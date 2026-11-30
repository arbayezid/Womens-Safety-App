import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart' show Position;
import 'package:smart_safety/models/location_fix.dart';

void main() {
  final now = DateTime(2026, 11, 30, 22, 42);

  LocationFix fix({
    double lat = 23.8,
    double lng = 90.4,
    required double accuracy,
    Duration age = Duration.zero,
    double? speedMps,
    double? bearing,
  }) =>
      LocationFix(
        latitude: lat,
        longitude: lng,
        accuracy: accuracy,
        timestamp: now.subtract(age),
        speedMps: speedMps,
        bearing: bearing,
      );

  group('selectBestFix', () {
    test('moving: a coarse fix from 3 s ago beats an accurate one from 5 min ago', () {
      const kmh60 = 60 / 3.6;
      final old = fix(accuracy: 40, age: const Duration(minutes: 5), speedMps: kmh60);
      final recent = fix(accuracy: 150, age: const Duration(seconds: 3), speedMps: kmh60);
      expect(selectBestFix([old, recent], now), same(recent));
      expect(selectBestFix([recent, old], now), same(recent));
    });

    test('stationary: the more accurate fix wins, even when older', () {
      final old = fix(accuracy: 8, age: const Duration(seconds: 90), speedMps: 0);
      final recent = fix(accuracy: 60, age: const Duration(seconds: 2), speedMps: 0);
      expect(selectBestFix([old, recent], now), same(old));
    });

    test('a missing or negative speed counts as 0', () {
      final missing = fix(accuracy: 20, age: const Duration(seconds: 60));
      final negative = fix(accuracy: 25, age: const Duration(seconds: 60), speedMps: -1);
      expect(missing.effectiveErrorAt(now), 20);
      expect(negative.effectiveErrorAt(now), 25);
      expect(selectBestFix([negative, missing], now), same(missing));
    });

    test('empty buffer gives null', () {
      expect(selectBestFix([], now), isNull);
    });

    test('at equal error the newer fix wins', () {
      final old = fix(accuracy: 20, age: const Duration(seconds: 60));
      final recent = fix(accuracy: 20, age: const Duration(seconds: 5));
      expect(selectBestFix([recent, old], now), same(recent));
      expect(selectBestFix([old, recent], now), same(recent));
    });

    test('a fix taken at a standstill loses once a newer fix is clearly somewhere else', () {
      // At the traffic light 90 s ago; now about 1.1 km further north.
      final light = fix(accuracy: 10, age: const Duration(seconds: 90), speedMps: 0);
      final later = fix(lat: 23.81, accuracy: 60, age: const Duration(seconds: 4), speedMps: 0);
      expect(selectBestFix([light, later], now), same(later));
    });

    test('a fix without a known accuracy never beats one that has it', () {
      final unknown = fix(accuracy: 0);
      final known = fix(accuracy: 200);
      expect(selectBestFix([unknown, known], now), same(known));
    });
  });

  group('LocationFixBuffer', () {
    test('keeps only the last two minutes', () {
      final buffer = LocationFixBuffer();
      buffer.add(fix(accuracy: 5, age: const Duration(minutes: 5)), now);
      buffer.add(fix(accuracy: 50, age: const Duration(seconds: 10)), now);
      expect(buffer.recent(now).map((f) => f.accuracy), [50]);
      expect(buffer.recent(now.add(const Duration(minutes: 3))), isEmpty);
    });

    test('keeps at most 20 fixes, the newest ones', () {
      final buffer = LocationFixBuffer();
      for (var i = 30; i >= 1; i--) {
        buffer.add(fix(accuracy: i.toDouble(), age: Duration(seconds: i)), now);
      }
      final kept = buffer.recent(now);
      expect(kept, hasLength(20));
      expect(kept.first.accuracy, 20);
      expect(kept.last.accuracy, 1);
    });

    test('ignores an exact duplicate', () {
      final buffer = LocationFixBuffer();
      buffer.add(fix(accuracy: 5), now);
      buffer.add(fix(accuracy: 5), now);
      expect(buffer.recent(now), hasLength(1));
    });
  });

  group('LocationFix', () {
    Position position({double speed = 0, double heading = 0, double headingAccuracy = 0}) => Position(
          latitude: 1,
          longitude: 2,
          accuracy: 7,
          timestamp: now,
          altitude: 0,
          altitudeAccuracy: 0,
          heading: heading,
          headingAccuracy: headingAccuracy,
          speed: speed,
          speedAccuracy: 0,
        );

    test('a heading the phone did not report is not "north"', () {
      expect(LocationFix.fromPosition(position(speed: 10)).bearing, isNull);
      expect(LocationFix.fromPosition(position(speed: 10, headingAccuracy: 4)).bearing, 0);
      expect(LocationFix.fromPosition(position(speed: 10, heading: 90)).bearing, 90);
    });

    test('survives storage, and corrupt values are rejected', () {
      final original = fix(accuracy: 9, speedMps: 4, bearing: 180);
      final restored = LocationFix.tryParse(original.toMap())!;
      expect(restored.toMap(), original.toMap());
      expect(LocationFix.tryParse(null), isNull);
      expect(LocationFix.tryParse('x'), isNull);
      expect(LocationFix.tryParse({'lat': 'x', 'lng': 1, 'acc': 1, 'at': 1}), isNull);
    });
  });
}
