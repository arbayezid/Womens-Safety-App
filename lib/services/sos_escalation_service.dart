import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart' show Position;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telephony/telephony.dart';
import '../models/activity_model.dart';
import 'activity_service.dart';
import 'contact_service.dart';
import 'emergency_service.dart';
import 'live_tracking_service.dart';
import 'sms_budget.dart';
import 'sms_settings.dart';
import 'safety_deadline_service.dart';

/// Configuration timing and thresholds for Smart SOS Escalation.
class EscalationConfig {
  final int stage1Seconds; // Default 180s (3 minutes)

  const EscalationConfig({
    this.stage1Seconds = 180,
  });
}

/// Stage state of the SOS escalation engine.
enum EscalationStage {
  stage0Initial,
  stage1BackupAlerted,
  resolved,
}

/// Central Singleton Service managing the Smart SOS Escalation Engine.
///
/// If primary emergency contacts do not acknowledge an SOS alert:
/// - Stage 0 (t=0 min): Alert regular contacts only.
/// - Stage 1 (t=3 min): If no guardian has acknowledged (`acknowledgedBy` empty),
///   alerts backup contacts via SMS and in-app cloud alert, and sends an SMS update
///   to regular contacts.
/// - Stops immediately when any guardian acknowledges or the alert is resolved.
class SosEscalationService {
  SosEscalationService._internal();

  /// Central singleton instance
  static final SosEscalationService instance = SosEscalationService._internal();

  Telephony? _telephonyInstance;
  Telephony get _telephony => _telephonyInstance ??= Telephony.instance;

  EscalationConfig _config = const EscalationConfig();
  EscalationConfig get config => _config;

  /// Custom override for config (useful for testing)
  void setConfig(EscalationConfig newConfig) {
    _config = newConfig;
  }

  static const String prefKeyEscalationEnabled = 'pref_smart_escalation_enabled';
  static const String prefKeyStage1Delay = 'pref_escalation_stage1_minutes';

  Timer? _stage1Timer;
  StreamSubscription<DocumentSnapshot>? _alertSub;

  String? _activeAlertId;
  String? _senderName;
  String? _mapsUrl;

  final ValueNotifier<EscalationStage> currentStageNotifier =
      ValueNotifier<EscalationStage>(EscalationStage.stage0Initial);

  /// Synchronously returns whether an escalation sequence is actively running
  bool get isEscalating => _activeAlertId != null;

  /// Queries whether Smart Escalation is enabled in settings (default true)
  Future<bool> isEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(prefKeyEscalationEnabled) ?? true;
    } catch (_) {
      return true;
    }
  }

  /// Sets whether Smart Escalation is enabled
  Future<void> setEnabled(bool enabled) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(prefKeyEscalationEnabled, enabled);
    } catch (_) {}
  }

  /// Starts the multi-stage escalation engine for an active SOS alert
  Future<void> startEscalation({
    required String alertId,
    required String senderName,
    String? mapsUrl,
  }) async {
    stopEscalation();

    final enabled = await isEnabled();
    if (!enabled) {
      debugPrint('[SosEscalation] Smart SOS Escalation disabled in settings. Skipping.');
      return;
    }

    _activeAlertId = alertId;
    _senderName = senderName;
    _mapsUrl = mapsUrl;
    currentStageNotifier.value = EscalationStage.stage0Initial;

    debugPrint('[SosEscalation] ⏳ Escalation engine started for SOS alert: $alertId');

    // Load custom stage delay if configured in preferences
    int stage1Sec = _config.stage1Seconds;
    try {
      final prefs = await SharedPreferences.getInstance();
      final custom1 = prefs.getInt(prefKeyStage1Delay);
      if (custom1 != null && custom1 > 0) stage1Sec = custom1 * 60;
    } catch (_) {}

    // 1. Listen reactively to the Firestore sos_alerts doc
    _attachDocListener(alertId);

    // 2. Schedule Stage 1 escalation (default 3 min)
    _stage1Timer = Timer(Duration(seconds: stage1Sec), () async {
      await _executeStage1(alertId);
    });

    // 3. Native exact-alarm backstop: Stage 1 still runs if the app is closed or killed
    final uid = Firebase.apps.isNotEmpty ? FirebaseAuth.instance.currentUser?.uid ?? '' : '';
    final now = DateTime.now();
    unawaited(SafetyDeadlineService.instance.arm(SafetyDeadline(
      id: sosStageDeadlineId(alertId, 1),
      kind: SafetyDeadlineKind.sosStage1,
      refId: alertId,
      uid: uid,
      fireAt: sosStageAt(startedAt: now, stageSeconds: stage1Sec),
      direct: true,
    )));
  }

  /// Native deadline for [stage] fired (the in-app timer did not run, e.g. the app was closed).
  /// Re-checks the alert first: nothing is sent once it is resolved or acknowledged.
  Future<String> runStageFromDeadline(String alertId, int stage) async {
    Map<String, dynamic>? data;
    try {
      final ref = FirebaseFirestore.instance.collection('sos_alerts').doc(alertId);
      DocumentSnapshot<Map<String, dynamic>> snap;
      try {
        snap = await ref.get(const GetOptions(source: Source.server)).timeout(const Duration(seconds: 8));
      } catch (_) {
        snap = await ref.get(const GetOptions(source: Source.cache));
      }
      data = snap.data();
    } catch (e) {
      debugPrint('[SosEscalation] Could not load alert $alertId for stage $stage: $e');
    }

    final acknowledged = (data?['acknowledgedBy'] as List<dynamic>?)?.isNotEmpty ?? false;
    if (data == null || data['status'] != 'active' || acknowledged || !await isEnabled()) {
      debugPrint('[SosEscalation] Stage $stage for $alertId not needed (resolved/acknowledged/disabled)');
      await SafetyDeadlineService.instance.clearSosStages(alertId);
      return 'skipped';
    }

    final previousAlertId = _activeAlertId;
    final previousName = _senderName;
    final previousMaps = _mapsUrl;
    _activeAlertId = alertId;
    _senderName = (data['senderName'] ?? data['sender_name'])?.toString() ?? previousName;
    final docMaps = data['google_maps_url']?.toString() ?? '';
    // An alert that still only has an old cached position says so, instead of passing it off
    // as the current location.
    _mapsUrl = docMaps.isEmpty
        ? previousMaps
        : data['locationStale'] == true
            ? '$docMaps (last seen, live GPS not available yet)'
            : docMaps;
    try {
      if (stage == 1) {
        await _executeStage1(alertId);
      }
    } finally {
      if (previousAlertId != alertId) {
        _activeAlertId = previousAlertId;
        _senderName = previousName;
        _mapsUrl = previousMaps;
      }
    }
    return 'escalated';
  }

  /// Listens to the alert document in Firestore.
  /// If any guardian acknowledges (`acknowledgedBy` not empty) or the alert resolves, stops immediately.
  void _attachDocListener(String alertId) {
    if (Firebase.apps.isEmpty) return;

    try {
      _alertSub = FirebaseFirestore.instance
          .collection('sos_alerts')
          .doc(alertId)
          .snapshots()
          .listen((snap) {
        if (!snap.exists) return;
        final data = snap.data();
        if (data == null) return;

        // Check if resolved
        if (data['status'] == 'resolved') {
          debugPrint('[SosEscalation] Alert $alertId was resolved. Stopping escalation.');
          stopEscalation();
          return;
        }

        // Check if acknowledged by any guardian
        final acknowledgedBy = data['acknowledgedBy'] as List<dynamic>?;
        if (acknowledgedBy != null && acknowledgedBy.isNotEmpty) {
          debugPrint('[SosEscalation] ✅ Guardian acknowledged alert ($acknowledgedBy). Escalation halted.');
          stopEscalation();
        }
      }, onError: (e) {
        debugPrint('[SosEscalation] Document listener warning: $e');
      });
    } catch (e) {
      debugPrint('[SosEscalation] Attach listener error: $e');
    }
  }

  /// Stage 1 Escalation: No response after 3 minutes
  Future<void> _executeStage1(String alertId) async {
    if (_activeAlertId != alertId) return;
    // Exactly one of the in-app timer and the native backstop runs this stage
    if (!await SafetyDeadlineService.instance.claim(sosStageDeadlineId(alertId, 1))) return;

    debugPrint('[SosEscalation] ⚠️ STAGE 1 ESCALATION: 3 minutes elapsed with no guardian response.');
    currentStageNotifier.value = EscalationStage.stage1BackupAlerted;

    // Contacts whose request is not accepted yet are never alerted.
    final contacts = ContactService.primaryFirst(
        ContactService.alertable(await ContactService.instance.getContacts()));
    final backupContacts = contacts.where((c) => c.isBackup).toList();
    final regularContacts = contacts.where((c) => !c.isBackup).toList();

    final name = _senderName ?? 'User';
    final locationUrl = _currentLocationText() ?? _mapsUrl ?? 'Location tracking active in app';
    // Settings > SMS alerts off: backups are still added to the in-app alert below.
    final bool smsEnabled = await SmsSettings.isEnabled();

    // 1. Alert Backup Contacts via SMS
    for (final backup in backupContacts.where((_) => smsEnabled)) {
      if (backup.hasPhone) {
        final formattedPhone = EmergencyService.instance.formatRecipientPhone(backup.phone);
        if (formattedPhone.isNotEmpty) {
          final msg =
              'EMERGENCY ESCALATION: $name triggered SOS. Emergency contacts have not responded after 3 minutes. You are alerted as backup. Location: $locationUrl';
          try {
            await _telephony.sendSms(to: formattedPhone, message: msg, isMultipart: false);
            await SmsBudgetStore.record(1);
            debugPrint('[SosEscalation] ✉️ Sent Stage 1 backup SMS to $formattedPhone');
          } catch (e) {
            debugPrint('[SosEscalation] Failed sending backup SMS to $formattedPhone: $e');
          }
        }
      }
    }

    // 2. Resend update SMS to regular contacts
    for (final reg in regularContacts.where((_) => smsEnabled)) {
      if (reg.hasPhone) {
        final formattedPhone = EmergencyService.instance.formatRecipientPhone(reg.phone);
        if (formattedPhone.isNotEmpty) {
          final updateMsg =
              'UPDATE: No one has responded to $name\'s emergency SOS yet. Current location: $locationUrl';
          try {
            await _telephony.sendSms(to: formattedPhone, message: updateMsg, isMultipart: false);
            await SmsBudgetStore.record(1);
          } catch (e) {
            debugPrint('[SosEscalation] Failed sending update SMS to $formattedPhone: $e');
          }
        }
      }
    }

    // 3. Update Firestore sos_alerts document with backup recipients and escalation log
    if (Firebase.apps.isNotEmpty) {
      try {
        // In-app alert only for backups who accepted the request
        final appBackups = backupContacts.where((c) => c.canReceiveAppAlerts);
        final backupUids = appBackups
            .map((c) => c.contactUid)
            .where((uid) => uid != null && uid.isNotEmpty && !uid.startsWith('offline_'))
            .cast<String>()
            .toList();
        final backupEmails = appBackups
            .map((c) => c.email.trim().toLowerCase())
            .where((e) => e.isNotEmpty)
            .toList();

        final updates = <String, dynamic>{
          'escalationLevel': 1,
          'lastUpdatedAt': FieldValue.serverTimestamp(),
          'escalationLog': FieldValue.arrayUnion([
            {
              'level': 1,
              'timestamp': Timestamp.now(),
              'reason': 'No guardian response within 3 minutes',
              'backupContactsAlertedCount': backupContacts.length,
            }
          ]),
        };

        if (backupUids.isNotEmpty) {
          updates['recipientUids'] = FieldValue.arrayUnion(backupUids);
        }
        if (backupEmails.isNotEmpty) {
          updates['recipientEmails'] = FieldValue.arrayUnion(backupEmails);
        }

        await FirebaseFirestore.instance
            .collection('sos_alerts')
            .doc(alertId)
            .update(updates);

        // Record Stage 1 timeline event
        await FirebaseFirestore.instance
            .collection('sos_alerts')
            .doc(alertId)
            .collection('events')
            .add({
          'type': 'escalation_stage_1',
          'title': 'Escalated to Stage 1 (Backup Contacts)',
          'description': '3 minutes elapsed without response. ${backupContacts.length} backup contact(s) alerted via SMS and added to cloud alert.',
          'timestamp': FieldValue.serverTimestamp(),
        }).timeout(const Duration(seconds: 2));
      } catch (e) {
        debugPrint('[SosEscalation] Error updating Firestore for Stage 1: $e');
      }
    }

    // 4. Log activity
    ActivityService.instance.logActivity(
      ActivityItem(
        id: DateTime.now().millisecondsSinceEpoch.toString(),
        type: ActivityType.sos,
        title: 'SOS Escalated (Stage 1)',
        subtitle: 'No guardian response in 3 min. Notified backup contacts.',
        timestamp: DateTime.now(),
      ),
    );
  }

  /// The newest GPS position taken during this SOS (the follow-up fix or live tracking), as a
  /// map link, marked with its age once it is older than a live fix. Null when there is none.
  String? _currentLocationText() {
    final emergency = EmergencyService.instance;
    Position? newest;
    for (final p in [
      emergency.latestFreshFix.value,
      LiveTrackingService.instance.isTracking
          ? LiveTrackingService.instance.currentPositionNotifier.value
          : null,
    ]) {
      if (p == null) continue;
      final current = newest;
      if (current == null || p.timestamp.isAfter(current.timestamp)) newest = p;
    }
    final p = newest;
    if (p == null) return null;
    final link = emergency.buildSmsMapsLink(p.latitude, p.longitude);
    final age = DateTime.now().difference(p.timestamp);
    return age < EmergencyService.freshFixMaxAge ? link : '$link (${emergency.formatAgo(age)})';
  }

  /// Cancels ongoing timers and listeners for escalation
  void stopEscalation() {
    final alertId = _activeAlertId;
    if (alertId != null) unawaited(SafetyDeadlineService.instance.clearSosStages(alertId));
    _stage1Timer?.cancel();
    _stage1Timer = null;
    _alertSub?.cancel();
    _alertSub = null;
    _activeAlertId = null;
    _senderName = null;
    _mapsUrl = null;
    currentStageNotifier.value = EscalationStage.resolved;
  }
}
