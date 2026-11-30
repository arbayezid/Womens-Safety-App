import '../models/location_fix.dart';

/// Pure text helpers for SOS SMS: map link, time, motion, and length limits.

/// GSM 03.38 basic characters, which cost one character each.
const String _gsm7Basic = '@£\$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !"#¤%&\'()*+,-./0123456789:;<=>?'
    '¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà';

/// GSM 03.38 extension characters, which cost two.
const String _gsm7Extension = '^{}\\[~]|€\f';

final Set<int> _gsm7BasicSet = _gsm7Basic.runes.toSet();
final Set<int> _gsm7ExtensionSet = _gsm7Extension.runes.toSet();

/// Longest SMS that still goes out as one GSM-7 segment.
const int smsSingleSegmentLimit = 160;

/// A fix older than this is never described as current in an SMS.
const Duration smsFreshFixMaxAge = Duration(minutes: 2);

/// Below this speed the user counts as standing still.
const double stationaryBelowKmh = 3;

/// True when every character is in the GSM-7 basic set (one character each).
bool isGsm7Basic(String text) => text.runes.every(_gsm7BasicSet.contains);

/// [text] without anything that would switch the SMS to the 70-character UCS-2 encoding.
String toGsm7Basic(String text) => String.fromCharCodes(text.runes.where(_gsm7BasicSet.contains))
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// Number of SMS segments [text] is charged as.
int smsSegments(String text) {
  if (text.isEmpty) return 1;
  var length = 0;
  for (final r in text.runes) {
    if (_gsm7BasicSet.contains(r)) {
      length++;
    } else if (_gsm7ExtensionSet.contains(r)) {
      length += 2;
    } else {
      // A single other character makes the whole message UCS-2.
      return text.length <= 70 ? 1 : (text.length / 67).ceil();
    }
  }
  return length <= smsSingleSegmentLimit ? 1 : (length / 153).ceil();
}

/// `23.76140,90.44534`
String smsCoordinates(double latitude, double longitude) =>
    '${latitude.toStringAsFixed(5)},${longitude.toStringAsFixed(5)}';

/// `22:42` (local time).
String smsHourMinute(DateTime time) {
  final t = time.toLocal();
  return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
}

/// Nearest of the 8 compass points for [bearing] in degrees clockwise from north.
String compassPoint(double bearing) {
  const points = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'];
  final normalized = (bearing % 360 + 360) % 360;
  return points[((normalized + 22.5) ~/ 45) % 8];
}

/// `45km/h NE`, or `stationary` below [stationaryBelowKmh] or without a bearing. A fix that is
/// no longer fresh at [now] says `last seen`: nobody can tell whether the user has moved since.
String smsMotion(LocationFix fix, DateTime now) {
  if (fix.ageAt(now) > smsFreshFixMaxAge) return 'last seen';
  final kmh = (fix.speedMps ?? 0) * 3.6;
  final bearing = fix.bearing;
  if (kmh < stationaryBelowKmh || bearing == null) return 'stationary';
  return '${kmh.round().clamp(0, 999)}km/h ${compassPoint(bearing)}';
}

/// `+/-12m` (the single plus-minus sign is not a GSM-7 character).
String smsAccuracy(LocationFix fix) => '+/-${fix.accuracy.round().clamp(0, 9999)}m';

/// `maps.google.com/?q=LAT,LNG +/-12m at 22:42 45km/h NE`
String smsLocationDetails(LocationFix fix, DateTime now) =>
    'maps.google.com/?q=${smsCoordinates(fix.latitude, fix.longitude)} '
    '${smsAccuracy(fix)} at ${smsHourMinute(fix.timestamp)} ${smsMotion(fix, now)}';

const int _maxNameLength = 30;

/// Numbered follow-up, e.g.
/// `SOS UPDATE 3/10 Nusrat: maps.google.com/?q=23.76140,90.44534 +/-12m at 22:42 45km/h NE`.
/// Always one GSM-7 segment.
String formatFollowUpSms({
  required int number,
  required int max,
  required String userName,
  required LocationFix fix,
  required DateTime now,
  bool silent = false,
}) =>
    _singleSegment('SOS UPDATE $number/$max', userName, fix, now, silent);

/// Completes a first SOS SMS that went out without a live location. Always one GSM-7 segment.
String formatLocationUpdateSms({
  required String userName,
  required LocationFix fix,
  required DateTime now,
  bool silent = false,
}) =>
    _singleSegment('EMERGENCY UPDATE', userName, fix, now, silent);

/// [silent] (Silent Panic) repeats the first message's warning: a call could expose the user.
String _singleSegment(String prefix, String userName, LocationFix fix, DateTime now, bool silent) {
  final details = '${smsLocationDetails(fix, now)}${silent ? ' DO NOT CALL' : ''}';
  final room = smsSingleSegmentLimit - prefix.length - details.length - 3; // ' ' + ': '
  final limit = room < _maxNameLength ? room : _maxNameLength;
  var name = toGsm7Basic(userName);
  if (name.length > limit) name = limit <= 0 ? '' : name.substring(0, limit).trimRight();
  return name.isEmpty ? '$prefix: $details' : '$prefix $name: $details';
}
