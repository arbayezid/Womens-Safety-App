import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smart_safety/models/follow_up_settings.dart';
import 'package:smart_safety/models/location_fix.dart';
import 'package:smart_safety/services/contact_service.dart';
import 'package:smart_safety/services/emergency_service.dart';
import 'package:smart_safety/services/follow_up_log.dart';
import 'package:smart_safety/services/follow_up_settings_service.dart';
import 'package:smart_safety/services/sms_budget.dart';
import 'package:smart_safety/services/sms_settings.dart';
import 'package:smart_safety/services/sos_fix_source.dart';
import 'package:smart_safety/services/sos_follow_up_service.dart';

typedef _Sms = ({List<String> to, String body, String tag});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const a = '+8801911111111', b = '+8801922222222', c = '+8801933333333';
  final service = SosFollowUpService.instance;
  var alertNumber = 0;

  late DateTime now;
  late List<_Sms> sent;
  late Set<String> unreachable;
  late bool tracking;
  late bool trackingAfterProbe;
  late bool endedOnServer;
  late LocationFix? position;
  late String alertId;

  LocationFix fixAt(double metersNorth, {double accuracy = 10, double kmh = 60}) => LocationFix(
        latitude: 23.8 + metersNorth / 111195,
        longitude: 90.4,
        accuracy: accuracy,
        timestamp: now,
        speedMps: kmh / 3.6,
        bearing: 0,
      );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ContactService.instance.resetMemoryCache();
    SosFixSource.instance.clear();
    now = DateTime.now();
    sent = [];
    unreachable = {};
    tracking = false;
    trackingAfterProbe = false;
    endedOnServer = false;
    position = null;
    alertId = 'alert${++alertNumber}';

    service
      ..clock = (() => now)
      ..currentFix = (() => position)
      ..acquireFix = (() async => position)
      ..trackingWorking = ((_, probeWith) async => tracking || (probeWith != null && trackingAfterProbe))
      ..endedOnServer = ((_) async => endedOnServer)
      ..sendSms = (to, body, tag) async {
        sent.add((to: [...to], body: body, tag: tag));
        final failed = to.where(unreachable.contains).toList();
        await SmsBudgetStore.record(to.length, now: now);
        return SosSmsOutcome(failed: failed);
      };
  });

  Future<void> startSos({
    DateTime? triggeredAt,
    List<String> recipients = const [a, b, c],
    List<String> failed = const [],
    LocationFix? fix,
    bool silent = false,
    bool withFix = true,
    String? customMessage,
  }) {
    position ??= fixAt(0);
    return service.onSosRound(SosSmsRound(
      alertId: alertId,
      silent: silent,
      userName: 'Nusrat',
      customMessage: customMessage,
      recipients: recipients,
      failed: failed,
      fix: withFix ? (fix ?? position) : null,
      triggeredAt: triggeredAt ?? now,
    ));
  }

  Future<String> tick([Map<String, dynamic> args = const {}]) => service.onTick(args, headless: false);

  /// Advances the clock to the next tick, moving [metersNorth] from the start.
  Future<String> tickAfter(Duration d, {double? metersNorth, double kmh = 60, Map<String, dynamic> args = const {}}) {
    now = now.add(d);
    if (metersNorth != null) position = fixAt(metersNorth, kmh: kmh);
    return tick(args);
  }

  Future<List<String>> log() async =>
      (await SharedPreferences.getInstance()).getStringList(FollowUpLog.prefKey) ?? [];

  group('Moving without internet', () {
    test('numbered updates at the interval, to the first two contacts, with the current location', () async {
      await startSos();
      expect(await tickAfter(const Duration(seconds: 30), metersNorth: 500), 'continue');
      expect(sent, isEmpty, reason: 'interval not over');

      await tickAfter(const Duration(seconds: 90), metersNorth: 2000);
      expect(sent, hasLength(1));
      expect(sent.last.to, [a, b]);
      expect(sent.last.tag, 'followUp');
      expect(sent.last.body, startsWith('SOS UPDATE 1/10 Nusrat: maps.google.com/?q=23.8179'));
      expect(sent.last.body, endsWith('60km/h N'));

      await tickAfter(const Duration(minutes: 2), metersNorth: 4000);
      expect(sent, hasLength(2));
      expect(sent.last.body, startsWith('SOS UPDATE 2/10 '));
    });

    test('nothing is sent while internet tracking works', () async {
      await startSos();
      tracking = true;
      await tickAfter(const Duration(minutes: 3), metersNorth: 3000);
      expect(sent, isEmpty);
    });

    test('a tracking write that succeeds on the spot also counts as working', () async {
      await startSos();
      trackingAfterProbe = true;
      await tickAfter(const Duration(minutes: 3), metersNorth: 3000);
      expect(sent, isEmpty);
    });

    test('stops at the maximum', () async {
      await FollowUpSettingsService.save(
          const FollowUpSettings(maxFollowUps: 5, recipients: FollowUpRecipients.allContacts));
      await startSos(recipients: [a]);
      var result = '';
      for (var i = 1; i <= 7; i++) {
        result = await tickAfter(const Duration(minutes: 3), metersNorth: i * 3000);
      }
      expect(sent, hasLength(5));
      expect(sent.last.body, startsWith('SOS UPDATE 5/5 '));
      expect(result, 'stop');
      expect(await tickAfter(const Duration(minutes: 3), metersNorth: 30000), 'stop');
    });

    test('settings are a snapshot: a change during the SOS does not apply', () async {
      await startSos();
      await FollowUpSettingsService.save(const FollowUpSettings(enabled: false));
      await tickAfter(const Duration(minutes: 3), metersNorth: 3000);
      expect(sent, hasLength(1));
    });

    test('over the SMS budget the update waits and goes out later', () async {
      await startSos();
      await SmsBudgetStore.record(24, now: now);
      await tickAfter(const Duration(minutes: 3), metersNorth: 3000);
      expect(sent, isEmpty);
      await tickAfter(const Duration(minutes: 28), metersNorth: 9000);
      expect(sent, hasLength(1));
      expect(sent.single.body, startsWith('SOS UPDATE 1/10 '));
    });
  });

  test('stationary: only a check-in every 15 minutes', () async {
    await startSos();
    for (var i = 0; i < 29; i++) {
      await tickAfter(const Duration(seconds: 30), metersNorth: i.isEven ? 0 : 20, kmh: 0);
    }
    expect(sent, isEmpty);
    await tickAfter(const Duration(seconds: 30), metersNorth: 0, kmh: 0);
    expect(sent, hasLength(1));
    expect(sent.single.body, contains('stationary'));
  });

  group('First SMS without a live location', () {
    test('the promised location goes to everyone as soon as GPS locks, unnumbered', () async {
      await FollowUpSettingsService.save(const FollowUpSettings(enabled: false));
      position = null;
      await service.onSosRound(SosSmsRound(
        alertId: alertId,
        silent: false,
        userName: 'Nusrat',
        customMessage: null,
        recipients: const [a, b, c],
        failed: const [],
        fix: null,
        triggeredAt: now,
      ));
      await tickAfter(const Duration(seconds: 30));
      expect(sent, isEmpty);

      await tickAfter(const Duration(seconds: 30), metersNorth: 0, kmh: 0);
      expect(sent, hasLength(1));
      expect(sent.single.to, [a, b, c]);
      expect(sent.single.body, startsWith('EMERGENCY UPDATE Nusrat: maps.google.com'));

      // Follow-ups are off and the first SMS is complete.
      expect(await tickAfter(const Duration(minutes: 4)), 'stop');
      expect(sent, hasLength(1));
    });

    test('a coarse fix is not accepted at once', () async {
      await startSos(withFix: false);
      position = fixAt(0, accuracy: 80);
      now = now.add(const Duration(seconds: 30));
      await tick();
      expect(sent, isEmpty);
      now = now.add(const Duration(minutes: 2));
      await tick();
      expect(sent, hasLength(1));
      expect(sent.single.body, startsWith('EMERGENCY UPDATE'));
    });
  });

  group('No signal', () {
    test('a failed first SMS is re-sent with the current location when the signal returns', () async {
      unreachable = {a, b, c};
      await startSos(failed: [a, b, c], customMessage: 'EMERGENCY: SOS triggered by shaking the phone.');
      await tickAfter(const Duration(seconds: 30), metersNorth: 400, args: {'inService': false});
      expect(sent, isEmpty, reason: 'nothing to follow up before the first SMS is out');

      unreachable = {};
      await tickAfter(const Duration(seconds: 10),
          metersNorth: 900, args: {'inService': true, 'serviceReturned': true});
      expect(sent, hasLength(1));
      expect(sent.single.to, [a, b, c]);
      expect(sent.single.tag, 'first');
      expect(sent.single.body, startsWith('EMERGENCY: SOS triggered by shaking the phone. Live location: '));
      expect(sent.single.body, contains('23.80809'), reason: 'the current location, not the old one');

      // Then the normal interval applies again.
      await tickAfter(const Duration(seconds: 30), metersNorth: 1500);
      expect(sent, hasLength(1));
      await tickAfter(const Duration(seconds: 90), metersNorth: 3000);
      expect(sent.last.body, startsWith('SOS UPDATE 1/10 '));
    });

    test('the retry works with follow-ups switched off', () async {
      await FollowUpSettingsService.save(const FollowUpSettings(enabled: false));
      await startSos(failed: [b]);
      await tickAfter(const Duration(seconds: 20), args: {'serviceReturned': true});
      expect(sent.single.to, [b]);
    });

    test('a failed follow-up keeps its number and is retried with a new location', () async {
      await startSos();
      unreachable = {a, b, c};
      await tickAfter(const Duration(minutes: 2), metersNorth: 2000);
      expect(sent, hasLength(1));

      await tickAfter(const Duration(seconds: 30), metersNorth: 2500);
      expect(sent, hasLength(1), reason: 'not on every tick');

      unreachable = {};
      await tickAfter(const Duration(seconds: 5), metersNorth: 2600, args: {'serviceReturned': true});
      expect(sent, hasLength(2));
      expect(sent.last.body, startsWith('SOS UPDATE 1/10 '));
      expect(sent.last.body, contains('23.82338'));

      await tickAfter(const Duration(minutes: 2), metersNorth: 5000);
      expect(sent.last.body, startsWith('SOS UPDATE 2/10 '));
    });

    test('when only some got a follow-up, only the others are retried, under the same number', () async {
      await startSos();
      unreachable = {b};
      await tickAfter(const Duration(minutes: 2), metersNorth: 2000);
      unreachable = {};
      await tickAfter(const Duration(seconds: 61), metersNorth: 2600);
      expect(sent, hasLength(2));
      expect(sent.last.to, [b]);
      expect(sent.last.body, startsWith('SOS UPDATE 1/10 '));
    });

    test('a retry waits for the SMS budget', () async {
      await startSos(failed: [a, b, c]);
      await SmsBudgetStore.record(25, now: now);
      await tickAfter(const Duration(seconds: 10), args: {'serviceReturned': true});
      expect(sent, isEmpty);
      await tickAfter(const Duration(minutes: 31), metersNorth: 0);
      expect(sent.single.to, [a, b, c]);
    });

    test('an SMS that failed after its round ended is retried too', () async {
      await startSos();
      await service.onFirstSmsConfirmed(alertId, [c]);
      await tickAfter(const Duration(seconds: 5), args: {'serviceReturned': true});
      expect(sent.single.to, [c]);

      await tickAfter(const Duration(minutes: 2), metersNorth: 2000, args: {
        'lateFailures': [
          {'recipient': a, 'tag': 'first'}
        ]
      });
      expect(sent.last.body, startsWith('SOS UPDATE 1/10 '));
      await tickAfter(const Duration(seconds: 61), metersNorth: 2100);
      expect(sent.last.to, [a]);
      expect(sent.last.tag, 'first');
    });

    test('after a successful manual Retry nothing is sent again', () async {
      await startSos(failed: [a]);
      await service.onManualRetry(failed: const [], fix: position);
      await tickAfter(const Duration(seconds: 61), args: {'serviceReturned': true});
      expect(sent, isEmpty);
    });
  });

  group('End of the SOS', () {
    test('"I\'m safe" ends it at once', () async {
      await startSos();
      await service.stop('markedSafe');
      expect(await tickAfter(const Duration(minutes: 5), metersNorth: 5000), 'stop');
      expect(sent, isEmpty);
    });

    test('"I\'m safe" while a tick waits for GPS: the SMS is not sent', () async {
      await startSos();
      service.acquireFix = () async {
        await service.stop('markedSafe');
        return position;
      };
      expect(await tickAfter(const Duration(minutes: 5), metersNorth: 5000), 'stop');
      expect(sent, isEmpty);
    });

    test('"I\'m safe" before the first SMS round finished: no follow-ups start', () async {
      final triggeredAt = now;
      now = now.add(const Duration(seconds: 1));
      await service.stop('markedSafe', endedAlertId: alertId);
      now = now.add(const Duration(seconds: 1));
      await startSos(triggeredAt: triggeredAt);
      expect(await tickAfter(const Duration(minutes: 5), metersNorth: 5000), 'stop');
      expect(sent, isEmpty);
    });

    test('a deliberate re-send after "I\'m safe" starts them again', () async {
      await startSos();
      await service.stop('markedSafe', endedAlertId: alertId);
      now = now.add(const Duration(minutes: 1));
      await startSos();
      await tickAfter(const Duration(minutes: 5), metersNorth: 5000);
      expect(sent, hasLength(1));
    });

    test('ended on another device: no more SMS', () async {
      await startSos();
      endedOnServer = true;
      expect(await tickAfter(const Duration(minutes: 5), metersNorth: 5000), 'stop');
      expect(sent, isEmpty);
    });

    test('the end of another alert does not stop it', () async {
      await startSos();
      await service.stop('sosEnded', alertId: 'another');
      await tickAfter(const Duration(minutes: 5), metersNorth: 5000);
      expect(sent, hasLength(1));
    });
  });

  test('a re-send counts as a location sent and keeps the numbering', () async {
    await startSos();
    await tickAfter(const Duration(minutes: 2), metersNorth: 2000);
    now = now.add(const Duration(minutes: 1));
    await startSos(fix: fixAt(3000));
    await tickAfter(const Duration(seconds: 90), metersNorth: 4000);
    expect(sent, hasLength(1));
    await tickAfter(const Duration(seconds: 30), metersNorth: 4500);
    expect(sent.last.body, startsWith('SOS UPDATE 2/10 '));
  });

  test('Silent Panic follow-ups say not to call', () async {
    await startSos(silent: true);
    await tickAfter(const Duration(minutes: 2), metersNorth: 2000);
    expect(sent.single.body, endsWith('DO NOT CALL'));
    expect(sent.single.body.length, lessThanOrEqualTo(160));
  });

  test('SMS alerts off in Settings: nothing is sent', () async {
    await startSos();
    await SmsSettings.setEnabled(false);
    await tickAfter(const Duration(minutes: 5), metersNorth: 5000);
    expect(sent, isEmpty);
  });

  test('without any location the SMS waits', () async {
    await startSos(withFix: false);
    position = null;
    expect(await tickAfter(const Duration(minutes: 5)), 'continue');
    expect(sent, isEmpty);
  });

  test('every decision is logged locally, repeated ones once', () async {
    await startSos();
    await tickAfter(const Duration(seconds: 30), metersNorth: 100);
    await tickAfter(const Duration(seconds: 30), metersNorth: 200);
    await tickAfter(const Duration(minutes: 2), metersNorth: 3000);
    final entries = await log();
    expect(entries.where((e) => e.contains('skip(interval)')), hasLength(1));
    expect(entries.firstWhere((e) => e.contains('skip(interval)')), contains('"count":2'));
    expect(entries.last, contains('send(moved) 1/10: 2 of 2 sent'));
  });
}
