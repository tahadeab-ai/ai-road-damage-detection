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

/// Device location updates are authoritative. Address lookup is optional
/// enrichment and never delays or replaces a newer location or lost fix.
class GpsService {
  GpsService({
    Stream<Position?> Function()? positionStream,
    Future<String?> Function(double, double)? reverseGeocode,
    Duration Function()? elapsed,
  })  : _positionStream = positionStream,
        _geocode = reverseGeocode ?? _lookupAddress,
        _elapsed = elapsed {
    _clock.start();
  }

  final Stream<Position?> Function()? _positionStream;
  final Future<String?> Function(double, double) _geocode;
  final Duration Function()? _elapsed;
  final Stopwatch _clock = Stopwatch();
  final _gpsDataController = StreamController<GpsData>.broadcast();
  StreamSubscription<Position?>? _positionSubscription;
  bool _disposed = false;
  int _fixGeneration = 0;
  bool _geocodingInFlight = false;
  Duration? _lastGeocodeStart;

  Stream<GpsData> get gpsStream => _gpsDataController.stream;
  GpsData _currentGpsData = GpsData.empty;
  GpsData get currentGpsData => _currentGpsData;

  Stream<Position?> _positions() {
    final injected = _positionStream;
    if (injected != null) return injected();
    if (Platform.isIOS || Platform.isMacOS) {
      return GeolocatorApple().getPositionStream(
          locationSettings: const LocationSettings(distanceFilter: 5));
    }
    return const EventChannel('velopath/location')
        .receiveBroadcastStream()
        .map((event) {
      if (event == null) return null;
      if (event is! List ||
          event.length != 3 ||
          event.any((value) => value is! num)) {
        throw const FormatException('Invalid location event');
      }
      return Position(
          latitude: (event[0] as num).toDouble(),
          longitude: (event[1] as num).toDouble(),
          speed: (event[2] as num).toDouble(),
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
    if (_disposed || _positionSubscription != null) return;
    try {
      _positionSubscription = _positions().listen(
        _acceptPosition,
        onError: (Object error) {
          debugPrint('[GpsService] Position unavailable');
          _acceptPosition(null);
        },
        onDone: () {
          _positionSubscription = null;
          _acceptPosition(null);
        },
      );
    } catch (_) {
      debugPrint('[GpsService] Initialization unavailable');
      _acceptPosition(null);
    }
  }

  void _acceptPosition(Position? position) {
    if (_disposed) return;
    final generation = ++_fixGeneration;
    if (position == null ||
        !position.latitude.isFinite ||
        !position.longitude.isFinite ||
        position.latitude.abs() > 90 ||
        position.longitude.abs() > 180) {
      _updateGpsData(GpsData.empty);
      return;
    }

    final lat = position.latitude;
    final lng = position.longitude;
    final convertedSpeed = position.speed * 3.6;
    final speed = convertedSpeed.isFinite && convertedSpeed > 0
        ? convertedSpeed
        : 0.0;
    final fallback = '${lat.toStringAsFixed(4)}, ${lng.toStringAsFixed(4)}';
    _updateGpsData(GpsData(
      latitude: lat,
      longitude: lng,
      speedKmh: speed,
      address: fallback,
      isGpsLocked: true,
    ));

    // Limit attempts, not only successful lookups, and do not start another
    // request while a previous platform geocoder is unresolved.
    final elapsed = _elapsed?.call() ?? _clock.elapsed;
    final lastStart = _lastGeocodeStart;
    if (_geocodingInFlight ||
        (lastStart != null &&
            elapsed - lastStart < const Duration(seconds: 10))) {
      return;
    }
    _lastGeocodeStart = elapsed;
    _geocodingInFlight = true;
    unawaited(_enrichAddress(generation, lat, lng, speed));
  }

  Future<void> _enrichAddress(
      int generation, double lat, double lng, double speed) async {
    try {
      final address = (await _geocode(lat, lng))?.trim();
      if (_disposed ||
          generation != _fixGeneration ||
          address == null ||
          address.isEmpty) {
        return;
      }
      _updateGpsData(GpsData(
        latitude: lat,
        longitude: lng,
        speedKmh: speed,
        address: address,
        isGpsLocked: true,
      ));
    } catch (_) {
      // The already-published coordinates remain valid if geocoding fails.
    } finally {
      _geocodingInFlight = false;
    }
  }

  static Future<String?> _lookupAddress(double lat, double lng) async {
    final placemarks = await placemarkFromCoordinates(lat, lng);
    if (placemarks.isEmpty) return null;
    final p = placemarks.first;
    final street = p.street?.isNotEmpty == true ? p.street : p.name;
    final locality = p.locality ?? p.subAdministrativeArea;
    return [street, locality]
        .whereType<String>()
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .join(', ');
  }

  void _updateGpsData(GpsData data) {
    if (_disposed) return;
    _currentGpsData = data;
    if (!_gpsDataController.isClosed) {
      _gpsDataController.add(data);
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    ++_fixGeneration;
    _currentGpsData = GpsData.empty;
    _clock.stop();
    unawaited(_positionSubscription?.cancel());
    _positionSubscription = null;
    unawaited(_gpsDataController.close());
  }
}
