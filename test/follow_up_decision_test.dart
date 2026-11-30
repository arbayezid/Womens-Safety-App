import 'package:flutter_test/flutter_test.dart';
import 'package:smart_safety/models/follow_up_settings.dart';
import 'package:smart_safety/models/location_fix.dart';
import 'package:smart_safety/services/follow_up_decision.dart';
import 'package:smart_safety/services/sms_budget.dart';

void main() {
  final now = DateTime(2026, 11, 30, 22, 42);

  /// One degree of latitude is about 111 km.
  LocationFix fix({double metersNorth = 0, double accuracy = 10, double kmh = 60}) => LocationFix(
        latitude: 23.8 + metersNorth / 111195,
        longitude: 90.4,
        accuracy: accuracy,
        timestamp: now,
        speedMps: kmh / 3.6,
        bearing: 0,
      );

  final origin = fix();

  FollowUpDecision run({
    FollowUpSettings settings = const FollowUpSettings(),
    LocationFix? lastSentFix,
    bool noLastFix = false,
    Duration? sinceLast = const Duration(minutes: 4),
    LocationFix? current,
    int sent = 0,
    int used = 0,
    bool tracking = false,
    bool pending = false,
    int recipients = 2,
    bool sosActive = true,
  }) =>
      decide(
        now: now,
        settings: settings,
        lastSentFix: noLastFix ? null : (lastSentFix ?? origin),
        lastSentAt: sinceLast == null ? null : now.subtract(sinceLast),
        currentBestFix: current ?? fix(metersNorth: 2000),
        followUpsSent: sent,
        budget: SmsBudget(used),
        isInternetTrackingWorking: tracking,
        hasPendingFailed: pending,
        recipientCount: recipients,
        sosActive: sosActive,
      );

  void expectDecision(FollowUpDecision d, FollowUpAction action, FollowUpReason reason) {
    expect(d.action, action, reason: '$d');
    expect(d.reason, reason, reason: '$d');
  }

  group('Stop', () {
    test('when the SOS has ended', () {
      expectDecision(run(sosActive: false), FollowUpAction.stop, FollowUpReason.sosEnded);
    });

    test('when follow-ups are off', () {
      expectDecision(run(settings: const FollowUpSettings(enabled: false)), FollowUpAction.stop,
          FollowUpReason.disabled);
    });

    test('when the maximum is reached, even with a retry pending', () {
      expectDecision(run(sent: 10), FollowUpAction.stop, FollowUpReason.maxReached);
      expectDecision(run(sent: 10, pending: true), FollowUpAction.stop, FollowUpReason.maxReached);
      expect(run(sent: 9).isSend, isTrue);
    });
  });

  group('Send condition', () {
    test('offline only: skips while internet tracking really works', () {
      expectDecision(run(tracking: true), FollowUpAction.skip, FollowUpReason.internetTracking);
    });

    test('offline only: sends when internet tracking does not work', () {
      expectDecision(run(tracking: false), FollowUpAction.send, FollowUpReason.moved);
    });

    test('always: sends although internet tracking works', () {
      expectDecision(
        run(settings: const FollowUpSettings(sendCondition: FollowUpSendCondition.always), tracking: true),
        FollowUpAction.send,
        FollowUpReason.moved,
      );
    });
  });

  group('Interval', () {
    test('auto depends on the current speed', () {
      const interval = FollowUpReason.interval;
      FollowUpDecision at(double kmh, Duration since) =>
          run(current: fix(metersNorth: 2000, kmh: kmh), sinceLast: since);
      expectDecision(at(60, const Duration(seconds: 119)), FollowUpAction.skip, interval);
      expectDecision(at(60, const Duration(minutes: 2)), FollowUpAction.send, FollowUpReason.moved);
      expectDecision(at(20, const Duration(seconds: 179)), FollowUpAction.skip, interval);
      expectDecision(at(20, const Duration(minutes: 3)), FollowUpAction.send, FollowUpReason.moved);
      expectDecision(at(4, const Duration(seconds: 299)), FollowUpAction.skip, interval);
      expectDecision(at(4, const Duration(minutes: 5)), FollowUpAction.send, FollowUpReason.moved);
    });

    test('fixed uses the chosen minutes', () {
      const ten = FollowUpSettings(intervalMode: FollowUpIntervalMode.fixed, fixedIntervalMinutes: 10);
      expectDecision(run(settings: ten, sinceLast: const Duration(minutes: 9)), FollowUpAction.skip,
          FollowUpReason.interval);
      expect(run(settings: ten, sinceLast: const Duration(minutes: 10)).isSend, isTrue);
    });
  });

  group('Distance', () {
    test('below the minimum: no SMS', () {
      expectDecision(run(current: fix(metersNorth: 250)), FollowUpAction.skip, FollowUpReason.notMoved);
    });

    test('at or above the minimum: SMS', () {
      expectDecision(run(current: fix(metersNorth: 320)), FollowUpAction.send, FollowUpReason.moved);
      expectDecision(
        run(settings: const FollowUpSettings(minDistanceMeters: 100), current: fix(metersNorth: 120)),
        FollowUpAction.send,
        FollowUpReason.moved,
      );
    });

    test('a jump within the fix error is not movement', () {
      expectDecision(run(current: fix(metersNorth: 600, accuracy: 900)), FollowUpAction.skip,
          FollowUpReason.notMoved);
    });

    test('no location sent so far: the first one is sent', () {
      expectDecision(run(noLastFix: true, current: origin), FollowUpAction.send, FollowUpReason.moved);
    });
  });

  group('Stationary check-in', () {
    final still = fix(kmh: 0);

    test('every 15 minutes when on', () {
      expectDecision(run(current: still, sinceLast: const Duration(minutes: 14, seconds: 59)),
          FollowUpAction.skip, FollowUpReason.notMoved);
      expectDecision(run(current: still, sinceLast: const Duration(minutes: 15)), FollowUpAction.send,
          FollowUpReason.stationaryCheckIn);
    });

    test('never when off', () {
      expectDecision(
        run(
          settings: const FollowUpSettings(stationaryCheckIn: false),
          current: still,
          sinceLast: const Duration(hours: 2),
        ),
        FollowUpAction.skip,
        FollowUpReason.notMoved,
      );
    });

    test('counts toward the maximum', () {
      expectDecision(run(current: still, sinceLast: const Duration(minutes: 15), sent: 10),
          FollowUpAction.stop, FollowUpReason.maxReached);
    });
  });

  group('Budget', () {
    test('defers a follow-up that would exceed it', () {
      expectDecision(run(used: 24), FollowUpAction.skip, FollowUpReason.budget);
      expect(run(used: 23).isSend, isTrue);
      expectDecision(run(used: 20, recipients: 6), FollowUpAction.skip, FollowUpReason.budget);
    });

    test('also holds back check-ins and retries', () {
      expectDecision(run(current: fix(kmh: 0), sinceLast: const Duration(minutes: 20), used: 25),
          FollowUpAction.skip, FollowUpReason.budget);
      expectDecision(run(pending: true, used: 25), FollowUpAction.skip, FollowUpReason.budget);
    });
  });

  group('Pending retry', () {
    test('ignores the interval and the distance', () {
      expectDecision(run(pending: true, current: origin, sinceLast: const Duration(seconds: 20)),
          FollowUpAction.send, FollowUpReason.pendingRetry);
    });

    test('is not needed while internet tracking works (offline only)', () {
      expectDecision(run(pending: true, tracking: true), FollowUpAction.skip,
          FollowUpReason.internetTracking);
    });
  });
}
