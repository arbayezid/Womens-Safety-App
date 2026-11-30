import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smart_safety/models/contact_model.dart';
import 'package:smart_safety/models/follow_up_settings.dart';
import 'package:smart_safety/services/follow_up_settings_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void expectDefaults(FollowUpSettings s) {
    expect(s.enabled, isTrue);
    expect(s.intervalMode, FollowUpIntervalMode.auto);
    expect(s.fixedIntervalMinutes, 3);
    expect(s.maxFollowUps, 10);
    expect(s.sendCondition, FollowUpSendCondition.offlineOnly);
    expect(s.minDistanceMeters, 300);
    expect(s.stationaryCheckIn, isTrue);
    expect(s.recipients, FollowUpRecipients.selectedContacts);
    expect(s.selectedContactIds, isEmpty);
  }

  Future<FollowUpSettings> loadStored(Object? stored) {
    SharedPreferences.setMockInitialValues(
        stored == null ? {} : {FollowUpSettingsService.prefKey: stored});
    return FollowUpSettingsService.load();
  }

  group('Storage', () {
    test('nothing stored gives the defaults', () async => expectDefaults(await loadStored(null)));

    test('corrupt storage gives the defaults', () async {
      expectDefaults(await loadStored('{not json'));
      expectDefaults(await loadStored(''));
      expectDefaults(await loadStored('[1, 2]'));
      expectDefaults(await loadStored('"text"'));
      expectDefaults(await loadStored('{}'));
    });

    test('each invalid value falls back on its own; valid ones are kept', () async {
      final s = await loadStored(json.encode({
        'enabled': 'yes',
        'intervalMode': 'sometimes',
        'fixedIntervalMinutes': 4,
        'maxFollowUps': 15,
        'sendCondition': 7,
        'minDistanceMeters': '300',
        'stationaryCheckIn': false,
        'recipients': null,
        'selectedContactIds': ['a', 5, null, 'b'],
      }));
      expect(s.enabled, isTrue);
      expect(s.intervalMode, FollowUpIntervalMode.auto);
      expect(s.fixedIntervalMinutes, 3);
      expect(s.maxFollowUps, 15);
      expect(s.sendCondition, FollowUpSendCondition.offlineOnly);
      expect(s.minDistanceMeters, 300);
      expect(s.stationaryCheckIn, isFalse);
      expect(s.recipients, FollowUpRecipients.selectedContacts);
      expect(s.selectedContactIds, ['a', 'b']);
    });

    test('save and load round trip', () async {
      SharedPreferences.setMockInitialValues({});
      const saved = FollowUpSettings(
        enabled: false,
        intervalMode: FollowUpIntervalMode.fixed,
        fixedIntervalMinutes: 10,
        maxFollowUps: 20,
        sendCondition: FollowUpSendCondition.always,
        minDistanceMeters: 100,
        stationaryCheckIn: false,
        recipients: FollowUpRecipients.allContacts,
        selectedContactIds: ['x'],
      );
      await FollowUpSettingsService.save(saved);
      expect((await FollowUpSettingsService.load()).toMap(), saved.toMap());
    });
  });

  test('auto interval follows the speed; fixed ignores it', () {
    const auto = FollowUpSettings();
    Duration at(double? kmh) => auto.intervalFor(kmh == null ? null : kmh / 3.6);
    expect(at(60), const Duration(minutes: 2));
    expect(at(40.01), const Duration(minutes: 2));
    expect(at(39), const Duration(minutes: 3));
    expect(at(8.01), const Duration(minutes: 3));
    expect(at(7), const Duration(minutes: 5));
    expect(at(0), const Duration(minutes: 5));
    expect(at(null), const Duration(minutes: 5));

    const fixed =
        FollowUpSettings(intervalMode: FollowUpIntervalMode.fixed, fixedIntervalMinutes: 10);
    expect(fixed.intervalFor(30), const Duration(minutes: 10));
  });

  group('Recipients', () {
    ContactModel contact(String id, {String phone = '01711000000', bool backup = false, bool accepted = true}) =>
        ContactModel(
          id: id,
          name: id,
          phone: phone,
          relationship: 'Family',
          isBackup: backup,
          isSyncedAppUser: accepted,
          syncStatus: accepted ? 'synced' : 'pending',
        );

    List<String> ids(List<ContactModel> list) => list.map((c) => c.id).toList();
    final contacts = [contact('a'), contact('b'), contact('c')];

    test('first two by default, the chosen ones after that', () {
      expect(ids(const FollowUpSettings().recipientsFrom(contacts)), ['a', 'b']);
      expect(ids(const FollowUpSettings(selectedContactIds: ['c', 'a']).recipientsFrom(contacts)), ['a', 'c']);
      expect(
        ids(const FollowUpSettings(recipients: FollowUpRecipients.allContacts).recipientsFrom(contacts)),
        ['a', 'b', 'c'],
      );
    });

    test('if every chosen contact was deleted, the defaults apply', () {
      expect(ids(const FollowUpSettings(selectedContactIds: ['gone']).recipientsFrom(contacts)), ['a', 'b']);
    });

    test('only contacts that may be texted; backups only when there is nobody else', () {
      expect(
        ids(FollowUpSettingsService.textableContacts([
          contact('nophone', phone: ''),
          contact('pending', accepted: false),
          contact('backup', backup: true),
          contact('ok'),
        ])),
        ['ok'],
      );
      expect(ids(FollowUpSettingsService.textableContacts([contact('backup', backup: true)])), ['backup']);
    });
  });
}
