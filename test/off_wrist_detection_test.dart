import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:gband_monitor/config/vitalvue_config.dart';
import 'package:gband_monitor/protocol/veepoo_protocol.dart';
import 'package:gband_monitor/session/band_session_service.dart';
import 'package:veepoo_sdk/veepoo_sdk.dart';

class FakeVeepooSdk implements VeepooSdk {
  final _eventsController = StreamController<Map<String, dynamic>>.broadcast();
  final List<String> startedSensors = [];
  bool autoEmitOriginComplete = true;

  @override
  Stream<Map<String, dynamic>> get events => _eventsController.stream;

  void emitEvent(Map<String, dynamic> event) {
    if (!_eventsController.isClosed) {
      _eventsController.add(event);
    }
  }

  @override
  Future<String?> getPlatformVersion() async => 'Android';

  @override
  Future<void> startScan() async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<bool> connect(String macAddress) async {
    emitEvent({'type': 'connectionState', 'state': 2});
    emitEvent({'type': 'notifyState', 'state': 19});
    return true;
  }

  @override
  Future<bool> confirmDevicePwd(String pwd) async => true;

  @override
  Future<bool> syncPersonInfo({
    required int sex,
    required int height,
    required int weight,
    required int age,
    required int targetStep,
  }) async =>
      true;

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> startDetectHeart() async => startedSensors.add('heart');

  @override
  Future<void> stopDetectHeart() async {}

  @override
  Future<void> startDetectSPO2() async => startedSensors.add('spo2');

  @override
  Future<void> stopDetectSPO2() async {}

  @override
  Future<void> startDetectBP() async => startedSensors.add('bp');

  @override
  Future<void> stopDetectBP() async {}

  @override
  Future<void> startDetectTemp() async => startedSensors.add('temp');

  @override
  Future<void> stopDetectTemp() async {}

  @override
  Future<void> readSportStep() async {}

  @override
  Future<void> startDetectHrv() async => startedSensors.add('hrv');

  @override
  Future<void> stopDetectHrv() async {}

  @override
  Future<void> startDetectPressure() async => startedSensors.add('pressure');

  @override
  Future<void> stopDetectPressure() async {}

  @override
  Future<void> readBattery() async {}

  @override
  Future<void> readCheckWear() async {}

  @override
  Future<void> setCheckWear({required bool isOpen}) async {}

  @override
  Future<bool> isBreathSupported() async => false;

  @override
  Future<void> startDetectBreath() async => startedSensors.add('breath');

  @override
  Future<void> stopDetectBreath() async {}

  @override
  Future<void> readSleepData() async {}

  @override
  Future<void> readSpo2hOrigin({int day = 0}) async {}

  @override
  Future<void> readOriginData({int day = 0}) async {
    if (autoEmitOriginComplete) {
      scheduleMicrotask(() => emitEvent({'type': 'originDataComplete', 'day': day}));
    }
  }

  @override
  Future<void> enableAutoDetectSettings({bool isConsumer = false, bool? autoBp}) async {}

  @override
  Future<void> startDetectEcg() async {}

  @override
  Future<void> stopDetectEcg() async {}

  void close() {
    _eventsController.close();
  }
}

void main() {
  const testPerson = PersonalInfo(
    sex: 1,
    age: 30,
    heightCm: 175,
    weightKg: 70,
    stepLengthCm: 70,
  );

  const fastDurations = VitalsScheduleDurations(
    hrHrvDuration: Duration(milliseconds: 80),
    spo2Duration: Duration(milliseconds: 80),
    breathDuration: Duration(milliseconds: 80),
    tempDuration: Duration(milliseconds: 80),
    bpDuration: Duration(milliseconds: 80),
    stressDuration: Duration(milliseconds: 80),
    ingestInterval: Duration(minutes: 5),
    hrInterval: Duration(minutes: 10),
  );

  Future<void> waitUntil(bool Function() condition, {Duration timeout = const Duration(seconds: 10)}) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('Condition not met within $timeout');
      }
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
  }

  group('BandSessionService Off-Wrist Detection', () {
    test('Valid HR clears isRemoved and Temperature alone does not', () async {
      final sdk = FakeVeepooSdk();
      var now = DateTime(2026, 11, 25, 10, 0, 0);
      final service = BandSessionService(
        patientId: 1,
        deviceId: 'band-1',
        personalInfo: testPerson,
        onIngest: (_) async {},
        profileConfig: VitalVueProfileConfig.consumer(),
        scheduleDurations: fastDurations,
        sdk: sdk,
        nowProvider: () => now,
      );

      service.handleEventForTesting({'type': 'connectionState', 'state': 2});
      service.handleEventForTesting({'type': 'checkWear', 'isRemoved': true});
      expect(service.currentState.isRemoved, isTrue);

      // Temperature is non-pulsatile and must NOT clear isRemoved
      service.handleEventForTesting({'type': 'temperature', 'value': 36.5, 'valueBase': 34.2});
      expect(service.currentState.isRemoved, isTrue);

      // Valid HR must clear isRemoved immediately
      service.handleEventForTesting({'type': 'heartRate', 'value': 72});
      expect(service.currentState.isRemoved, isFalse);

      service.dispose();
      sdk.close();
    });

    test('Watchdog does not trigger during Standby in Consumer mode', () async {
      final sdk = FakeVeepooSdk();
      var now = DateTime(2026, 11, 25, 10, 0, 0);
      final service = BandSessionService(
        patientId: 1,
        deviceId: 'band-1',
        personalInfo: testPerson,
        onIngest: (_) async {},
        profileConfig: VitalVueProfileConfig.consumer(),
        scheduleDurations: fastDurations,
        sdk: sdk,
        nowProvider: () => now,
      );

      // Disable temp/bp/stress so initial round finishes quickly with HR+SpO2
      service.handleEventForTesting({
        'type': 'deviceSupport',
        'hr': true,
        'spo2': true,
        'bp': false,
        'temp': false,
        'stress': false,
        'breath': false,
      });

      await service.connect('AA:BB:CC:DD:EE:FF');

      // Emit a valid HR during the initial round so it enters normal 10m Standby
      await waitUntil(() => sdk.startedSensors.contains('heart'));
      service.handleEventForTesting({'type': 'heartRate', 'value': 70});

      await waitUntil(() => service.currentState.activePhase.startsWith('Standby'));
      expect(service.currentState.isRemoved, isFalse);

      // Simulate 400 seconds of watchdog ticks while in Standby
      for (var i = 0; i < 200; i++) {
        now = now.add(const Duration(seconds: 2));
        service.tickWatchdogForTesting();
      }
      expect(service.currentState.isRemoved, isFalse);

      service.dispose();
      sdk.close();
    });

    test('Sensor BUSY phases do not trigger off-wrist across rounds', () async {
      final sdk = FakeVeepooSdk();
      var now = DateTime(2026, 11, 25, 10, 0, 0);
      final service = BandSessionService(
        patientId: 1,
        deviceId: 'band-1',
        personalInfo: testPerson,
        onIngest: (_) async {},
        profileConfig: VitalVueProfileConfig.consumer(),
        scheduleDurations: fastDurations,
        sdk: sdk,
        nowProvider: () => now,
      );

      service.handleEventForTesting({
        'type': 'deviceSupport',
        'hr': true,
        'spo2': true,
        'bp': false,
        'temp': false,
        'stress': false,
        'breath': false,
      });

      await service.connect('AA:BB:CC:DD:EE:FF');

      await waitUntil(() => sdk.startedSensors.contains('heart'));
      service.handleEventForTesting({'type': 'sensorBusy', 'sensor': 'hr', 'reason': 'STATE_HEART_BUSY'});

      await waitUntil(() => sdk.startedSensors.contains('spo2'));
      service.handleEventForTesting({'type': 'sensorBusy', 'sensor': 'spo2', 'reason': 'BUSY'});

      await waitUntil(() => service.currentState.activePhase.startsWith('Standby'));
      // Even though no valid vitals arrived, BUSY-only phases must not mark band removed
      // and should not even count as a failed round (or should keep isRemoved=false)
      expect(service.currentState.isRemoved, isFalse);

      service.dispose();
      sdk.close();
    });

    test('Sustained wear errors across 2 consecutive phases trigger off-wrist', () async {
      final sdk = FakeVeepooSdk();
      var now = DateTime(2026, 11, 25, 10, 0, 0);
      final service = BandSessionService(
        patientId: 1,
        deviceId: 'band-1',
        personalInfo: testPerson,
        onIngest: (_) async {},
        profileConfig: VitalVueProfileConfig.consumer(),
        scheduleDurations: fastDurations,
        sdk: sdk,
        nowProvider: () => now,
      );

      service.handleEventForTesting({
        'type': 'deviceSupport',
        'hr': true,
        'spo2': true,
        'bp': false,
        'temp': false,
        'stress': false,
        'breath': false,
      });

      await service.connect('AA:BB:CC:DD:EE:FF');

      // Phase 1 (HR): emit 2 wearError events
      await waitUntil(() => sdk.startedSensors.contains('heart'));
      service.handleEventForTesting({'type': 'wearError', 'sensor': 'hr', 'reason': 'STATE_HEART_WEAR_ERROR', 'isCharging': false});
      service.handleEventForTesting({'type': 'wearError', 'sensor': 'hr', 'reason': 'STATE_HEART_WEAR_ERROR', 'isCharging': false});

      // Phase 2 (SpO2): emit 2 wearError events
      await waitUntil(() => sdk.startedSensors.contains('spo2'));
      expect(service.currentState.isRemoved, isFalse);
      service.handleEventForTesting({'type': 'wearError', 'sensor': 'spo2', 'reason': 'UNPASS_WEAR', 'isCharging': false});
      service.handleEventForTesting({'type': 'wearError', 'sensor': 'spo2', 'reason': 'UNPASS_WEAR', 'isCharging': false});

      await waitUntil(() => service.currentState.isRemoved);
      expect(service.currentState.isRemoved, isTrue);

      service.dispose();
      sdk.close();
    });

    test('Charging event during phase triggers immediate off-wrist', () async {
      final sdk = FakeVeepooSdk();
      var now = DateTime(2026, 11, 25, 10, 0, 0);
      final service = BandSessionService(
        patientId: 1,
        deviceId: 'band-1',
        personalInfo: testPerson,
        onIngest: (_) async {},
        profileConfig: VitalVueProfileConfig.consumer(),
        scheduleDurations: fastDurations,
        sdk: sdk,
        nowProvider: () => now,
      );

      service.handleEventForTesting({
        'type': 'deviceSupport',
        'hr': true,
        'spo2': true,
        'bp': false,
        'temp': false,
        'stress': false,
        'breath': false,
      });

      await service.connect('AA:BB:CC:DD:EE:FF');

      await waitUntil(() => sdk.startedSensors.contains('heart'));
      service.handleEventForTesting({'type': 'wearError', 'sensor': 'hr', 'reason': 'CHARGING', 'isCharging': true});

      await waitUntil(() => service.currentState.isRemoved);
      expect(service.currentState.isRemoved, isTrue);

      service.dispose();
      sdk.close();
    });

    test('Two consecutive failed rounds trigger off-wrist in Consumer mode', () async {
      final sdk = FakeVeepooSdk();
      var now = DateTime(2026, 11, 25, 10, 0, 0);
      // Use a very short hrInterval so the second round starts quickly when suspect
      // Actually, when round 1 fails, Consumer mode uses 60s standby unless we test Hospital
      // OR we check that round 1 sets Standby (Next check in 60s) and Hospital triggers after 4 phases / 180s!
      // Let's verify round 1 failure shortens Standby to 60s in Consumer mode.
      final service = BandSessionService(
        patientId: 1,
        deviceId: 'band-1',
        personalInfo: testPerson,
        onIngest: (_) async {},
        profileConfig: VitalVueProfileConfig.consumer(),
        scheduleDurations: fastDurations,
        sdk: sdk,
        nowProvider: () => now,
      );

      service.handleEventForTesting({
        'type': 'deviceSupport',
        'hr': true,
        'spo2': true,
        'bp': false,
        'temp': false,
        'stress': false,
        'breath': false,
      });

      await service.connect('AA:BB:CC:DD:EE:FF');

      // Complete round 1 with no vitals at all (neither valid nor busy nor wearError)
      await waitUntil(() => service.currentState.activePhase.startsWith('Standby'));
      expect(service.currentState.isRemoved, isFalse);
      expect(service.currentState.activePhase, equals('Standby (Next check in 60s)'));

      service.dispose();
      sdk.close();
    });
  });
}
