import 'dart:async';
import 'dart:ui' as ui;
import 'dart:typed_data';
import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../../../core/ffi/velopath_rust_bridge.dart';
import '../../../../core/utils/alert_cooldown_manager.dart';
import '../../../../core/utils/image_processor.dart';
import '../../../../core/utils/snapshot_capture_service.dart';
import '../../../../core/utils/temporal_filter.dart';
import '../../../history/data/repositories/hazard_repository.dart';
import '../../../telemetry/services/gps_service.dart';
import '../../data/datasources/tflite_engine.dart';
import '../../domain/models/detection_result.dart';
import '../../domain/models/road_hazard.dart';
import 'detection_event.dart';
import 'detection_state.dart';

class DetectionBloc extends Bloc<DetectionEvent, DetectionState> {
  final TfliteEngine tfliteEngine;
  final GpsService gpsService;
  final HazardRepository hazardRepository;
  final TemporalFilter _temporalFilter = TemporalFilter();
  final AlertCooldownManager _alertManager = AlertCooldownManager();
  final VeloPathRustBridge _rustBridge = VeloPathRustBridge.instance;

  StreamSubscription<GpsData>? _gpsSubscription;
  Completer<void>? _worker;
  Future<void>? _engineInitialization;
  Future<void>? _closeFuture;
  int _generation = 0;
  bool _closing = false;
  bool _cameraSourceActive = true;
  bool _isInitializing = false;
  DateTime _lastFrameTime = DateTime.now();
  int _rawFrameCounter = 0;

  final Future<void> Function(String, Int8List) _loadSampleInput;
  final Future<String> Function(Int8List, DetectionResult) _captureSnapshot;
  final Future<void> Function(List<TrackedDetection>, double, DateTime)
      _evaluateAlerts;

  bool get isProcessingFrame => _worker != null;

  // Only the currently selected camera source can enqueue production frames.
  // Stamp the source generation at enqueue, not after asynchronous handling.
  void submitCameraFrame(CameraImage image) {
    if (_closing ||
        isClosed ||
        !_cameraSourceActive ||
        !state.isInitialized ||
        !state.isStreaming ||
        state.sampleTestMode != 0 ||
        _worker != null) {
      return;
    }
    add(ProcessCameraFrame(image, generation: _generation));
  }

  void setCameraSourceActive(bool active) {
    if (_closing || isClosed || _cameraSourceActive == active) return;
    _cameraSourceActive = active;
    final generation = _invalidate();
    add(CameraSourceChanged(generation, active));
  }

  int _invalidate() {
    _temporalFilter.reset();
    _alertManager.reset();
    return ++_generation;
  }

  bool _current(int generation, Emitter<DetectionState> emit) =>
      !_closing && !emit.isDone && generation == _generation;

  Completer<void>? _acquire(int generation, Emitter<DetectionState> emit) {
    if (!_current(generation, emit) || _worker != null) return null;
    return _worker = Completer<void>();
  }

  void _release(Completer<void> owner) {
    if (!identical(_worker, owner)) {
      throw StateError('Inference worker ownership mismatch');
    }
    _worker = null;
    owner.complete();
  }

  Future<void> _ensureEngine() {
    if (tfliteEngine.isInitialized) return Future<void>.value();
    return _engineInitialization ??=
        Future<void>.sync(tfliteEngine.initialize).whenComplete(() {
      _engineInitialization = null;
    });
  }

  String _idleStatus(DetectionState current) =>
      !current.isStreaming || !_cameraSourceActive
          ? 'PAUSED'
          : current.isBenchTestMode
              ? 'BENCH TEST (PREVIEW ONLY)'
              : 'ROAD SCANNING';

  DetectionState _clearPreview(DetectionState current, String message) =>
      current.copyWith(
        detections: [],
        trackedDetections: [],
        criticalHazardAlert: () => null,
        maxSeverityScore: 0,
        isRoadDetected: false,
        inferenceLatencyMs: 0,
        fps: 0,
        sceneStatusText: message,
        // Camera/preview retirement must not erase the uninitialized
        // model failure that keeps Retry available. Only initialization
        // owns that error; initialized preview errors are still cleared.
        lastPipelineError: current.isInitialized ? () => null : null,
      );

  DetectionBloc({
    required this.tfliteEngine,
    required this.gpsService,
    required this.hazardRepository,
    Future<void> Function(String, Int8List)? loadSampleInput,
    Future<String> Function(Int8List, DetectionResult)? captureSnapshot,
    Future<void> Function(List<TrackedDetection>, double, DateTime)?
        evaluateAlerts,
  })  : _loadSampleInput = loadSampleInput ?? _decodeSample,
        _captureSnapshot = captureSnapshot ?? _saveSnapshot,
        _evaluateAlerts = evaluateAlerts ?? _dispatchAlerts,
        super(DetectionState.initial()) {
    on<InitializeDetectionSystem>(_onInitialize);
    on<ProcessCameraFrame>(_onProcessFrame);
    on<UpdateTelemetryData>(_onUpdateTelemetry);
    on<ToggleDetectionStreaming>(_onToggleStreaming);
    on<ChangeConfidenceThreshold>(_onChangeConfidenceThreshold);
    on<ToggleMuteAudio>(_onToggleMute);
    on<ToggleTorchMode>(_onToggleTorch);
    on<ToggleBenchTestMode>(_onToggleBenchTest);
    on<ToggleRoadGateMode>(_onToggleRoadGate);
    on<ToggleLanguageMode>(_onToggleLanguage);
    on<ResetHazardCounters>(_onResetCounters);
    on<CycleSampleTestMode>(_onCycleSampleTest);
    on<CameraSourceChanged>(_onCameraSourceChanged);
  }

  void _onCameraSourceChanged(
      CameraSourceChanged event, Emitter<DetectionState> emit) {
    if (!_current(event.generation, emit)) return;
    final next = state.copyWith(sampleTestMode: 0, sampleImagePath: () => null);
    emit(_clearPreview(next, _idleStatus(next)));
  }

  void _onToggleBenchTest(
    ToggleBenchTestMode event,
    Emitter<DetectionState> emit,
  ) {
    _invalidate();
    final nextBenchMode = !state.isBenchTestMode;
    final next = state.copyWith(
      isBenchTestMode: nextBenchMode,
      isRoadGateEnabled: !nextBenchMode,
      confidenceThreshold: nextBenchMode ? 0.12 : 0.20,
      sampleTestMode: 0,
      sampleImagePath: () => null,
    );
    emit(_clearPreview(next, _idleStatus(next)));
  }

  void _onToggleRoadGate(
    ToggleRoadGateMode event,
    Emitter<DetectionState> emit,
  ) {
    _invalidate();
    emit(_clearPreview(
        state.copyWith(
          isRoadGateEnabled: !state.isRoadGateEnabled,
          sampleTestMode: 0,
          sampleImagePath: () => null,
        ),
        _idleStatus(state)));
  }

  void _onToggleLanguage(
    ToggleLanguageMode event,
    Emitter<DetectionState> emit,
  ) {
    emit(state.copyWith(isArabic: !state.isArabic));
  }

  void _onResetCounters(
    ResetHazardCounters event,
    Emitter<DetectionState> emit,
  ) {
    _invalidate();
    _rawFrameCounter = 0;
    emit(_clearPreview(
        state.copyWith(
          d00Count: 0,
          d10Count: 0,
          d20Count: 0,
          d40Count: 0,
          frameCount: 0,
          sampleTestMode: 0,
          sampleImagePath: () => null,
        ),
        _idleStatus(state)));
  }

  static Future<void> _decodeSample(String assetPath, Int8List buffer) async {
    final byteData = await rootBundle.load(assetPath);
    final bytes = byteData.buffer.asUint8List(
      byteData.offsetInBytes,
      byteData.lengthInBytes,
    );
    final codec = await ui.instantiateImageCodec(bytes,
        targetWidth: 512, targetHeight: 512);
    try {
      final frame = await codec.getNextFrame();
      final image = frame.image;
      try {
        final rgba = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        if (rgba == null ||
            image.width != 512 ||
            image.height != 512 ||
            rgba.lengthInBytes != 512 * 512 * 4) {
          throw StateError('Sample image unavailable');
        }
        ImageProcessor.rgbaToInt8Tensor512(
          rgba.buffer.asUint8List(rgba.offsetInBytes, rgba.lengthInBytes),
          buffer,
        );
      } finally {
        image.dispose();
      }
    } finally {
      codec.dispose();
    }
  }

  static Future<String> _saveSnapshot(
          Int8List buffer, DetectionResult detection) =>
      SnapshotCaptureService.captureHazardSnapshotFromInt8(
        int8Buffer: buffer,
        detection: detection,
      );

  static Future<void> _dispatchAlerts(
          List<TrackedDetection> tracks, double speed, DateTime timestamp) =>
      AlertCooldownManager().evaluateAlerts(
        detections: tracks,
        currentSpeedKmh: speed,
        timestamp: timestamp,
      );

  Future<void> _onCycleSampleTest(
    CycleSampleTestMode event,
    Emitter<DetectionState> emit,
  ) async {
    if (_closing) return;
    final generation = _invalidate();
    final nextMode = (state.sampleTestMode + 1) % 3;
    if (nextMode == 0) {
      emit(_clearPreview(
          state.copyWith(
            sampleTestMode: 0,
            sampleImagePath: () => null,
          ),
          _idleStatus(state)));
      return;
    }
    final assetPath = nextMode == 1
        ? 'assets/samples/sample_pothole.jpg'
        : 'assets/samples/sample_cracks.jpg';
    final modeLabel = nextMode == 1 ? 'SAMPLE 1: POTHOLE' : 'SAMPLE 2: CRACKS';

    // Select immediately, retiring old live/sample publication. Do not
    // acquire the engine or its shared buffer until the previous owner drains.
    emit(_clearPreview(
        state.copyWith(
          sampleTestMode: nextMode,
          sampleImagePath: () => assetPath,
        ),
        'PREPARING SAMPLE'));
    final previous = _worker;
    if (previous != null) await previous.future;
    final owner = _acquire(generation, emit);
    if (owner == null) return;
    try {
      await _ensureEngine();
      if (!_current(generation, emit)) return;
      final buffer = tfliteEngine.reusableInputBuffer;
      buffer.fillRange(0, buffer.length, -128);
      await _loadSampleInput(assetPath, buffer);
      if (!_current(generation, emit)) return;
      final sw = Stopwatch()..start();
      final detections = await tfliteEngine.runInferenceInt8(
        buffer,
        confThreshold: 0.15,
        iouThreshold: 0.35,
        roadRoiTop: 0.0,
        benchMode: true,
      );
      if (!_current(generation, emit)) return;
      sw.stop();
      double maxSeverity = 0;
      for (final d in detections) {
        final severity =
            d.classId == 3 ? 7 + 3 * d.confidence : 3 + 3 * d.confidence;
        if (severity > maxSeverity) maxSeverity = severity;
      }
      // Demonstration only: no tracking across live frames, alerts or writes.
      emit(state.copyWith(
        detections: detections,
        trackedDetections: [],
        inferenceLatencyMs: sw.elapsedMilliseconds,
        maxSeverityScore: maxSeverity,
        sceneStatusText: '🧪 $modeLabel • PREVIEW',
        criticalHazardAlert: () => null,
      ));
    } catch (e, st) {
      if (_current(generation, emit)) {
        debugPrint('[SampleTestMode] Sample unavailable: $e\n$st');
        emit(_clearPreview(state, 'SAMPLE UNAVAILABLE').copyWith(
          lastPipelineError: () => 'Sample unavailable',
        ));
      }
    } finally {
      _release(owner);
    }
  }

  Future<void> _onInitialize(
    InitializeDetectionSystem event,
    Emitter<DetectionState> emit,
  ) async {
    if (_closing || _isInitializing || state.isInitialized) return;
    _isInitializing = true;
    emit(state.copyWith(lastPipelineError: () => null));
    try {
      // Await the shared engine initialization; no device latency assumption.
      await _ensureEngine();
      if (_closing || emit.isDone) return;

      // 2. Non-blocking background Rust Bridge initialization
      unawaited(_rustBridge.initialize().catchError((e) {
        debugPrint('[DetectionBloc] Rust init notice: $e');
        return false;
      }));

      // 3. Non-blocking background Hazard repository initialization
      unawaited(hazardRepository.initialize().then((_) {
        if (!_closing && !isClosed) {
          add(UpdateTelemetryData(state.gpsData));
        }
      }).catchError((e) {
        debugPrint('[DetectionBloc] Hazard repo init notice: $e');
      }));

      // 4. Non-blocking background GPS service initialization & stream subscription
      _gpsSubscription?.cancel();
      _gpsSubscription = gpsService.gpsStream.listen((gpsData) {
        if (!_closing && !isClosed) {
          add(UpdateTelemetryData(gpsData));
        }
      });
      emit(state.copyWith(
        isInitialized: true,
        gpsData: gpsService.currentGpsData,
        isMuted: _alertManager.isMuted,
        isNativeRustEngine: _rustBridge.isNativeLoaded,
        sceneStatusText: state.sceneStatusText,
        lastPipelineError: () => null,
      ));
    } catch (e, st) {
      if (_closing || emit.isDone) return;
      debugPrint('[DetectionBloc] Initialize error: $e\n$st');
      emit(state.copyWith(
        isInitialized: false,
        isStreaming: false,
        isNativeRustEngine: _rustBridge.isNativeLoaded,
        lastPipelineError: () => 'Init: $e',
      ));
    } finally {
      _isInitializing = false;
    }
  }

  void _onUpdateTelemetry(
    UpdateTelemetryData event,
    Emitter<DetectionState> emit,
  ) {
    emit(state.copyWith(gpsData: event.gpsData));
  }

  void _onToggleStreaming(
    ToggleDetectionStreaming event,
    Emitter<DetectionState> emit,
  ) {
    _invalidate();
    final next = state.copyWith(
      isStreaming: event.isStreaming,
      sampleTestMode: 0,
      sampleImagePath: () => null,
    );
    emit(_clearPreview(next, _idleStatus(next)));
  }

  void _onChangeConfidenceThreshold(
    ChangeConfidenceThreshold event,
    Emitter<DetectionState> emit,
  ) {
    _invalidate();
    emit(_clearPreview(
        state.copyWith(
          confidenceThreshold: event.threshold,
          sampleTestMode: 0,
          sampleImagePath: () => null,
        ),
        _idleStatus(state)));
  }

  void _onToggleMute(
    ToggleMuteAudio event,
    Emitter<DetectionState> emit,
  ) {
    _alertManager.toggleMute();
    emit(state.copyWith(isMuted: _alertManager.isMuted));
  }

  void _onToggleTorch(
    ToggleTorchMode event,
    Emitter<DetectionState> emit,
  ) {
    emit(state.copyWith(isTorchOn: !state.isTorchOn));
  }

  Future<void> _onProcessFrame(
    ProcessCameraFrame event,
    Emitter<DetectionState> emit,
  ) async {
    final generation = _generation;
    if (_closing ||
        !_cameraSourceActive ||
        !state.isStreaming ||
        state.sampleTestMode != 0 ||
        event.generation != generation) {
      return;
    }
    final owner = _acquire(generation, emit);
    if (owner == null) return;

    // Every asynchronous step belongs to this exact frame and mode.
    // Control changes retire publication immediately, but do not release
    // the native engine/shared input buffer until this worker actually drains.
    final bench = state.isBenchTestMode;
    final roadGate = state.isRoadGateEnabled;
    final confidence = state.confidenceThreshold;
    _rawFrameCounter++;
    final stopwatch = Stopwatch()..start();
    final now = DateTime.now();
    final double deltaSec =
        now.difference(_lastFrameTime).inMilliseconds / 1000.0;
    _lastFrameTime = now;
    final double currentFps =
        deltaSec > 0.005 ? (1.0 / deltaSec).clamp(1.0, 120.0) : 30.0;
    final fps = double.parse(currentFps.toStringAsFixed(1));

    try {
      emit(state.copyWith(frameCount: _rawFrameCounter, fps: fps));
      await _ensureEngine();
      if (!_current(generation, emit)) return;
      final int8Buffer = tfliteEngine.reusableInputBuffer;
      if (event.image.width <= 0 ||
          event.image.height <= 0 ||
          event.image.planes.isEmpty ||
          event.image.planes.first.bytes.isEmpty) {
        throw StateError('Camera frame unavailable');
      }
      // Decoders can reject or partially fill a malformed frame. Never carry
      // pixels from a previous live/sample owner into the next invocation.
      int8Buffer.fillRange(0, int8Buffer.length, -128);
      ImageProcessor.cameraImageToInt8Tensor512(event.image, int8Buffer);

      if (ImageProcessor.isLensOccludedInt8(int8Buffer)) {
        stopwatch.stop();
        emit(state.copyWith(
          sceneStatusText: '⚠️ CAMERA LENS OCCLUDED',
          detections: [],
          trackedDetections: [],
          criticalHazardAlert: () => null,
          maxSeverityScore: 0,
          isRoadDetected: false,
          inferenceLatencyMs: stopwatch.elapsedMilliseconds,
          fps: fps,
          lastPipelineError: () => null,
        ));
        return;
      }

      if (roadGate && !bench) {
        final isRoad = await tfliteEngine.checkRoadSurfaceInt8(
          int8Buffer,
          benchMode: false,
        );
        if (!_current(generation, emit)) return;
        if (!isRoad) {
          stopwatch.stop();
          emit(state.copyWith(
            sceneStatusText: 'SURFACE GATE: NON-ROAD SCENE (PAUSE)',
            isRoadDetected: false,
            detections: [],
            trackedDetections: [],
            criticalHazardAlert: () => null,
            maxSeverityScore: 0,
            inferenceLatencyMs: stopwatch.elapsedMilliseconds,
            fps: fps,
            lastPipelineError: () => null,
          ));
          return;
        }
      }

      final rawDetections = await tfliteEngine.runInferenceInt8(
        int8Buffer,
        confThreshold: confidence,
        iouThreshold: 0.35,
        roadRoiTop: bench ? 0.0 : 0.20,
        benchMode: bench,
      );
      if (!_current(generation, emit)) return;

      double maxSeverity = 0;
      for (final d in rawDetections) {
        double severity = 3;
        switch (d.classId) {
          case 0:
            severity = 2 + 2 * d.confidence;
            break;
          case 1:
            severity = 3 + 2 * d.confidence;
            break;
          case 2:
            severity = 5 + 3 * d.confidence;
            break;
          case 3:
            severity = 7 + 3 * d.confidence;
            break;
        }
        if (severity > maxSeverity) maxSeverity = severity;
      }
      stopwatch.stop();
      final latencyMs = stopwatch.elapsedMilliseconds;
      final trackedList =
          _temporalFilter.processFrame(rawDetections, timestamp: now);

      // Bench is a preview, not a simulated moving vehicle or audit record.
      // Actual alerts and evidence remain exclusive to the live drive mode.
      DetectionResult? criticalAlert;
      int d00 = state.d00Count;
      int d10 = state.d10Count;
      int d20 = state.d20Count;
      int d40 = state.d40Count;
      int loggedCount = state.totalLoggedCount;
      if (!bench) {
        await _evaluateAlerts(trackedList, state.gpsData.speedKmh, now);
        if (!_current(generation, emit)) return;
        final critical = trackedList.where((t) => t.isCritical);
        if (critical.isNotEmpty) {
          criticalAlert = critical.first.toDetectionResult();
        }

        for (final track in trackedList.where((t) => t.isConfirmed)) {
          if (!_current(generation, emit)) return;
          if (track.hasBeenLogged) continue;
          track.hasBeenLogged = true;
          final det = track.toDetectionResult();

          switch (det.classId) {
            case 0:
              d00++;
              break;
            case 1:
              d10++;
              break;
            case 2:
              d20++;
              break;
            case 3:
              d40++;
              break;
          }

          // Bind the latest service observation at confirmed evidence capture,
          // not a newer fix that may arrive while the snapshot is being saved.
          final gpsAtEvidence = state.gpsData;
          final snapshotPath = await _captureSnapshot(int8Buffer, det);
          // If stopped during a capture, never dispatch a new history write.
          // An already dispatched capture/write is not automatically undone.
          if (!_current(generation, emit)) return;
          final hazard = RoadHazard.fromDetection(
            id: '${track.formattedTrackId}_${det.classId}_${now.millisecondsSinceEpoch ~/ 1000}',
            detection: det,
            latitude: gpsAtEvidence.latitude,
            longitude: gpsAtEvidence.longitude,
            speedKmh: gpsAtEvidence.speedKmh,
            address: gpsAtEvidence.address,
            isGpsLocked: gpsAtEvidence.isGpsLocked,
            snapshotPath: snapshotPath,
          );
          final logged = await hazardRepository.logHazard(hazard);
          if (!_current(generation, emit)) return;
          if (logged) loggedCount++;
        }
      }
      if (!_current(generation, emit)) return;
      emit(state.copyWith(
        isRoadDetected: true,
        detections: rawDetections,
        trackedDetections: List.from(trackedList),
        inferenceLatencyMs: latencyMs,
        fps: fps,
        criticalHazardAlert: () => criticalAlert,
        totalLoggedCount: loggedCount,
        maxSeverityScore: maxSeverity,
        sceneStatusText: bench
            ? 'BENCH TEST (PREVIEW ONLY)'
            : rawDetections.isNotEmpty
                ? 'HAZARDS DETECTED'
                : 'ROAD SCANNING',
        isNativeRustEngine: _rustBridge.isNativeLoaded,
        d00Count: d00,
        d10Count: d10,
        d20Count: d20,
        d40Count: d40,
        frameCount: _rawFrameCounter,
        pendingSyncCount: _rustBridge.getPendingSyncCount(),
        lastPipelineError: () => null,
      ));
    } catch (e, st) {
      if (_current(generation, emit)) {
        debugPrint('[DetectionBloc] Frame error: $e\n$st');
        stopwatch.stop();
        emit(_clearPreview(state, 'FRAME UNAVAILABLE').copyWith(
          inferenceLatencyMs: stopwatch.elapsedMilliseconds,
          isNativeRustEngine: _rustBridge.isNativeLoaded,
          frameCount: _rawFrameCounter,
          lastPipelineError: () => e.toString(),
        ));
      }
    } finally {
      _release(owner);
    }
  }

  @override
  Future<void> close() {
    final existing = _closeFuture;
    if (existing != null) return existing;
    // Publish the shared close receipt before revoking or closing event input,
    // so every caller (including a re-entrant observer) joins the same drain.
    final completion = Completer<void>();
    _closeFuture = completion.future;
    try {
      _closing = true;
      _invalidate();
      final eventsClosed = super.close();
      completion.complete(_closeOwned(eventsClosed));
    } catch (error, stack) {
      completion.completeError(error, stack);
    }
    return completion.future;
  }

  Future<void> _closeOwned(Future<void> eventsClosed) async {
    await _gpsSubscription?.cancel();
    // Cancellation of a Bloc emitter does not cancel a native inference.
    // Await the exact owner, and any independently started initial load.
    final worker = _worker;
    if (worker != null) await worker.future;
    final initialization = _engineInitialization;
    if (initialization != null) {
      try {
        await initialization;
      } catch (_) {}
    }
    await eventsClosed;
    _alertManager.dispose();
    tfliteEngine.dispose();
    gpsService.dispose();
  }
}
