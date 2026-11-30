import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

import '../models/location_fix.dart';

/// Recent location fixes from every source (GPS warm-up, live tracking, the follow-up service),
/// and the choice of the one an SOS SMS carries.
class SosFixSource {
  SosFixSource._internal();
  static final SosFixSource instance = SosFixSource._internal();

  /// A fix this recent and this good needs no waiting for a better one.
  static const Duration _currentMaxAge = Duration(seconds: 10);
  static const Duration _justTakenMaxAge = Duration(seconds: 5);
  static const double _currentMaxError = 30;

  final LocationFixBuffer _buffer = LocationFixBuffer();
  LocationFix? _newest;

  /// The newest fix seen, however old. Only for "last seen" wording, never as the live location.
  LocationFix? get newest => _newest;

  void addPosition(Position p) => add(LocationFix.fromPosition(p));

  void add(LocationFix fix) {
    if (fix.accuracy <= 0) return;
    final newest = _newest;
    if (newest == null || fix.timestamp.isAfter(newest.timestamp)) _newest = fix;
    _buffer.add(fix, DateTime.now());
  }

  /// Best fix of the last two minutes, or null.
  LocationFix? best() {
    final now = DateTime.now();
    return selectBestFix(_buffer.recent(now), now);
  }

  @visibleForTesting
  void clear() {
    _buffer.clear();
    _newest = null;
  }

  bool _isCurrent(LocationFix? fix) {
    if (fix == null) return false;
    final now = DateTime.now();
    final age = fix.ageAt(now);
    // In a fast vehicle a fix a few seconds old is as good as it gets.
    return (age <= _justTakenMaxAge && fix.accuracy <= _currentMaxError) ||
        (age <= _currentMaxAge && fix.effectiveErrorAt(now) <= _currentMaxError);
  }

  /// Tries to get a fresh fix for at most [maxWait] (returns at once when one is already there),
  /// then picks the best recent one. Null when there is nothing from the last two minutes.
  Future<LocationFix?> acquire({required Duration maxWait}) async {
    final ready = best();
    if (_isCurrent(ready)) return ready;

    final done = Completer<void>();
    void finish() {
      if (!done.isCompleted) done.complete();
    }

    var failures = 0;
    void onFailure(Object e) {
      debugPrint('[SosFixSource] Location notice: $e');
      if (++failures >= 2) finish();
    }

    void onPosition(Position p) {
      addPosition(p);
      if (_isCurrent(LocationFix.fromPosition(p))) finish();
    }

    StreamSubscription<Position>? sub;
    try {
      sub = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.best),
      ).listen(onPosition, onError: onFailure);
    } catch (e) {
      onFailure(e);
    }
    // The plugin shares one position stream, so the stream above may be another listener's, with
    // a distance filter that stays quiet while the user stands still. This request does not.
    unawaited(Geolocator.getCurrentPosition(
      locationSettings: LocationSettings(accuracy: LocationAccuracy.best, timeLimit: maxWait),
    ).then(onPosition, onError: onFailure));

    await done.future.timeout(maxWait, onTimeout: () {});
    try {
      await sub?.cancel();
    } catch (_) {}
    return best();
  }
}
