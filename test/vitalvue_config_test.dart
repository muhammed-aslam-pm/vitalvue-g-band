import 'package:flutter_test/flutter_test.dart';
import 'package:gband_monitor/config/vitalvue_config.dart';

void main() {
  group('VitalVue Profile Configuration', () {
    test('Hospital RPM profile matches specification', () {
      final config = VitalVueProfileConfig.hospitalRpm();

      expect(config.mode, equals(AppProfileMode.hospitalRpm));
      expect(config.isHospital, isTrue);
      expect(config.isConsumer, isFalse);

      // Hospital frequencies
      expect(config.hrInterval, equals(const Duration(minutes: 1)));
      expect(config.hrvInterval, equals(const Duration(minutes: 5)));
      expect(config.rrInterval, equals(const Duration(minutes: 5)));
      expect(config.spo2Interval, equals(const Duration(minutes: 5)));
      expect(config.tempInterval, equals(const Duration(minutes: 15)));
      expect(config.stressInterval, equals(const Duration(minutes: 12)));
      expect(config.stepsInterval, equals(const Duration(minutes: 2)));
      expect(config.caloriesInterval, equals(const Duration(minutes: 30)));
      expect(config.distanceInterval, equals(const Duration(minutes: 5)));
      expect(config.personalBaselineInterval, equals(const Duration(minutes: 10)));
      expect(config.enableContinuousBpDetection, isTrue);

      // Battery priorities
      expect(config.getBatteryPriority('hr'), equals(BatteryPriority.high));
      expect(config.getBatteryPriority('rr'), equals(BatteryPriority.high));
      expect(config.getBatteryPriority('spo2'), equals(BatteryPriority.high));
      expect(config.getBatteryPriority('baseline'), equals(BatteryPriority.high));
      expect(config.getBatteryPriority('steps'), equals(BatteryPriority.veryLow));
    });

    test('Consumer profile matches specification', () {
      final config = VitalVueProfileConfig.consumer();

      expect(config.mode, equals(AppProfileMode.consumer));
      expect(config.isHospital, isFalse);
      expect(config.isConsumer, isTrue);

      // Consumer frequencies (Battery optimized for Consumer Edition)
      expect(config.hrInterval, equals(const Duration(minutes: 10)));
      expect(config.hrvInterval, equals(const Duration(minutes: 10)));
      expect(config.rrInterval, equals(const Duration(hours: 1)));
      expect(config.spo2Interval, equals(const Duration(minutes: 10)));
      expect(config.tempInterval, equals(const Duration(hours: 1)));
      expect(config.bpInterval, equals(const Duration(hours: 4)));
      expect(config.stressInterval, equals(const Duration(minutes: 10)));
      expect(config.stepsInterval, equals(const Duration(minutes: 5)));
      expect(config.caloriesInterval, equals(const Duration(minutes: 30)));
      expect(config.distanceInterval, equals(const Duration(minutes: 10)));
      expect(config.personalBaselineInterval, equals(const Duration(hours: 1)));
      expect(config.enableContinuousBpDetection, isFalse); // Power saving
    });

    test('Active profile defaults to Consumer Edition on this branch', () {
      expect(VitalVueProfileConfig.currentMode, equals(AppProfileMode.consumer));
      expect(VitalVueProfileConfig.current.isConsumer, isTrue);
      expect(VitalVueProfileConfig.current.isHospital, isFalse);
    });

    test('Detection windows cover Veepoo hardware warm-up & completion times', () {
      for (final config in [
        VitalVueProfileConfig.hospitalRpm(),
        VitalVueProfileConfig.consumer(),
      ]) {
        expect(config.hrDetectionDuration.inSeconds, greaterThanOrEqualTo(40));
        expect(config.spo2DetectionDuration.inSeconds, greaterThanOrEqualTo(40));
        expect(config.bpDetectionDuration.inSeconds, greaterThanOrEqualTo(60));
        expect(config.stressDetectionDuration.inSeconds, greaterThanOrEqualTo(55));
      }
    });
  });
}
