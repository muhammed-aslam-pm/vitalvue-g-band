import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:veepoo_sdk/veepoo_sdk.dart';
import '../config/vitalvue_config.dart';
import '../engine/rr_estimation_engine.dart';
import '../engine/personal_baseline_engine.dart';
import '../protocol/veepoo_protocol.dart';
import 'vital_consistency_tracker.dart';

class VitalsScheduleDurations {
  const VitalsScheduleDurations({
    this.spo2Duration = const Duration(seconds: 40),
    this.breathDuration = const Duration(seconds: 30),
    this.tempDuration = const Duration(seconds: 20),
    this.bpDuration = const Duration(seconds: 60),
    this.stressDuration = const Duration(seconds: 55),
    this.hrHrvDuration = const Duration(seconds: 40),
    this.ingestInterval = const Duration(seconds: 60),
    this.hrInterval = const Duration(minutes: 10),
    this.tempInterval = const Duration(hours: 1),
    this.rrInterval = const Duration(hours: 1),
    this.bpInterval = const Duration(hours: 4),
  });

  factory VitalsScheduleDurations.fromProfile(VitalVueProfileConfig config) {
    return VitalsScheduleDurations(
      spo2Duration: config.spo2DetectionDuration,
      breathDuration: config.breathDetectionDuration,
      tempDuration: config.tempDetectionDuration,
      bpDuration: config.bpDetectionDuration,
      stressDuration: config.stressDetectionDuration,
      hrHrvDuration: config.hrDetectionDuration,
      ingestInterval: config.ingestInterval,
      hrInterval: config.hrInterval,
      tempInterval: config.tempInterval,
      rrInterval: config.rrInterval,
      bpInterval: config.bpInterval,
    );
  }

  final Duration spo2Duration;
  final Duration breathDuration;
  final Duration tempDuration;
  final Duration bpDuration;
  final Duration stressDuration;
  final Duration hrHrvDuration;
  final Duration ingestInterval;
  final Duration hrInterval;
  final Duration tempInterval;
  final Duration rrInterval;
  final Duration bpInterval;
}

class BandSessionService {
  BandSessionService({
    required this.patientId,
    required this.deviceId,
    required PersonalInfo personalInfo,
    required this.onIngest,
    this.onHistoryRecords,
    this.onHistoryComplete,
    VitalVueProfileConfig? profileConfig,
    VitalsScheduleDurations? scheduleDurations,
    VeepooSdk? sdk,
    DateTime Function()? nowProvider,
  })  : profileConfig = profileConfig ?? VitalVueProfileConfig.current,
        scheduleDurations = scheduleDurations ??
            VitalsScheduleDurations.fromProfile(profileConfig ?? VitalVueProfileConfig.current),
        _personalInfo = personalInfo,
        _sdk = sdk ?? VeepooSdk(),
        _now = nowProvider ?? DateTime.now {
    _rrEngine = RrEstimationEngine(
      publicationInterval: (profileConfig ?? VitalVueProfileConfig.current).rrInterval,
      isHospitalMode: (profileConfig ?? VitalVueProfileConfig.current).mode.isHospital,
    );
    _baselineEngine = PersonalBaselineEngine(
      profileConfig: profileConfig ?? VitalVueProfileConfig.current,
    );

    _consistencyTracker = VitalConsistencyTracker(
      patientId: patientId,
      deviceId: deviceId,
      onMetricsChanged: (metrics) {
        _emit(_state.copyWith(
          consistencyScore: metrics.consistencyScore,
          cycleCount: metrics.totalCyclesCompleted,
          activePhase: metrics.currentPhaseName,
          vitalGapWarning: metrics.activeWarning,
        ));
      },
      onSchedulerStallDetected: (stalledPhase) async {
        debugPrint('[BandSession] ⚡ Auto-recovering from stalled phase: $stalledPhase');
        _schedulerTimer?.cancel();
        _schedulerTimer = null;
        _earlyCompleteTimer?.cancel();
        _earlyCompleteTimer = null;
        try {
          if (_activePhases.isNotEmpty && _currentPhaseIndex < _activePhases.length) {
            final current = _activePhases[_currentPhaseIndex];
            await current.stop();
          }
        } catch (_) {}
        _currentPhaseIndex++;
        _runNextPhase();
      },
    );
  }

  final int patientId;
  final String deviceId;
  final PersonalInfo _personalInfo;
  final Future<void> Function(BandState state) onIngest;
  final Future<void> Function(List<Map<String, dynamic>> records)? onHistoryRecords;
  final Future<void> Function()? onHistoryComplete;
  final VitalVueProfileConfig profileConfig;
  final VitalsScheduleDurations scheduleDurations;

  late final RrEstimationEngine _rrEngine;
  late final PersonalBaselineEngine _baselineEngine;
  Timer? _baselineTimer;

  // Measurement timestamps for freshness evaluation
  DateTime _lastHrTime = DateTime.now();
  DateTime _lastRrTime = DateTime.now();
  DateTime _lastSpo2Time = DateTime.now();
  DateTime _lastBpTime = DateTime.now();
  DateTime _lastTempTime = DateTime.now();
  DateTime _lastHrvTime = DateTime.now();
  DateTime _lastStressTime = DateTime.now();

  final VeepooSdk _sdk;
  final DateTime Function() _now;

  late final VitalConsistencyTracker _consistencyTracker;
  VitalConsistencyTracker get consistencyTracker => _consistencyTracker;

  BandState _state = const BandState();
  final _controller = StreamController<BandState>.broadcast();
  Stream<BandState> get stateStream => _controller.stream;
  BandState get currentState => _state;

  StreamSubscription? _eventSub;
  Timer? _hrIngestTimer;   // fires every ingestInterval → ingest current vitals
  Timer? _otherTimer;      // fires every 5 min → restart BP / SpO2 / Temp
  Timer? _watchdogTimer;   // fires every 2s → evaluates off-wrist status & vital consistency
  Timer? _earlyCompleteTimer; // completes single-shot phases (BP / Stress) early once result arrives
  DateTime _lastValidPulseTime = DateTime.now();
  int _activeNoVitalSeconds = 0; // increments ONLY while actively measuring (never during Standby)
  bool _currentPhaseHadValidVital = false;
  bool _currentRoundHadValidVital = false;
  bool _isFinishingPhase = false;
  int _consecutiveFailedPhases = 0;
  int _consecutiveFailedRounds = 0;
  int _consecutiveWearErrorPhases = 0;
  int _phaseWearErrorCount = 0;
  int _phaseBusyCount = 0;
  bool _phaseCharging = false;
  Completer<void>? _historyReadCompleter;
  bool _isHrHardwareSupported = true;
  bool _isSpo2HardwareSupported = true;
  bool _isBpHardwareSupported = true;
  bool _isTempHardwareSupported = true;
  bool _isStressHardwareSupported = true;
  bool _isBreathHardwareSupported = false;
  Timer? _bpMeasureTimer;

  // Off-wrist & per-phase diagnostic logging counters (non-functional telemetry)
  int _phasePacketCount = 0;
  int _phaseValidCount = 0;
  int _phaseInvalidCount = 0;
  bool _phaseFirstValidLogged = false;
  bool _phaseFirstInvalidLogged = false;
  DateTime? _removedAt;
  DateTime? _lastWatchdogLogTime;
  int _lastLoggedWatchdogThresholdPct = -1;

  String _ts() {
    final now = _now();
    final h = now.hour.toString().padLeft(2, '0');
    final m = now.minute.toString().padLeft(2, '0');
    final s = now.second.toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  // Battery-optimized scheduled round tracking (Consumer mode)
  DateTime? _lastTempScheduledTime;
  DateTime? _lastRrScheduledTime;
  DateTime? _lastBpScheduledTime;
  DateTime _roundStartTime = DateTime.now();
  bool _isInitialCycle = true;
  bool _isStandby = false;
  List<_MeasurementPhase> _activePhases = [];
  int _currentPhaseIndex = 0;

  final List<double> _recentRrIntervals = [];

  void _resetOffWristTracking() {
    _activeNoVitalSeconds = 0;
    _consecutiveFailedPhases = 0;
    _consecutiveFailedRounds = 0;
    _consecutiveWearErrorPhases = 0;
    _phaseWearErrorCount = 0;
    _phaseBusyCount = 0;
    _phaseCharging = false;
    _currentPhaseHadValidVital = false;
    _currentRoundHadValidVital = false;
    _lastValidPulseTime = _now();
    _lastLoggedWatchdogThresholdPct = -1;
    _removedAt = null;
  }

  void _confirmBandRemoved([String reason = 'hardware']) {
    if (!_state.isRemoved) {
      final now = _now();
      _removedAt = now;
      final noPulseSec = now.difference(_lastValidPulseTime).inSeconds;
      final activePhaseName = _activePhases.isNotEmpty && _currentPhaseIndex < _activePhases.length
          ? _activePhases[_currentPhaseIndex].name
          : _state.activePhase;
      debugPrint(
        '[OffWrist][${_ts()}] 🚨 TRIGGERED isRemoved=true | reason="$reason" | mode=${profileConfig.mode.name} | '
        'activeNoVital=${_activeNoVitalSeconds}s | noPulseWall=${noPulseSec}s | '
        'consecFailedPhases=$_consecutiveFailedPhases | consecFailedRounds=$_consecutiveFailedRounds | '
        'wearErrPhases=$_consecutiveWearErrorPhases | standby=$_isStandby | '
        'phase="$activePhaseName" | cycle=${_state.cycleCount} | '
        'lastVitals(hr=${_state.hr},spo2=${_state.spo2},rr=${_state.respiratoryRate},'
        'temp=${_state.tempC.toStringAsFixed(1)},bp=${_state.systolic}/${_state.diastolic},stress=${_state.stress},bat=${_state.battery}%)',
      );
      _emit(_state.copyWith(
        isRemoved: true,
        hr: 0,
        spo2: 0,
      ));
      // Trigger immediate ingest so cloud and database receive is_removed=true without delay
      onIngest(_state);
    }
  }

  void _onValidVitalsReceived([String? info]) {
    final now = _now();
    final hadFailedPhases = _consecutiveFailedPhases;
    final hadFailedRounds = _consecutiveFailedRounds;
    final prevActiveNoVital = _activeNoVitalSeconds;
    _currentPhaseHadValidVital = true;
    _currentRoundHadValidVital = true;
    _consecutiveFailedPhases = 0;
    _consecutiveFailedRounds = 0;
    _consecutiveWearErrorPhases = 0;
    _activeNoVitalSeconds = 0;
    _lastValidPulseTime = now;
    _lastLoggedWatchdogThresholdPct = -1;
    if (_state.isRemoved) {
      final removedDur = _removedAt != null ? now.difference(_removedAt!).inSeconds : -1;
      _removedAt = null;
      debugPrint(
        '[OffWrist][${_ts()}] ✅ CLEARED isRemoved=false | reason="valid vital: $info" | '
        'removedDuration=${removedDur}s | prevConsecFailed=$hadFailedPhases',
      );
      _emit(_state.copyWith(isRemoved: false));
      onIngest(_state);
    } else if (hadFailedPhases > 0 || hadFailedRounds > 0 || prevActiveNoVital > 0) {
      debugPrint(
        '[OffWrist][${_ts()}] 🔄 Pulse timer reset by "$info" (prevActiveNoVital=${prevActiveNoVital}s, cleared consecFailed=$hadFailedPhases/$hadFailedRounds)',
      );
    }
  }

  void _processHrvFromHeartRate(int hr) {
    if (hr <= 20 || hr >= 220) return;
    final rrMs = 60000.0 / hr;
    _recentRrIntervals.add(rrMs);
    if (_recentRrIntervals.length > 30) {
      _recentRrIntervals.removeAt(0);
    }
    if (_recentRrIntervals.length >= 5) {
      double sumSqDiff = 0.0;
      for (int i = 0; i < _recentRrIntervals.length - 1; i++) {
        final diff = _recentRrIntervals[i + 1] - _recentRrIntervals[i];
        sumSqDiff += diff * diff;
      }
      final rmssd = math.sqrt(sumSqDiff / (_recentRrIntervals.length - 1)).round();
      if (rmssd > 10 && rmssd < 200) {
        _lastHrvTime = DateTime.now();
        _rrEngine.addHrv(rmssd);
        _emit(_state.copyWith(hrv: rmssd));
      }
    }
  }

  void _recalculatePersonalBaseline() {
    if (_state.connectionStatus != BleConnectionStatus.connected) return;
    final report = _baselineEngine.evaluate(
      hr: _state.hr,
      hrTimestamp: _lastHrTime,
      rr: _state.respiratoryRate,
      rrTimestamp: _lastRrTime,
      spo2: _state.spo2,
      spo2Timestamp: _lastSpo2Time,
      systolicBp: _state.systolic ?? 0,
      diastolicBp: _state.diastolic ?? 0,
      bpTimestamp: _lastBpTime,
      tempC: _state.tempC,
      tempTimestamp: _lastTempTime,
      hrv: _state.hrv ?? 0,
      hrvTimestamp: _lastHrvTime,
      stress: _state.stress ?? 0,
      stressTimestamp: _lastStressTime,
      steps: _state.steps,
      totalSleepMinutes: _state.totalSleepMinutes,
    );

    _emit(_state.copyWith(
      news2Score: report.news2Score,
      personalBaselineScore: report.personalBaselineScore,
      trendStatus: report.trend.name,
      parameterFreshness: report.freshnessMap.map((k, v) => MapEntry(k, v.name)),
      clinicalSummary: report.clinicalSummary,
    ));
    debugPrint('[BandSession] 📊 Baseline Score: ${report.personalBaselineScore}/100, NEWS2: ${report.news2Score}, Trend: ${report.trend.displayName}');
  }

  void _tickWatchdog() {
    if (_state.connectionStatus != BleConnectionStatus.connected) return;
    if (_state.isEcgMeasuring) return;

    final now = _now();
    // Accrue no-vital time ONLY while actively executing sensor phases (never during Standby sleep).
    if (!_isStandby && _activePhases.isNotEmpty) {
      _activeNoVitalSeconds += 2;
    }

    final maxActiveNoVitalSeconds = profileConfig.isHospital ? 270 : 300;
    final pct = maxActiveNoVitalSeconds > 0
        ? ((_activeNoVitalSeconds * 100) ~/ maxActiveNoVitalSeconds)
        : 0;
    final milestone = pct >= 90 ? 90 : (pct >= 75 ? 75 : (pct >= 50 ? 50 : (pct >= 25 ? 25 : 0)));
    final periodicDue = _lastWatchdogLogTime == null || now.difference(_lastWatchdogLogTime!).inSeconds >= 60;
    if (periodicDue || milestone > _lastLoggedWatchdogThresholdPct) {
      _lastWatchdogLogTime = now;
      if (milestone > _lastLoggedWatchdogThresholdPct) {
        _lastLoggedWatchdogThresholdPct = milestone;
      }
      final activePhaseName = _activePhases.isNotEmpty && _currentPhaseIndex < _activePhases.length
          ? _activePhases[_currentPhaseIndex].name
          : _state.activePhase;
      final wallNoPulse = now.difference(_lastValidPulseTime).inSeconds;
      debugPrint(
        '[OffWrist][Watchdog][${_ts()}] isRemoved=${_state.isRemoved} | '
        'activeNoVital=${_activeNoVitalSeconds}s/${maxActiveNoVitalSeconds}s ($pct%) | wallNoPulse=${wallNoPulse}s | '
        'consecPhases=$_consecutiveFailedPhases consecRounds=$_consecutiveFailedRounds wearErrPhases=$_consecutiveWearErrorPhases | '
        'standby=$_isStandby | phase="$activePhaseName" | cycle=${_state.cycleCount}',
      );
    }

    final watchdogTriggered = profileConfig.isHospital
        ? _activeNoVitalSeconds >= maxActiveNoVitalSeconds
        : (!_isStandby &&
            _activeNoVitalSeconds >= maxActiveNoVitalSeconds &&
            (_consecutiveFailedRounds >= 1 || _consecutiveFailedPhases >= 4));
    if (watchdogTriggered && !_state.isRemoved) {
      debugPrint('[OffWrist][${_ts()}] ⚠️ WATCHDOG EXPIRED: ${_activeNoVitalSeconds}s active no-vitals (limit=${maxActiveNoVitalSeconds}s).');
      _confirmBandRemoved('watchdog_expired (${_activeNoVitalSeconds}s active no vitals)');
    }

    // 24/7 Vital Consistency & Anomaly Watchdog evaluation
    final currentDuration = _activePhases.isNotEmpty && _currentPhaseIndex < _activePhases.length
        ? _activePhases[_currentPhaseIndex].duration
        : const Duration(seconds: 40);

    _consistencyTracker.evaluateConsistency(
      isConnected: _state.connectionStatus == BleConnectionStatus.connected,
      isRemoved: _state.isRemoved,
      currentPhaseDuration: currentDuration,
      isStandby: _isStandby,
    );
  }

  Future<bool> connect(String macAddress) async {
    _emit(_state.copyWith(connectionStatus: BleConnectionStatus.connecting));

    // Listen to events from the Native SDK
    _eventSub ??= _sdk.events.listen(_onEvent);

    bool ok = await _sdk.connect(macAddress);
    if (!ok) {
      debugPrint('[BandSession] First connection attempt failed. Retrying in 1.2s...');
      await Future.delayed(const Duration(milliseconds: 1200));
      ok = await _sdk.connect(macAddress);
    }

    if (!ok) {
      _emit(_state.copyWith(
        connectionStatus: BleConnectionStatus.disconnected,
        errorMessage: 'Connection failed',
      ));
      return false;
    }
    return true;
  }

  @visibleForTesting
  void handleEventForTesting(Map<String, dynamic> event) => _onEvent(event);

  @visibleForTesting
  void tickWatchdogForTesting() => _tickWatchdog();

  void _onEvent(Map<String, dynamic> event) {
    final type = event['type'] as String?;
    if (type == null) return;
    _consistencyTracker.recordBlePacket();
    
    switch(type) {
      case 'connectionState':
        final state = event['state'] as int;
        final isDisconnect = state == 0 || state == 32; // DEV_DISCONNECTED / STATUS_DISCONNECTED
        final isConnect = state == 1 || state == 2 || state == 16; // DEV_CONNECTING / DEV_CONNECTED / STATUS_CONNECTED
        final handled = isDisconnect ? 'DISCONNECT' : (isConnect ? 'CONNECTED' : 'IGNORED');
        debugPrint('[BandSession][${_ts()}] connectionState state=$state -> $handled');
        if (isDisconnect) {
            _handleDisconnect();
        } else if (isConnect) {
            _emit(_state.copyWith(
              connectionStatus: BleConnectionStatus.connected,
              clearError: true,
            ));
            // Do NOT call _runInitPhase() here. Wait for notifyState.
        }
        break;
      case 'deviceSupport':
        _isHrHardwareSupported = event['hr'] as bool? ?? true;
        _isSpo2HardwareSupported = event['spo2'] as bool? ?? true;
        _isBpHardwareSupported = event['bp'] as bool? ?? true;
        _isTempHardwareSupported = event['temp'] as bool? ?? true;
        _isStressHardwareSupported = event['stress'] as bool? ?? true;
        if (event.containsKey('breath')) {
          _isBreathHardwareSupported = event['breath'] as bool? ?? false;
        }
        debugPrint(
          '[BandSession][${_ts()}] deviceSupport updated: hr=$_isHrHardwareSupported spo2=$_isSpo2HardwareSupported '
          'bp=$_isBpHardwareSupported temp=$_isTempHardwareSupported stress=$_isStressHardwareSupported '
          'breath=$_isBreathHardwareSupported checkWear=${event['checkWear']} wearDetect=${event['wearDetectStatus']}',
        );
        break;
      case 'notifyState':
        debugPrint('[BandSession][${_ts()}] notifyState state=${event['state']} → starting init phase');
        // Fallback: ensure the connection status is set to connected so the scheduler runs
        _emit(_state.copyWith(
          connectionStatus: BleConnectionStatus.connected,
          clearError: true,
        ));
        _runInitPhase();
        break;
      case 'heartRate':
        final hrVal = event['value'] as int;
        final isValid = hrVal > 20 && hrVal < 250;
        _phasePacketCount++;
        if (isValid) {
          _phaseValidCount++;
          if (!_phaseFirstValidLogged) {
            _phaseFirstValidLogged = true;
            debugPrint('[BandSession][${_ts()}] ❤️ HR first valid=$hrVal');
          }
          _onValidVitalsReceived('HR $hrVal bpm');
          _consistencyTracker.recordVitalReading('hr', hrVal);
          _lastHrTime = DateTime.now();
          _rrEngine.addHeartRate(hrVal);
          _processHrvFromHeartRate(hrVal);

          final publishedRr = _rrEngine.pollValidatedRr();
          if (publishedRr != null) {
            _lastRrTime = publishedRr.timestamp;
            _emit(_state.copyWith(
              hr: hrVal,
              respiratoryRate: publishedRr.respiratoryRate,
              isRrValidated: publishedRr.isValidated,
              rrConfidence: publishedRr.confidence,
              rrSource: publishedRr.source,
              isRemoved: false,
            ));
          } else {
            _emit(_state.copyWith(hr: hrVal, isRemoved: false));
          }
        } else {
          _phaseInvalidCount++;
          if (!_phaseFirstInvalidLogged) {
            _phaseFirstInvalidLogged = true;
            debugPrint('[BandSession][${_ts()}] ⚠️ HR invalid val=$hrVal');
          }
        }
        break;
      case 'spo2':
        final spo2Val = event['value'] as int;
        final isValid = spo2Val > 50 && spo2Val <= 100;
        _phasePacketCount++;
        if (isValid) {
          _phaseValidCount++;
          if (!_phaseFirstValidLogged) {
            _phaseFirstValidLogged = true;
            debugPrint('[BandSession][${_ts()}] 🩸 SpO2 first valid=$spo2Val%');
          }
          _onValidVitalsReceived('SpO2 $spo2Val%');
          _consistencyTracker.recordVitalReading('spo2', spo2Val);
          _lastSpo2Time = DateTime.now();
          _rrEngine.addSpo2(spo2Val);
          _emit(_state.copyWith(spo2: spo2Val, isRemoved: false));
        } else {
          _phaseInvalidCount++;
          if (!_phaseFirstInvalidLogged) {
            _phaseFirstInvalidLogged = true;
            debugPrint('[BandSession][${_ts()}] ⚠️ SpO2 invalid val=$spo2Val');
          }
        }
        break;
      case 'respiratoryRate':
        final rrVal = event['value'] as int? ?? 0;
        final isValid = rrVal >= 5 && rrVal <= 60;
        _phasePacketCount++;
        if (isValid) {
          _phaseValidCount++;
          if (!_phaseFirstValidLogged) {
            _phaseFirstValidLogged = true;
            debugPrint('[BandSession][${_ts()}] 🫁 RR first valid=$rrVal rpm');
          }
          _onValidVitalsReceived('RR $rrVal rpm');
          _consistencyTracker.recordVitalReading('rr', rrVal);
          _lastRrTime = DateTime.now();
          _rrEngine.addHardwareBreathRate(rrVal);
          final publishedRr = _rrEngine.pollValidatedRr(force: true);
          _emit(_state.copyWith(
            respiratoryRate: publishedRr?.respiratoryRate ?? rrVal,
            isRrValidated: publishedRr?.isValidated ?? true,
            rrConfidence: publishedRr?.confidence ?? 0.90,
            rrSource: publishedRr?.source ?? 'hardware_sensor',
            isRemoved: false,
          ));
        } else {
          _phaseInvalidCount++;
          if (!_phaseFirstInvalidLogged) {
            _phaseFirstInvalidLogged = true;
            debugPrint('[BandSession][${_ts()}] ⚠️ RR invalid val=$rrVal');
          }
        }
        break;
      case 'bloodPressure':
        final sys = event['sys'] as int;
        final dia = event['dia'] as int;
        // Veepoo SDK docs: systolic range [60-300], diastolic range [20-200]
        final isValid = sys >= 60 && dia >= 20;
        _phasePacketCount++;
        debugPrint('[BandSession][${_ts()}] 💉 bp=$sys/$dia (valid: $isValid)');
        if (isValid) {
          _phaseValidCount++;
          _onValidVitalsReceived('BP $sys/$dia');
          _consistencyTracker.recordVitalReading('bp', sys);
          _lastBpTime = _now();
          _emit(_state.copyWith(systolic: sys, diastolic: dia, isRemoved: false));
          _scheduleEarlyPhaseFinish('Blood Pressure');
        } else {
          _phaseInvalidCount++;
        }
        break;
      case 'temperature':
        final tempVal = (event['value'] as num).toDouble();
        final tempBaseVal = (event['valueBase'] as num?)?.toDouble() ?? 0.0;
        _phasePacketCount++;
        
        double? validBodyTemp;
        double? validSkinTemp;
        if (tempVal > 30.0 && tempVal < 45.0) {
          validBodyTemp = tempVal;
          _lastTempTime = DateTime.now();
          _consistencyTracker.recordVitalReading('temp', validBodyTemp);
        }
        if (tempBaseVal > 30.0 && tempBaseVal < 45.0) {
          validSkinTemp = tempBaseVal;
        }
        if (validBodyTemp != null || validSkinTemp != null) {
          _phaseValidCount++;
          if (!_phaseFirstValidLogged) {
            _phaseFirstValidLogged = true;
            debugPrint('[BandSession][${_ts()}] 🌡️ Temp first valid core=${tempVal.toStringAsFixed(1)} skin=${tempBaseVal.toStringAsFixed(1)}');
          }
        } else {
          _phaseInvalidCount++;
          if (!_phaseFirstInvalidLogged) {
            _phaseFirstInvalidLogged = true;
            debugPrint('[BandSession][${_ts()}] ⚠️ Temp out-of-range core=$tempVal skin=$tempBaseVal');
          }
        }
        // Note: Temperature sensor does not measure pulse and retains heat after removal.
        // It must NOT reset _lastValidPulseTime or clear isRemoved.
        _emit(_state.copyWith(
          tempC: validBodyTemp ?? _state.tempC,
          tempSkin: validSkinTemp ?? _state.tempSkin,
        ));
        break;
      case 'sportData':
        final stepsVal = event['step'] as int? ?? 0;
        final disVal = (event['distance'] as num?)?.toDouble() ?? 0.0;
        final kcalVal = (event['calories'] as num?)?.toDouble() ?? 0.0;
        debugPrint('[BandSession][${_ts()}] 🏃 sportData: steps=$stepsVal dis=$disVal kcal=$kcalVal');
        _rrEngine.addMotion(stepsVal);
        _emit(_state.copyWith(
          steps: stepsVal,
          distanceKm: disVal,
          calories: kcalVal,
        ));
        break;
      case 'hrv':
        final hrvVal = event['value'] as int? ?? 0;
        _phasePacketCount++;
        debugPrint('[BandSession][${_ts()}] 💓 hrv=$hrvVal');
        if (hrvVal > 0) {
          _phaseValidCount++;
          _onValidVitalsReceived('HRV $hrvVal ms');
          _consistencyTracker.recordVitalReading('hrv', hrvVal);
          _lastHrvTime = DateTime.now();
          _rrEngine.addHrv(hrvVal);
          _emit(_state.copyWith(hrv: hrvVal, isRemoved: false));
        } else {
          _phaseInvalidCount++;
        }
        break;
      case 'stress':
        final stressVal = event['value'] as int? ?? 0;
        _phasePacketCount++;
        debugPrint('[BandSession][${_ts()}] ☯️ stress=$stressVal');
        if (stressVal > 0) {
          _phaseValidCount++;
          _onValidVitalsReceived('Stress $stressVal');
          _consistencyTracker.recordVitalReading('stress', stressVal);
          _lastStressTime = _now();
          _emit(_state.copyWith(stress: stressVal, isRemoved: false));
          _scheduleEarlyPhaseFinish('Stress');
        } else {
          _phaseInvalidCount++;
        }
        break;
      case 'battery':
        final batteryVal = event['value'] as int? ?? 0;
        debugPrint('[BandSession][${_ts()}] 🔋 battery=$batteryVal%');
        if (batteryVal > 0) {
          _emit(_state.copyWith(battery: batteryVal));
        }
        break;
      case 'wearError':
        final sensor = event['sensor'] as String? ?? 'unknown';
        final reason = event['reason'] as String? ?? 'wear_error';
        final isCharging = event['isCharging'] as bool? ?? false;
        _phasePacketCount++;
        _phaseWearErrorCount++;
        if (isCharging) _phaseCharging = true;
        if (!_phaseFirstInvalidLogged) {
          _phaseFirstInvalidLogged = true;
          debugPrint('[OffWrist][${_ts()}] ⚠️ Hardware wearError sensor=$sensor reason=$reason isCharging=$isCharging (count=$_phaseWearErrorCount)');
        }
        break;
      case 'sensorBusy':
        _phasePacketCount++;
        _phaseBusyCount++;
        break;
      case 'checkWear':
        // Legacy event handler kept only for explicit removal reports
        final isRemovedVal = event['isRemoved'] as bool? ?? false;
        debugPrint('[OffWrist][${_ts()}] ℹ️ native checkWear event=$event (isRemovedVal=$isRemovedVal, current=${_state.isRemoved})');
        if (isRemovedVal && !_state.isRemoved) {
          _confirmBandRemoved('checkWear');
        }
        break;
      case 'checkWearStatus':
        debugPrint('[OffWrist][${_ts()}] ℹ️ native checkWearStatus event=$event');
        break;
      case 'sleepData':
        final total = event['totalSleepMinutes'] as int? ?? 0;
        final deep = event['deepSleepMinutes'] as int? ?? 0;
        final light = event['lightSleepMinutes'] as int? ?? 0;
        final rem = event['remSleepMinutes'] as int? ?? 0;
        final wake = event['wakeCount'] as int? ?? 0;
        final quality = event['sleepQuality'] as int? ?? 0;
        debugPrint('[BandSession] 😴 sleepData total=$total deep=$deep light=$light rem=$rem wake=$wake quality=$quality');
        _emit(_state.copyWith(
          totalSleepMinutes: total,
          deepSleepMinutes: deep,
          lightSleepMinutes: light,
          remSleepMinutes: rem,
          wakeCount: wake,
          sleepQuality: quality,
        ));
        break;
      case 'ecgState':
        final progress = event['progress'] as int? ?? 0;
        final statusName = event['deviceStatus'] as String? ?? '';
        final unpassWear = event['unpassWear'] as bool? ?? false;
        final hrVal = event['hr'] as int? ?? 0;
        final hrvVal = event['hrv'] as int? ?? 0;

        String? msg;
        if (unpassWear) {
          msg = 'Touch lost - Place index finger firmly on top electrode';
        } else if (statusName == 'KEEP_QUIT') {
          msg = 'Measuring... Keep still and stay calm';
        } else if (statusName == 'BUSY') {
          msg = 'Device busy... Please wait';
        } else if (progress >= 100) {
          msg = 'ECG Analysis Complete';
        } else {
          msg = 'Measuring ECG ($progress%)';
        }

        final isDone = progress >= 100;
        final finalHr = hrVal > 0 ? hrVal : _state.hr;
        final finalHrv = hrvVal > 0 ? hrvVal : _state.hrv;

        EcgResultData? fallbackRes = _state.lastEcgResult;
        if (isDone && fallbackRes == null) {
          fallbackRes = EcgResultData(
            isSuccess: true,
            aveHeart: finalHr,
            aveHrv: finalHrv ?? 0,
            aveQt: 0,
            aveResRate: 0,
            diseaseResult: 0,
            timestamp: DateTime.now(),
          );
        }

        _emit(_state.copyWith(
          isEcgMeasuring: !isDone,
          ecgProgress: progress,
          unpassWear: unpassWear,
          ecgStatusMessage: msg,
          hr: finalHr,
          hrv: finalHrv,
          lastEcgResult: fallbackRes,
        ));

        if (isDone) {
          try {
            _sdk.stopDetectEcg();
          } catch (_) {}
          _resumeAfterEcg();
        }
        break;
      case 'ecgAdc':
        if (!_state.isEcgMeasuring) break;
        final rawAdc = (event['adc'] as List<dynamic>?)?.map((e) => e as int).toList() ?? [];
        if (rawAdc.isNotEmpty) {
          final updatedPoints = List<int>.from(_state.ecgAdcPoints)..addAll(rawAdc);
          if (updatedPoints.length > 300) {
            updatedPoints.removeRange(0, updatedPoints.length - 300);
          }
          _emit(_state.copyWith(ecgAdcPoints: updatedPoints));
        }
        break;
      case 'ecgResult':
        final isSuccess = event['isSuccess'] as bool? ?? false;
        final aveHeart = event['aveHeart'] as int? ?? 0;
        final aveHrv = event['aveHrv'] as int? ?? 0;
        final aveQt = event['aveQt'] as int? ?? 0;
        final aveResRate = event['aveResRate'] as int? ?? 0;
        final diseaseResult = event['diseaseResult'] as int? ?? 0;

        final res = EcgResultData(
          isSuccess: isSuccess,
          aveHeart: aveHeart,
          aveHrv: aveHrv,
          aveQt: aveQt,
          aveResRate: aveResRate,
          diseaseResult: diseaseResult,
          timestamp: DateTime.now(),
        );

        _emit(_state.copyWith(
          isEcgMeasuring: false,
          ecgProgress: 100,
          lastEcgResult: res,
          hr: aveHeart > 0 ? aveHeart : _state.hr,
          hrv: aveHrv > 0 ? aveHrv : _state.hrv,
        ));

        try {
          _sdk.stopDetectEcg();
        } catch (_) {}
        _resumeAfterEcg();
        break;
      case 'ecgDiagnosis':
        final diseaseRisk = event['diseaseRisk'] as int? ?? 0;
        final pressureIndex = event['pressureIndex'] as int? ?? 0;
        final fatigueIndex = event['fatigueIndex'] as int? ?? 0;
        final myocarditisRisk = event['myocarditisRisk'] as int? ?? 0;
        final chdRisk = event['chdRisk'] as int? ?? 0;
        final angioscleroticRisk = event['angioscleroticRisk'] as int? ?? 0;

        final diag = EcgDiagnosisData(
          diseaseRisk: diseaseRisk,
          pressureIndex: pressureIndex,
          fatigueIndex: fatigueIndex,
          myocarditisRisk: myocarditisRisk,
          chdRisk: chdRisk,
          angioscleroticRisk: angioscleroticRisk,
        );

        _emit(_state.copyWith(
          lastEcgDiagnosis: diag,
          stress: pressureIndex > 0 ? pressureIndex : _state.stress,
        ));
        break;
      case 'originVitalsHistory':
        final rawRecords = event['records'] as List<dynamic>?;
        if (rawRecords != null && rawRecords.isNotEmpty) {
          final mapped = rawRecords.map((e) => Map<String, dynamic>.from(e as Map)).toList();
          debugPrint('[BandSession] 📦 Received ${mapped.length} historical 5-minute vitals from band');
          onHistoryRecords?.call(mapped);
          _seedLatestVitalsFromHistory(mapped);
        }
        break;
      case 'originHrvHistory':
      case 'originSpo2History':
        final rawRecords = event['records'] as List<dynamic>?;
        if (rawRecords != null && rawRecords.isNotEmpty) {
          final mapped = rawRecords.map((e) => Map<String, dynamic>.from(e as Map)).toList();
          debugPrint('[BandSession] 📦 Received ${mapped.length} auxiliary history items ($type) from band');
          onHistoryRecords?.call(mapped);
          if (type == 'originSpo2History') {
            _seedLatestVitalsFromHistory(mapped);
          }
        }
        break;
      case 'originDataComplete':
        debugPrint('[BandSession] 🏁 Band historical data reading complete');
        if (_historyReadCompleter != null && !_historyReadCompleter!.isCompleted) {
          _historyReadCompleter!.complete();
        }
        onHistoryComplete?.call();
        break;
      default:
        debugPrint('[BandSession] Unknown event type: $type, data=$event');
        break;
    }
  }

  Timer? _schedulerTimer;

  void _runInitPhase() async {
    _resetOffWristTracking();
    if (_state.isRemoved) {
      _emit(_state.copyWith(isRemoved: false));
    }

    final watchdogSec = profileConfig.isHospital ? 270 : 300;
    final standbyMin = profileConfig.hrInterval.inMinutes;
    debugPrint(
      '[BandSession][${_ts()}] ── INIT START (mode=${profileConfig.mode.name}, hrInt=${profileConfig.hrInterval.inSeconds}s, '
      'ingestInt=${scheduleDurations.ingestInterval.inSeconds}s, activeWatchdog=${watchdogSec}s, standby=${standbyMin}m) ──',
    );

    final ok = await _sdk.confirmDevicePwd("0000");
    debugPrint('[BandSession][${_ts()}] Init pwd=${ok ? "OK" : "FAILED"}');
    if (!ok) {
        debugPrint('[BandSession][${_ts()}] ❌ Password verification failed! Aborting init.');
        return;
    }
    
    final infoOk = await _sdk.syncPersonInfo(
      sex: _personalInfo.sex,
      height: _personalInfo.heightCm,
      weight: _personalInfo.weightKg,
      age: _personalInfo.age,
      targetStep: 8000,
    );
    debugPrint('[BandSession][${_ts()}] Init personInfo=${infoOk ? "OK" : "FAILED"} (sex=${_personalInfo.sex}, h=${_personalInfo.heightCm}, w=${_personalInfo.weightKg}, age=${_personalInfo.age})');
    
    try {
      await _sdk.enableAutoDetectSettings(
        isConsumer: profileConfig.isConsumer,
        autoBp: profileConfig.isHospital,
      );
      await Future<void>.delayed(const Duration(milliseconds: 600));

      try {
        _isBreathHardwareSupported = await _sdk.isBreathSupported();
        debugPrint('[BandSession][${_ts()}] Init breathSupported=$_isBreathHardwareSupported');
      } catch (_) {
        _isBreathHardwareSupported = false;
      }

      await _sdk.readBattery();
      await Future<void>.delayed(const Duration(milliseconds: 600));

      await _sdk.readSportStep();
      await Future<void>.delayed(const Duration(milliseconds: 600));

      debugPrint('[BandSession][${_ts()}] Init reading historical origin data...');
      _historyReadCompleter = Completer<void>();
      await _sdk.readOriginData(day: -1);
      // Allow up to 35s for historical origin dump to finish before launching live sensors
      try {
        await _historyReadCompleter?.future.timeout(const Duration(seconds: 35));
      } catch (_) {
        debugPrint('[BandSession][${_ts()}] ⏱ Historical read timed out; settling BLE before live scheduler');
        await Future<void>.delayed(const Duration(milliseconds: 1000));
      }
    } catch (e) {
      debugPrint('[BandSession][${_ts()}] Error during init status/vitals: $e');
    }

    // Start watchdog timer and sequential rotation scheduler
    _resetOffWristTracking();
    _watchdogTimer?.cancel();
    _watchdogTimer =
        Timer.periodic(const Duration(seconds: 2), (_) => _tickWatchdog());
    _startScheduler();

    // Start Personal Baseline evaluation timer
    _recalculatePersonalBaseline();
    _baselineTimer?.cancel();
    _baselineTimer = Timer.periodic(profileConfig.personalBaselineInterval, (_) {
      _recalculatePersonalBaseline();
    });

    // ── HR ingest timer: periodic ingest ──────────────────────────────────
    // Ingests the current BandState to cloud & DB without interrupting active BLE sensors.
    _hrIngestTimer?.cancel();
    _hrIngestTimer = Timer.periodic(scheduleDurations.ingestInterval, (_) async {
      if (_state.connectionStatus == BleConnectionStatus.connected) {
        try {
          debugPrint('[BandSession][${_ts()}] ⏱ Routine ingest: hr=${_state.hr} spo2=${_state.spo2} rr=${_state.respiratoryRate} temp=${_state.tempC.toStringAsFixed(1)} bp=${_state.systolic}/${_state.diastolic} hrv=${_state.hrv} stress=${_state.stress} steps=${_state.steps} bat=${_state.battery}% isRemoved=${_state.isRemoved}');
          await onIngest(_state);
        } catch (e) {
          debugPrint('[BandSession][${_ts()}] ⚠️ Error during routine ingest: $e');
        }
      }
    });

    debugPrint('[BandSession][${_ts()}] ── INIT COMPLETE ──');
  }

  void _pollAndEmitRr({bool force = false}) {
    final published = _rrEngine.pollValidatedRr(force: force);
    if (published != null) {
      _lastRrTime = published.timestamp;
      _emit(_state.copyWith(
        respiratoryRate: published.respiratoryRate,
        isRrValidated: published.isValidated,
        rrConfidence: published.confidence,
        rrSource: published.source,
      ));
    }
  }

  Future<void> _stopAllSensors() async {
    try {
      await _sdk.stopDetectHeart();
      await _sdk.stopDetectSPO2();
      await _sdk.stopDetectBP();
      await _sdk.stopDetectTemp();
      await _sdk.stopDetectPressure();
      if (_isBreathHardwareSupported) {
        await _sdk.stopDetectBreath();
      }
    } catch (_) {}
  }

  Future<void> _startSensorPhase(Future<void> Function() startFn) async {
    await _stopAllSensors();
    await Future.delayed(const Duration(milliseconds: 1200));
    if (_state.connectionStatus != BleConnectionStatus.connected) return;
    await startFn();
  }

  _MeasurementPhase _buildHrPhase() {
    return _MeasurementPhase(
      name: 'Heart Rate & HRV',
      duration: scheduleDurations.hrHrvDuration,
      start: () => _startSensorPhase(() => _sdk.startDetectHeart()),
      stop: () async {
        await _sdk.stopDetectHeart();
        _pollAndEmitRr();
      },
    );
  }

  _MeasurementPhase _buildSpo2Phase() {
    return _MeasurementPhase(
      name: 'SpO2',
      duration: scheduleDurations.spo2Duration,
      start: () => _startSensorPhase(() => _sdk.startDetectSPO2()),
      stop: () async {
        await _sdk.stopDetectSPO2();
        _pollAndEmitRr();
      },
    );
  }

  _MeasurementPhase _buildBreathPhase() {
    return _MeasurementPhase(
      name: 'Respiration',
      duration: scheduleDurations.breathDuration,
      start: () => _startSensorPhase(() => _sdk.startDetectBreath()),
      stop: () async {
        await _sdk.stopDetectBreath();
        _pollAndEmitRr(force: true);
      },
    );
  }

  _MeasurementPhase _buildTempPhase() {
    return _MeasurementPhase(
      name: 'Temperature',
      duration: scheduleDurations.tempDuration,
      start: () => _startSensorPhase(() => _sdk.startDetectTemp()),
      stop: () async {
        await _sdk.stopDetectTemp();
      },
    );
  }

  _MeasurementPhase _buildBpPhase() {
    return _MeasurementPhase(
      name: 'Blood Pressure',
      duration: scheduleDurations.bpDuration,
      start: () => _startSensorPhase(() => _sdk.startDetectBP()),
      stop: () async {
        await _sdk.stopDetectBP();
      },
    );
  }

  _MeasurementPhase _buildStressPhase() {
    return _MeasurementPhase(
      name: 'Stress',
      duration: scheduleDurations.stressDuration,
      start: () => _startSensorPhase(() => _sdk.startDetectPressure()),
      stop: () async {
        await _sdk.stopDetectPressure();
        _pollAndEmitRr();
      },
    );
  }

  void _appendSupportedPhases(
    List<_MeasurementPhase> phases, {
    required bool includeBreath,
    required bool includeTemp,
    required bool includeBp,
    required bool includeStress,
  }) {
    if (_isHrHardwareSupported) {
      phases.add(_buildHrPhase());
    }
    if (_isSpo2HardwareSupported) {
      phases.add(_buildSpo2Phase());
    }
    if (includeBreath && _isBreathHardwareSupported) {
      phases.add(_buildBreathPhase());
    }
    if (includeTemp && _isTempHardwareSupported) {
      phases.add(_buildTempPhase());
    }
    if (includeBp && _isBpHardwareSupported) {
      phases.add(_buildBpPhase());
    }
    if (includeStress && _isStressHardwareSupported) {
      phases.add(_buildStressPhase());
    }
    if (phases.isEmpty) {
      phases.add(_buildHrPhase());
    }
  }

  List<_MeasurementPhase> _buildPhasesForCurrentRound() {
    final now = _now();
    final phases = <_MeasurementPhase>[];

    // In Hospital RPM mode: continuous rotation of all supported parameters
    if (profileConfig.isHospital) {
      _appendSupportedPhases(
        phases,
        includeBreath: true,
        includeTemp: true,
        includeBp: true,
        includeStress: true,
      );
      return phases;
    }

    // When band is currently Off-Wrist in Consumer mode, run fast HR+SpO2 spot check to recover quickly
    if (_state.isRemoved) {
      _appendSupportedPhases(
        phases,
        includeBreath: false,
        includeTemp: false,
        includeBp: false,
        includeStress: false,
      );
      return phases;
    }

    // 1. Initial Round on Connect: Measure ALL supported vitals to establish baseline
    if (_isInitialCycle) {
      debugPrint('[BandSession] ⚡ Initial Round: Measuring ALL supported vitals...');
      _appendSupportedPhases(
        phases,
        includeBreath: true,
        includeTemp: true,
        includeBp: true,
        includeStress: true,
      );
      return phases;
    }

    // 2. Routine Scheduled Cycles (Consumer mode)
    final tempDue = _state.tempC <= 0.0 ||
        _lastTempScheduledTime == null ||
        now.difference(_lastTempScheduledTime!) >= (scheduleDurations.tempInterval - const Duration(minutes: 5));

    final rrDue = _state.respiratoryRate <= 0 ||
        _lastRrScheduledTime == null ||
        now.difference(_lastRrScheduledTime!) >= (scheduleDurations.rrInterval - const Duration(minutes: 5));

    final bpDue = _state.systolic == null ||
        _lastBpScheduledTime == null ||
        now.difference(_lastBpScheduledTime!) >= (scheduleDurations.bpInterval - const Duration(minutes: 10));

    _appendSupportedPhases(
      phases,
      includeBreath: rrDue,
      includeTemp: tempDue,
      includeBp: bpDue,
      includeStress: true,
    );

    return phases;
  }

  void _startScheduler() async {
    _schedulerTimer?.cancel();
    _schedulerTimer = null;
    _earlyCompleteTimer?.cancel();
    _earlyCompleteTimer = null;
    _isStandby = false;
    _isFinishingPhase = false;
    _currentPhaseIndex = 0;
    _isInitialCycle = true;
    // Allow BLE bus to settle for 800ms before starting initial measurement round
    await Future.delayed(const Duration(milliseconds: 800));
    _startNextRound();
  }

  void _startNextRound() async {
    if (_state.connectionStatus != BleConnectionStatus.connected) return;

    _isStandby = false;
    _isFinishingPhase = false;
    _currentRoundHadValidVital = false;
    _roundStartTime = _now();
    _activePhases = _buildPhasesForCurrentRound();
    _currentPhaseIndex = 0;

    debugPrint('[BandSession][${_ts()}] 🚀 Starting round (${_activePhases.length} phases, initial=$_isInitialCycle): ${_activePhases.map((p) => p.name).join(" -> ")}');
    _runNextPhase();
  }

  void _scheduleEarlyPhaseFinish(String phaseName) {
    if (_isFinishingPhase || _activePhases.isEmpty || _currentPhaseIndex >= _activePhases.length) return;
    final current = _activePhases[_currentPhaseIndex];
    if (current.name != phaseName) return;
    if (_earlyCompleteTimer != null) return;
    debugPrint('[BandSession][${_ts()}] ⚡ $phaseName received valid result — finishing phase in 1.5s');
    _earlyCompleteTimer = Timer(const Duration(milliseconds: 1500), () {
      _earlyCompleteTimer = null;
      _finishCurrentPhase(current);
    });
  }

  void _runNextPhase() async {
    if (_state.connectionStatus != BleConnectionStatus.connected) return;

    if (_currentPhaseIndex >= _activePhases.length) {
      _onRoundCompleted();
      return;
    }

    final current = _activePhases[_currentPhaseIndex];
    debugPrint('[BandSession][${_ts()}] 🔄 Phase [${_currentPhaseIndex + 1}/${_activePhases.length}] Start: ${current.name} (${current.duration.inSeconds}s)');
    _isFinishingPhase = false;
    _earlyCompleteTimer?.cancel();
    _earlyCompleteTimer = null;
    _currentPhaseHadValidVital = false;
    _phaseWearErrorCount = 0;
    _phaseBusyCount = 0;
    _phaseCharging = false;
    _phasePacketCount = 0;
    _phaseValidCount = 0;
    _phaseInvalidCount = 0;
    _phaseFirstValidLogged = false;
    _phaseFirstInvalidLogged = false;
    _consistencyTracker.recordPhaseStart(current.name, current.duration);

    try {
      await current.start();
    } catch (e) {
      debugPrint('[BandSession][${_ts()}] Error starting phase ${current.name}: $e');
    }
    if (_state.connectionStatus != BleConnectionStatus.connected) return;

    _schedulerTimer?.cancel();
    _schedulerTimer = Timer(current.duration, () {
      _finishCurrentPhase(current);
    });
  }

  Future<void> _finishCurrentPhase(_MeasurementPhase current) async {
    if (_isFinishingPhase) return;
    if (_activePhases.isEmpty ||
        _currentPhaseIndex >= _activePhases.length ||
        !identical(_activePhases[_currentPhaseIndex], current)) {
      return;
    }
    _isFinishingPhase = true;
    _schedulerTimer?.cancel();
    _schedulerTimer = null;
    _earlyCompleteTimer?.cancel();
    _earlyCompleteTimer = null;

    try {
      await current.stop();
    } catch (e) {
      debugPrint('[BandSession][${_ts()}] Error stopping phase ${current.name}: $e');
    }

    // Check if this phase recorded valid vitals (skip Temperature as it is non-pulsatile)
    if (current.name != 'Temperature') {
      final isBusyOnly =
          !_currentPhaseHadValidVital && _phaseBusyCount > 0 && _phaseWearErrorCount == 0;
      if (_currentPhaseHadValidVital) {
        _consecutiveFailedPhases = 0;
        _consecutiveWearErrorPhases = 0;
      } else if (_phaseCharging && !_state.isRemoved) {
        _consecutiveFailedPhases++;
        _consecutiveWearErrorPhases++;
        _confirmBandRemoved('device_charging (${current.name})');
      } else if (isBusyOnly) {
        debugPrint(
          '[OffWrist][${_ts()}] ⏳ Phase "${current.name}" sensor BUSY ($_phaseBusyCount) — not counting toward off-wrist',
        );
      } else {
        _consecutiveFailedPhases++;
        final hasSustainedWearError = _phaseWearErrorCount >= 2 ||
            (_phaseWearErrorCount >= 1 &&
                (current.name == 'Blood Pressure' || current.name == 'Stress'));
        if (hasSustainedWearError) {
          _consecutiveWearErrorPhases++;
        } else {
          _consecutiveWearErrorPhases = 0;
        }

        if (_consecutiveWearErrorPhases >= 2 && !_state.isRemoved) {
          _confirmBandRemoved(
            'hardware_wear_error ($_consecutiveWearErrorPhases consecutive phases)',
          );
        } else if (profileConfig.isHospital &&
            _consecutiveFailedPhases >= 4 &&
            _activeNoVitalSeconds >= 180 &&
            !_state.isRemoved) {
          _confirmBandRemoved(
            'no vitals across $_consecutiveFailedPhases consecutive phases (${_activeNoVitalSeconds}s active)',
          );
        }
      }
    }

    final noPulseAgo = _now().difference(_lastValidPulseTime).inSeconds;
    debugPrint(
      '[BandSession][PhaseEnd][${_ts()}] phase=${current.name} hadValid=$_currentPhaseHadValidVital '
      'pkts=$_phasePacketCount(ok=$_phaseValidCount,bad=$_phaseInvalidCount,wearErr=$_phaseWearErrorCount,busy=$_phaseBusyCount) '
      'consecPhases=$_consecutiveFailedPhases consecRounds=$_consecutiveFailedRounds wearErrPhases=$_consecutiveWearErrorPhases '
      'activeNoVital=${_activeNoVitalSeconds}s wallNoPulse=${noPulseAgo}s isRemoved=${_state.isRemoved} '
      'vitals(hr=${_state.hr},spo2=${_state.spo2},rr=${_state.respiratoryRate},temp=${_state.tempC.toStringAsFixed(1)},bp=${_state.systolic}/${_state.diastolic},stress=${_state.stress})',
    );

    // Record consistency metrics for completed phase
    _consistencyTracker.recordPhaseEnd(current.name, hadValidVital: _currentPhaseHadValidVital);

    // Trigger an immediate ingest after each phase completes to persist new values right away
    if (_state.connectionStatus == BleConnectionStatus.connected) {
      try {
        await onIngest(_state);
      } catch (e) {
        debugPrint('[BandSession][${_ts()}] ⚠️ Ingest error post-phase: $e');
      }
    }

    _currentPhaseIndex++;
    _isFinishingPhase = false;
    _runNextPhase();
  }

  void _onRoundCompleted() async {
    final now = _now();

    // Mark scheduled timestamps for the parameters that were evaluated in this round
    if (_activePhases.any((p) => p.name == 'Temperature')) {
      _lastTempScheduledTime = now;
    }
    if (_activePhases.any((p) => p.name == 'Respiration')) {
      _lastRrScheduledTime = now;
    }
    if (_activePhases.any((p) => p.name == 'Blood Pressure')) {
      _lastBpScheduledTime = now;
    }

    final hadPulsatilePhase = _activePhases.any((p) => p.name != 'Temperature');
    if (hadPulsatilePhase && !profileConfig.isHospital) {
      if (_currentRoundHadValidVital) {
        _consecutiveFailedRounds = 0;
      } else {
        _consecutiveFailedRounds++;
        if (_consecutiveFailedRounds >= 2 && !_state.isRemoved) {
          _confirmBandRemoved(
            'no vitals across $_consecutiveFailedRounds consecutive rounds ($_consecutiveFailedPhases phases, ${_activeNoVitalSeconds}s active)',
          );
        }
      }
    }

    _consistencyTracker.recordCycleCompleted(
      hr: _state.hr,
      spo2: _state.spo2,
      tempC: _state.tempC,
      bpSys: _state.systolic,
      bpDia: _state.diastolic,
    );

    // Stop all active sensors to power down LEDs completely
    await _stopAllSensors();

    // Between measurement cycles: refresh battery and steps safely without heavy sleep dump
    try {
      await _sdk.readBattery();
      await _sdk.readSportStep();
    } catch (_) {}

    _isInitialCycle = false;

    if (profileConfig.isHospital) {
      // Hospital mode: continuous sensing loop
      await Future.delayed(const Duration(milliseconds: 600));
      _startNextRound();
    } else {
      // Consumer mode: Enter Standby mode (short 60s verification/re-wear check if suspect or Off-Wrist)
      _isStandby = true;
      final elapsed = now.difference(_roundStartTime);
      final targetInterval = scheduleDurations.hrInterval; // 10 minutes
      final remaining = targetInterval - elapsed;
      final restDuration = (_state.isRemoved || _consecutiveFailedRounds > 0)
          ? const Duration(seconds: 60)
          : (remaining.isNegative ? const Duration(seconds: 5) : remaining);
      final nextCheckLabel = restDuration.inSeconds >= 90
          ? '${(restDuration.inSeconds / 60).ceil()}m'
          : '${restDuration.inSeconds}s';

      debugPrint('[BandSession][${_ts()}] 💤 Round finished in ${elapsed.inSeconds}s. Standby for ${restDuration.inSeconds}s (Next check in $nextCheckLabel)');
      _emit(_state.copyWith(
        activePhase: 'Standby (Next check in $nextCheckLabel)',
      ));

      _schedulerTimer?.cancel();
      _schedulerTimer = Timer(restDuration, () {
        _startNextRound();
      });
    }
  }

  Future<void> disconnect() async {
    await _sdk.disconnect();
    _handleDisconnect();
  }

  void _emit(BandState s) {
    _state = s;
    if (!_controller.isClosed) {
      _controller.add(_state);
    }
  }

  void _handleDisconnect() {
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    _earlyCompleteTimer?.cancel();
    _earlyCompleteTimer = null;
    _baselineTimer?.cancel();
    _baselineTimer = null;
    _hrIngestTimer?.cancel();
    _otherTimer?.cancel();
    _schedulerTimer?.cancel();
    _schedulerTimer = null;
    _bpMeasureTimer?.cancel();
    _bpMeasureTimer = null;
    _isStandby = false;
    _isFinishingPhase = false;
    _isInitialCycle = true;
    _activePhases.clear();
    _currentPhaseIndex = 0;
    _resetOffWristTracking();
    if (_historyReadCompleter != null && !_historyReadCompleter!.isCompleted) {
      _historyReadCompleter!.complete();
    }
    _historyReadCompleter = null;
    _emit(_state.copyWith(
      connectionStatus: BleConnectionStatus.disconnected,
      isRemoved: false,
    ));
  }

  Future<void> startEcgMeasurement() async {
    if (_state.connectionStatus != BleConnectionStatus.connected) return;

    debugPrint('[BandSession] ⚡ Starting ECG Measurement - Pausing routine vitals rotation');
    _schedulerTimer?.cancel();
    _schedulerTimer = null;
    _earlyCompleteTimer?.cancel();
    _earlyCompleteTimer = null;
    _isFinishingPhase = false;
    try {
      await _sdk.stopDetectSPO2();
      await _sdk.stopDetectBP();
      await _sdk.stopDetectTemp();
      await _sdk.stopDetectPressure();
    } catch (_) {}
    await Future.delayed(const Duration(milliseconds: 300));

    _emit(_state.copyWith(
      isEcgMeasuring: true,
      ecgProgress: 0,
      unpassWear: false,
      ecgStatusMessage: 'Initializing ECG sensor...',
      clearEcgAdc: true,
    ));

    await _sdk.startDetectEcg();
  }

  Future<void> stopEcgMeasurement() async {
    debugPrint('[BandSession] 🛑 Stopping ECG Measurement');
    try {
      await _sdk.stopDetectEcg();
    } catch (_) {}
    _emit(_state.copyWith(isEcgMeasuring: false));
    _resumeAfterEcg();
  }

  void _resumeAfterEcg() async {
    debugPrint('[BandSession] 🔄 Resuming routine vitals rotation post-ECG');
    await Future.delayed(const Duration(milliseconds: 500));
    if (_state.connectionStatus == BleConnectionStatus.connected && !_state.isEcgMeasuring) {
      _startScheduler();
    }
  }

  /// On-demand Blood Pressure measurement triggered by the user or algorithm.
  Future<void> measureBloodPressure() async {
    if (_state.connectionStatus != BleConnectionStatus.connected) return;

    debugPrint('[BandSession] ⚡ Starting on-demand Blood Pressure Measurement');
    _schedulerTimer?.cancel();
    try {
      await _sdk.stopDetectHeart();
      await _sdk.stopDetectSPO2();
      await _sdk.stopDetectTemp();
      await _sdk.stopDetectPressure();
      if (_isBreathHardwareSupported) {
        await _sdk.stopDetectBreath();
      }
    } catch (_) {}
    await Future.delayed(const Duration(milliseconds: 300));

    _emit(_state.copyWith(
      activePhase: 'Measuring BP...',
    ));

    await _sdk.startDetectBP();

    _bpMeasureTimer?.cancel();
    _bpMeasureTimer = Timer(const Duration(seconds: 50), () async {
      await stopBloodPressure();
    });
  }

  Future<void> stopBloodPressure() async {
    debugPrint('[BandSession] 🛑 Stopping Blood Pressure Measurement');
    _bpMeasureTimer?.cancel();
    _bpMeasureTimer = null;
    try {
      await _sdk.stopDetectBP();
    } catch (_) {}
    _lastBpScheduledTime = DateTime.now();
    _startScheduler();
  }

  /// Extracts latest valid readings from historical records to seed the current UI state.
  void _seedLatestVitalsFromHistory(List<Map<String, dynamic>> records) {
    if (records.isEmpty) return;

    final sorted = List<Map<String, dynamic>>.from(records)
      ..sort((a, b) => ((b['timestamp'] as num?) ?? 0).compareTo((a['timestamp'] as num?) ?? 0));

    int? latestSys;
    int? latestDia;
    int? latestRr;
    double? latestTemp;
    int? latestSpo2;
    int? latestHr;
    int? latestStress;

    for (final r in sorted) {
      final sys = (r['bpSys'] as num?)?.toInt() ?? 0;
      final dia = (r['bpDia'] as num?)?.toInt() ?? 0;
      if (latestSys == null && sys >= 60 && dia >= 20) {
        latestSys = sys;
        latestDia = dia;
      }

      final rr = (r['respirationRate'] as num?)?.toInt() ?? 0;
      if (latestRr == null && rr >= 8 && rr <= 45) {
        latestRr = rr;
      }

      final temp = (r['tempC'] as num?)?.toDouble() ?? 0.0;
      if (latestTemp == null && temp >= 30.0 && temp <= 45.0) {
        latestTemp = temp;
      }

      final spo2 = (r['spo2'] as num?)?.toInt() ?? 0;
      if (latestSpo2 == null && spo2 >= 70 && spo2 <= 100) {
        latestSpo2 = spo2;
      }

      final hr = (r['hr'] as num?)?.toInt() ?? 0;
      if (latestHr == null && hr >= 40 && hr <= 220) {
        latestHr = hr;
      }

      final stress = (r['stress'] as num?)?.toInt() ?? 0;
      if (latestStress == null && stress > 0 && stress <= 100) {
        latestStress = stress;
      }
    }

    if (latestRr != null) {
      _rrEngine.addHardwareBreathRate(latestRr);
    }

    _emit(_state.copyWith(
      systolic: _state.systolic ?? latestSys,
      diastolic: _state.diastolic ?? latestDia,
      respiratoryRate: (_state.respiratoryRate > 0) ? _state.respiratoryRate : (latestRr ?? _state.respiratoryRate),
      isRrValidated: (_state.respiratoryRate > 0) ? _state.isRrValidated : (latestRr != null),
      rrConfidence: (_state.respiratoryRate > 0) ? _state.rrConfidence : (latestRr != null ? 0.85 : _state.rrConfidence),
      rrSource: (_state.respiratoryRate > 0) ? _state.rrSource : (latestRr != null ? 'band_history' : _state.rrSource),
      tempC: (_state.tempC > 0.0) ? _state.tempC : (latestTemp ?? _state.tempC),
      spo2: (_state.spo2 > 0) ? _state.spo2 : (latestSpo2 ?? _state.spo2),
      hr: (_state.hr > 0) ? _state.hr : (latestHr ?? _state.hr),
      stress: _state.stress ?? latestStress,
      isRemoved: false,
    ));
    if (latestSys != null || latestRr != null || latestTemp != null || latestSpo2 != null || latestHr != null) {
      debugPrint(
        '[BandSession][${_ts()}] 💡 Seeded from history: HR=${latestHr ?? "--"} SpO2=${latestSpo2 ?? "--"} '
        'BP=${latestSys ?? "--"}/${latestDia ?? "--"} RR=${latestRr ?? "--"} '
        'Temp=${latestTemp != null ? latestTemp.toStringAsFixed(1) : "--"}°C',
      );
    }
  }

  void dispose() {
    disconnect();
    _bpMeasureTimer?.cancel();
    _eventSub?.cancel();
    _controller.close();
  }
}

class _MeasurementPhase {
  final String name;
  final Duration duration;
  final Future<void> Function() start;
  final Future<void> Function() stop;

  _MeasurementPhase({
    required this.name,
    required this.duration,
    required this.start,
    required this.stop,
  });
}
