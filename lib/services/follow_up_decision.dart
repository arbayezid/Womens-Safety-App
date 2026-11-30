import '../models/follow_up_settings.dart';
import '../models/location_fix.dart';
import 'sms_budget.dart';

enum FollowUpAction { send, skip, stop }

enum FollowUpReason {
  sosEnded,
  disabled,
  maxReached,
  internetTracking,
  interval,
  moved,
  stationaryCheckIn,
  pendingRetry,
  notMoved,
  budget,
}

/// What the follow-up engine does on one tick, and why.
class FollowUpDecision {
  final FollowUpAction action;
  final FollowUpReason reason;

  const FollowUpDecision.send(this.reason) : action = FollowUpAction.send;
  const FollowUpDecision.skip(this.reason) : action = FollowUpAction.skip;
  const FollowUpDecision.stop(this.reason) : action = FollowUpAction.stop;

  bool get isSend => action == FollowUpAction.send;

  @override
  String toString() => '${action.name}(${reason.name})';
}

/// Decides one tick of the follow-up engine. Pure: everything it depends on is passed in.
///
/// [isInternetTrackingWorking]: a live location reached Firestore in the last 60 s.
/// [hasPendingFailed]: an earlier update did not go out and its retry is due now; it bypasses the
/// interval and distance rules, but not [budget] or the maximum.
/// [recipientCount]: SMS this follow-up would cost (one segment per recipient).
FollowUpDecision decide({
  required DateTime now,
  required FollowUpSettings settings,
  required LocationFix? lastSentFix,
  required DateTime? lastSentAt,
  required LocationFix currentBestFix,
  required int followUpsSent,
  required SmsBudget budget,
  required bool isInternetTrackingWorking,
  required bool hasPendingFailed,
  required int recipientCount,
  bool sosActive = true,
}) {
  if (!sosActive) return const FollowUpDecision.stop(FollowUpReason.sosEnded);
  if (!settings.enabled) return const FollowUpDecision.stop(FollowUpReason.disabled);
  if (followUpsSent >= settings.maxFollowUps) {
    return const FollowUpDecision.stop(FollowUpReason.maxReached);
  }

  if (settings.sendCondition == FollowUpSendCondition.offlineOnly && isInternetTrackingWorking) {
    return const FollowUpDecision.skip(FollowUpReason.internetTracking);
  }

  final sinceLast = lastSentAt == null ? null : now.difference(lastSentAt);
  if (!hasPendingFailed &&
      sinceLast != null &&
      sinceLast < settings.intervalFor(currentBestFix.speedMps)) {
    return const FollowUpDecision.skip(FollowUpReason.interval);
  }

  final FollowUpReason reason;
  if (hasPendingFailed) {
    reason = FollowUpReason.pendingRetry;
  } else if (_hasMoved(lastSentFix, currentBestFix, settings.minDistanceMeters)) {
    reason = FollowUpReason.moved;
  } else if (settings.stationaryCheckIn &&
      (sinceLast == null || sinceLast >= FollowUpSettings.stationaryCheckInInterval)) {
    reason = FollowUpReason.stationaryCheckIn;
  } else {
    return const FollowUpDecision.skip(FollowUpReason.notMoved);
  }

  if (!budget.canSend(recipientCount)) return const FollowUpDecision.skip(FollowUpReason.budget);
  return FollowUpDecision.send(reason);
}

/// With no location sent so far, any location is news. A distance within the new fix's own error
/// is not movement: indoors, a Wi-Fi or cell estimate jumps around by itself.
bool _hasMoved(LocationFix? lastSent, LocationFix current, int minDistanceMeters) {
  if (lastSent == null) return true;
  final distance = lastSent.distanceTo(current);
  return distance >= minDistanceMeters && distance >= current.accuracy;
}
