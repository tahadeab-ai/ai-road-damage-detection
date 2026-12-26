import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:geocoding/geocoding.dart';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:geolocator_apple/geolocator_apple.dart';

class GpsData {
  final double latitude;
  final double longitude;
  final double speedKmh;
  final String address;
  final bool isGpsLocked;

  const GpsData({
    required this.latitude,
    required this.longitude,
    required this.speedKmh,
    required this.address,
    required this.isGpsLocked,
  });

  static const empty = GpsData(
    latitude: 0.0,
    longitude: 0.0,
    speedKmh: 0.0,
    address: 'Acquiring GPS Signal...',
    isGpsLocked: false,
  );
}

/// Service managing device GNSS/GPS positioning and street reverse geocoding.
class GpsService {
  StreamSubscription<Position?>? _positionSubscription;
  final _gpsDataController = StreamController<GpsData>.broadcast();

  Stream<GpsData> get gpsStream => _gpsDataController.stream;
  GpsData _currentGpsData = GpsData.empty;
  GpsData get currentGpsData => _currentGpsData;

  DateTime _lastGeocodingTime = DateTime.fromMillisecondsSinceEpoch(0);
  String _cachedAddress = 'Locating Roadway...';

  Stream<Position?> _positions() {
    if (Platform.isIOS || Platform.isMacOS) {
      return GeolocatorApple().getPositionStream(
          locationSettings: const LocationSettings(distanceFilter: 5));
    }
    return const EventChannel('velopath/location')
        .receiveBroadcastStream()
        .map((event) {
      if (event == null) return null;
      final values = (event as List).cast<double>();
      return Position(
          latitude: values[0],
          longitude: values[1],
          speed: values[2],
          timestamp: DateTime.now(),
          accuracy: 0,
          altitude: 0,
          altitudeAccuracy: 0,
          heading: 0,
          headingAccuracy: 0,
          speedAccuracy: 0);
    });
  }

  Future<void> initialize() async {
    try {
      _positionSubscription ??= _positions().listen(
        (position) async {
          if (position == null) {
            _updateGpsData(GpsData.empty);
            return;
          }
          final speedKmh = position.speed > 0 ? (position.speed * 3.6) : 0.0;
          final address =
              await _reverseGeocode(position.latitude, position.longitude);

          final data = GpsData(
            latitude: position.latitude,
            longitude: position.longitude,
            speedKmh: speedKmh,
            address: address,
            isGpsLocked: true,
          );
          _updateGpsData(data);
        },
        onError: (e) {
          debugPrint('[GpsService] Position error: $e');
        },
      );
    } catch (e) {
      debugPrint('[GpsService] Initialization error: $e');
    }
  }

  void _updateGpsData(GpsData data) {
    _currentGpsData = data;
    if (!_gpsDataController.isClosed) {
      _gpsDataController.add(data);
    }
  }

  /// Throttled reverse geocoding to prevent rate limiting geocoding services.
  Future<String> _reverseGeocode(double lat, double lng) async {
    final now = DateTime.now();
    if (now.difference(_lastGeocodingTime).inSeconds < 10) {
      return _cachedAddress;
    }

    try {
      final placemarks = await placemarkFromCoordinates(lat, lng);
      if (placemarks.isNotEmpty) {
        final p = placemarks.first;
        final street = p.street?.isNotEmpty == true ? p.street : p.name;
        final locality = p.locality ?? p.subAdministrativeArea ?? '';
        _cachedAddress = '$street, $locality'.trim();
        _lastGeocodingTime = now;
      }
    } catch (_) {
      // In case offline, retain coordinate summary
      _cachedAddress =
          '${lat.toStringAsFixed(4)}°N, ${lng.toStringAsFixed(4)}°E';
    }
    return _cachedAddress;
  }

  void dispose() {
    _positionSubscription?.cancel();
    _gpsDataController.close();
  }
}
