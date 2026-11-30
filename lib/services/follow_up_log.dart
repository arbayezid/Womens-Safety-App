import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Local log of every follow-up decision, for checking afterwards what happened during an SOS.
/// Kept on the phone only. Identical decisions in a row share one entry with a count.
class FollowUpLog {
  FollowUpLog._();

  static const String prefKey = 'sos_follow_up_log';
  static const int _maxEntries = 200;

  static Future<void> add(String alertId, String text, DateTime at) async {
    debugPrint('[SosFollowUp] $alertId: $text');
    try {
      final prefs = await SharedPreferences.getInstance();
      final entries = prefs.getStringList(prefKey) ?? <String>[];
      final last = entries.isEmpty ? null : json.decode(entries.last) as Map<String, dynamic>;
      if (last != null && last['alert'] == alertId && last['text'] == text) {
        entries[entries.length - 1] = json.encode({
          ...last,
          'until': at.toIso8601String(),
          'count': ((last['count'] as num?)?.toInt() ?? 1) + 1,
        });
      } else {
        entries.add(json.encode({'alert': alertId, 'at': at.toIso8601String(), 'text': text}));
      }
      if (entries.length > _maxEntries) entries.removeRange(0, entries.length - _maxEntries);
      await prefs.setStringList(prefKey, entries);
    } catch (e) {
      debugPrint('[SosFollowUp] Log notice: $e');
    }
  }
}
