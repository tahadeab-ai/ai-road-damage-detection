import 'dart:async';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:road_guard_mobile/core/utils/temporal_filter.dart';
import 'package:road_guard_mobile/features/detection/data/datasources/tflite_engine.dart';
import 'package:road_guard_mobile/features/detection/domain/models/detection_result.dart';
import 'package:road_guard_mobile/features/detection/domain/models/road_hazard.dart';
import 'package:road_guard_mobile/features/detection/presentation/bloc/detection_bloc.dart';
import 'package:road_guard_mobile/features/detection/presentation/bloc/detection_event.dart';
import 'package:road_guard_mobile/features/history/data/repositories/hazard_repository.dart';
import 'package:road_guard_mobile/features/telemetry/services/gps_service.dart';

class _Format extends Fake implements ImageFormat {
  @override
  ImageFormatGroup get group => ImageFormatGroup.bgra8888;
  @override
  dynamic get raw => 1111970369;
}

class _Plane extends Fake implements Plane {
  @override
  final bytes = Uint8List.fromList(List<int>.filled(16, 160));
  @override
  int get bytesPerRow => 8;
  @override
  int get bytesPerPixel => 4;
}

class _Frame extends Fake implements CameraImage {
  @override
  int get width => 2;
  @override
  int get height => 2;
  @override
  final ImageFormat format = _Format();
  @override
  final List<Plane> planes = [_Plane()];
}

class _Inference {
  final Int8List input;
  final bool bench;
  final double confidence;
  final Completer<List<DetectionResult>> result = Completer();
  _Inference(this.input, this.bench, this.confidence);
}

class _DelayedEngine extends TfliteEngine {
  final List<_Inference> calls = [];
  bool disposed = false;
  int gateCalls = 0;
  bool roadSurface = true;
  bool ready = true;
  int initializeCalls = 0;
  Completer<void>? initialLoad;
  @override
  bool get isInitialized => ready;
  @override
  Future<void> initialize() async {
    initializeCalls++;
    final load = initialLoad;
    if (load != null) await load.future;
    ready = true;
  }

  @override
  Future<bool> checkRoadSurfaceInt8(Int8List inputBuffer,
      {bool benchMode = false}) async {
    gateCalls++;
    return roadSurface;
  }

  @override
  Future<List<DetectionResult>> runInferenceInt8(
    Int8List inputTensor, {
    double confThreshold = 0.20,
    double iouThreshold = 0.35,
    double roadRoiTop = 0.20,
    bool benchMode = false,
  }) {
    final call = _Inference(inputTensor, benchMode, confThreshold);
    calls.add(call);
    return call.result.future;
  }

  @override
  void dispose() {
    disposed = true;
  }
}

class _Repository extends HazardRepository {
  final List<RoadHazard> writes = [];
  Completer<bool>? pendingWrite;
  @override
  Future<void> initialize() async {}
  @override
  Future<bool> logHazard(RoadHazard hazard) async {
    writes.add(hazard);
    return pendingWrite == null ? true : await pendingWrite!.future;
  }
}

final _hazard = DetectionResult(
  classId: 3,
  className: 'Pothole',
  confidence: 0.85,
  normalizedRect: const Rect.fromLTWH(0.2, 0.4, 0.2, 0.2),
);

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 30; i++) {
    if (condition()) return;
    await pumpEventQueue(times: 2);
  }
  expect(condition(), isTrue, reason: 'synthetic operation did not settle');
}

class _Fixture {
  final engine = _DelayedEngine();
  final repository = _Repository();
  final samples = <String>[];
  final captures = <int>[];
  final alerts = <double>[];
  Completer<void>? pendingDecode;
  Completer<String>? pendingCapture;
  late final DetectionBloc bloc = DetectionBloc(
    tfliteEngine: engine,
    gpsService: GpsService(),
    hazardRepository: repository,
    loadSampleInput: (path, buffer) async {
      samples.add(path);
      final pending = pendingDecode;
      if (pending != null) await pending.future;
      buffer.fillRange(0, buffer.length, 17);
    },
    captureSnapshot: (buffer, detection) async {
      captures.add(buffer.first);
      return pendingCapture == null ? '' : await pendingCapture!.future;
    },
    evaluateAlerts: (List<TrackedDetection> tracks, double speed,
        DateTime timestamp) async {
      alerts.add(speed);
    },
  );

  Future<void> start() async {
    bloc.add(const InitializeDetectionSystem());
    await _until(() => bloc.state.isInitialized);
  }

  Future<_Inference> nextFrame() async {
    final count = engine.calls.length;
    bloc.submitCameraFrame(_Frame());
    await _until(() => engine.calls.length == count + 1);
    return engine.calls.last;
  }

  Future<void> finishFrame() async {
    final call = await nextFrame();
    call.result.complete([_hazard]);
    await _until(() => !bloc.isProcessingFrame);
  }

  Future<void> close() => bloc.close();

  Future<void> cleanup() async {
    final closing = close();
    if (pendingDecode != null && !pendingDecode!.isCompleted) {
      pendingDecode!.complete();
    }
    if (pendingCapture != null && !pendingCapture!.isCompleted) {
      pendingCapture!.complete('');
    }
    if (engine.initialLoad != null && !engine.initialLoad!.isCompleted) {
      engine.initialLoad!.complete();
    }
    if (repository.pendingWrite != null &&
        !repository.pendingWrite!.isCompleted) {
      repository.pendingWrite!.complete(false);
    }
    for (final call in engine.calls) {
      if (!call.result.isCompleted) call.result.complete([]);
    }
    await closing;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('sample waits for live owner, then uses buffer without old effects',
      () async {
    final f = _Fixture();
    addTearDown(f.cleanup);
    await f.start();
    final live = await f.nextFrame();
    expect(live.input.first, 32);
    f.bloc.add(CycleSampleTestMode());
    await _until(() => f.bloc.state.sampleTestMode == 1);
    expect(f.samples, isEmpty);
    expect(live.input.first, 32);
    expect(f.engine.calls, hasLength(1));
    live.result.complete([_hazard]);
    await _until(() => f.engine.calls.length == 2);
    final demo = f.engine.calls.last;
    expect(demo.input.first, 17);
    expect(demo.bench, isTrue);
    expect(f.samples, hasLength(1));
    expect(f.alerts, isEmpty);
    expect(f.captures, isEmpty);
    expect(f.repository.writes, isEmpty);
    demo.result.complete([_hazard]);
    await _until(() => !f.bloc.isProcessingFrame);
    expect(f.bloc.state.detections, [_hazard]);
    expect(f.bloc.state.criticalHazardAlert, isNull);
    expect(f.bloc.state.totalHazardsCount, 0);
    f.bloc.submitCameraFrame(_Frame());
    await pumpEventQueue();
    expect(f.engine.calls, hasLength(2));
    expect(f.repository.writes, isEmpty);
  });

  test('rapid sample cycling retires a delayed decoder without inference',
      () async {
    final f = _Fixture();
    addTearDown(f.cleanup);
    await f.start();
    f.pendingDecode = Completer<void>();
    f.bloc.add(CycleSampleTestMode());
    await _until(() => f.samples.length == 1);
    f.bloc.add(CycleSampleTestMode());
    await _until(() => f.bloc.state.sampleTestMode == 2);
    f.bloc.add(CycleSampleTestMode());
    await _until(() => f.bloc.state.sampleTestMode == 0);
    f.bloc.submitCameraFrame(_Frame());
    await pumpEventQueue();
    expect(f.engine.calls, isEmpty);
    f.pendingDecode!.complete();
    await _until(() => !f.bloc.isProcessingFrame);
    expect(f.samples, hasLength(1));
    expect(f.engine.calls, isEmpty);
    final live = await f.nextFrame();
    expect(live.input.first, 32);
    live.result.complete([]);
    await _until(() => !f.bloc.isProcessingFrame);
    expect(f.bloc.state.sampleTestMode, 0);
  });

  test('sample result cannot publish under the next sample selection',
      () async {
    final f = _Fixture();
    addTearDown(f.cleanup);
    await f.start();
    f.bloc.add(CycleSampleTestMode());
    await _until(() => f.engine.calls.length == 1);
    final old = f.engine.calls.single;
    f.bloc.add(CycleSampleTestMode());
    await _until(() => f.bloc.state.sampleTestMode == 2);
    expect(f.samples, hasLength(1));
    old.result.complete([_hazard]);
    await _until(() => f.engine.calls.length == 2);
    expect(f.samples, hasLength(2));
    expect(f.bloc.state.detections, isEmpty);
    f.engine.calls.last.result.complete([]);
    await _until(() => !f.bloc.isProcessingFrame);
    expect(f.bloc.state.sampleTestMode, 2);
    expect(f.bloc.state.detections, isEmpty);
    expect(f.alerts, isEmpty);
    expect(f.repository.writes, isEmpty);
  });

  test(
      'threshold and gate edits retire old inference and affect the next frame',
      () async {
    final f = _Fixture();
    addTearDown(f.cleanup);
    await f.start();
    final old = await f.nextFrame();
    expect(f.engine.gateCalls, 1);
    f.bloc.add(const ChangeConfidenceThreshold(0.7));
    await _until(() => f.bloc.state.confidenceThreshold == 0.7);
    f.bloc.add(ToggleRoadGateMode());
    await _until(() => !f.bloc.state.isRoadGateEnabled);
    old.result.complete([_hazard]);
    await _until(() => !f.bloc.isProcessingFrame);
    expect(f.bloc.state.detections, isEmpty);
    expect(f.alerts, isEmpty);
    final fresh = await f.nextFrame();
    expect(fresh.confidence, 0.7);
    expect(f.engine.gateCalls, 1);
    fresh.result.complete([]);
    await _until(() => !f.bloc.isProcessingFrame);
  });

  test(
      'Stop and resume before drain cannot publish or write stale live results',
      () async {
    final f = _Fixture();
    addTearDown(f.cleanup);
    expect(f.bloc.state.isRoadDetected, isFalse);
    await f.start();
    expect(f.bloc.state.isRoadDetected, isFalse);
    final old = await f.nextFrame();
    expect(f.bloc.state.isRoadDetected, isFalse);
    f.bloc.add(const ToggleDetectionStreaming(false));
    await _until(() => !f.bloc.state.isStreaming);
    expect(f.bloc.state.detections, isEmpty);
    expect(f.bloc.state.isRoadDetected, isFalse);
    f.bloc.add(const ToggleDetectionStreaming(true));
    await _until(() => f.bloc.state.isStreaming);
    f.bloc.submitCameraFrame(_Frame());
    await pumpEventQueue();
    expect(f.engine.calls, hasLength(1));
    old.result.complete([_hazard]);
    await _until(() => !f.bloc.isProcessingFrame);
    expect(f.bloc.state.detections, isEmpty);
    expect(f.bloc.state.isRoadDetected, isFalse);
    expect(f.alerts, isEmpty);
    expect(f.repository.writes, isEmpty);
    final fresh = await f.nextFrame();
    expect(f.bloc.state.isRoadDetected, isFalse);
    fresh.result.complete([_hazard]);
    await _until(() => !f.bloc.isProcessingFrame);
    expect(f.bloc.state.detections, [_hazard]);
    expect(f.bloc.state.isRoadDetected, isTrue);
    f.bloc.add(const ToggleDetectionStreaming(false));
    await _until(() => !f.bloc.state.isStreaming);
    expect(f.bloc.state.isRoadDetected, isFalse);
    expect(f.bloc.state.detections, isEmpty);
  });

  test('non-road gate clears the previously accepted live road flag', () async {
    final f = _Fixture();
    addTearDown(f.cleanup);
    await f.start();
    expect(f.bloc.state.isRoadGateEnabled, isTrue);
    expect(f.bloc.state.isRoadDetected, isFalse);

    final first = await f.nextFrame();
    first.result.complete([_hazard]);
    await _until(() => !f.bloc.isProcessingFrame);
    expect(f.engine.gateCalls, 1);
    expect(f.bloc.state.isRoadDetected, isTrue);
    expect(f.bloc.state.detections, [_hazard]);
    final alertCount = f.alerts.length;
    final captureCount = f.captures.length;
    final writeCount = f.repository.writes.length;

    f.engine.roadSurface = false;
    f.bloc.submitCameraFrame(_Frame());
    await _until(() => f.engine.gateCalls == 2 && !f.bloc.isProcessingFrame);
    expect(
        f.bloc.state.sceneStatusText, 'SURFACE GATE: NON-ROAD SCENE (PAUSE)');
    expect(f.bloc.state.isRoadDetected, isFalse);
    expect(f.bloc.state.detections, isEmpty);
    expect(f.bloc.state.trackedDetections, isEmpty);
    expect(f.bloc.state.criticalHazardAlert, isNull);
    expect(f.bloc.state.maxSeverityScore, 0);
    expect(f.engine.calls, hasLength(1));
    expect(f.alerts, hasLength(alertCount));
    expect(f.captures, hasLength(captureCount));
    expect(f.repository.writes, hasLength(writeCount));

    f.engine.roadSurface = true;
    final fresh = await f.nextFrame();
    fresh.result.complete([]);
    await _until(() => !f.bloc.isProcessingFrame);
    expect(f.engine.gateCalls, 3);
    expect(f.engine.calls, hasLength(2));
    expect(f.bloc.state.isRoadDetected, isTrue);
    expect(f.bloc.state.sceneStatusText, 'ROAD SCANNING');
  });

  test('camera source retirement rejects old-generation frames after resume',
      () async {
    final f = _Fixture();
    addTearDown(f.cleanup);
    await f.start();
    final old = await f.nextFrame();
    f.bloc.setCameraSourceActive(false);
    f.bloc.setCameraSourceActive(true);
    f.bloc.submitCameraFrame(_Frame());
    await pumpEventQueue();
    expect(f.engine.calls, hasLength(1));
    old.result.complete([_hazard]);
    await _until(() => !f.bloc.isProcessingFrame);
    expect(f.bloc.state.detections, isEmpty);
    expect(f.alerts, isEmpty);
    f.bloc.add(ProcessCameraFrame(_Frame(), generation: 0));
    await pumpEventQueue();
    expect(f.engine.calls, hasLength(1));
    final fresh = await f.nextFrame();
    fresh.result.complete([]);
    await _until(() => !f.bloc.isProcessingFrame);
  });

  test('bench preview cannot dispatch alerts or write confirmed tracks',
      () async {
    final f = _Fixture();
    addTearDown(f.cleanup);
    await f.start();
    f.bloc.add(ToggleBenchTestMode());
    await _until(() => f.bloc.state.isBenchTestMode);
    for (var i = 0; i < 3; i++) {
      await f.finishFrame();
    }
    expect(f.bloc.state.trackedDetections.any((track) => track.isConfirmed),
        isTrue);
    expect(f.bloc.state.criticalHazardAlert, isNull);
    expect(f.bloc.state.totalHazardsCount, 0);
    expect(f.alerts, isEmpty);
    expect(f.captures, isEmpty);
    expect(f.repository.writes, isEmpty);
    f.bloc.add(ToggleBenchTestMode());
    await _until(() => !f.bloc.state.isBenchTestMode);
    await f.finishFrame();
    expect(f.bloc.state.trackedDetections.any((track) => track.isConfirmed),
        isFalse);
    expect(f.repository.writes, isEmpty);
  });

  test('Stop during completed-frame snapshot prevents new history dispatch',
      () async {
    final f = _Fixture();
    addTearDown(f.cleanup);
    await f.start();
    await f.finishFrame();
    await f.finishFrame();
    f.pendingCapture = Completer<String>();
    final third = await f.nextFrame();
    third.result.complete([_hazard]);
    await _until(() => f.captures.length == 1);
    f.bloc.add(const ToggleDetectionStreaming(false));
    await _until(() => !f.bloc.state.isStreaming);
    f.pendingCapture!.complete('');
    await _until(() => !f.bloc.isProcessingFrame);
    expect(f.repository.writes, isEmpty);
    expect(f.bloc.state.detections, isEmpty);
    expect(f.bloc.state.criticalHazardAlert, isNull);
  });

  for (final lockedAtCapture in [true, false]) {
    test('hazard preserves GPS snapshot when lock changes during capture ($lockedAtCapture)',
        () async {
      final f = _Fixture();
      addTearDown(f.cleanup);
      await f.start();
      await f.finishFrame();
      await f.finishFrame();
      const locked = GpsData(
        latitude: 0,
        longitude: 0,
        speedKmh: 20,
        address: 'Synthetic confirmed origin',
        isGpsLocked: true,
      );
      final atCapture = lockedAtCapture ? locked : GpsData.empty;
      final later = lockedAtCapture ? GpsData.empty : locked;
      f.bloc.add(UpdateTelemetryData(atCapture));
      await _until(() => identical(f.bloc.state.gpsData, atCapture));
      f.pendingCapture = Completer<String>();
      final third = await f.nextFrame();
      third.result.complete([_hazard]);
      await _until(() => f.captures.length == 1);
      f.bloc.add(UpdateTelemetryData(later));
      await _until(() => identical(f.bloc.state.gpsData, later));
      expect(f.repository.writes, isEmpty);
      f.pendingCapture!.complete('');
      await _until(() => !f.bloc.isProcessingFrame);
      expect(f.repository.writes, hasLength(1));
      final hazard = f.repository.writes.single;
      expect(hazard.gpsFixRecorded, lockedAtCapture);
      expect(hazard.latitude, atCapture.latitude);
      expect(hazard.longitude, atCapture.longitude);
      expect(hazard.address, atCapture.address);
      expect(hazard.speedKmh, atCapture.speedKmh);
      expect(hazard.hasKnownLocation, lockedAtCapture);
      expect(identical(f.bloc.state.gpsData, later), isTrue);
    });
  }

  test('already-dispatched write settles without reviving retired preview',
      () async {
    final f = _Fixture();
    addTearDown(f.cleanup);
    await f.start();
    await f.finishFrame();
    await f.finishFrame();
    f.repository.pendingWrite = Completer<bool>();
    final third = await f.nextFrame();
    third.result.complete([_hazard]);
    await _until(() => f.repository.writes.length == 1);
    f.bloc.add(const ToggleDetectionStreaming(false));
    await _until(() => !f.bloc.state.isStreaming);
    f.repository.pendingWrite!.complete(true);
    await _until(() => !f.bloc.isProcessingFrame);
    expect(f.repository.writes, hasLength(1));
    expect(f.bloc.state.detections, isEmpty);
    expect(f.bloc.state.totalLoggedCount, 0);
  });

  test('close waits for native work drain before disposing engine', () async {
    final f = _Fixture();
    addTearDown(f.cleanup);
    await f.start();
    final old = await f.nextFrame();
    final closing = f.close();
    expect(identical(f.close(), closing), isTrue);
    await pumpEventQueue();
    expect(f.engine.disposed, isFalse);
    old.result.complete([_hazard]);
    await closing;
    expect(identical(f.close(), closing), isTrue);
    expect(f.engine.disposed, isTrue);
    expect(f.alerts, isEmpty);
    expect(f.repository.writes, isEmpty);
    expect(f.bloc.state.detections, isEmpty);
  });

  test('initial model completion cannot turn Stop back into streaming',
      () async {
    final f = _Fixture();
    addTearDown(f.cleanup);
    f.engine.ready = false;
    f.engine.initialLoad = Completer<void>();
    f.bloc.add(const InitializeDetectionSystem());
    await pumpEventQueue();
    f.bloc.add(const ToggleDetectionStreaming(false));
    await _until(() => !f.bloc.state.isStreaming);
    f.engine.initialLoad!.complete();
    await _until(() => f.bloc.state.isInitialized);
    expect(f.bloc.state.isStreaming, isFalse);
    f.bloc.submitCameraFrame(_Frame());
    await pumpEventQueue();
    expect(f.engine.calls, isEmpty);
  });

  test(
      'initialization failure survives camera source changes until explicit retry',
      () async {
    final f = _Fixture();
    addTearDown(f.cleanup);
    f.engine.ready = false;
    f.engine.initialLoad = Completer<void>();
    f.bloc.setCameraSourceActive(false);
    await _until(() => f.bloc.state.sceneStatusText == 'PAUSED');
    f.bloc.add(const InitializeDetectionSystem());
    await _until(() => f.engine.initializeCalls == 1);
    f.engine.initialLoad!.completeError(StateError('synthetic init failure'));
    await _until(() => f.bloc.state.lastPipelineError != null);
    final failure = f.bloc.state.lastPipelineError;
    expect(failure, 'Init: Bad state: synthetic init failure');
    expect(f.bloc.state.isInitialized, isFalse);
    expect(f.bloc.state.isStreaming, isFalse);

    f.bloc.setCameraSourceActive(true);
    await pumpEventQueue();
    // DrivingDetectorScreen exposes Retry when !isInitialized and this
    // error is non-null; camera activation must leave that predicate true.
    expect(f.bloc.state.isInitialized, isFalse);
    expect(f.bloc.state.lastPipelineError, failure);
    expect(f.bloc.state.detections, isEmpty);
    expect(f.bloc.state.isRoadDetected, isFalse);
    f.bloc.submitCameraFrame(_Frame());
    await pumpEventQueue();
    expect(f.engine.calls, isEmpty);

    f.bloc.setCameraSourceActive(false);
    await pumpEventQueue();
    expect(f.bloc.state.lastPipelineError, failure);
    f.bloc.setCameraSourceActive(true);
    await pumpEventQueue();
    expect(f.bloc.state.lastPipelineError, failure);

    f.engine.initialLoad = Completer<void>();
    f.bloc.add(const InitializeDetectionSystem());
    await _until(() => f.engine.initializeCalls == 2);
    expect(f.bloc.state.lastPipelineError, isNull);
    expect(f.bloc.state.isInitialized, isFalse);
    f.engine.initialLoad!.complete();
    await _until(() => f.bloc.state.isInitialized);
    expect(f.bloc.state.lastPipelineError, isNull);
    expect(f.bloc.state.isStreaming, isFalse);
    expect(f.engine.calls, isEmpty);

    f.bloc.add(const ToggleDetectionStreaming(true));
    await _until(() => f.bloc.state.isStreaming);
    final frame = await f.nextFrame();
    frame.result.complete([]);
    await _until(() => !f.bloc.isProcessingFrame);
    expect(f.bloc.state.lastPipelineError, isNull);
    expect(f.bloc.state.isRoadDetected, isTrue);
  });

  test(
      'initialized frame and sample failures clear on preview reset and recovery',
      () async {
    final f = _Fixture();
    addTearDown(f.cleanup);
    await f.start();

    final brokenFrame = await f.nextFrame();
    brokenFrame.result.completeError(StateError('synthetic frame failure'));
    await _until(() =>
        !f.bloc.isProcessingFrame && f.bloc.state.lastPipelineError != null);
    expect(
        f.bloc.state.lastPipelineError, 'Bad state: synthetic frame failure');
    expect(f.bloc.state.sceneStatusText, 'FRAME UNAVAILABLE');

    f.bloc.setCameraSourceActive(false);
    await _until(() => f.bloc.state.sceneStatusText == 'PAUSED');
    expect(f.bloc.state.lastPipelineError, isNull);
    f.bloc.setCameraSourceActive(true);
    await _until(() => f.bloc.state.sceneStatusText == 'ROAD SCANNING');
    final frame = await f.nextFrame();
    frame.result.complete([]);
    await _until(() => !f.bloc.isProcessingFrame);
    expect(f.bloc.state.lastPipelineError, isNull);
    expect(f.bloc.state.isRoadDetected, isTrue);

    f.pendingDecode = Completer<void>();
    f.bloc.add(CycleSampleTestMode());
    await _until(() => f.samples.length == 1);
    f.pendingDecode!.completeError(StateError('synthetic sample failure'));
    await _until(() =>
        !f.bloc.isProcessingFrame && f.bloc.state.lastPipelineError != null);
    expect(f.bloc.state.lastPipelineError, 'Sample unavailable');
    expect(f.bloc.state.sceneStatusText, 'SAMPLE UNAVAILABLE');

    f.pendingDecode = null;
    f.bloc.add(CycleSampleTestMode());
    await _until(() => f.engine.calls.length == 3);
    expect(f.bloc.state.lastPipelineError, isNull);
    expect(f.bloc.state.sampleTestMode, 2);
    final sample = f.engine.calls.last;
    expect(sample.bench, isTrue);
    sample.result.complete([_hazard]);
    await _until(() => !f.bloc.isProcessingFrame);
    expect(f.bloc.state.lastPipelineError, isNull);
    expect(f.bloc.state.detections, [_hazard]);
    expect(f.repository.writes, isEmpty);
  });
}
