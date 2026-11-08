import 'package:flutter_test/flutter_test.dart';
import 'package:gband_monitor/auth/user_profile.dart';

void main() {
  test('UserProfile.fromJson parses server response with integer nurse_id and double height/weight', () {
    final json = {
      "id": 104,
      "user_id": "p010",
      "full_name": "Aslam",
      "role": "patient",
      "organization_id": 3,
      "phone_number": "9902687121",
      "age": 32,
      "gender": "Male",
      "height": 210.0,
      "weight": 90.0,
      "blood_group": "A-",
      "alt_phone": null,
      "device_id": null,
      "nurse_id": 62,
      "doctor_name": "Ajay",
      "room_number": "1A",
      "ward_name": null,
      "department_name": null
    };

    final profile = UserProfile.fromJson(json);

    expect(profile.id, 104);
    expect(profile.userId, 'p010');
    expect(profile.fullName, 'Aslam');
    expect(profile.role, 'patient');
    expect(profile.organizationId, 3);
    expect(profile.phoneNumber, '9902687121');
    expect(profile.age, 32);
    expect(profile.gender, 'Male');
    expect(profile.height, 210);
    expect(profile.weight, 90);
    expect(profile.bloodGroup, 'A-');
    expect(profile.altPhone, isNull);
    expect(profile.deviceId, isNull);
    expect(profile.nurseId, '62');
    expect(profile.doctorName, 'Ajay');
    expect(profile.roomNumber, '1A');
    expect(profile.wardName, isNull);
    expect(profile.departmentName, isNull);
    expect(profile.isPatient, isTrue);
  });
}

