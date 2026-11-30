import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/activity_model.dart';
import '../models/contact_model.dart';
import '../models/follow_up_session.dart';
import '../models/follow_up_settings.dart';
import '../models/location_fix.dart';
import 'activity_service.dart';
import 'contact_service.dart';
import 'emergency_service.dart';
import 'follow_up_decision.dart';
import 'follow_up_log.dart';
import 'follow_up_settings_service.dart';
import 'live_tracking_service.dart';
import 'sms_budget.dart';
import 'sms_settings.dart';
import 'sos_fix_source.dart';
import 'sos_sms_formatter.dart';

/// What a first SOS SMS round (the SOS itself or a re-send) did.
class SosSmsRound {
  /// The alert document, or a local ID when it could not be created.
  final String alertId;
  final bool silent;
  final String userName;
  final String? customMessage;
  final List<String> recipients;
  final List<String> failed;

  /// The live location the SMS carried; null when it carried none.
  final LocationFix? fix;

  /// When the SOS or re-send was triggered.
  final DateTime triggeredAt;

  const SosSmsRound({
    required this.alertId,
    required this.silent,
    required this.userName,
    required this.customMessage,
    required this.recipients,
    required this.failed,
    required this.fix,
    required this.triggeredAt,
  });
}

/// Keeps contacts updated by SMS while an SOS is active: numbered follow-ups with the current
/// location, the promised location when the first SMS had none, and automatic retries of SMS that
/// failed (no signal), always with a fresh location.
///
/// The native `SosFollowUpService` calls [onTick] every 30 s and as soon as the mobile network is
/// back. It does so in the open app or, when that is closed, in the headless engine; all state is
/// in the stored [FollowUpSession], so either can run any tick.
class SosFollowUpService {
  SosFollowUpService._internal();
  static final SosFollowUpService instance = SosFollowUpService._internal();

  static const MethodChannel _channel = MethodChannel('com.smartsafety.smart_safety/follow_up');
  static const String sessionPrefKey = 'sos_follow_up_session';

  /// How long a send waits for a fresh fix.
  static const Duration _fixWait = Duration(seconds: 12);

  /// Live tracking counts as working when it reached Firestore this recently.
  static const Duration _trackingWorkingWithin = Duration(seconds: 60);

  /// Safety net for an SOS that is never ended, so GPS does not run for days.
  static const Duration _maxSessionAge = Duration(hours: 12);

  /// Late failure reports of the first SMS can still arrive this long after it.
  static const Duration _lateResultWindow = Duration(minutes: 3);

  /// With follow-ups off, how long a promised location or a failed first SMS is still worked on.
  static const Duration _completionWindow = Duration(minutes: 30);

  static const double _preciseMeters = 30;
  static const double _usableMeters = 100;
  static const List<int> _retryDelayMinutes = [1, 2, 5, 10];

  /// Alerts ended in this engine, so a tick or an SMS round that is just finishing cannot revive
  /// their follow-ups.
  final Map<String, ({String reason, DateTime at})> _ended = {};

  Timer? _fallbackTimer;
  Future<void> _queue = Future<void>.value();

  // Replaced in tests.
  @visibleForTesting
  DateTime Function() clock = DateTime.now;
  @visibleForTesting
  LocationFix? Function() currentFix = SosFixSource.instance.best;
  @visibleForTesting
  Future<LocationFix?> Function() acquireFix =
      () => SosFixSource.instance.acquire(maxWait: _fixWait);
  @visibleForTesting
  Future<SosSmsOutcome> Function(List<String> recipients, String body, String tag) sendSms =
      (recipients, body, tag) =>
          EmergencyService.instance.sendSosSms(recipients: recipients, body: body, tag: tag);
  @visibleForTesting
  late Future<bool> Function(FollowUpSession s, LocationFix? probeWith) trackingWorking =
      _isTrackingWorking;
  @visibleForTesting
  late Future<bool> Function(FollowUpSession s) endedOnServer = _endedOnServer;

  // ── SOS life cycle (called by EmergencyService) ────────────────────────────

  /// A first-SMS round went out. Starts the follow-ups of a new SOS (with a snapshot of the
  /// settings), or updates those of the running one after a re-send.
  Future<void> onSosRound(SosSmsRound round) => _locked(() async {
        final now = clock();
        final alertId = round.alertId;
        final ended = _ended[alertId];
        if (ended != null && round.triggeredAt.isBefore(ended.at)) return; // "I'm safe" came first
        _ended.remove(alertId); // a later, deliberate re-send
        var s = await _load();
        if (s == null || s.alertId != alertId) s = await _newSession(round, now);
        s
          ..finished = null
          ..lastRoundAt = now;
        final anyReached = round.failed.length < round.recipients.length;
        s
          ..pendingFirst = [...round.failed]
          ..retryAttempts = 0
          ..nextRetryAt = null;
        if (round.failed.isNotEmpty) _scheduleRetry(s, now);
        if (anyReached) {
          s
            ..lastSentAt = now
            ..lastSentFix = round.fix ?? s.lastSentFix
            ..locationOwed = round.fix == null
            ..coarseFix =
                round.fix != null && round.fix!.accuracy > _preciseMeters ? round.fix : null
            ..pendingFollowUp = []
            ..pendingFollowUpPartial = false;
        }
        await _store(s);
        await FollowUpLog.add(
            alertId,
            'SOS SMS: ${round.recipients.length - round.failed.length} of '
            '${round.recipients.length} sent, location ${round.fix == null ? 'missing' : 'included'}',
            now);
        await _startNative();
      });

  Future<FollowUpSession> _newSession(SosSmsRound round, DateTime now) async {
    var settings = await FollowUpSettingsService.load();
    // Without an alert there is no "I'm safe" to end numbered follow-ups.
    if (FollowUpSession.isLocalAlertId(round.alertId)) settings = settings.copyWith(enabled: false);
    return FollowUpSession(
      alertId: round.alertId,
      uid: _currentUid() ?? '',
      startedAt: now,
      silent: round.silent,
      userName: round.userName,
      customMessage: round.customMessage,
      settings: settings,
      allRecipients: [...round.recipients],
      recipients: await _followUpPhones(settings, round.recipients),
      lastRoundAt: now,
    );
  }

  /// Phones of the chosen contacts, limited to those the first SMS went to and to what one budget
  /// window can carry.
  Future<List<String>> _followUpPhones(FollowUpSettings settings, List<String> all) async {
    var phones = all;
    if (settings.recipients == FollowUpRecipients.selectedContacts) {
      List<ContactModel> contacts = const [];
      try {
        contacts =
            FollowUpSettingsService.textableContacts(await ContactService.instance.getContacts());
      } catch (e) {
        debugPrint('[SosFollowUp] Contacts notice: $e');
      }
      final chosen = settings
          .recipientsFrom(contacts)
          .map((c) => EmergencyService.instance.formatRecipientPhone(c.phone))
          .toSet();
      final matching = all.where(chosen.contains).toList();
      phones = matching.isNotEmpty
          ? matching
          : all.take(FollowUpSettings.defaultContactCount).toList();
    }
    return phones.take(SmsBudget.limit).toList();
  }

  /// The network confirmed (or rejected) the first SMS after the round had already returned.
  Future<void> onFirstSmsConfirmed(String alertId, List<String> failed) => _locked(() async {
        final s = await _load();
        if (s == null || s.alertId != alertId || s.isFinished || failed.isEmpty) return;
        final now = clock();
        s.pendingFirst = {...s.pendingFirst, ...failed}.toList();
        if (s.allRecipients.every(s.pendingFirst.contains) && s.followUpsSent == 0) {
          // Nobody got it, so it does not count as a location sent.
          s
            ..lastSentAt = null
            ..lastSentFix = null
            ..locationOwed = false
            ..coarseFix = null;
        }
        _scheduleRetry(s, now);
        await _save(s);
      });

  /// The user's own Retry button re-sent the first SMS; [failed] are still not reached.
  Future<void> onManualRetry({required List<String> failed, LocationFix? fix}) => _locked(() async {
        final s = await _load();
        if (s == null || s.isFinished || s.pendingFirst.isEmpty) return;
        _firstSmsReached(s, failed: failed, fix: fix, now: clock());
        await _save(s);
      });

  /// Ends the follow-ups at once ("I'm safe", alert ended, signed out). With [alertId] only when
  /// they belong to that alert. [endedAlertId] is an alert known to be over even if its follow-ups
  /// have not started yet. Never throws.
  Future<void> stop(String reason, {String? alertId, String? endedAlertId}) async {
    final known = alertId ?? endedAlertId;
    if (known != null) _ended[known] = (reason: reason, at: clock());
    try {
      // Not queued behind a running tick: the tick re-reads this before it sends anything.
      final s = await _load();
      if (s == null || s.isFinished || (alertId != null && s.alertId != alertId)) return;
      _ended[s.alertId] = (reason: reason, at: clock());
      await _store(s);
      await FollowUpLog.add(s.alertId, 'stop($reason)', clock());
      await _stopNative();
    } catch (e) {
      debugPrint('[SosFollowUp] Stop notice: $e');
    }
  }

  /// App opened during an SOS: makes sure its follow-ups are still running.
  Future<void> resume(String alertId) => _locked(() async {
        final s = await _load();
        if (s != null && s.alertId == alertId && !s.isFinished) await _startNative();
      });

  // ── Tick ───────────────────────────────────────────────────────────────────

  /// One engine tick. Returns `stop` when there is nothing left to do, otherwise `continue`.
  Future<String> onTick(Map<String, dynamic> args, {required bool headless}) async {
    var result = 'continue';
    await _locked(() async => result = await _tick(args, headless));
    return result;
  }

  Future<String> _tick(Map<String, dynamic> args, bool headless) async {
    final s = await _load();
    if (s == null || s.isFinished) return 'stop';
    final now = clock();
    _takeFixes(args['fixes'], now);
    _takeLateFailures(s, args['lateFailures'], now);

    if (now.difference(s.startedAt) > _maxSessionAge) return _finish(s, 'expired');
    final uid = _currentUid();
    if (uid != null && s.uid.isNotEmpty && uid != s.uid) return _finish(s, 'accountChanged');
    if (headless) _resumeTracking(s);

    if (!await SmsSettings.isEnabled()) {
      await _log(s, 'skip(smsOff)');
      await _save(s);
      return 'continue';
    }

    if (args['serviceReturned'] == true && s.hasPending) {
      s
        ..retryAttempts = 0
        ..nextRetryAt = now;
    }
    final nextRetryAt = s.nextRetryAt;
    final retryDue = s.hasPending && (nextRetryAt == null || !now.isBefore(nextRetryAt));

    var followUpsDone = false;
    if (s.pendingFirst.isNotEmpty && retryDue) {
      await _retryFirstSms(s);
    } else if (!(s.locationOwed && await _sendOwedLocation(s))) {
      followUpsDone = await _followUp(s, retryDue: retryDue);
    }
    await _save(s);
    if (s.isFinished) return 'stop';
    if (followUpsDone && _nothingLeft(s, inService: args['inService'] as bool?)) {
      return _finish(s, s.settings.enabled ? FollowUpReason.maxReached.name : FollowUpReason.disabled.name);
    }
    return 'continue';
  }

  /// The numbered follow-ups are over: is the first SMS complete as well?
  bool _nothingLeft(FollowUpSession s, {bool? inService}) {
    final sinceRound = clock().difference(s.lastRoundAt);
    if (sinceRound < _lateResultWindow) return false;
    if (sinceRound > _completionWindow && inService != false) return true;
    return s.pendingFirst.isEmpty && !s.locationOwed;
  }

  /// Resends the first SOS SMS, rebuilt with the current location, to those who did not get it.
  Future<void> _retryFirstSms(FollowUpSession s) async {
    final emergency = EmergencyService.instance;
    final fix = await acquireFix();
    final now = clock();
    final body = emergency.buildSosSmsMessage(
      userName: s.userName,
      fix: fix,
      lastSeen: fix == null ? SosFixSource.instance.newest ?? s.lastSentFix : null,
      time: now,
      customMessage: s.customMessage,
    );
    // An automatic retry waits for the budget; if it only has room for some contacts, the first
    // ones (primary first) are texted now.
    final segments = smsSegments(body);
    final room = (await SmsBudgetStore.load(now: now)).remaining ~/ segments;
    final phones = s.pendingFirst.take(room).toList();
    if (phones.isEmpty) return _log(s, 'skip(budget) first SMS retry');
    if (!await _mayStillSend(s)) return;

    final outcome = await sendSms(phones, body, 'first');
    final failed = [...outcome.failed, ...s.pendingFirst.skip(phones.length)];
    emergency.applyAutoRetry(attempted: phones, failed: outcome.failed);
    final reached = phones.length - outcome.failed.length;
    _firstSmsReached(s, failed: failed, fix: fix, now: now, anyReached: reached > 0);
    if (fix != null) emergency.latestFreshFix.value = fix.toPosition();
    await _log(s, 'send(first SMS retry) $reached of ${phones.length} sent');
    if (reached > 0) _history(s, 'SOS SMS sent', 'Sent to $reached contact(s) after the signal came back.');
  }

  void _firstSmsReached(
    FollowUpSession s, {
    required List<String> failed,
    required LocationFix? fix,
    required DateTime now,
    bool? anyReached,
  }) {
    if (anyReached ?? failed.length < s.pendingFirst.length) {
      s
        ..lastSentAt = now
        ..lastSentFix = fix ?? s.lastSentFix
        ..locationOwed = fix == null && s.lastSentFix == null;
    }
    s.pendingFirst = failed;
    if (failed.isEmpty) {
      _clearRetryIfDone(s);
    } else {
      _scheduleRetry(s, now);
    }
  }

  /// Texts the location that the first SMS promised, to everyone who got that SMS. This completes
  /// the first SMS, so it neither counts as a follow-up nor depends on the follow-up settings.
  /// Returns whether it was sent.
  Future<bool> _sendOwedLocation(FollowUpSession s) async {
    final fix = currentFix();
    if (fix == null) return false;
    final waited = clock().difference(s.lastRoundAt);
    final usable = fix.accuracy <= _preciseMeters ||
        (waited >= const Duration(minutes: 2) && fix.accuracy <= _usableMeters) ||
        waited >= const Duration(minutes: 5);
    if (!usable) return false;
    final phones = s.allRecipients.where((p) => !s.pendingFirst.contains(p)).toList();
    if (phones.isEmpty) return false;
    final now = clock();
    if (!(await SmsBudgetStore.load(now: now)).canSend(math.min(phones.length, SmsBudget.limit))) {
      await _log(s, 'skip(budget) promised location');
      return false;
    }
    if (!await _mayStillSend(s)) return false;

    final body =
        formatLocationUpdateSms(userName: s.userName, fix: fix, now: now, silent: s.silent);
    final outcome = await sendSms(phones, body, 'first');
    final reached = phones.length - outcome.failed.length;
    s.pendingFirst = {...s.pendingFirst, ...outcome.failed}.toList();
    if (outcome.failed.isNotEmpty) _scheduleRetry(s, now);
    if (reached > 0) {
      s
        ..locationOwed = false
        ..lastSentAt = now
        ..lastSentFix = fix;
      EmergencyService.instance.latestFreshFix.value = fix.toPosition();
      // Corrects the in-app alert too.
      unawaited(LiveTrackingService.instance.pushFix(fix.toPosition()));
      _history(s, 'Location SMS sent', 'GPS location sent to $reached contact(s).');
    }
    await _log(s, 'send(promised location) $reached of ${phones.length} sent');
    return true;
  }

  /// The numbered follow-ups. Returns true when they are over.
  Future<bool> _followUp(FollowUpSession s, {required bool retryDue}) async {
    final settings = s.settings;
    final partialRetry = s.pendingFollowUpPartial && retryDue && s.pendingFollowUp.isNotEmpty;
    final phones = partialRetry ? s.pendingFollowUp : s.recipients;
    final pendingDue = retryDue && s.pendingFollowUp.isNotEmpty;

    Future<FollowUpDecision> choose(LocationFix fix,
            {required bool tracking, required bool correction}) async =>
        decide(
          now: clock(),
          settings: settings,
          lastSentFix: s.lastSentFix,
          lastSentAt: s.lastSentAt,
          currentBestFix: fix,
          followUpsSent: s.followUpsSent,
          budget: await SmsBudgetStore.load(now: clock()),
          isInternetTrackingWorking: tracking,
          hasPendingFailed: pendingDue || correction,
          recipientCount: phones.length,
        );

    // Without any position only the stop rules can apply.
    final known = currentFix() ?? SosFixSource.instance.newest ?? s.lastSentFix;
    final tracking = await trackingWorking(s, null);
    var decision = await choose(known ?? _noFix,
        tracking: tracking, correction: known != null && _correctsCoarse(s, known));
    if (decision.action == FollowUpAction.stop) {
      await _log(s, '$decision');
      return true;
    }
    // A failed SMS is retried on its own schedule, not on every tick.
    final firstPending = phones.isNotEmpty && phones.every(s.pendingFirst.contains);
    final allPending = s.pendingFollowUp.isNotEmpty && !s.pendingFollowUpPartial;
    if (firstPending || (allPending && !retryDue)) {
      await _log(s, 'skip(waitingForRetry)');
      return false;
    }
    if (known == null || !decision.isSend) {
      await _log(s, known == null ? 'skip(noLocation)' : '$decision');
      return false;
    }

    // Worth sending: decide again with a fresh fix, and make sure live tracking is really down.
    final fix = await acquireFix() ?? known;
    final probe = settings.sendCondition == FollowUpSendCondition.offlineOnly && !pendingDue;
    final working = await trackingWorking(s, probe ? fix : null);
    decision = await choose(fix, tracking: working, correction: _correctsCoarse(s, fix));
    if (!decision.isSend) {
      await _log(s, '$decision');
      return false;
    }
    if (!await _mayStillSend(s)) return false;

    final now = clock();
    final number = partialRetry ? s.followUpsSent : s.followUpsSent + 1;
    final body = formatFollowUpSms(
      number: number,
      max: settings.maxFollowUps,
      userName: s.userName,
      fix: fix,
      now: now,
      silent: s.silent,
    );
    final outcome = await sendSms(phones, body, 'followUp');
    final reached = phones.length - outcome.failed.length;
    if (reached > 0) {
      if (!partialRetry) {
        s
          ..followUpsSent = number
          ..lastSentAt = now
          ..lastSentFix = fix
          ..coarseFix = null;
      }
      EmergencyService.instance.latestFreshFix.value = fix.toPosition();
      _history(s, 'Follow-up SMS $number/${settings.maxFollowUps} sent',
          'Updated location sent to $reached contact(s).');
    }
    s.pendingFollowUp = [...outcome.failed];
    s.pendingFollowUpPartial = outcome.failed.isNotEmpty && (partialRetry || reached > 0);
    if (outcome.failed.isEmpty) {
      _clearRetryIfDone(s);
    } else {
      _scheduleRetry(s, now);
    }
    await _log(s, '$decision $number/${settings.maxFollowUps}: $reached of ${phones.length} sent');
    return false;
  }

  /// The first SMS had only a coarse location and [fix] is a precise one that adds something.
  bool _correctsCoarse(FollowUpSession s, LocationFix fix) {
    final coarse = s.coarseFix;
    if (coarse == null || fix.accuracy > _preciseMeters) return false;
    if (clock().difference(s.lastRoundAt) > const Duration(minutes: 5)) return false;
    return fix.ageAt(clock()) <= smsFreshFixMaxAge && coarse.distanceTo(fix) >= coarse.accuracy / 2;
  }

  static final LocationFix _noFix = LocationFix(
      latitude: 0, longitude: 0, accuracy: 0, timestamp: DateTime.fromMillisecondsSinceEpoch(0));

  // ── Retry schedule ─────────────────────────────────────────────────────────

  void _scheduleRetry(FollowUpSession s, DateTime now) {
    final step = math.min(s.retryAttempts, _retryDelayMinutes.length - 1);
    s
      ..nextRetryAt = now.add(Duration(minutes: _retryDelayMinutes[step]))
      ..retryAttempts = s.retryAttempts + 1;
  }

  void _clearRetryIfDone(FollowUpSession s) {
    if (s.hasPending) return;
    s
      ..retryAttempts = 0
      ..nextRetryAt = null;
  }

  // ── Input from native code ─────────────────────────────────────────────────

  void _takeFixes(Object? raw, DateTime now) {
    if (raw is! List) return;
    for (final m in raw) {
      if (m is! Map) continue;
      final ageMs = m['ageMs'], lat = m['latitude'], lng = m['longitude'], acc = m['accuracy'];
      if (ageMs is! num || lat is! num || lng is! num || acc is! num) continue;
      final speed = m['speed'], bearing = m['bearing'];
      SosFixSource.instance.add(LocationFix(
        latitude: lat.toDouble(),
        longitude: lng.toDouble(),
        accuracy: acc.toDouble(),
        timestamp: now.subtract(Duration(milliseconds: ageMs.toInt())),
        speedMps: speed is num ? speed.toDouble() : null,
        bearing: bearing is num ? bearing.toDouble() : null,
      ));
    }
  }

  /// SMS that were still being sent when their round ended, and failed afterwards.
  void _takeLateFailures(FollowUpSession s, Object? raw, DateTime now) {
    if (raw is! List || raw.isEmpty) return;
    for (final m in raw) {
      if (m is! Map) continue;
      final phone = m['recipient']?.toString() ?? '';
      if (m['tag'] == 'first' && s.allRecipients.contains(phone)) {
        s.pendingFirst = {...s.pendingFirst, phone}.toList();
      } else if (m['tag'] == 'followUp' && s.recipients.contains(phone)) {
        s
          ..pendingFollowUp = {...s.pendingFollowUp, phone}.toList()
          ..pendingFollowUpPartial = true; // its number is already used
      }
    }
    if (s.hasPending && s.nextRetryAt == null) _scheduleRetry(s, now);
  }

  // ── Conditions ─────────────────────────────────────────────────────────────

  /// Whether the SOS is still on. Re-reads the stored session, because "I'm safe" may have been
  /// pressed (also in the other engine) while this tick was waiting for GPS.
  Future<bool> _mayStillSend(FollowUpSession s) async {
    if (await endedOnServer(s)) {
      s.finished = FollowUpReason.sosEnded.name;
      await _log(s, 'stop(${FollowUpReason.sosEnded.name})');
      await _stopNative();
      return false;
    }
    final stored = await _load();
    if (stored == null || stored.alertId != s.alertId) return false; // a newer SOS replaced it
    s.finished ??= stored.finished ?? _ended[s.alertId]?.reason;
    return !s.isFinished;
  }

  /// True only when Firestore itself says the alert is over (e.g. ended from another device).
  /// Offline, or while the document is still waiting to be uploaded, the SOS counts as active.
  Future<bool> _endedOnServer(FollowUpSession s) async {
    if (s.isLocalOnly || Firebase.apps.isEmpty) return false;
    try {
      final snap = await FirebaseFirestore.instance
          .collection('sos_alerts')
          .doc(s.alertId)
          .get(const GetOptions(source: Source.server))
          .timeout(const Duration(seconds: 3));
      return snap.exists && snap.data()?['status'] != 'active';
    } catch (_) {
      return false;
    }
  }

  /// Whether a live location reached Firestore in the last minute. Live tracking itself writes only
  /// every two minutes while the user stands still, so with [probeWith] one write is made now when
  /// the last one is older.
  Future<bool> _isTrackingWorking(FollowUpSession s, LocationFix? probeWith) async {
    final tracking = LiveTrackingService.instance;
    if (tracking.activeSessionType != 'sos' || tracking.activeDocumentId != s.alertId) return false;
    bool working() {
      final at = tracking.lastSuccessfulWriteAt;
      return at != null && clock().difference(at) <= _trackingWorkingWithin;
    }

    if (working()) return true;
    if (probeWith == null || probeWith.ageAt(clock()) > smsFreshFixMaxAge) return false;
    await tracking.pushFix(probeWith.toPosition());
    return working();
  }

  /// App closed: live tracking ended with its engine, so this one takes it over.
  void _resumeTracking(FollowUpSession s) {
    final tracking = LiveTrackingService.instance;
    if (tracking.isTracking || s.isLocalOnly || _currentUid() == null) return;
    unawaited(tracking
        .startTrackingSession(
          sessionType: 'sos',
          documentId: s.alertId,
          initialPosition: currentFix()?.toPosition(),
        )
        .then((_) {}, onError: (Object e) {
      debugPrint('[SosFollowUp] Could not resume live tracking: $e');
    }));
  }

  String? _currentUid() {
    if (Firebase.apps.isEmpty) return null;
    try {
      return FirebaseAuth.instance.currentUser?.uid;
    } catch (_) {
      return null;
    }
  }

  // ── Storage, log and native service ────────────────────────────────────────

  Future<FollowUpSession?> _load() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final raw = prefs.getString(sessionPrefKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      return FollowUpSession.tryParse(json.decode(raw));
    } catch (_) {
      return null;
    }
  }

  Future<void> _store(FollowUpSession s) async {
    final prefs = await SharedPreferences.getInstance();
    s.finished ??= _ended[s.alertId]?.reason;
    await prefs.setString(sessionPrefKey, json.encode(s.toMap()));
  }

  /// Stores [s] unless a newer SOS replaced it; never un-finishes a session that was ended meanwhile.
  Future<void> _save(FollowUpSession s) async {
    final stored = await _load();
    if (stored != null && stored.alertId != s.alertId) return;
    s.finished ??= stored?.finished;
    await _store(s);
  }

  Future<String> _finish(FollowUpSession s, String reason) async {
    s.finished = reason;
    await _save(s);
    await _log(s, 'stop($reason)');
    await _stopNative();
    return 'stop';
  }

  Future<void> _log(FollowUpSession s, String text) => FollowUpLog.add(s.alertId, text, clock());

  /// Entry in the user's alert history.
  void _history(FollowUpSession s, String title, String subtitle) {
    unawaited(ActivityService.instance.logActivity(ActivityItem(
      id: 'followup_${clock().millisecondsSinceEpoch}',
      type: ActivityType.location,
      title: title,
      subtitle: subtitle,
      timestamp: clock(),
      metadata: {'alertId': s.alertId},
    )));
  }

  bool get _hasNativeService => !kIsWeb && Platform.isAndroid;

  Future<void> _startNative() async {
    var started = false;
    if (_hasNativeService) {
      try {
        started = await _channel.invokeMethod<bool>('start') ?? false;
      } catch (e) {
        debugPrint('[SosFollowUp] Native start notice: $e');
      }
      // Last resort: runs for as long as this engine lives.
      if (!started) {
        _fallbackTimer ??= Timer.periodic(const Duration(seconds: 30), (_) async {
          if (await onTick(const {}, headless: false) == 'stop') await _stopNative();
        });
        return;
      }
    }
    _fallbackTimer?.cancel();
    _fallbackTimer = null;
  }

  Future<void> _stopNative() async {
    _fallbackTimer?.cancel();
    _fallbackTimer = null;
    if (!_hasNativeService) return;
    try {
      await _channel.invokeMethod('stop');
    } catch (e) {
      debugPrint('[SosFollowUp] Native stop notice: $e');
    }
  }

  /// Runs one step at a time; an error never blocks the next one or reaches the SOS pipeline.
  Future<void> _locked(Future<void> Function() body) =>
      _queue = _queue.then((_) => body()).catchError((Object e, StackTrace st) {
        debugPrint('[SosFollowUp] $e\n$st');
      });
}
