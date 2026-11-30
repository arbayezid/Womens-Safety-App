import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smart_safety/models/follow_up_settings.dart';
import 'package:smart_safety/services/sms_budget.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final now = DateTime(2026, 11, 30, 22, 42);

  group('Rolling window', () {
    test('counts only the last 30 minutes', () {
      final entries = [
        SmsBudgetEntry(now.subtract(const Duration(minutes: 45)), 10),
        SmsBudgetEntry(now.subtract(const Duration(minutes: 30)), 4),
        SmsBudgetEntry(now.subtract(const Duration(minutes: 29, seconds: 59)), 6),
        SmsBudgetEntry(now, 2),
      ];
      expect(smsBudgetAt(entries, now).used, 8);
      expect(smsBudgetAt(entries, now.add(const Duration(minutes: 15))).used, 2);
      expect(smsBudgetAt(entries, now.add(const Duration(minutes: 30))).used, 0);
    });

    test('ignores entries from the future (clock set back)', () {
      expect(smsBudgetAt([SmsBudgetEntry(now.add(const Duration(hours: 1)), 25)], now).used, 0);
    });

    test('allows exactly 25, not 26', () {
      expect(const SmsBudget(23).canSend(2), isTrue);
      expect(const SmsBudget(23).canSend(3), isFalse);
      expect(const SmsBudget(25).canSend(1), isFalse);
      expect(const SmsBudget(30).remaining, 0);
    });
  });

  group('Store', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('records every dispatch and forgets old ones', () async {
      await SmsBudgetStore.record(6, now: now.subtract(const Duration(minutes: 20)));
      await SmsBudgetStore.record(2, now: now);
      expect((await SmsBudgetStore.load(now: now)).used, 8);
      expect((await SmsBudgetStore.load(now: now.add(const Duration(minutes: 11)))).used, 2);
    });

    test('concurrent records are all counted', () async {
      await Future.wait([for (var i = 0; i < 5; i++) SmsBudgetStore.record(1, now: now)]);
      expect((await SmsBudgetStore.load(now: now)).used, 5);
    });

    test('corrupt storage counts as empty', () async {
      SharedPreferences.setMockInitialValues({SmsBudgetStore.prefKey: '{broken'});
      expect((await SmsBudgetStore.load(now: now)).used, 0);
      await SmsBudgetStore.record(3, now: now);
      expect((await SmsBudgetStore.load(now: now)).used, 3);
    });
  });

  group('Worst case shown in Settings', () {
    int worst(FollowUpSettings s, {int recipients = 2, int first = 2}) =>
        worstCaseSmsPerWindow(settings: s, followUpRecipients: recipients, firstSmsCount: first);

    test('defaults with two contacts stay within the budget', () {
      expect(worst(const FollowUpSettings()), 22);
    });

    test('many contacts or updates exceed it', () {
      expect(worst(const FollowUpSettings(maxFollowUps: 20)), 30);
      expect(worst(const FollowUpSettings(), recipients: 5, first: 5), 55);
    });

    test('a longer fixed interval lowers it; off means only the first SMS', () {
      const tenMinutes =
          FollowUpSettings(intervalMode: FollowUpIntervalMode.fixed, fixedIntervalMinutes: 10);
      expect(worst(tenMinutes), 6);
      expect(worst(const FollowUpSettings(enabled: false), first: 4), 4);
    });
  });
}
