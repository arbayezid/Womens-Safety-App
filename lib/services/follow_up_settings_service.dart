import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/contact_model.dart';
import '../models/follow_up_settings.dart';
import 'contact_service.dart';

/// Loads and saves [FollowUpSettings] on the phone only, so an SOS without internet can read them.
class FollowUpSettingsService {
  FollowUpSettingsService._();

  static const String prefKey = 'sos_follow_up_settings';

  /// Missing or corrupt values fall back to the defaults. Reloads first, so the background engine
  /// (pendant SOS while the app is closed) sees a change made in Settings.
  static Future<FollowUpSettings> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final raw = prefs.getString(prefKey);
      if (raw == null || raw.isEmpty) return const FollowUpSettings();
      return FollowUpSettings.fromMap(json.decode(raw));
    } catch (e) {
      debugPrint('[FollowUpSettings] Using defaults: $e');
      return const FollowUpSettings();
    }
  }

  static Future<void> save(FollowUpSettings settings) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(prefKey, json.encode(settings.toMap()));
  }

  /// Contacts that can be texted during an SOS, in alert order. Backup contacts are left out, as in
  /// the first SOS SMS, unless there is nobody else.
  static List<ContactModel> textableContacts(List<ContactModel> contacts) {
    final all = ContactService.primaryFirst(ContactService.alertable(contacts))
        .where((c) => c.hasPhone)
        .toList();
    final regular = all.where((c) => !c.isBackup).toList();
    return regular.isNotEmpty ? regular : all;
  }
}
