import 'follow_up_settings.dart';
import 'location_fix.dart';

/// State of the follow-up SMS of one SOS. Stored on the phone, so whichever engine runs the next
/// tick (the open app, or the background engine after it was closed) carries on from here.
class FollowUpSession {
  FollowUpSession({
    required this.alertId,
    required this.uid,
    required this.startedAt,
    required this.silent,
    required this.userName,
    required this.customMessage,
    required this.settings,
    required this.allRecipients,
    required this.recipients,
    required this.lastRoundAt,
  });

  /// The `sos_alerts` document, or `local_...` when none could be created.
  final String alertId;

  /// Account the SOS belongs to (empty when not signed in).
  final String uid;
  final DateTime startedAt;

  /// Silent Panic: contacts must not call.
  final bool silent;
  final String userName;

  /// Custom first sentence of the SOS SMS (shake, journey, Silent Panic...).
  final String? customMessage;

  /// Snapshot taken when the SOS started.
  final FollowUpSettings settings;

  /// Everyone the first SOS SMS goes to.
  final List<String> allRecipients;

  /// Those of them who get follow-ups.
  final List<String> recipients;

  /// Last first-SMS round (the SOS itself, or a re-send).
  DateTime lastRoundAt;

  LocationFix? lastSentFix;

  /// Null until any SMS reached somebody.
  DateTime? lastSentAt;
  int followUpsSent = 0;

  /// Who still has not got the first SOS SMS.
  List<String> pendingFirst = [];

  /// Who still has not got the last follow-up.
  List<String> pendingFollowUp = [];

  /// The last follow-up reached some recipients, so it already counts.
  bool pendingFollowUpPartial = false;

  int retryAttempts = 0;
  DateTime? nextRetryAt;

  /// The first SMS went out without a live location and promised one.
  bool locationOwed = false;

  /// The first SMS carried only a coarse location; a precise one is sent without waiting.
  LocationFix? coarseFix;

  /// Why the session ended; null while it runs.
  String? finished;

  bool get isFinished => finished != null;
  bool get hasPending => pendingFirst.isNotEmpty || pendingFollowUp.isNotEmpty;

  /// The SOS itself could not be registered, so only its first SMS is completed or retried.
  bool get isLocalOnly => isLocalAlertId(alertId);

  static bool isLocalAlertId(String alertId) => alertId.startsWith('local_');

  static String newLocalAlertId() => 'local_${DateTime.now().millisecondsSinceEpoch}';

  Map<String, dynamic> toMap() => {
        'alertId': alertId,
        'uid': uid,
        'startedAt': startedAt.millisecondsSinceEpoch,
        'silent': silent,
        'userName': userName,
        'customMessage': customMessage,
        'settings': settings.toMap(),
        'allRecipients': allRecipients,
        'recipients': recipients,
        'lastRoundAt': lastRoundAt.millisecondsSinceEpoch,
        'lastSentFix': lastSentFix?.toMap(),
        'lastSentAt': lastSentAt?.millisecondsSinceEpoch,
        'followUpsSent': followUpsSent,
        'pendingFirst': pendingFirst,
        'pendingFollowUp': pendingFollowUp,
        'pendingFollowUpPartial': pendingFollowUpPartial,
        'retryAttempts': retryAttempts,
        'nextRetryAt': nextRetryAt?.millisecondsSinceEpoch,
        'locationOwed': locationOwed,
        'coarseFix': coarseFix?.toMap(),
        'finished': finished,
      };

  /// Null when [raw] is not a readable session.
  static FollowUpSession? tryParse(Object? raw) {
    if (raw is! Map) return null;
    DateTime? time(String key) {
      final v = raw[key];
      return v is int ? DateTime.fromMillisecondsSinceEpoch(v) : null;
    }

    List<String> phones(String key) {
      final v = raw[key];
      return v is List ? v.whereType<String>().toList() : [];
    }

    final alertId = raw['alertId'];
    final startedAt = time('startedAt');
    if (alertId is! String || alertId.isEmpty || startedAt == null) return null;
    final attempts = raw['retryAttempts'], sent = raw['followUpsSent'];
    return FollowUpSession(
      alertId: alertId,
      uid: raw['uid']?.toString() ?? '',
      startedAt: startedAt,
      silent: raw['silent'] == true,
      userName: raw['userName']?.toString() ?? '',
      customMessage: raw['customMessage']?.toString(),
      settings: FollowUpSettings.fromMap(raw['settings']),
      allRecipients: phones('allRecipients'),
      recipients: phones('recipients'),
      lastRoundAt: time('lastRoundAt') ?? startedAt,
    )
      ..lastSentFix = LocationFix.tryParse(raw['lastSentFix'])
      ..lastSentAt = time('lastSentAt')
      ..followUpsSent = sent is int ? sent : 0
      ..pendingFirst = phones('pendingFirst')
      ..pendingFollowUp = phones('pendingFollowUp')
      ..pendingFollowUpPartial = raw['pendingFollowUpPartial'] == true
      ..retryAttempts = attempts is int ? attempts : 0
      ..nextRetryAt = time('nextRetryAt')
      ..locationOwed = raw['locationOwed'] == true
      ..coarseFix = LocationFix.tryParse(raw['coarseFix'])
      ..finished = raw['finished']?.toString();
  }
}
