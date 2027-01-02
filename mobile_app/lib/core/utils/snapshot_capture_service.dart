import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import '../../features/detection/domain/models/detection_result.dart';

/// Best-effort evidence from complete camera RGB tensors only.
/// An empty path means no usable snapshot was captured. Never synthesize
/// a replacement image when rendering or saving the actual frame fails.
class SnapshotCaptureService {
  static const int imageWidth = 640;
  static const int imageHeight = 640;
  static const int _int8Width = 512;
  static const int _int8Height = 512;

  static Future<String> captureHazardSnapshotFromInt8({
    required Int8List int8Buffer,
    required DetectionResult detection,
  }) =>
      _capture(int8Buffer, detection, getApplicationDocumentsDirectory);

  static Future<String> captureHazardSnapshot({
    required Float32List rgbBuffer,
    required DetectionResult detection,
  }) =>
      _capture(rgbBuffer, detection, getApplicationDocumentsDirectory);

  /// Isolated fixtures may supply an owned temporary documents directory and
  /// simulate a renderer failure. Production uses the real directory and
  /// the same default camera-pixel renderer.
  @visibleForTesting
  static Future<String> captureForTesting({
    required TypedData pixels,
    required DetectionResult detection,
    required Future<Directory> Function() documentsDirectory,
    Future<String?> Function(Map<String, dynamic>)? render,
  }) =>
      _capture(pixels, detection, documentsDirectory, render: render);

  static Future<String> _capture(
    TypedData pixels,
    DetectionResult detection,
    Future<Directory> Function() documentsDirectory, {
    Future<String?> Function(Map<String, dynamic>)? render,
  }) async {
    try {
      final isInt8 = pixels is Int8List;
      final width = isInt8 ? _int8Width : imageWidth;
      final height = isInt8 ? _int8Height : imageHeight;
      final normRect = detection.normalizedRect;
      if (_pixelBounds(width, height, normRect.left, normRect.top,
              normRect.right, normRect.bottom) ==
          null) {
        return '';
      }

      // Validate lengths before copying or creating any files. Take the
      // copy before the first await so the renderer receives this frame.
      final TypedData bufferCopy;
      if (pixels is Int8List) {
        if (pixels.length != width * height * 3) return '';
        bufferCopy = Int8List.fromList(pixels);
      } else if (pixels is Float32List) {
        if (pixels.length != width * height * 3) return '';
        final normalized = Float32List.fromList(pixels);
        if (normalized
            .any((value) => !value.isFinite || value < 0.0 || value > 1.0)) {
          return '';
        }
        bufferCopy = normalized;
      } else {
        return '';
      }

      final appDir = await documentsDirectory();
      final hazardsDir = Directory('${appDir.path}/hazards');
      if (!await hazardsDir.exists()) {
        await hazardsDir.create(recursive: true);
      }

      final fileName =
          'hazard_${DateTime.now().millisecondsSinceEpoch}_${detection.classId}.jpg';
      final filePath = '${hazardsDir.path}/$fileName';
      final params = <String, dynamic>{
        'buffer': bufferCopy,
        'left': normRect.left,
        'top': normRect.top,
        'right': normRect.right,
        'bottom': normRect.bottom,
        'classId': detection.classId,
        'confidence': detection.confidence,
        'outputPath': filePath,
      };

      final savedPath = render != null
          ? await render(params)
          : isInt8
              ? await compute(_renderAndEncodeInt8Snapshot, params)
              : await compute(_renderAndEncodeSnapshot, params);
      if (savedPath == filePath) {
        final savedFile = File(filePath);
        if (savedFile.existsSync() && savedFile.lengthSync() > 0) {
          return filePath;
        }
      }
    } catch (_) {
      debugPrint('[SnapshotCaptureService] Camera snapshot unavailable');
    }
    return '';
  }

  static (int, int, int, int)? _pixelBounds(int width, int height, double left,
      double top, double right, double bottom) {
    if (!left.isFinite ||
        !top.isFinite ||
        !right.isFinite ||
        !bottom.isFinite ||
        right <= left ||
        bottom <= top) {
      return null;
    }
    // Confirmed tracks can extend slightly beyond the visible frame. Keep
    // the existing clipping behavior for a visible, nondegenerate box.
    int pixel(double value, int size) =>
        (value.clamp(0.0, 1.0) * size).clamp(0, size - 1).toInt();
    final x1 = pixel(left, width);
    final y1 = pixel(top, height);
    final x2 = pixel(right, width);
    final y2 = pixel(bottom, height);
    if (x2 <= x1 || y2 <= y1) return null;
    return (x1, y1, x2, y2);
  }

  static String? _renderAndEncodeInt8Snapshot(Map<String, dynamic> params) {
    try {
      final Int8List buffer = params['buffer'] as Int8List;
      final double left = params['left'] as double;
      final double top = params['top'] as double;
      final double right = params['right'] as double;
      final double bottom = params['bottom'] as double;
      final int classId = params['classId'] as int;
      final String outputPath = params['outputPath'] as String;

      const int w = _int8Width;
      const int h = _int8Height;
      final bounds = _pixelBounds(w, h, left, top, right, bottom);
      if (buffer.length != w * h * 3 || bounds == null) return null;
      final (x1, y1, x2, y2) = bounds;
      final image = img.Image(width: w, height: h);

      final int totalPixels = w * h;
      for (int i = 0; i < totalPixels; i++) {
        final int y = i ~/ w;
        final int x = i % w;
        final int idx = i * 3;
        final int r = buffer[idx] + 128;
        final int g = buffer[idx + 1] + 128;
        final int b = buffer[idx + 2] + 128;
        image.setPixelRgb(x, y, r, g, b);
      }

      img.ColorRgba8 boxColor;
      switch (classId) {
        case 0:
          boxColor = img.ColorRgba8(0, 242, 254, 255);
          break;
        case 1:
          boxColor = img.ColorRgba8(249, 115, 22, 255);
          break;
        case 2:
          boxColor = img.ColorRgba8(245, 158, 11, 255);
          break;
        case 3:
        default:
          boxColor = img.ColorRgba8(239, 68, 68, 255);
          break;
      }

      img.drawRect(image,
          x1: x1, y1: y1, x2: x2, y2: y2, color: boxColor, thickness: 3);

      final jpegBytes = img.encodeJpg(image, quality: 85);
      File(outputPath).writeAsBytesSync(jpegBytes);
      return outputPath;
    } catch (_) {
      return null;
    }
  }

  /// Background isolate function to build image, draw bounding box, and encode JPEG.
  static String? _renderAndEncodeSnapshot(Map<String, dynamic> params) {
    try {
      final Float32List buffer = params['buffer'] as Float32List;
      final double left = params['left'] as double;
      final double top = params['top'] as double;
      final double right = params['right'] as double;
      final double bottom = params['bottom'] as double;
      final int classId = params['classId'] as int;
      final String outputPath = params['outputPath'] as String;

      final bounds =
          _pixelBounds(imageWidth, imageHeight, left, top, right, bottom);
      if (buffer.length != imageWidth * imageHeight * 3 || bounds == null) {
        return null;
      }
      final (x1, y1, x2, y2) = bounds;
      final image = img.Image(width: imageWidth, height: imageHeight);

      // Populate pixels from normalized Float32 RGB buffer
      final int totalPixels = imageWidth * imageHeight;
      for (int i = 0; i < totalPixels; i++) {
        final int y = i ~/ imageWidth;
        final int x = i % imageWidth;
        final int idx = i * 3;
        final int r = (buffer[idx] * 255.0).clamp(0.0, 255.0).toInt();
        final int g = (buffer[idx + 1] * 255.0).clamp(0.0, 255.0).toInt();
        final int b = (buffer[idx + 2] * 255.0).clamp(0.0, 255.0).toInt();
        image.setPixelRgb(x, y, r, g, b);
      }

      // Determine bounding box color
      // 0: Cyan, 1: Orange, 2: Amber, 3: Red
      img.ColorRgba8 boxColor;
      switch (classId) {
        case 0:
          boxColor = img.ColorRgba8(0, 242, 254, 255); // Cyan
          break;
        case 1:
          boxColor = img.ColorRgba8(249, 115, 22, 255); // Orange
          break;
        case 2:
          boxColor = img.ColorRgba8(245, 158, 11, 255); // Amber
          break;
        case 3:
          boxColor = img.ColorRgba8(239, 68, 68, 255); // Red Pothole
          break;
        default:
          boxColor = img.ColorRgba8(255, 255, 255, 255);
      }

      // Render prominent bounding box on raster image
      img.drawRect(
        image,
        x1: x1,
        y1: y1,
        x2: x2,
        y2: y2,
        color: boxColor,
        thickness: 4,
      );

      // Render solid header badge on top border of box
      final int badgeY1 = (y1 - 18).clamp(0, imageHeight - 1);
      final int badgeX2 = (x1 + 120).clamp(0, imageWidth - 1);
      img.fillRect(
        image,
        x1: x1,
        y1: badgeY1,
        x2: badgeX2,
        y2: y1,
        color: boxColor,
      );

      // Encode as JPEG with 85% quality
      final jpegBytes = img.encodeJpg(image, quality: 85);
      File(outputPath).writeAsBytesSync(jpegBytes);
      return outputPath;
    } catch (_) {
      return null;
    }
  }
}
