import 'package:flutter_test/flutter_test.dart';
import 'package:gband_monitor/auth/user_profile.dart';
import 'package:gband_monitor/cloud/assigned_patient.dart';

void main() {
  group('UserProfile', () {
    test('identifies staff roles vs patient role', () {
      final nurse = UserProfile.fromJson({
        'id': 1,
        'user_id': 'NUR-001',
        'full_name': 'Alice Nurse',
        'role': 'nurse',
      });
      expect(nurse.isPatient, isFalse);
      expect(nurse.role, 'nurse');

      final doctor = UserProfile.fromJson({
        'id': 2,
        'user_id': 'DR-042',
        'full_name': 'Dr. Bob',
        'role': 'doctor',
        'specialization': 'Cardiology',
        'is_on_call': true,
      });
      expect(doctor.isPatient, isFalse);
      expect(doctor.specialization, 'Cardiology');
      expect(doctor.isOnCall, isTrue);

      final patient = UserProfile.fromJson({
        'id': 3,
        'user_id': 'PAT-100',
        'full_name': 'John Doe',
        'role': 'patient',
      });
      expect(patient.isPatient, isTrue);
    });
  });

  group('AssignedPatient & PatientVitalsSnapshot', () {
    test('computes overallSeverity and prefers liveVitals over history', () {
      final patient = AssignedPatient.fromJson({
        'id': 118,
        'user_id': 'PAT-118',
        'full_name': 'Jane Doe',
        'age': 45,
        'gender': 'Female',
        'blood_group': 'O+',
        'room_no': '101A',
        'assigned_doctor': 'Dr. Smith',
        'phone_number': '1234567890',
        'alt_phone': '',
        'news2_score': 1,
        'af_warning': 'Normal',
        'is_connected': true,
        'is_removed': false,
        'vitals_history': [
          {
            'patient_id': 118,
            'device_id': 'dev-1',
            'heart_rate': 75,
            'spo2': 98.0,
            'temp': 36.6,
            'bp_systolic': 120,
            'bp_diastolic': 80,
            'hrv_score': 50,
            'stress_level': 'Low',
            'movement': 10,
            'sleep_pattern': 'Awake',
            'battery_percent': 85,
            'is_connected': true,
            'is_removed': false,
            'heart_rate_status': 'Stable',
            'spo2_status': 'Stable',
            'bp_status': 'Stable',
            'temperature_status': 'Stable',
          },
        ],
      });

      expect(patient.overallSeverity, 0);
      expect(patient.overallStatusLabel, 'Stable');
      expect(patient.latestVitals?.heartRate, 75);

      final liveUpdate = PatientVitalsSnapshot.fromJson({
        'patient_id': 118,
        'device_id': 'dev-1',
        'heart_rate': 142,
        'spo2': 88.0,
        'temp': 37.5,
        'bp_systolic': 150,
        'bp_diastolic': 95,
        'hrv_score': 20,
        'stress_level': 'High',
        'movement': 0,
        'sleep_pattern': 'Awake',
        'battery_percent': 80,
        'is_connected': true,
        'is_removed': false,
        'heart_rate_status': 'Critical',
        'spo2_status': 'Warning',
        'bp_status': 'Warning',
        'temperature_status': 'Stable',
        'news2_score': 7,
      });

      final updated = patient.withLiveVitals(liveUpdate);
      expect(updated.overallSeverity, 2);
      expect(updated.overallStatusLabel, 'Critical');
      expect(updated.latestVitals?.heartRate, 142);
      expect(updated.news2Score, 7);
    });
  });
}
