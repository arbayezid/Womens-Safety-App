import 'package:flutter_test/flutter_test.dart';
import 'package:smart_safety/models/location_fix.dart';
import 'package:smart_safety/services/sos_sms_formatter.dart';

void main() {
  final now = DateTime(2026, 11, 30, 22, 42);

  LocationFix fix({
    double lat = 23.7614038,
    double lng = 90.4453419,
    double accuracy = 12,
    Duration age = Duration.zero,
    double? speedMps,
    double? bearing,
  }) =>
      LocationFix(
        latitude: lat,
        longitude: lng,
        accuracy: accuracy,
        timestamp: now.subtract(age),
        speedMps: speedMps,
        bearing: bearing,
      );

  group('Follow-up SMS', () {
    test('carries number, name, link, accuracy, fix time, speed and direction', () {
      expect(
        formatFollowUpSms(
          number: 3,
          max: 10,
          userName: 'Nusrat',
          fix: fix(age: const Duration(minutes: 1), speedMps: 12.5, bearing: 45),
          now: now,
        ),
        'SOS UPDATE 3/10 Nusrat: maps.google.com/?q=23.76140,90.44534 +/-12m at 22:41 45km/h NE',
      );
    });

    test('says stationary below 3 km/h or without a bearing', () {
      for (final f in [
        fix(),
        fix(speedMps: 0.5, bearing: 90),
        fix(speedMps: 20), // moving, direction unknown
      ]) {
        final sms = formatFollowUpSms(number: 1, max: 5, userName: 'Nusrat', fix: f, now: now);
        expect(sms, endsWith(' at 22:42 stationary'));
      }
      expect(smsMotion(fix(speedMps: 3 / 3.6, bearing: 90), now), '3km/h E');
    });

    test('an old fix is never presented as current movement', () {
      final sms = formatFollowUpSms(
        number: 1,
        max: 5,
        userName: 'Nusrat',
        fix: fix(age: const Duration(minutes: 9), speedMps: 20, bearing: 90),
        now: now,
      );
      expect(sms, endsWith(' at 22:33 last seen'));
    });

    test('fits one GSM-7 segment for the longest realistic values', () {
      final longest = fix(
        lat: -89.1234567,
        lng: -179.1234567,
        accuracy: 123456,
        age: const Duration(seconds: 5),
        speedMps: 1000,
        bearing: 315,
      );
      const names = [
        '',
        'Nusrat',
        'Nusrat Jahan Binte Abdur Rahman Chowdhury Mazumder Siddiqua Begum Khanam',
        'নুসরাত জাহান',
        'Zoë Ångström ~ {test} [x] €',
        '\u{1F600} Emoji Name \u{1F6A8}',
      ];
      for (final name in names) {
        for (final silent in [false, true]) {
          for (final sms in [
            formatFollowUpSms(
                number: 20, max: 20, userName: name, fix: longest, now: now, silent: silent),
            formatLocationUpdateSms(userName: name, fix: longest, now: now, silent: silent),
          ]) {
            expect(sms.length, lessThanOrEqualTo(160), reason: sms);
            expect(isGsm7Basic(sms), isTrue, reason: sms);
            expect(smsSegments(sms), 1);
            expect(sms, contains('maps.google.com/?q=-89.12346,-179.12346 +/-9999m at 22:41'));
            expect(sms, contains('999km/h NW'));
          }
        }
      }
    });

    test('a name with no GSM-7 characters is left out; a long one is cut', () {
      expect(
        formatFollowUpSms(number: 1, max: 5, userName: 'নুসরাত', fix: fix(), now: now),
        startsWith('SOS UPDATE 1/5: maps.google.com'),
      );
      expect(
        formatFollowUpSms(number: 1, max: 5, userName: 'A' * 80, fix: fix(), now: now),
        startsWith('SOS UPDATE 1/5 ${'A' * 30}: maps.google.com'),
      );
    });

    test('a Silent Panic follow-up repeats the no-call warning', () {
      final sms =
          formatFollowUpSms(number: 1, max: 5, userName: 'Nusrat', fix: fix(), now: now, silent: true);
      expect(sms, endsWith('stationary DO NOT CALL'));
    });
  });

  test('location update for a first SMS without a live location', () {
    expect(
      formatLocationUpdateSms(userName: 'Nusrat', fix: fix(accuracy: 6.4), now: now),
      'EMERGENCY UPDATE Nusrat: maps.google.com/?q=23.76140,90.44534 +/-6m at 22:42 stationary',
    );
  });

  test('compass points', () {
    final expected = {
      0.0: 'N', 22.4: 'N', 22.5: 'NE', 45.0: 'NE', 90.0: 'E', 135.0: 'SE', 180.0: 'S',
      225.0: 'SW', 270.0: 'W', 315.0: 'NW', 337.4: 'NW', 337.5: 'N', 359.9: 'N', 360.0: 'N', -45.0: 'NW',
    };
    expected.forEach((bearing, point) => expect(compassPoint(bearing), point, reason: '$bearing'));
  });

  test('counts SMS segments', () {
    expect(smsSegments('A' * 160), 1);
    expect(smsSegments('A' * 161), 2);
    expect(smsSegments('A' * 306), 2);
    expect(smsSegments('A' * 307), 3);
    expect(smsSegments('${'A' * 158}€'), 1); // the euro sign costs two
    expect(smsSegments('${'A' * 159}€'), 2);
    expect(smsSegments('ন' * 70), 1); // UCS-2
    expect(smsSegments('ন' * 71), 2);
    expect(isGsm7Basic('±'), isFalse); // the plus-minus sign
  });
}
