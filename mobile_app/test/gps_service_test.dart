import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator_apple/geolocator_apple.dart';
import 'package:road_guard_mobile/features/telemetry/services/gps_service.dart';

Position position(double lat, double lng, {double speed = 5}) => Position(
      latitude: lat,
      longitude: lng,
      speed: speed,
      timestamp: DateTime.utc(2026, 12, 31),
      accuracy: 1,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speedAccuracy: 0,
    );

Future<void> drain() => Future<void>.delayed(Duration.zero);

void main() {
  test('new fixes publish immediately and stale address cannot overwrite them',
      () async {
    final locations = StreamController<Position?>(sync: true);
    final oldAddress = Completer<String?>();
    var requests = 0;
    final service = GpsService(
      positionStream: () => locations.stream,
      reverseGeocode: (_, __) {
        requests++;
        return oldAddress.future;
      },
      elapsed: () => Duration.zero,
    );
    addTearDown(() async {
      service.dispose();
      await locations.close();
    });
    final published = <GpsData>[];
    final sub = service.gpsStream.listen(published.add);
    addTearDown(sub.cancel);
    await service.initialize();

    locations.add(position(14, 44));
    expect(service.currentGpsData.latitude, 14);
    expect(service.currentGpsData.speedKmh, 18);
    expect(service.currentGpsData.isGpsLocked, isTrue);
    expect(requests, 1);

    locations.add(position(-15, -45, speed: 10));
    expect(service.currentGpsData.latitude, -15);
    expect(service.currentGpsData.longitude, -45);
    expect(service.currentGpsData.address, '-15.0000, -45.0000');
    expect(service.currentGpsData.speedKmh, 36);
    expect(requests, 1);

    oldAddress.complete('OLD ADDRESS');
    await drain();
    expect(service.currentGpsData.latitude, -15);
    expect(service.currentGpsData.address, '-15.0000, -45.0000');
    expect(published.map((fix) => fix.latitude), [14, -15]);
  });

  test('null provider revokes lock and late geocode cannot restore it', () async {
    final locations = StreamController<Position?>(sync: true);
    final address = Completer<String?>();
    final service = GpsService(
      positionStream: () => locations.stream,
      reverseGeocode: (_, __) => address.future,
    );
    addTearDown(() async {
      service.dispose();
      await locations.close();
    });
    await service.initialize();
    locations.add(position(14, 44));
    expect(service.currentGpsData.isGpsLocked, isTrue);
    locations.add(null);
    expect(service.currentGpsData, same(GpsData.empty));
    address.complete('STALE');
    await drain();
    expect(service.currentGpsData, same(GpsData.empty));
  });

  test('provider error and stream completion revoke the previous fix', () async {
    final locations = StreamController<Position?>(sync: true);
    final service = GpsService(
      positionStream: () => locations.stream,
      reverseGeocode: (_, __) async => null,
    );
    addTearDown(service.dispose);
    await service.initialize();
    locations.add(position(14, 44));
    locations.addError(const FormatException('synthetic error'));
    expect(service.currentGpsData, same(GpsData.empty));
    locations.add(position(15, 45));
    expect(service.currentGpsData.isGpsLocked, isTrue);
    await locations.close();
    expect(service.currentGpsData, same(GpsData.empty));
  });

  test('only one lookup in flight and failed attempts stay throttled', () async {
    final locations = StreamController<Position?>(sync: true);
    final first = Completer<String?>();
    final second = Completer<String?>();
    var elapsed = Duration.zero;
    var requests = 0;
    final service = GpsService(
      positionStream: () => locations.stream,
      reverseGeocode: (_, __) => ++requests == 1 ? first.future : second.future,
      elapsed: () => elapsed,
    );
    addTearDown(() async {
      service.dispose();
      await locations.close();
    });
    await service.initialize();
    locations.add(position(14, 44));
    elapsed = const Duration(seconds: 20);
    locations.add(position(15, 45));
    expect(requests, 1);
    first.completeError(StateError('synthetic geocoder failure'));
    await drain();

    // The next eligible position can enrich only its own fix.
    locations.add(position(16, 46));
    expect(requests, 2);
    second.complete('CURRENT ADDRESS');
    await drain();
    expect(service.currentGpsData.latitude, 16);
    expect(service.currentGpsData.address, 'CURRENT ADDRESS');
    elapsed = const Duration(seconds: 29);
    locations.add(position(17, 47));
    expect(requests, 2);
    expect(service.currentGpsData.address, '17.0000, 47.0000');
  });

  test('a failed lookup still consumes its ten-second attempt interval',
      () async {
    final locations = StreamController<Position?>(sync: true);
    var elapsed = Duration.zero;
    var requests = 0;
    final service = GpsService(
      positionStream: () => locations.stream,
      reverseGeocode: (_, __) async {
        requests++;
        throw StateError('synthetic offline');
      },
      elapsed: () => elapsed,
    );
    addTearDown(() async {
      service.dispose();
      await locations.close();
    });
    await service.initialize();
    locations.add(position(14, 44));
    await drain();
    elapsed = const Duration(seconds: 9);
    locations.add(position(15, 45));
    expect(requests, 1);
    elapsed = const Duration(seconds: 10);
    locations.add(position(16, 46));
    expect(requests, 2);
    await drain();
    expect(service.currentGpsData.address, '16.0000, 46.0000');
  });

  test('invalid location clears lock and invalid speed becomes zero', () async {
    final locations = StreamController<Position?>(sync: true);
    final service = GpsService(
      positionStream: () => locations.stream,
      reverseGeocode: (_, __) async => null,
    );
    addTearDown(() async {
      service.dispose();
      await locations.close();
    });
    await service.initialize();
    locations.add(position(0, 45, speed: double.nan));
    expect(service.currentGpsData.isGpsLocked, isTrue);
    expect(service.currentGpsData.speedKmh, 0);
    locations.add(position(91, 45));
    expect(service.currentGpsData, same(GpsData.empty));
    locations.add(position(14, double.infinity));
    expect(service.currentGpsData, same(GpsData.empty));
  });

  test('dispose rejects pending lookup and does not resubscribe', () async {
    final locations = StreamController<Position?>(sync: true);
    final address = Completer<String?>();
    var subscriptions = 0;
    final service = GpsService(
      positionStream: () {
        subscriptions++;
        return locations.stream;
      },
      reverseGeocode: (_, __) => address.future,
    );
    await service.initialize();
    await service.initialize();
    expect(subscriptions, 1);
    locations.add(position(14, 44));
    service.dispose();
    service.dispose();
    expect(service.currentGpsData, same(GpsData.empty));
    address.complete('STALE');
    await drain();
    await service.initialize();
    expect(subscriptions, 1);
    expect(service.currentGpsData, same(GpsData.empty));
    await locations.close();
  });
}
