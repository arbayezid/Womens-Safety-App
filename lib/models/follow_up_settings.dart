import 'contact_model.dart';

enum FollowUpIntervalMode { auto, fixed }

enum FollowUpSendCondition { offlineOnly, always }

enum FollowUpRecipients { allContacts, selectedContacts }

/// The user's choices for the location SMS that follow the first SOS SMS. They never affect the
/// first SOS SMS itself, which always goes to every contact with a phone number.
class FollowUpSettings {
  static const List<int> intervalOptions = [2, 3, 5, 10];
  static const List<int> maxFollowUpsOptions = [5, 10, 15, 20];
  static const List<int> minDistanceOptions = [100, 300, 500];

  /// How many contacts get follow-ups until the user picks their own.
  static const int defaultContactCount = 2;

  static const Duration stationaryCheckInInterval = Duration(minutes: 15);

  final bool enabled;
  final FollowUpIntervalMode intervalMode;
  final int fixedIntervalMinutes;
  final int maxFollowUps;
  final FollowUpSendCondition sendCondition;
  final int minDistanceMeters;

  /// One SMS every 15 minutes while the user is not moving.
  final bool stationaryCheckIn;
  final FollowUpRecipients recipients;

  /// Empty until the user picks contacts: then the first [defaultContactCount] with a phone count.
  final List<String> selectedContactIds;

  const FollowUpSettings({
    this.enabled = true,
    this.intervalMode = FollowUpIntervalMode.auto,
    this.fixedIntervalMinutes = 3,
    this.maxFollowUps = 10,
    this.sendCondition = FollowUpSendCondition.offlineOnly,
    this.minDistanceMeters = 300,
    this.stationaryCheckIn = true,
    this.recipients = FollowUpRecipients.selectedContacts,
    this.selectedContactIds = const [],
  });

  FollowUpSettings copyWith({
    bool? enabled,
    FollowUpIntervalMode? intervalMode,
    int? fixedIntervalMinutes,
    int? maxFollowUps,
    FollowUpSendCondition? sendCondition,
    int? minDistanceMeters,
    bool? stationaryCheckIn,
    FollowUpRecipients? recipients,
    List<String>? selectedContactIds,
  }) =>
      FollowUpSettings(
        enabled: enabled ?? this.enabled,
        intervalMode: intervalMode ?? this.intervalMode,
        fixedIntervalMinutes: fixedIntervalMinutes ?? this.fixedIntervalMinutes,
        maxFollowUps: maxFollowUps ?? this.maxFollowUps,
        sendCondition: sendCondition ?? this.sendCondition,
        minDistanceMeters: minDistanceMeters ?? this.minDistanceMeters,
        stationaryCheckIn: stationaryCheckIn ?? this.stationaryCheckIn,
        recipients: recipients ?? this.recipients,
        selectedContactIds: selectedContactIds ?? this.selectedContactIds,
      );

  /// Time between two follow-ups at [speedMps]. Auto: 2 min from 40 km/h, 3 min from 8 km/h,
  /// otherwise 5 min.
  Duration intervalFor(double? speedMps) {
    if (intervalMode == FollowUpIntervalMode.fixed) return Duration(minutes: fixedIntervalMinutes);
    final kmh = (speedMps ?? 0) * 3.6;
    if (kmh >= 40) return const Duration(minutes: 2);
    if (kmh >= 8) return const Duration(minutes: 3);
    return const Duration(minutes: 5);
  }

  /// The shortest interval these settings allow.
  Duration get shortestInterval => intervalMode == FollowUpIntervalMode.fixed
      ? Duration(minutes: fixedIntervalMinutes)
      : const Duration(minutes: 2);

  /// The contacts that get follow-ups, out of [candidates] (contacts that may be texted, in alert
  /// order). Selected contacts that no longer exist are skipped; if none is left, the defaults
  /// apply, so follow-ups never silently go to nobody.
  List<ContactModel> recipientsFrom(List<ContactModel> candidates) {
    if (recipients == FollowUpRecipients.allContacts) return candidates;
    final selected = candidates.where((c) => selectedContactIds.contains(c.id)).toList();
    return selected.isNotEmpty ? selected : candidates.take(defaultContactCount).toList();
  }

  Map<String, dynamic> toMap() => {
        'enabled': enabled,
        'intervalMode': intervalMode.name,
        'fixedIntervalMinutes': fixedIntervalMinutes,
        'maxFollowUps': maxFollowUps,
        'sendCondition': sendCondition.name,
        'minDistanceMeters': minDistanceMeters,
        'stationaryCheckIn': stationaryCheckIn,
        'recipients': recipients.name,
        'selectedContactIds': selectedContactIds,
      };

  /// Every missing or invalid value falls back to its own default.
  factory FollowUpSettings.fromMap(Object? raw) {
    const defaults = FollowUpSettings();
    if (raw is! Map) return defaults;

    bool flag(String key, bool fallback) => raw[key] is bool ? raw[key] as bool : fallback;
    int oneOf(String key, List<int> options, int fallback) =>
        options.contains(raw[key]) ? raw[key] as int : fallback;
    T named<T extends Enum>(String key, List<T> values, T fallback) =>
        values.firstWhere((v) => v.name == raw[key], orElse: () => fallback);

    final ids = raw['selectedContactIds'];
    return FollowUpSettings(
      enabled: flag('enabled', defaults.enabled),
      intervalMode: named('intervalMode', FollowUpIntervalMode.values, defaults.intervalMode),
      fixedIntervalMinutes:
          oneOf('fixedIntervalMinutes', intervalOptions, defaults.fixedIntervalMinutes),
      maxFollowUps: oneOf('maxFollowUps', maxFollowUpsOptions, defaults.maxFollowUps),
      sendCondition: named('sendCondition', FollowUpSendCondition.values, defaults.sendCondition),
      minDistanceMeters: oneOf('minDistanceMeters', minDistanceOptions, defaults.minDistanceMeters),
      stationaryCheckIn: flag('stationaryCheckIn', defaults.stationaryCheckIn),
      recipients: named('recipients', FollowUpRecipients.values, defaults.recipients),
      selectedContactIds: ids is List ? ids.whereType<String>().toList() : const [],
    );
  }
}
