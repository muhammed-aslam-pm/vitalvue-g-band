import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import '../auth/user_profile.dart';

class BackgroundPreferences {
  static const _kProfile = 'bg_profile';
  static const _kEnableTTS = 'bg_enable_tts';
  static const _kEnablePush = 'bg_enable_push';
  static const _kPatientNames = 'bg_patient_names';

  static Future<void> saveProfile(UserProfile profile) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kProfile, jsonEncode(profile.toJson()));
  }

  static Future<UserProfile?> getProfile() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final str = prefs.getString(_kProfile);
    if (str == null) return null;
    try {
      return UserProfile.fromJson(jsonDecode(str));
    } catch (_) {
      return null;
    }
  }

  static Future<void> clearAll() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kProfile);
  }

  static Future<bool> getEnableTts() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return prefs.getBool(_kEnableTTS) ?? true;
  }

  static Future<void> setEnableTts(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kEnableTTS, value);
  }

  static Future<bool> getEnablePush() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return prefs.getBool(_kEnablePush) ?? true;
  }

  static Future<void> setEnablePush(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kEnablePush, value);
  }

  static Future<void> savePatientNames(Map<int, String> names) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _kPatientNames,
      jsonEncode(names.map((k, v) => MapEntry(k.toString(), v))),
    );
  }

  static Future<Map<int, String>> getPatientNames() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final str = prefs.getString(_kPatientNames);
    if (str == null) return {};
    try {
      final map = jsonDecode(str) as Map<String, dynamic>;
      return map.map((k, v) => MapEntry(int.parse(k), v.toString()));
    } catch (_) {
      return {};
    }
  }
}
