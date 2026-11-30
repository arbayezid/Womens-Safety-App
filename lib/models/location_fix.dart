import 'dart:math' as math;

import 'package:geolocator/geolocator.dart' show Geolocator, Position;

/// One location reading with its real time, used to choose what an SOS SMS carries.
class LocationFix {
  final double latitude;
  final double longitude;

  /// Radius in metres; 0 or less means unknown.
  final double accuracy;

  /// When the fix was taken (never the time it was sent).
  final DateTime timestamp;

  /// Metres per second, or null when the phone did not report it.
  final double? speedMps;

  /// Degrees clockwise from north, or null when the phone did not report it.
  final double? bearing;

  const LocationFix({
    required this.latitude,
    required this.longitude,
    required this.accuracy,
    required this.timestamp,
    this.speedMps,
    this.bearing,
  });

  /// The geolocator plugin reports a missing speed or heading as 0, so a heading of exactly 0
  /// without a heading accuracy counts as "not available" rather than "north".
  factory LocationFix.fromPosition(Position p) => LocationFix(
        latitude: p.latitude,
        longitude: p.longitude,
        accuracy: p.accuracy,
        timestamp: p.timestamp,
        speedMps: p.speed > 0 ? p.speed : null,
        bearing: p.heading < 0 || (p.heading == 0 && p.headingAccuracy == 0) ? null : p.heading,
      );

  Position toPosition() => Position(
        latitude: latitude,
        longitude: longitude,
        accuracy: accuracy,
        timestamp: timestamp,
        altitude: 0,
        altitudeAccuracy: 0,
        heading: bearing ?? 0,
        headingAccuracy: 0,
        speed: speedMps ?? 0,
        speedAccuracy: 0,
      );

  Map<String, dynamic> toMap() => {
        'lat': latitude,
        'lng': longitude,
        'acc': accuracy,
        'at': timestamp.millisecondsSinceEpoch,
        if (speedMps != null) 'speed': speedMps,
        if (bearing != null) 'bearing': bearing,
      };

  /// Null when [raw] is not a readable fix.
  static LocationFix? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final lat = raw['lat'], lng = raw['lng'], acc = raw['acc'], at = raw['at'];
    if (lat is! num || lng is! num || acc is! num || at is! num) return null;
    final speed = raw['speed'], bearing = raw['bearing'];
    return LocationFix(
      latitude: lat.toDouble(),
      longitude: lng.toDouble(),
      accuracy: acc.toDouble(),
      timestamp: DateTime.fromMillisecondsSinceEpoch(at.toInt()),
      speedMps: speed is num ? speed.toDouble() : null,
      bearing: bearing is num ? bearing.toDouble() : null,
    );
  }

  /// Never negative: a fix stamped slightly in the future counts as just taken.
  Duration ageAt(DateTime now) {
    final age = now.difference(timestamp);
    return age.isNegative ? Duration.zero : age;
  }

  /// Estimated error now: the fix's own accuracy plus how far the user may have travelled since.
  double effectiveErrorAt(DateTime now) =>
      (accuracy > 0 ? accuracy : _unknownAccuracyMeters) +
      math.max(0.0, speedMps ?? 0) * ageAt(now).inMilliseconds / 1000;

  double distanceTo(LocationFix other) =>
      Geolocator.distanceBetween(latitude, longitude, other.latitude, other.longitude);

  static const double _unknownAccuracyMeters = 5000;

  @override
  String toString() => 'LocationFix($latitude, $longitude, ${accuracy.round()} m, '
      '${timestamp.toIso8601String()}, speed: $speedMps, bearing: $bearing)';
}

/// The candidate closest to where the user is at [now]: the lowest
/// `accuracy + speed * age` (not the best raw accuracy). Null when [candidates] is empty.
///
/// A candidate that a newer one contradicts is ignored: a fix taken while standing at a traffic
/// light has speed 0, so it would keep winning although a later fix is clearly somewhere else.
LocationFix? selectBestFix(List<LocationFix> candidates, DateTime now) {
  bool contradicted(LocationFix a) => candidates.any((b) =>
      b.timestamp.isAfter(a.timestamp) &&
      b.accuracy > 0 &&
      a.distanceTo(b) > 2 * (a.effectiveErrorAt(b.timestamp) + b.accuracy));

  LocationFix? best;
  for (final c in candidates) {
    if (contradicted(c)) continue;
    final current = best;
    if (current == null) {
      best = c;
      continue;
    }
    final difference = c.effectiveErrorAt(now) - current.effectiveErrorAt(now);
    if (difference < 0 || (difference == 0 && c.timestamp.isAfter(current.timestamp))) best = c;
  }
  return best;
}

/// Rolling buffer of the fixes of the last [maxAge], at most [maxCount].
class LocationFixBuffer {
  LocationFixBuffer({this.maxCount = 20, this.maxAge = const Duration(minutes: 2)});

  final int maxCount;
  final Duration maxAge;
  final List<LocationFix> _fixes = [];

  void add(LocationFix fix, DateTime now) {
    final duplicate = _fixes.any((f) =>
        f.timestamp == fix.timestamp && f.latitude == fix.latitude && f.longitude == fix.longitude);
    if (!duplicate) _fixes.add(fix);
    _prune(now);
  }

  List<LocationFix> recent(DateTime now) {
    _prune(now);
    return List.unmodifiable(_fixes);
  }

  void clear() => _fixes.clear();

  void _prune(DateTime now) {
    _fixes.removeWhere((f) => f.ageAt(now) > maxAge);
    _fixes.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    if (_fixes.length > maxCount) _fixes.removeRange(0, _fixes.length - maxCount);
  }
}
