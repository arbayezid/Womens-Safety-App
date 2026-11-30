import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/follow_up_settings.dart';

/// How many SOS SMS the app has sent in the last [window].
///
/// Android stops an app (or asks the user to confirm) at about 30 SMS in 30 minutes, counting every
/// recipient and every segment. [limit] stays below that.
class SmsBudget {
  static const int limit = 25;
  static const Duration window = Duration(minutes: 30);

  final int used;

  const SmsBudget(this.used);

  int get remaining => math.max(0, limit - used);

  bool canSend(int count) => used + count <= limit;
}

/// One dispatch: [count] SMS (recipients x segments) handed to Android at [at].
class SmsBudgetEntry {
  final DateTime at;
  final int count;

  const SmsBudgetEntry(this.at, this.count);
}

/// The entries that still count at [now]. One from the future (the clock was set back) is dropped.
List<SmsBudgetEntry> entriesInWindow(List<SmsBudgetEntry> entries, DateTime now) => entries
    .where((e) => !e.at.isAfter(now) && now.difference(e.at) < SmsBudget.window)
    .toList();

SmsBudget smsBudgetAt(List<SmsBudgetEntry> entries, DateTime now) =>
    SmsBudget(entriesInWindow(entries, now).fold(0, (sum, e) => sum + e.count));

/// The most SMS that could fall into one [SmsBudget.window] with [settings]: either the first SOS
/// SMS ([firstSmsCount] = recipients x segments) and the follow-ups right after it, or a window
/// full of follow-ups.
int worstCaseSmsPerWindow({
  required FollowUpSettings settings,
  required int followUpRecipients,
  required int firstSmsCount,
}) {
  if (!settings.enabled) return firstSmsCount;
  final perWindow = SmsBudget.window.inMinutes ~/ settings.shortestInterval.inMinutes;
  final afterFirst = math.min(settings.maxFollowUps, perWindow - 1) * followUpRecipients;
  final later = math.min(settings.maxFollowUps, perWindow) * followUpRecipients;
  return math.max(firstSmsCount + afterFirst, later);
}

/// Persists the SOS SMS count, shared by the app and the background engine.
class SmsBudgetStore {
  SmsBudgetStore._();

  static const String prefKey = 'sos_sms_budget';

  static Future<void> _last = Future<void>.value();

  static Future<SmsBudget> load({DateTime? now}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      return smsBudgetAt(_read(prefs), now ?? DateTime.now());
    } catch (e) {
      debugPrint('[SmsBudget] Load notice: $e');
      return const SmsBudget(0);
    }
  }

  /// Counts [count] SMS as sent now. Never throws: it must not get in the way of an SOS.
  static Future<void> record(int count, {DateTime? now}) {
    if (count <= 0) return Future<void>.value();
    return _last = _last.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        final at = now ?? DateTime.now();
        final entries = [...entriesInWindow(_read(prefs), at), SmsBudgetEntry(at, count)];
        await prefs.setString(
          prefKey,
          json.encode([
            for (final e in entries) [e.at.millisecondsSinceEpoch, e.count]
          ]),
        );
      } catch (e) {
        debugPrint('[SmsBudget] Record notice: $e');
      }
    });
  }

  static List<SmsBudgetEntry> _read(SharedPreferences prefs) {
    final raw = prefs.getString(prefKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final list = json.decode(raw) as List;
      return [
        for (final e in list)
          if (e is List && e.length == 2 && e[0] is int && e[1] is int)
            SmsBudgetEntry(DateTime.fromMillisecondsSinceEpoch(e[0] as int), e[1] as int),
      ];
    } catch (_) {
      return const [];
    }
  }
}
