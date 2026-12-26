import 'dart:typed_data';
import 'dart:math';
import 'package:flutter/foundation.dart' show listEquals;
import '../../../../core/services/model_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:tflite_flutter/tflite_flutter.dart';
import '../../../../core/utils/nms_utils.dart';
import '../../domain/models/detection_result.dart';

/// On-Device TFLite inference engine for YOLO road damage detection.
/// Strictly executes real TFLite neural network inference with NO fake/synthetic fallbacks.
class TfliteEngine {
  // Use the verified road damage model (per-tensor INT8, 512x512 input, [1, 9, 5376] output)
  static const String primaryModelAssetPath =
      'assets/models/road_damage_yolo11n_float16.tflite';
  bool usingBackup = false;
  static const String labelsAssetPath = 'assets/models/labels.txt';

  Interpreter? _interpreter;
  List<String> _labels = [];
  bool _isInitialized = false;

  int get _modelInputW => usingBackup ? 640 : 512;
  int get _modelInputH => _modelInputW;
  late final _backupInput = Float32List(3 * 640 * 640);
  late final _backupOutput = Float32List(8 * 8400);
  late List<int> _outputShape;
  double _outputScale = 0.00392157;
  int _outputZeroPoint = -128;

  // Pre-allocated static buffers for Zero-Allocation inference pipeline
  final Int8List _reusableInputBuffer = Int8List(1 * 512 * 512 * 3);
  final Int8List _reusableOutputBuffer = Int8List(1 * 9 * 5376);
  final Float32List _reusableDequantizedOutput = Float32List(1 * 9 * 5376);

  Int8List get reusableInputBuffer => _reusableInputBuffer;

  bool get isInitialized => _isInitialized;
  List<String> get labels => _labels;

  /// Initializes TFLite interpreters with hardware delegate acceleration.
  Future<void> initialize() async {
    if (_isInitialized) return;

    try {
      // 1. Load labels
      try {
        final labelsData = await rootBundle.loadString(labelsAssetPath);
        _labels = labelsData
            .split('\n')
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList();
      } catch (_) {}

      if (_labels.isEmpty) {
        _labels = [
          'Longitudinal Crack',
          'Transverse Crack',
          'Alligator Crack',
          'Pothole',
          'Speed Breaker',
        ];
      }

      final options = InterpreterOptions()..threads = 4;

      try {
        try {
          _interpreter = await Interpreter.fromAsset(primaryModelAssetPath,
              options: options);
          _validateModel();
        } catch (_) {
          _interpreter?.close();
          _interpreter = null;
          _interpreter =
              Interpreter.fromBuffer(await ModelStore.read(), options: options);
          usingBackup = true;
          _validateModel();
        }
      } finally {
        options.delete();
      }

      _isInitialized = true;
      debugPrint('[TfliteEngine] Engine ready.');
    } catch (e, st) {
      debugPrint('[TfliteEngine] Initialization failed: $e\n$st');
      dispose();
      rethrow;
    }
  }

  // Registry filenames describe the weights. Tensor layouts differ between exports.
  void _validateModel() {
    final input = _interpreter!.getInputTensor(0);
    final output = _interpreter!.getOutputTensor(0);
    final type = usingBackup ? TensorType.float32 : TensorType.int8;
    if (input.type != type ||
        output.type != type ||
        !listEquals(
            input.shape, usingBackup ? [1, 3, 640, 640] : [1, 512, 512, 3]) ||
        !listEquals(output.shape, usingBackup ? [1, 8, 8400] : [1, 9, 5376])) {
      throw StateError('Unsupported model tensors');
    }
    _outputShape = output.shape;
    if (!usingBackup) {
      _outputScale = output.params.scale;
      _outputZeroPoint = output.params.zeroPoint;
    }
  }

  /// Resize interleaved camera RGB to normalized planar RGB for the backup.
  static void prepareBackupInput(Int8List rgb, Float32List target) {
    const plane = 640 * 640;
    for (int y = 0; y < 640; y++) {
      final row = (y * 512 ~/ 640) * 512;
      for (int x = 0; x < 640; x++) {
        final src = (row + x * 512 ~/ 640) * 3;
        final dst = y * 640 + x;
        target[dst] = (rgb[src] + 128) / 255;
        target[plane + dst] = (rgb[src + 1] + 128) / 255;
        target[2 * plane + dst] = (rgb[src + 2] + 128) / 255;
      }
    }
  }

  /// Gatekeeper: Spectral Road Surface Classifier (Road vs Non-Road).
  /// Rejects indoor scenes (white walls, doors, colorful carpets, wooden floors).
  Future<bool> checkRoadSurface(Float32List inputBuffer,
      {bool benchMode = false}) async {
    if (benchMode) return true; // Bench test bypasses road surface gate

    try {
      const int w = 640;
      int sampledPixels = 0;
      double totalSaturation = 0.0;
      double totalLuminance = 0.0;
      double sumLumSq = 0.0;

      // Sample pixels in lower road zone (Y from 280 to 600, X from 100 to 540)
      for (int y = 280; y < 600; y += 16) {
        for (int x = 100; x < 540; x += 16) {
          final int idx = (y * w + x) * 3;
          if (idx + 2 < inputBuffer.length) {
            final double r = inputBuffer[idx];
            final double g = inputBuffer[idx + 1];
            final double b = inputBuffer[idx + 2];

            final double maxC = max(r, max(g, b));
            final double minC = min(r, min(g, b));
            final double delta = maxC - minC;

            final double sat = maxC > 0.01 ? (delta / maxC) : 0.0;
            final double lum = 0.299 * r + 0.587 * g + 0.114 * b;

            totalSaturation += sat;
            totalLuminance += lum;
            sumLumSq += lum * lum;
            sampledPixels++;
          }
        }
      }

      if (sampledPixels > 0) {
        final double avgSat = totalSaturation / sampledPixels;
        final double avgLum = totalLuminance / sampledPixels;
        final double variance = (sumLumSq / sampledPixels) - (avgLum * avgLum);

        // 1. High saturation indicates colorful indoor objects, rugs, wood, flowers (avgSat > 0.26)
        if (avgSat > 0.26) {
          return false;
        }

        // 2. Very bright uniform surface indicates white door, ceiling, or interior wall (avgLum > 0.70)
        if (avgLum > 0.70) {
          return false;
        }

        // 3. Flat painted wall/surface with low texture variance (< 0.0020) and moderate/high brightness
        if (variance < 0.0020 && avgLum > 0.40) {
          return false;
        }

        // 4. Extreme darkness (< 0.05)
        if (avgLum < 0.05) {
          return false;
        }
      }
    } catch (_) {
      // On error allow pass
    }

    return true;
  }

  /// Fast Zero-Allocation Road Surface Classifier directly on [1, 512, 512, 3] Int8 buffer.
  Future<bool> checkRoadSurfaceInt8(Int8List inputBuffer,
      {bool benchMode = false}) async {
    if (benchMode) return true; // Bench test bypasses road surface gate

    try {
      const int w = 512;
      int sampledPixels = 0;
      double totalSaturation = 0.0;
      double totalLuminance = 0.0;
      double sumLumSq = 0.0;

      // Sample pixels in lower road zone of 512x512 (Y from 220 to 480 step 16, X from 80 to 432 step 16)
      for (int y = 220; y < 480; y += 16) {
        final int rowOffset = y * w * 3;
        for (int x = 80; x < 432; x += 16) {
          final int idx = rowOffset + x * 3;
          if (idx + 2 < inputBuffer.length) {
            final double r = (inputBuffer[idx] + 128) / 255.0;
            final double g = (inputBuffer[idx + 1] + 128) / 255.0;
            final double b = (inputBuffer[idx + 2] + 128) / 255.0;

            final double maxC = max(r, max(g, b));
            final double minC = min(r, min(g, b));
            final double delta = maxC - minC;

            final double sat = maxC > 0.01 ? (delta / maxC) : 0.0;
            final double lum = 0.299 * r + 0.587 * g + 0.114 * b;

            totalSaturation += sat;
            totalLuminance += lum;
            sumLumSq += lum * lum;
            sampledPixels++;
          }
        }
      }

      if (sampledPixels > 0) {
        final double avgSat = totalSaturation / sampledPixels;
        final double avgLum = totalLuminance / sampledPixels;
        final double variance = (sumLumSq / sampledPixels) - (avgLum * avgLum);

        // 1. High saturation indicates colorful indoor objects, rugs, wood, flowers (avgSat > 0.26)
        if (avgSat > 0.26) {
          return false;
        }

        // 2. Very bright uniform surface indicates white door, ceiling, or interior wall (avgLum > 0.70)
        if (avgLum > 0.70) {
          return false;
        }

        // 3. Flat painted wall/surface with low texture variance (< 0.0020) and moderate/high brightness
        if (variance < 0.0020 && avgLum > 0.40) {
          return false;
        }

        // 4. Extreme darkness (< 0.05)
        if (avgLum < 0.05) {
          return false;
        }
      }
    } catch (_) {}

    return true;
  }

  /// High-performance zero-allocation inference directly executing on [1, 512, 512, 3] Int8 tensor.
  Future<List<DetectionResult>> runInferenceInt8(
    Int8List inputTensor, {
    double confThreshold = 0.20,
    double iouThreshold = 0.35,
    double roadRoiTop = 0.20,
    bool benchMode = false,
  }) async {
    if (!_isInitialized) {
      await initialize();
    }

    if (_interpreter == null) {
      return [];
    }

    final effectiveRoiTop = benchMode ? 0.0 : roadRoiTop;
    final effectiveConf = confThreshold;

    if (usingBackup) {
      prepareBackupInput(inputTensor, _backupInput);
      _interpreter!.runForMultipleInputs(
          [_backupInput.buffer], {0: _backupOutput.buffer});
      return _parseFlatYoloOutput(
          _backupOutput, _outputShape, effectiveConf, iouThreshold,
          roadRoiTop: effectiveRoiTop);
    }
    // 1. Direct model invocation into pre-allocated output buffer (0 heap bytes allocated)
    _interpreter!.runForMultipleInputs(
        [inputTensor.buffer], {0: _reusableOutputBuffer.buffer});

    final int totalOutElements = _outputShape.reduce((a, b) => a * b);
    final double os = _outputScale;
    final int ozp = _outputZeroPoint;

    for (int i = 0; i < totalOutElements; i++) {
      _reusableDequantizedOutput[i] = (_reusableOutputBuffer[i] - ozp) * os;
    }

    // 2. Parse YOLO boxes
    return _parseFlatYoloOutput(
      _reusableDequantizedOutput,
      _outputShape,
      effectiveConf,
      iouThreshold,
      roadRoiTop: effectiveRoiTop,
    );
  }

  /// Parses flat YOLO tensor buffer [1, C, N] or [1, N, C] into bounding boxes and applies NMS.
  List<DetectionResult> _parseFlatYoloOutput(
    Float32List outputBuffer,
    List<int> outputShape,
    double confThreshold,
    double iouThreshold, {
    double roadRoiTop = 0.20,
  }) {
    final List<DetectionResult> candidates = [];
    final int dim1 =
        outputShape.length >= 2 ? outputShape[outputShape.length - 2] : 9;
    final int dim2 =
        outputShape.isNotEmpty ? outputShape[outputShape.length - 1] : 5376;

    // Detect Channels-First ([C, N] where C < N, e.g. [9, 5376]) vs Channels-Last ([N, C])
    final bool isChannelsFirst = dim1 < dim2;
    final int numChannels = isChannelsFirst ? dim1 : dim2;
    final int numPredictions = isChannelsFirst ? dim2 : dim1;
    final int numClasses = (numChannels - 4).clamp(1, 80);

    for (int i = 0; i < numPredictions; i++) {
      final double cx = isChannelsFirst
          ? outputBuffer[0 * numPredictions + i]
          : outputBuffer[i * numChannels + 0];
      final double cy = isChannelsFirst
          ? outputBuffer[1 * numPredictions + i]
          : outputBuffer[i * numChannels + 1];
      final double w = isChannelsFirst
          ? outputBuffer[2 * numPredictions + i]
          : outputBuffer[i * numChannels + 2];
      final double h = isChannelsFirst
          ? outputBuffer[3 * numPredictions + i]
          : outputBuffer[i * numChannels + 3];

      // Handle both normalized (0.0..1.0) and pixel-space (0.0..512.0 or 0.0..640.0) coordinates
      final double normCx = cx > 1.5 ? (cx / _modelInputW.toDouble()) : cx;
      final double normCy = cy > 1.5 ? (cy / _modelInputH.toDouble()) : cy;
      final double normW = w > 1.5 ? (w / _modelInputW.toDouble()) : w;
      final double normH = h > 1.5 ? (h / _modelInputH.toDouble()) : h;

      if (normW <= 0.01 || normH <= 0.01 || normW > 1.0 || normH > 1.0) {
        continue;
      }

      // Suppress detections outside Road Surface ROI (top zone is sky/horizon)
      if (normCy < roadRoiTop) {
        continue;
      }

      // Find highest class confidence among available damage classes
      double maxScore = -1.0;
      int bestClassId = -1;

      for (int c = 0; c < numClasses; c++) {
        final double score = isChannelsFirst
            ? outputBuffer[(4 + c) * numPredictions + i]
            : outputBuffer[i * numChannels + (4 + c)];
        if (score > maxScore) {
          maxScore = score;
          bestClassId = c;
        }
      }

      if (maxScore >= confThreshold && bestClassId >= 0) {
        final double left = (normCx - (normW / 2.0)).clamp(0.0, 1.0);
        final double top = (normCy - (normH / 2.0)).clamp(0.0, 1.0);
        final double right = (normCx + (normW / 2.0)).clamp(0.0, 1.0);
        final double bottom = (normCy + (normH / 2.0)).clamp(0.0, 1.0);

        final className = bestClassId < _labels.length
            ? _labels[bestClassId]
            : 'Defect #$bestClassId';

        candidates.add(
          DetectionResult(
            classId: bestClassId,
            className: className,
            confidence: maxScore,
            normalizedRect: Rect.fromLTRB(left, top, right, bottom),
          ),
        );
      }
    }

    if (candidates.isEmpty) return [];

    return NmsUtils.performNMS(
      candidates,
      iouThreshold: iouThreshold,
      confThreshold: confThreshold,
    );
  }

  void dispose() {
    _interpreter?.close();
    _interpreter = null;
    usingBackup = false;
    _isInitialized = false;
  }
}
