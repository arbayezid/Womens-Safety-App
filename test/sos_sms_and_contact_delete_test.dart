import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smart_safety/models/contact_model.dart';
import 'package:smart_safety/models/location_fix.dart';
import 'package:smart_safety/services/contact_service.dart';
import 'package:smart_safety/services/emergency_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SOS SMS message format', () {
    final service = EmergencyService.instance;
    final time = DateTime(2026, 10, 30, 22, 42);

    LocationFix fixAt(
      double latitude,
      double longitude, {
      double accuracy = 12,
      Duration age = Duration.zero,
      double? speedMps,
      double? bearing,
    }) =>
        LocationFix(
          latitude: latitude,
          longitude: longitude,
          accuracy: accuracy,
          timestamp: time.subtract(age),
          speedMps: speedMps,
          bearing: bearing,
        );

    test('uses the required EMERGENCY format with a maps.google.com link, fix time and sent time', () {
      final msg = service.buildSosSmsMessage(
        userName: 'Nusrat',
        fix: fixAt(23.7614038, 90.4453419),
        time: time,
      );
      expect(
        msg,
        'EMERGENCY! Nusrat needs help. Live location: '
        'https://maps.google.com/?q=23.76140,90.44534 at 22:42 +/-12m stationary  '
        'Sent: 10:42 PM, 30 Oct 2026',
      );
    });

    test('shows when the fix was taken (not when it was sent), and speed and direction', () {
      final msg = service.buildSosSmsMessage(
        userName: 'Nusrat',
        fix: fixAt(23.7614038, 90.4453419,
            age: const Duration(seconds: 70), speedMps: 12.5, bearing: 44),
        time: time,
      );
      expect(msg, contains(' at 22:40 +/-12m 45km/h NE  Sent: 10:42 PM, 30 Oct 2026'));
      expect(msg.length, lessThanOrEqualTo(160));
    });

    test('still sends text when location is unavailable, promising the live location', () {
      final msg = service.buildSosSmsMessage(userName: 'Nusrat', time: time);
      expect(
        msg,
        'EMERGENCY! Nusrat needs help. Getting live GPS location, will text it shortly.  '
        'Sent: 10:42 PM, 30 Oct 2026',
      );
      expect(msg, isNot(contains('Live location')));
    });

    test('an old cached position is only "last seen", with its own time and age', () {
      // e.g. data turned off in Uttara 35 min ago; SOS pressed somewhere else
      final uttara = fixAt(23.8759, 90.3795, accuracy: 8, age: const Duration(minutes: 35));
      final msg = service.buildSosSmsMessage(userName: 'Nusrat', lastSeen: uttara, time: time);
      expect(
        msg,
        'EMERGENCY! Nusrat needs help. Getting live GPS location, will text it shortly. '
        'Last seen: https://maps.google.com/?q=23.87590,90.37950 +/-8m at 22:07 (35 min ago)  '
        'Sent: 10:42 PM, 30 Oct 2026',
      );
      expect(msg, isNot(contains('Live location')));
    });

    test('a fresh fix wins over a last-seen position', () {
      final msg = service.buildSosSmsMessage(
        userName: 'Nusrat',
        fix: fixAt(23.8069, 90.3687),
        lastSeen: fixAt(23.8759, 90.3795, accuracy: 8, age: const Duration(minutes: 35)),
        time: time,
      );
      expect(msg, contains('Live location: https://maps.google.com/?q=23.80690,90.36870'));
      expect(msg, isNot(contains('Last seen')));
    });

    test('formats how long ago a fix was taken', () {
      expect(service.formatAgo(const Duration(seconds: 40)), 'just now');
      expect(service.formatAgo(const Duration(minutes: 35)), '35 min ago');
      expect(service.formatAgo(const Duration(hours: 2)), '2 h ago');
      expect(service.formatAgo(const Duration(hours: 2, minutes: 10)), '2 h 10 min ago');
      expect(service.formatAgo(const Duration(days: 1, hours: 3)), '1 day ago');
      expect(service.formatAgo(const Duration(days: 3)), '3 days ago');
      expect(service.formatAgo(const Duration(seconds: -5)), 'just now');
    });

    test('custom messages keep their text and gain the location link', () {
      final msg = service.buildSosSmsMessage(
        userName: 'Nusrat',
        fix: fixAt(1.5, 2.25),
        time: time,
        customMessage: 'AUTOMATIC SOS: A fall impact was detected.',
      );
      expect(msg, startsWith('AUTOMATIC SOS: A fall impact was detected. Live location: '));
      expect(msg, contains('https://maps.google.com/?q=1.50000,2.25000'));
    });

    test('falls back to a generic name and formats midnight/noon correctly', () {
      expect(service.buildSosSmsMessage(userName: '  ', time: time), startsWith('EMERGENCY! A Woman Guard user needs help.'));
      expect(service.formatSmsTime(DateTime(2026, 1, 5, 0, 7)), '12:07 AM, 5 Jan 2026');
      expect(service.formatSmsTime(DateTime(2026, 12, 31, 12, 0)), '12:00 PM, 31 Dec 2026');
    });

    test('a coarse Wi-Fi / cell fix is labelled approximate; a GPS fix is not', () {
      final coarse = service.buildSosSmsMessage(
        userName: 'Nusrat',
        fix: fixAt(23.7772338, 90.3486637, accuracy: 148.6),
        time: time,
      );
      expect(coarse, contains('needs help. Approx. location (within 149 m): https://maps.google.com/?q=23.77723,90.34866 at 22:42 stationary'));

      final precise = service.buildSosSmsMessage(
        userName: 'Nusrat',
        fix: fixAt(23.7772338, 90.3486637),
        time: time,
      );
      expect(precise, contains('needs help. Live location: https://maps.google.com/'));
    });
  });

  group('Contact deletion stays deleted', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      ContactService.instance.resetMemoryCache();
    });

    test('a stale cloud snapshot cannot bring a deleted contact back', () async {
      final before = await ContactService.instance.getContacts();
      final mom = before.firstWhere((c) => c.id == 'default_1');

      expect(await ContactService.instance.deleteContact(mom.id), isTrue);

      // A sync carrying data read before the delete (the old resurrection path)
      ContactService.instance.syncFromCloud(before);

      final after = await ContactService.instance.getContacts(forceRefresh: true);
      expect(after.any((c) => c.id == 'default_1'), isFalse);
      expect(ContactService.instance.contactsNotifier.value.any((c) => c.id == 'default_1'), isFalse);
    });

    test('a deleted contact never receives SOS SMS', () async {
      await ContactService.instance.getContacts();
      await ContactService.instance.deleteContact('default_1');
      final numbers = await ContactService.instance.getEmergencyPhoneNumbers();
      expect(numbers, isNot(contains('+8801711000001')));
    });

    test('re-adding the same contact makes it visible again', () async {
      final before = await ContactService.instance.getContacts();
      final mom = before.firstWhere((c) => c.id == 'default_1');
      await ContactService.instance.deleteContact(mom.id);

      expect(await ContactService.instance.addContact(mom), isTrue);
      ContactService.instance.syncFromCloud([mom]);

      final after = await ContactService.instance.getContacts();
      expect(after.map((c) => c.id), contains('default_1'));
    });

    test('deleting removes every duplicate of the same person', () async {
      await ContactService.instance.getContacts();
      await ContactService.instance.addContact(const ContactModel(
        id: 'offline_dup',
        name: 'Mom (old)',
        email: 'mom@family.local',
        phone: '',
        relationship: 'Family',
        isPrimary: true,
      ));

      await ContactService.instance.deleteContact('default_1', email: 'mom@family.local');
      final after = await ContactService.instance.getContacts();
      expect(after.any((c) => c.email == 'mom@family.local'), isFalse);
    });
  });
}
