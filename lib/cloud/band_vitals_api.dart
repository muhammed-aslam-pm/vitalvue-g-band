import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

import '../auth/auth_interceptor.dart';

/// Cloud ingest client — POST /api/v1/vitals/ingest.
/// Matches the Python cloud.py payload exactly.
///
/// [AuthInterceptor] is injected at construction time so that every request
/// automatically carries a valid Bearer token, with silent refresh on 401.
class BandVitalsApi {
  BandVitalsApi({
    required String baseUrl,
    AuthInterceptor? authInterceptor,
    Dio? dio,
  }) : _baseUrl = baseUrl.endsWith('/') ? baseUrl : '$baseUrl/' {
    if (dio != null) {
      _dio = dio;
    } else {
      _dio = Dio(BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 20),
        headers: {'Content-Type': 'application/json'},
      ));
      if (authInterceptor != null) {
        _dio.interceptors.add(authInterceptor);
      }
    }
  }

  final String _baseUrl;
  late final Dio _dio;

  /// Full ingest URL — matches Python: base_url.rstrip("/") + "/api/v1/vitals/ingest"
  String get _endpoint => '${_baseUrl}api/v1/vitals/ingest';

  /// Bulk ingest URL — POST /api/v1/vitals/bulk-ingest
  String get _bulkEndpoint => '${_baseUrl}api/v1/vitals/bulk-ingest';

  /// Standard payload builder matching the vital ingest schema
  static Map<String, dynamic> buildVitalPayload({
    required int patientId,
    required String deviceId,
    required int hr,
    required int spo2,
    int respirationRate = 0,
    required double tempC,
    double tempSkin = 0.0,
    int bpSys = 0,
    int bpDia = 0,
    int hrv = 0,
    String stress = '0',
    int movement = 0,
    int steps = 0,
    double calories = 0.0,
    double distanceKm = 0.0,
    int battery = -1,
    int phoneBattery = -1,
    bool isConnected = true,
    bool isRemoved = false,
    int? news2Score,
    int? personalBaselineScore,
    bool isRrValidated = false,
    DateTime? recordedAt,
  }) {
    final now = DateTime.now().toUtc();
    final effectiveRecordedAt = recordedAt?.toUtc() ?? now;

    return {
      'patient_id': patientId,
      'device_id': deviceId,
      'heart_rate': hr,
      'spo2': spo2.toDouble(),
      'temp': tempC,
      'temp_skin': tempSkin,
      'respiration_rate': respirationRate,
      'respiratory_rate': respirationRate,
      'bp_systolic': bpSys,
      'bp_diastolic': bpDia,
      'hrv_score': hrv,
      'stress_level': stress,
      'movement': movement,
      'steps': steps,
      'calories': calories,
      'distance_km': distanceKm,
      'sleep_pattern': 'unknown',
      'battery_percent': battery,
      'phone_battery': phoneBattery,
      'is_connected': isConnected,
      'is_removed': isRemoved,
      if (news2Score != null) 'news2_score': news2Score,
      if (personalBaselineScore != null) 'baseline_score': personalBaselineScore,
      'rr_validated': isRrValidated,
      'timestamp': effectiveRecordedAt.millisecondsSinceEpoch,
      'recorded_at': effectiveRecordedAt.toIso8601String(),
      'created_at': now.toIso8601String(),
    };
  }

  Future<bool> ingest({
    required int patientId,
    required String deviceId,
    required int hr,
    required int spo2,
    int respirationRate = 0,
    required double tempC,
    double tempSkin = 0.0,
    int bpSys = 0,
    int bpDia = 0,
    int hrv = 0,
    String stress = '0',
    int movement = 0,
    int steps = 0,
    double calories = 0.0,
    double distanceKm = 0.0,
    int battery = -1,
    int phoneBattery = -1,
    bool isConnected = true,
    bool isRemoved = false,
    int? news2Score,
    int? personalBaselineScore,
    bool isRrValidated = false,
    DateTime? recordedAt,
  }) async {
    final body = buildVitalPayload(
      patientId: patientId,
      deviceId: deviceId,
      hr: hr,
      spo2: spo2,
      respirationRate: respirationRate,
      tempC: tempC,
      tempSkin: tempSkin,
      bpSys: bpSys,
      bpDia: bpDia,
      hrv: hrv,
      stress: stress,
      movement: movement,
      steps: steps,
      calories: calories,
      distanceKm: distanceKm,
      battery: battery,
      phoneBattery: phoneBattery,
      isConnected: isConnected,
      isRemoved: isRemoved,
      news2Score: news2Score,
      personalBaselineScore: personalBaselineScore,
      isRrValidated: isRrValidated,
      recordedAt: recordedAt,
    );

    final span = Sentry.getSpan()?.startChild(
      'http.client',
      description: 'POST $_endpoint',
    );

    try {
      final resp = await _dio.post(_endpoint, data: body);
      final ok = resp.statusCode != null && resp.statusCode! < 300;
      
      span?.status = ok ? const SpanStatus.ok() : const SpanStatus.internalError();
      span?.finish();

      if (!isConnected) {
        debugPrint('[Cloud] ✓ Disconnect ingest (${resp.statusCode}) isRemoved=$isRemoved');
      } else {
        debugPrint('[Cloud] ✓ Ingest (${resp.statusCode}) isConnected=$isConnected isRemoved=$isRemoved hr=$hr spo2=$spo2 rr=$respirationRate');
      }

      Sentry.addBreadcrumb(Breadcrumb(
        message: isConnected
            ? 'Live ingest sent (Status: ${resp.statusCode}, HR: $hr, SpO2: $spo2, RR: $respirationRate)'
            : 'Disconnect ingest sent (Status: ${resp.statusCode})',
        category: 'cloud.ingest',
        level: ok ? SentryLevel.info : SentryLevel.warning,
        data: {
          'patient_id': patientId,
          'device_id': deviceId,
          'is_connected': isConnected,
          'status_code': resp.statusCode,
        },
      ));
      
      return ok;
    } on DioException catch (e, stackTrace) {
      span?.status = const SpanStatus.internalError();
      span?.finish();
      
      Sentry.captureException(
        e,
        stackTrace: stackTrace,
        withScope: (scope) => scope.setContexts('Request', {
          'url': _endpoint,
          'patient_id': patientId,
          'device_id': deviceId,
          'is_connected': isConnected,
          'status_code': e.response?.statusCode,
          'response_data': e.response?.data?.toString(),
        }),
      );

      if (!isConnected) {
        debugPrint('[Cloud] ✗ Disconnect ingest failed (${e.response?.statusCode ?? "net"}): ${e.response?.data ?? e.message}');
      } else {
        debugPrint('[Cloud] ✗ Ingest failed (${e.response?.statusCode ?? "net"}): ${e.response?.data ?? e.message}');
      }
      return false;
    }
  }

  /// Bulk ingest client — POST /api/v1/vitals/bulk-ingest
  /// Takes a list of vital payloads and sends them in batches (default 25 items per batch).
  /// Optional [onBatchSuccess] is invoked immediately after each batch succeeds,
  /// passing the sublist start and end indexes so caller can mark them as ingested right away.
  Future<bool> bulkIngest(
    List<Map<String, dynamic>> payloads, {
    int batchSize = 25,
    bool logEachBatch = true,
    Future<void> Function(int startIndex, int endIndex)? onBatchSuccess,
  }) async {
    if (payloads.isEmpty) return true;

    final transaction = Sentry.startTransaction(
      'bulkIngest',
      'task',
      description: 'Bulk ingest ${payloads.length} vitals in batches of $batchSize',
    );
    transaction.setData('total_payloads', payloads.length);
    transaction.setData('batch_size', batchSize);

    // Process in batches to avoid payload size limitations
    for (int i = 0; i < payloads.length; i += batchSize) {
      final end = (i + batchSize < payloads.length) ? i + batchSize : payloads.length;
      final batch = payloads.sublist(i, end);

      final span = transaction.startChild('http.client', description: 'POST $_bulkEndpoint batch ${i ~/ batchSize + 1}');
      span.setData('batch_size', batch.length);
      span.setData('batch_index', i ~/ batchSize);

      try {
        final resp = await _dio.post(_bulkEndpoint, data: batch);
        final ok = resp.statusCode != null && resp.statusCode! < 300;
        
        span.status = ok ? const SpanStatus.ok() : const SpanStatus.internalError();
        span.finish();

        if (!ok) {
          debugPrint('[Cloud] ✗ Bulk ingest batch ${i ~/ batchSize + 1} failed (${resp.statusCode}): ${resp.data}');
          transaction.finish(status: const SpanStatus.internalError());
          return false;
        }

        // Immediately notify caller that this batch succeeded
        if (onBatchSuccess != null) {
          try {
            await onBatchSuccess(i, end);
          } catch (e) {
            debugPrint('[Cloud] ⚠️ onBatchSuccess error: $e');
          }
        }

        Sentry.addBreadcrumb(Breadcrumb(
          message: 'Bulk ingest batch ${i ~/ batchSize + 1} succeeded (${batch.length} items)',
          category: 'cloud.bulk_ingest',
          level: SentryLevel.info,
          data: {
            'batch_index': i ~/ batchSize,
            'batch_size': batch.length,
            'status_code': resp.statusCode,
          },
        ));

        if (logEachBatch) {
          debugPrint('[Cloud] ✓ Bulk ingest (${resp.statusCode}) batch ${i ~/ batchSize + 1} (${batch.length} items)');
        }
      } on DioException catch (e, stackTrace) {
        span.status = const SpanStatus.internalError();
        span.finish();
        
        Sentry.captureException(
          e,
          stackTrace: stackTrace,
          withScope: (scope) => scope.setContexts('Request', {
            'url': _bulkEndpoint,
            'batch_size': batch.length,
            'batch_index': i ~/ batchSize,
            'total_payloads': payloads.length,
            'status_code': e.response?.statusCode,
            'response_data': e.response?.data?.toString(),
          }),
        );

        debugPrint('[Cloud] ✗ Bulk ingest batch ${i ~/ batchSize + 1} failed (${e.response?.statusCode ?? "net"}): ${e.response?.data ?? e.message}');
        transaction.finish(status: const SpanStatus.internalError());
        return false;
      }
    }
    
    transaction.finish(status: const SpanStatus.ok());
    return true;
  }

  Future<bool> changeDevice(String newDeviceId) async {
    final url = '${_baseUrl}api/v1/patients/me/change-device';
    final span = Sentry.getSpan()?.startChild(
      'http.client',
      description: 'PATCH $url',
    );
    try {
      final resp = await _dio.patch(url, data: {
        'new_device_id': newDeviceId,
      });
      final ok = resp.statusCode != null && resp.statusCode! < 300;
      span?.status = ok ? const SpanStatus.ok() : const SpanStatus.internalError();
      span?.finish();

      if (ok) {
        debugPrint('[Cloud] ✓ changeDevice($newDeviceId) ok (${resp.statusCode})');
      } else {
        debugPrint('[Cloud] ✗ changeDevice($newDeviceId) status=${resp.statusCode} body=${resp.data}');
      }

      Sentry.addBreadcrumb(Breadcrumb(
        message: 'changeDevice PATCH response: status=${resp.statusCode}, ok=$ok',
        category: 'cloud.device',
        level: ok ? SentryLevel.info : SentryLevel.warning,
        data: {'new_device_id': newDeviceId, 'status_code': resp.statusCode},
      ));

      return ok;
    } on DioException catch (e, stackTrace) {
      span?.status = const SpanStatus.internalError();
      span?.finish();

      Sentry.captureException(
        e,
        stackTrace: stackTrace,
        withScope: (scope) => scope.setContexts('Request', {
          'url': url,
          'new_device_id': newDeviceId,
          'status_code': e.response?.statusCode,
          'response_data': e.response?.data?.toString(),
        }),
      );

      debugPrint('[Cloud] ✗ changeDevice($newDeviceId) failed (${e.response?.statusCode ?? "net"}): ${e.response?.data ?? e.message}');
      return false;
    }
  }
}
