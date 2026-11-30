import 'dart:async';
import 'package:battery_plus/battery_plus.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:geocoding/geocoding.dart';
import 'package:geolocator/geolocator.dart';
import 'safety_report_service.dart';
import 'sos_cloud_dispatcher.dart';
import 'sos_fix_source.dart';

/// Reusable singleton service managing live GPS location tracking and throttled
/// Firestore synchronization for active SOS emergencies and Safe Journeys.
///
/// **Throttling Policy:**
/// - Writes to Firestore ONLY when:
///   1. Elapsed time >= 30 seconds AND distance moved >= 25 meters, OR
///   2. Elapsed time >= 120 seconds (2-minute heartbeat regardless of movement).
/// - Writes are NEVER executed faster than every 30 seconds to conserve battery
///   and remain comfortably within free Firebase Spark plan write quotas.
class LiveTrackingService {
  LiveTrackingService._internal();

  /// Central singleton instance
  static final LiveTrackingService instance = LiveTrackingService._internal();

  final Battery _battery = Battery();
  FirebaseFirestore get _firestore => FirebaseFirestore.instance;

  /// Current session type ('sos' or 'journey')
  String? _sessionType;

  /// Firestore document ID for the active session (alertId or journeyId)
  String? _documentId;

  /// Journey to keep moving while an SOS session tracks instead (an SOS sent during
  /// Followed Mode or a Safe Journey): its guardians keep seeing a live location.
  /// Set and cleared by JourneyService; survives the SOS session restarting.
  String? mirrorJourneyId;

  /// Stream subscription for live device GPS positions
  StreamSubscription<Position>? _positionSubscription;

  /// Heartbeat timer ensuring writes at least once every 2 minutes
  Timer? _heartbeatTimer;

  /// Timestamp of the last successful Firestore write
  DateTime? _lastWriteTime;

  /// Coordinates recorded at the time of the last Firestore write
  double? _lastWriteLat;
  double? _lastWriteLng;

  /// True once this SOS session has marked the alert's location as live (`locationStale: false`).
  bool _locationMarkedLive = false;

  /// When this session last reached Firestore (the server confirmed the write), or null.
  DateTime? get lastSuccessfulWriteAt => _lastWriteTime;

  /// Current reactive location notifier for UI and background monitors
  final ValueNotifier<Position?> currentPositionNotifier = ValueNotifier<Position?>(null);

  /// Current tracking active status notifier
  final ValueNotifier<bool> isTrackingNotifier = ValueNotifier<bool>(false);

  /// Current battery level notifier
  final ValueNotifier<int> batteryLevelNotifier = ValueNotifier<int>(100);

  /// Getter for current tracking active state
  bool get isTracking => isTrackingNotifier.value;

  /// Getter for current session document ID
  String? get activeDocumentId => _documentId;

  /// Getter for current session type
  String? get activeSessionType => _sessionType;

  /// Pure, testable helper evaluating whether a Firestore write should occur based on
  /// elapsed time, distance moved, and heartbeat intervals.
  static bool shouldWriteUpdate({
    required DateTime? lastWriteTime,
    required double? lastLat,
    required double? lastLng,
    required DateTime now,
    required double currentLat,
    required double currentLng,
  }) {
    if (lastWriteTime == null) return true;

    final elapsedSeconds = now.difference(lastWriteTime).inSeconds;
    // Enforce strict 30-second minimum interval
    if (elapsedSeconds < 30) return false;

    // Heartbeat: write regardless of distance if 2 minutes (120s) have passed
    if (elapsedSeconds >= 120) return true;

    if (lastLat == null || lastLng == null) return true;

    final distanceMeters = Geolocator.distanceBetween(lastLat, lastLng, currentLat, currentLng);
    // Write if moved at least 25 meters
    return distanceMeters >= 25.0;
  }

  /// Starts a live tracking session for an active SOS emergency or Safe Journey.
  Future<bool> startTrackingSession({
    required String sessionType, // 'sos' | 'journey'
    required String documentId,
    Position? initialPosition,
  }) async {
    if (isTracking && _documentId == documentId) {
      debugPrint('[LiveTracking] Tracking session already active for $documentId');
      return true;
    }

    // Stop any existing session before starting a new one
    await stopTrackingSession();

    _sessionType = sessionType;
    _documentId = documentId;
    _lastWriteTime = null;
    _lastWriteLat = null;
    _lastWriteLng = null;
    _locationMarkedLive = false;

    if (initialPosition != null) {
      currentPositionNotifier.value = initialPosition;
    }

    isTrackingNotifier.value = true;
    debugPrint('[LiveTracking] 🚀 Started $sessionType live tracking for doc: $documentId');

    // 1. Initial immediate write if an initial position is provided
    if (initialPosition != null) {
      await _syncLocationToCloud(initialPosition, force: true);
    }

    // 2. Start high-accuracy location stream with a 5m distance filter
    try {
      _positionSubscription = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 5,
        ),
      ).listen(
        (position) {
          SosFixSource.instance.addPosition(position);
          currentPositionNotifier.value = position;
          _checkAndSyncPosition(position);
        },
        onError: (err) {
          debugPrint('[LiveTracking] Position stream error: $err');
        },
      );
    } catch (e) {
      debugPrint('[LiveTracking] Error initializing position stream: $e');
    }

    // 3. Heartbeat timer checking every 30 seconds whether a write is needed
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 30), (_) async {
      final currentPos = currentPositionNotifier.value;
      if (currentPos != null && isTracking) {
        _checkAndSyncPosition(currentPos);
      }
    });

    return true;
  }

  /// Writes [position] (a fresh GPS fix found outside this service, e.g. by the SOS follow-up)
  /// right away, skipping the write throttle. Does nothing when no session is running.
  Future<void> pushFix(Position position) async {
    if (!isTracking) return;
    currentPositionNotifier.value = position;
    await _syncLocationToCloud(position, force: true);
  }

  /// Evaluates throttling conditions and triggers cloud sync if met.
  void _checkAndSyncPosition(Position position) {
    // Proximity Risk Check for community hazards
    SafetyReportService.instance.evaluateAndNotifyProximityRisk(position.latitude, position.longitude);

    final now = DateTime.now();
    final shouldWrite = shouldWriteUpdate(
      lastWriteTime: _lastWriteTime,
      lastLat: _lastWriteLat,
      lastLng: _lastWriteLng,
      now: now,
      currentLat: position.latitude,
      currentLng: position.longitude,
    );

    if (shouldWrite) {
      _syncLocationToCloud(position);
    }
  }

  /// Writes updated location and battery metadata to Firestore.
  Future<void> _syncLocationToCloud(Position position, {bool force = false}) async {
    final docId = _documentId;
    final type = _sessionType;
    if (docId == null || type == null || (!isTracking && !force)) return;

    final lat = position.latitude;
    final lng = position.longitude;
    final acc = position.accuracy;
    final mapsUrl = 'https://www.google.com/maps/search/?api=1&query=$lat,$lng';

    int batteryLevel = 100;
    try {
      batteryLevel = await _battery.batteryLevel;
      batteryLevelNotifier.value = batteryLevel;
    } catch (_) {}

    String address = 'Live Coordinates';
    try {
      final placemarks = await placemarkFromCoordinates(lat, lng)
          .timeout(const Duration(seconds: 2), onTimeout: () => []);
      if (placemarks.isNotEmpty) {
        final p = placemarks.first;
        final parts = [p.name, p.subLocality, p.locality]
            .where((s) => s != null && s.trim().isNotEmpty)
            .toList();
        if (parts.isNotEmpty) address = parts.join(', ');
      }
    } catch (_) {}

    final locationMap = {
      'latitude': lat,
      'longitude': lng,
      'accuracy': acc,
      'address': address,
      'googleMapsUrl': mapsUrl,
    };

    try {
      if (type == 'sos') {
        await _firestore.collection('sos_alerts').doc(docId).update({
          'liveLocation': locationMap,
          'location': locationMap,
          'latitude': lat,
          'longitude': lng,
          'lat': lat,
          'lng': lng,
          'address': address,
          'google_maps_url': mapsUrl,
          'liveUpdatedAt': FieldValue.serverTimestamp(),
          'lastUpdatedAt': FieldValue.serverTimestamp(),
          'batteryLevel': batteryLevel,
          'isTrackingActive': true,
          'recentTrail': FieldValue.arrayUnion([
            {
              'latitude': lat,
              'longitude': lng,
              'timestamp': DateTime.now().millisecondsSinceEpoch,
            }
          ]),
        }).timeout(const Duration(seconds: 4));
        // While the sender's phone keeps reporting, the alert stays live; if it dies, the alert
        // expires [sosAlertLifetime] after the last update. Written separately so a rejection
        // (e.g. before the new security rules are deployed) never blocks the location update.
        unawaited(_firestore.collection('sos_alerts').doc(docId).update({
          'expiresAt': Timestamp.fromDate(DateTime.now().add(sosAlertLifetime)),
        }).timeout(const Duration(seconds: 4)).catchError((Object e) {
          debugPrint('[LiveTracking] Notice extending SOS expiry: $e');
        }));
        // A live fix now replaces any old "last seen" position the alert started with (once per
        // session). Separate for the same reason as the expiry above.
        if (!_locationMarkedLive) {
          _locationMarkedLive = true;
          unawaited(_firestore.collection('sos_alerts').doc(docId).update({
            'locationStale': false,
            'locationFixedAt': Timestamp.fromDate(position.timestamp),
          }).timeout(const Duration(seconds: 4)).catchError((Object e) {
            debugPrint('[LiveTracking] Notice marking SOS location live: $e');
          }));
        }
        final journeyId = mirrorJourneyId;
        if (journeyId != null) {
          unawaited(_firestore.collection('journeys').doc(journeyId).update({
            'currentLocation': locationMap,
            'lastUpdatedAt': FieldValue.serverTimestamp(),
            'batteryLevel': batteryLevel,
          }).timeout(const Duration(seconds: 4)).catchError((Object e) {
            debugPrint('[LiveTracking] Notice mirroring SOS location to journey: $e');
          }));
        }
      } else if (type == 'journey') {
        await _firestore.collection('journeys').doc(docId).update({
          'currentLocation': locationMap,
          'lastUpdatedAt': FieldValue.serverTimestamp(),
          'batteryLevel': batteryLevel,
        }).timeout(const Duration(seconds: 4));
      } else if (type == 'ride') {
        await _firestore.collection('ride_checkins').doc(docId).update({
          'currentLocation': locationMap,
          'lastUpdatedAt': FieldValue.serverTimestamp(),
          'batteryLevel': batteryLevel,
          'recentTrail': FieldValue.arrayUnion([
            {
              'latitude': lat,
              'longitude': lng,
              'timestamp': DateTime.now().millisecondsSinceEpoch,
            }
          ]),
        }).timeout(const Duration(seconds: 4));
      }

      _lastWriteTime = DateTime.now();
      _lastWriteLat = lat;
      _lastWriteLng = lng;
      debugPrint('[LiveTracking] 📍 Synced location to $type/$docId (battery: $batteryLevel%)');
    } catch (e) {
      debugPrint('[LiveTracking] Notice syncing to Firestore: $e');
    }
  }

  /// Stops tracking cleanly, cancels subscriptions, and marks session as inactive.
  Future<void> stopTrackingSession({bool markCloudInactive = true}) async {
    final docId = _documentId;
    final type = _sessionType;

    _positionSubscription?.cancel();
    _positionSubscription = null;

    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;

    isTrackingNotifier.value = false;
    _documentId = null;
    _sessionType = null;
    _lastWriteTime = null;
    _lastWriteLat = null;
    _lastWriteLng = null;

    if (markCloudInactive && docId != null && type == 'sos') {
      try {
        await _firestore.collection('sos_alerts').doc(docId).update({
          'isTrackingActive': false,
          'lastUpdatedAt': FieldValue.serverTimestamp(),
        }).timeout(const Duration(seconds: 3));
        debugPrint('[LiveTracking] Marked isTrackingActive: false for $docId');
      } catch (_) {}
    }

    debugPrint('[LiveTracking] 🛑 Live tracking stopped.');
  }

  /// Android's cached position, only if it is under 2 minutes old: an older one may be from
  /// somewhere else entirely (e.g. data was off while travelling) and must not be written as
  /// the live location. The position stream supplies a real fix shortly after.
  Future<Position?> _freshLastKnownPosition() async {
    try {
      final p = await Geolocator.getLastKnownPosition();
      if (p == null) return null;
      final age = DateTime.now().difference(p.timestamp).abs();
      return age < const Duration(minutes: 2) ? p : null;
    } catch (_) {
      return null;
    }
  }

  /// Checks Firestore on app launch: if the current user has an active SOS alert or journey,
  /// automatically resumes tracking.
  Future<void> autoResumeActiveSessions() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    try {
      // 1. Check for active SOS alert where current user is sender
      final activeSosSnap = await _firestore
          .collection('sos_alerts')
          .where('senderId', isEqualTo: user.uid)
          .where('status', isEqualTo: 'active')
          .limit(1)
          .get()
          .timeout(const Duration(seconds: 3));

      // An expired alert is over: resuming it would push its expiry forward again.
      final expiresAt = activeSosSnap.docs.isEmpty
          ? null
          : (activeSosSnap.docs.first.data()['expiresAt'] as Timestamp?)?.toDate();
      final sosExpired = expiresAt != null && expiresAt.isBefore(DateTime.now());
      if (sosExpired) {
        debugPrint('[LiveTracking] Active SOS ${activeSosSnap.docs.first.id} has expired; not resuming tracking');
      }

      if (activeSosSnap.docs.isNotEmpty && !sosExpired) {
        final alertDoc = activeSosSnap.docs.first;
        final alertId = alertDoc.id;
        debugPrint('[LiveTracking] 🔄 Auto-resuming active SOS tracking for $alertId');
        final currentPos = await _freshLastKnownPosition();
        await startTrackingSession(
          sessionType: 'sos',
          documentId: alertId,
          initialPosition: currentPos,
        );
        return;
      }

      // 2. Check for active Safe Journey where current user is owner
      final activeJourneySnap = await _firestore
          .collection('journeys')
          .where('ownerId', isEqualTo: user.uid)
          .where('status', isEqualTo: 'active')
          .limit(1)
          .get()
          .timeout(const Duration(seconds: 3));

      if (activeJourneySnap.docs.isNotEmpty) {
        final journeyDoc = activeJourneySnap.docs.first;
        final journeyId = journeyDoc.id;
        debugPrint('[LiveTracking] 🔄 Auto-resuming active Journey tracking for $journeyId');
        final currentPos = await _freshLastKnownPosition();
        await startTrackingSession(
          sessionType: 'journey',
          documentId: journeyId,
          initialPosition: currentPos,
        );
        return;
      }

      // 3. Check for active Ride Check-in where current user is userId
      final activeRideSnap = await _firestore
          .collection('ride_checkins')
          .where('userId', isEqualTo: user.uid)
          .where('status', isEqualTo: 'active')
          .limit(1)
          .get()
          .timeout(const Duration(seconds: 3));

      if (activeRideSnap.docs.isNotEmpty) {
        final rideDoc = activeRideSnap.docs.first;
        final rideId = rideDoc.id;
        debugPrint('[LiveTracking] 🔄 Auto-resuming active Ride tracking for $rideId');
        final currentPos = await _freshLastKnownPosition();
        await startTrackingSession(
          sessionType: 'ride',
          documentId: rideId,
          initialPosition: currentPos,
        );
      }
    } catch (e) {
      debugPrint('[LiveTracking] Notice checking active sessions: $e');
    }
  }
}
