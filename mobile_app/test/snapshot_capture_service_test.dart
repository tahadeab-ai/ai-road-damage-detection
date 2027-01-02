import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:road_guard_mobile/core/utils/snapshot_capture_service.dart';
import 'package:road_guard_mobile/features/detection/domain/models/detection_result.dart';

const _int8Length = 512 * 512 * 3;
const _floatLength = 640 * 640 * 3;

DetectionResult _detection(
        [Rect rect = const Rect.fromLTRB(0.3, 0.3, 0.7, 0.7)]) =>
    DetectionResult(
      classId: 0,
      className: 'D00',
      confidence: 0.9,
      normalizedRect: rect,
    );

Int8List _int8Pixels() {
  final data = Int8List(_int8Length);
  for (var i = 0; i < data.length; i += 3) {
    final x = (i ~/ 3) % 512;
    if (x < 256) {
      data[i] = 64 - 128;
      data[i + 1] = 128 - 128;
      data[i + 2] = 192 - 128;
    } else {
      data[i] = 210 - 128;
      data[i + 1] = 40 - 128;
      data[i + 2] = 80 - 128;
    }
  }
  return data;
}

Float32List _floatPixels() {
  final data = Float32List(_floatLength);
  for (var i = 0; i < data.length; i += 3) {
    final x = (i ~/ 3) % 640;
    if (x < 320) {
      data[i] = 0.2;
      data[i + 1] = 0.4;
      data[i + 2] = 0.8;
    } else {
      data[i] = 0.8;
      data[i + 1] = 0.2;
      data[i + 2] = 0.4;
    }
  }
  return data;
}

void _expectPixel(img.Image image, int x, int y, int r, int g, int b) {
  final pixel = image.getPixel(x, y);
  expect(pixel.r, closeTo(r, 15));
  expect(pixel.g, closeTo(g, 15));
  expect(pixel.b, closeTo(b, 15));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('snapshot_evidence_');
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  test('rejects incomplete and oversized tensors before directory or renderer',
      () async {
    final inputs = <TypedData>[
      Int8List(0),
      Int8List(_int8Length - 1),
      Int8List(_int8Length + 1),
      Float32List(0),
      Float32List(_floatLength - 1),
      Float32List(_floatLength + 1),
    ];
    for (final pixels in inputs) {
      var directoryCalls = 0;
      var renderCalls = 0;
      final result = await SnapshotCaptureService.captureForTesting(
        pixels: pixels,
        detection: _detection(),
        documentsDirectory: () async {
          directoryCalls++;
          return root;
        },
        render: (_) async {
          renderCalls++;
          return null;
        },
      );
      expect(result, isEmpty);
      expect(directoryCalls, 0);
      expect(renderCalls, 0);
    }
    expect(root.listSync(), isEmpty);
  });

  test('rejects nonfinite or out-of-range normalized float RGB before render',
      () async {
    for (final value in [double.nan, double.infinity, -0.1, 1.1]) {
      final pixels = Float32List(_floatLength)..[100] = value;
      var directoryCalls = 0;
      var renderCalls = 0;
      final result = await SnapshotCaptureService.captureForTesting(
        pixels: pixels,
        detection: _detection(),
        documentsDirectory: () async {
          directoryCalls++;
          return root;
        },
        render: (_) async {
          renderCalls++;
          return null;
        },
      );
      expect(result, isEmpty);
      expect(directoryCalls, 0);
      expect(renderCalls, 0);
    }
    expect(root.listSync(), isEmpty);
  });

  test('rejects nonfinite, degenerate and wholly invisible evidence geometry',
      () async {
    final pixels = Int8List(_int8Length);
    final invalid = [
      const Rect.fromLTRB(double.nan, 0.2, 0.6, 0.7),
      const Rect.fromLTRB(0.2, 0.2, double.infinity, 0.7),
      const Rect.fromLTRB(0.8, 0.2, 0.1, 0.7),
      const Rect.fromLTRB(0.2, 0.4, 0.8, 0.4),
      const Rect.fromLTRB(0.2, 1.01, 0.8, 1.12),
      const Rect.fromLTRB(0.5, 0.5, 0.50001, 0.50001),
    ];
    for (final rect in invalid) {
      var directoryCalls = 0;
      var renderCalls = 0;
      final path = await SnapshotCaptureService.captureForTesting(
        pixels: pixels,
        detection: _detection(rect),
        documentsDirectory: () async {
          directoryCalls++;
          return root;
        },
        render: (_) async {
          renderCalls++;
          return null;
        },
      );
      expect(path, isEmpty);
      expect(directoryCalls, 0);
      expect(renderCalls, 0);
    }
    expect(root.listSync(), isEmpty);
  });

  test('snapshot copies the complete frame before the directory await',
      () async {
    final pixels = _int8Pixels();
    final directory = Completer<Directory>();
    Int8List? observed;
    final capture = SnapshotCaptureService.captureForTesting(
      pixels: pixels,
      detection: _detection(),
      documentsDirectory: () => directory.future,
      render: (params) async {
        observed = params['buffer'] as Int8List;
        return null;
      },
    );
    pixels.fillRange(0, 3, -128);
    directory.complete(root);
    expect(await capture, isEmpty);
    expect(observed, isNotNull);
    expect(identical(observed, pixels), isFalse);
    expect(observed!.sublist(0, 3), [64 - 128, 128 - 128, 192 - 128]);
  });

  test('renderer null, exception or missing output never fabricates evidence',
      () async {
    final pixels = _int8Pixels();
    final callbacks = <Future<String?> Function(Map<String, dynamic>)>[
      (_) async => null,
      (_) async => throw StateError('synthetic renderer failure'),
      (params) async => params['outputPath'] as String,
    ];
    for (final render in callbacks) {
      final path = await SnapshotCaptureService.captureForTesting(
        pixels: pixels,
        detection: _detection(),
        documentsDirectory: () async => root,
        render: render,
      );
      expect(path, isEmpty);
      expect(Directory('${root.path}/hazards').listSync(), isEmpty);
    }
  });

  test(
      'renderer cannot report an unrelated path or an empty output as evidence',
      () async {
    final unrelated = File('${root.path}/unrelated.jpg');
    await unrelated.writeAsBytes([1, 2, 3]);
    final wrongPath = await SnapshotCaptureService.captureForTesting(
      pixels: _int8Pixels(),
      detection: _detection(),
      documentsDirectory: () async => root,
      render: (_) async => unrelated.path,
    );
    expect(wrongPath, isEmpty);
    expect(await unrelated.readAsBytes(), [1, 2, 3]);

    final emptyPath = await SnapshotCaptureService.captureForTesting(
      pixels: _int8Pixels(),
      detection: _detection(),
      documentsDirectory: () async => root,
      render: (params) async {
        final file = File(params['outputPath'] as String);
        await file.create();
        return file.path;
      },
    );
    expect(emptyPath, isEmpty);
  });

  test('float renderer failure does not generate fallback evidence', () async {
    final path = await SnapshotCaptureService.captureForTesting(
      pixels: _floatPixels(),
      detection: _detection(),
      documentsDirectory: () async => root,
      render: (_) async => throw StateError('synthetic renderer failure'),
    );
    expect(path, isEmpty);
    expect(Directory('${root.path}/hazards').listSync(), isEmpty);
  });

  test('directory failure returns absence without a synthetic file', () async {
    final path = await SnapshotCaptureService.captureForTesting(
      pixels: _int8Pixels(),
      detection: _detection(),
      documentsDirectory: () async =>
          throw StateError('synthetic directory failure'),
    );
    expect(path, isEmpty);
    expect(root.listSync(), isEmpty);
  });

  test('valid complete Int8 frame retains actual JPEG pixels and dimensions',
      () async {
    final path = await SnapshotCaptureService.captureForTesting(
      pixels: _int8Pixels(),
      detection: _detection(),
      documentsDirectory: () async => root,
    );
    expect(path, isNotEmpty);
    final file = File(path);
    expect(file.parent.path, '${root.path}/hazards');
    final decoded = img.decodeJpg(await file.readAsBytes());
    expect(decoded, isNotNull);
    final evidence = decoded!;
    expect(evidence.width, 512);
    expect(evidence.height, 512);
    _expectPixel(evidence, 20, 20, 64, 128, 192);
    _expectPixel(evidence, 490, 20, 210, 40, 80);
  });

  test('valid complete normalized Float32 frame retains actual JPEG pixels',
      () async {
    final path = await SnapshotCaptureService.captureForTesting(
      pixels: _floatPixels(),
      detection: _detection(),
      documentsDirectory: () async => root,
    );
    expect(path, isNotEmpty);
    final decoded = img.decodeJpg(await File(path).readAsBytes());
    expect(decoded, isNotNull);
    final evidence = decoded!;
    expect(evidence.width, 640);
    expect(evidence.height, 640);
    _expectPixel(evidence, 20, 20, 51, 102, 204);
    _expectPixel(evidence, 610, 20, 204, 51, 102);
  });

  test('visible partially clipped confirmed track remains valid evidence',
      () async {
    final path = await SnapshotCaptureService.captureForTesting(
      pixels: _int8Pixels(),
      detection: _detection(const Rect.fromLTRB(0.2, 0.7, 0.8, 1.08)),
      documentsDirectory: () async => root,
    );
    expect(path, isNotEmpty);
    final decoded = img.decodeJpg(await File(path).readAsBytes());
    expect(decoded, isNotNull);
    final evidence = decoded!;
    expect(evidence.width, 512);
    _expectPixel(evidence, 20, 20, 64, 128, 192);
  });
}
