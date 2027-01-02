import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator_platform_interface/geolocator_platform_interface.dart';
import 'package:hive/hive.dart';
import 'package:road_guard_mobile/core/localization/app_localizations.dart';
import 'package:road_guard_mobile/features/detection/domain/models/road_hazard.dart';
import 'package:road_guard_mobile/features/history/data/repositories/hazard_repository.dart';
import 'package:road_guard_mobile/features/history/presentation/pages/hazard_log_screen.dart';

// Original ten-field adapter, for synthetic backwards/forwards readback only.
class _LegacyRoadHazardAdapter extends TypeAdapter<RoadHazard> {
  @override
  final int typeId = 0;

  @override
  RoadHazard read(BinaryReader reader) {
    final numOfFields = reader.readByte();
    final fields = <int, dynamic>{
      for (int i = 0; i < numOfFields; i++) reader.readByte(): reader.read(),
    };
    return RoadHazard(
      id: fields[0] as String,
      defectClass: fields[1] as String,
      classId: fields[2] as int,
      confidence: fields[3] as double,
      latitude: fields[4] as double,
      longitude: fields[5] as double,
      speedKmh: fields[6] as double,
      timestamp: DateTime.fromMillisecondsSinceEpoch(fields[7] as int),
      address: fields[8] as String,
      snapshotPath: fields[9] as String?,
    );
  }

  @override
  void write(BinaryWriter writer, RoadHazard obj) {
    writer
      ..writeByte(10)
      ..writeByte(0)
      ..write(obj.id)
      ..writeByte(1)
      ..write(obj.defectClass)
      ..writeByte(2)
      ..write(obj.classId)
      ..writeByte(3)
      ..write(obj.confidence)
      ..writeByte(4)
      ..write(obj.latitude)
      ..writeByte(5)
      ..write(obj.longitude)
      ..writeByte(6)
      ..write(obj.speedKmh)
      ..writeByte(7)
      ..write(obj.timestamp.millisecondsSinceEpoch)
      ..writeByte(8)
      ..write(obj.address)
      ..writeByte(9)
      ..write(obj.snapshotPath);
  }

  @override
  int get hashCode => typeId.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _LegacyRoadHazardAdapter &&
          runtimeType == other.runtimeType &&
          typeId == other.typeId;
}


class _MalformedFixReader extends Fake implements BinaryReader {
  final _keys = [11, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10].iterator;
  final _values = <Object?>[
    'fixture', 'Pothole', 3, 0.9, 1.0, 2.0, 20.0, 0, 'fixture', null, 'true',
  ].iterator;

  @override
  int readByte() {
    expect(_keys.moveNext(), isTrue);
    return _keys.current;
  }

  @override
  dynamic read([int? typeId]) {
    expect(_values.moveNext(), isTrue);
    return _values.current;
  }
}

class _DistanceSpy extends GeolocatorPlatform {
  double distance = 15.0;
  final calls = <List<double>>[];

  @override
  double distanceBetween(
      double startLatitude, double startLongitude,
      double endLatitude, double endLongitude) {
    calls.add([startLatitude, startLongitude, endLatitude, endLongitude]);
    return distance;
  }
}

final _time = DateTime(2026, 1, 2, 12);

RoadHazard _hazard(String id, double lat, double lng, bool? fix,
    {double speed = 20.0, int seconds = 0, int classId = 3,
    String address = 'Fixture address'}) {
  return RoadHazard(
    id: id,
    defectClass: classId == 3 ? 'Pothole' : 'Crack',
    classId: classId,
    confidence: 0.9,
    latitude: lat,
    longitude: lng,
    speedKmh: speed,
    timestamp: _time.add(Duration(seconds: seconds)),
    address: address,
    gpsFixRecorded: fix,
  );
}

void _expectUnlocated(RoadHazard hazard) {
  expect(hazard.hasKnownLocation, isFalse);
  final json = jsonDecode(jsonEncode(hazard.toGeoJsonFeature()))
      as Map<String, dynamic>;
  expect(json['geometry'], isNull);
  expect(json['properties']['id'], hazard.id);
  expect(json['properties']['class'], hazard.defectClass);
  expect(json['properties']['address'], '');
  final fields = hazard.toCsvRow().split(',');
  expect(fields, hasLength(9));
  expect(fields[4], '');
  expect(fields[5], '');
  expect(fields[8], '""');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('location validity preserves explicit origin and valid zero axes', () {
    for (final hazard in [
      _hazard('equator', 0, 45, true),
      _hazard('meridian', 14, 0, true),
      _hazard('origin', 0, 0, true),
      _hazard('boundaries', -90, 180, true),
      _hazard('legacy-equator', 0, 45, null),
      _hazard('legacy-meridian', 14, 0, null),
      _hazard('legacy-ordinary', 14, 44, null),
    ]) {
      expect(hazard.hasKnownLocation, isTrue);
      expect(hazard.toGeoJsonFeature()['geometry'], {
        'type': 'Point',
        'coordinates': [hazard.longitude, hazard.latitude],
      });
      expect(hazard.toCsvRow().split(',')[4], hazard.latitude.toString());
      expect(hazard.toCsvRow().split(',')[5], hazard.longitude.toString());
      expect(hazard.toCsvRow().split(',')[8], '"Fixture address"');
    }
  });

  test('unavailable and invalid coordinates never fabricate a GIS point', () {
    for (final hazard in [
      _hazard('empty', 0, 0, false),
      _hazard('stale', 14, 44, false),
      _hazard('legacy-ambiguous', 0, 0, null),
      _hazard('nan', double.nan, 0, true),
      _hazard('infinite', 0, double.infinity, null),
      _hazard('lat-outside', 91, 45, true),
      _hazard('lng-outside', 14, -181, null),
    ]) {
      _expectUnlocated(hazard);
      expect(hazard.address, 'Fixture address');
    }
    expect(RoadHazard.csvHeader(),
        'id,defect_class,class_id,confidence,latitude,longitude,speed_kmh,timestamp,address');
    expect(_hazard('same', 0, 0, true),
        isNot(_hazard('same', 0, 0, false)));
  });

  test('malformed present Hive fix bit is rejected, not inferred', () {
    expect(() => RoadHazardAdapter().read(_MalformedFixReader()),
        throwsA(isA<TypeError>()));
  });

  test('actual Hive old rows and new fix bits reopen without a reset', () async {
    final dir = await Directory.systemTemp.createTemp('velo-location-hive-');
    final legacyOrigin = _hazard('legacy-origin', 0, 0, null);
    final legacyValid = RoadHazard(
      id: 'legacy-valid',
      defectClass: 'Pothole',
      classId: 3,
      confidence: 0.9,
      latitude: 0,
      longitude: 45,
      speedKmh: 20,
      timestamp: _time,
      address: 'Fixture address',
      snapshotPath: 'synthetic-evidence.jpg',
    );
    final origin = _hazard('new-origin', 0, 0, true, seconds: 1);
    final stale = _hazard('new-stale', 14, 44, false, seconds: 2);
    try {
      Hive.init(dir.path);
      Hive.registerAdapter(_LegacyRoadHazardAdapter(), override: true);
      var box = await Hive.openBox<RoadHazard>(HazardRepository.boxName);
      await box.put(legacyOrigin.id, legacyOrigin);
      await box.put(legacyValid.id, legacyValid);
      await box.close();

      Hive.registerAdapter(RoadHazardAdapter(), override: true);
      box = await Hive.openBox<RoadHazard>(HazardRepository.boxName);
      final oldOrigin = box.get(legacyOrigin.id)!;
      final oldValid = box.get(legacyValid.id)!;
      expect(oldOrigin, legacyOrigin);
      expect(oldValid, legacyValid);
      expect(oldOrigin.gpsFixRecorded, isNull);
      expect(oldOrigin.hasKnownLocation, isFalse);
      expect(oldValid.hasKnownLocation, isTrue);
      expect(oldValid.snapshotPath, 'synthetic-evidence.jpg');
      await box.put(origin.id, origin);
      await box.put(stale.id, stale);
      await box.close();

      // Older count-driven adapter can still read original fields; it has
      // no fix provenance and must not be used to rewrite current records.
      Hive.registerAdapter(_LegacyRoadHazardAdapter(), override: true);
      box = await Hive.openBox<RoadHazard>(HazardRepository.boxName);
      expect(box.get(origin.id)!.latitude, origin.latitude);
      expect(box.get(stale.id)!.longitude, stale.longitude);
      expect(box.get(origin.id)!.gpsFixRecorded, isNull);
      await box.close();

      Hive.registerAdapter(RoadHazardAdapter(), override: true);
      final repository = HazardRepository();
      await repository.initialize();
      expect(repository.getAllHazards().length, 4);
      final reopened = Hive.box<RoadHazard>(HazardRepository.boxName);
      expect(reopened.get(origin.id), origin);
      expect(reopened.get(stale.id), stale);
      expect(reopened.get(legacyOrigin.id), legacyOrigin);
      expect(reopened.get(legacyValid.id), legacyValid);

      final geo = jsonDecode(repository.exportToGeoJson()) as Map<String, dynamic>;
      expect(geo['type'], 'FeatureCollection');
      final features = geo['features'] as List<dynamic>;
      expect(features, hasLength(4));
      expect(features[0]['properties']['id'], stale.id);
      expect(features[0]['geometry'], isNull);
      expect(features[1]['properties']['id'], origin.id);
      expect(features[1]['geometry']['coordinates'], [0.0, 0.0]);
      final byId = {for (final f in features) f['properties']['id']: f};
      expect(byId[legacyOrigin.id]['geometry'], isNull);
      expect(byId[legacyValid.id]['geometry']['coordinates'], [45.0, 0.0]);
      final csv = const LineSplitter().convert(repository.exportToCsv());
      expect(csv.first, RoadHazard.csvHeader());
      expect(csv, hasLength(5));
      expect(csv[1].split(',').sublist(4, 6), ['', '']);
      expect(csv[2].split(',').sublist(4, 6), ['0.0', '0.0']);
      expect(csv.skip(1).map((row) => row.split(',').first).toSet(),
          {origin.id, stale.id, legacyOrigin.id, legacyValid.id});
    } finally {
      await Hive.close();
      await dir.delete(recursive: true);
    }
  });

  test('movement and dedup use fix availability, not zero-axis sentinel', () async {
    final dir = await Directory.systemTemp.createTemp('velo-location-dedup-');
    final original = GeolocatorPlatform.instance;
    final spy = _DistanceSpy();
    try {
      GeolocatorPlatform.instance = spy;
      Hive.init(dir.path);
      Hive.registerAdapter(RoadHazardAdapter(), override: true);
      final repository = HazardRepository();
      await repository.initialize();
      expect(await repository.logHazard(
          _hazard('stationary-equator', 0, 45, true, speed: 4)), isFalse);
      expect(await repository.logHazard(
          _hazard('moving-equator', 0, 45, true, speed: 5)), isTrue);
      expect(await repository.logHazard(
          _hazard('near', 0, 45.001, true, seconds: 7)), isFalse);
      expect(spy.calls, [[0.0, 45.0, 0.0, 45.001]]);
      spy.distance = 15.1;
      expect(await repository.logHazard(
          _hazard('far', 0, 45.002, true, seconds: 7)), isTrue);
      final beforeBoundary = spy.calls.length;
      expect(await repository.logHazard(
          _hazard('eight-second-boundary', 0, 40, true, seconds: 15)), isTrue);
      expect(spy.calls.length, beforeBoundary);
      await repository.clearAll();
      spy.calls.clear();
      expect(await repository.logHazard(
          _hazard('unknown', 14, 44, false, speed: 0)), isTrue);
      expect(await repository.logHazard(
          _hazard('unknown-near-time', 15, 45, false, seconds: 7)), isFalse);
      expect(await repository.logHazard(
          _hazard('unknown-boundary', 15, 45, false, seconds: 8)), isTrue);
      expect(await repository.logHazard(
          _hazard('different-class', 0, 0, true, classId: 2, seconds: 8)), isTrue);
      expect(spy.calls, isEmpty);
    } finally {
      GeolocatorPlatform.instance = original;
      await Hive.close();
      await dir.delete(recursive: true);
    }
  });

  testWidgets('history and detail show bilingual unavailable location',
      (tester) async {
    final initialLanguage = AppStrings.currentLanguage;
    Directory? owned;
    await tester.binding.setSurfaceSize(const Size(400, 800));
    try {
      await tester.runAsync(() async {
        owned = await Directory.systemTemp.createTemp('velo-location-ui-');
        Hive.init(owned!.path);
        Hive.registerAdapter(RoadHazardAdapter(), override: true);
        final box = await Hive.openBox<RoadHazard>(HazardRepository.boxName);
        await box.put('unknown', _hazard('unknown', 14, 44, false,
            seconds: 1, address: 'Stale location'));
        await box.put('known', _hazard('known', 0, 0, true,
            address: 'Verified fixture origin'));
      });
      for (final language in AppLanguage.values) {
        AppStrings.currentLanguage = language;
        await tester.pumpWidget(MaterialApp(
          theme: language == AppLanguage.arabic ? ThemeData.dark() : ThemeData.light(),
          home: const HazardLogScreen(),
        ));
        await tester.pumpAndSettle();
        final unavailable = AppStrings.locationUnavailable;
        expect(find.text(unavailable), findsOneWidget);
        expect(find.text('Stale location'), findsNothing);
        expect(find.text('14.0000, 44.0000'), findsNothing);
        expect(find.text('0.0000, 0.0000'), findsOneWidget);
        await tester.tap(find.text(unavailable));
        await tester.pumpAndSettle();
        expect(find.text(unavailable), findsWidgets);
        expect(find.textContaining('14.00000, 44.00000'), findsNothing);
        expect(find.text('Stale location'), findsNothing);
        Navigator.of(tester.element(find.byType(HazardLogScreen))).pop();
        await tester.pumpAndSettle();
      }
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      AppStrings.currentLanguage = initialLanguage;
      await tester.binding.setSurfaceSize(null);
      await tester.runAsync(() async {
        await Hive.close();
        if (owned != null) await owned!.delete(recursive: true);
      });
    }
  });
}
