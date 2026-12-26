import 'dart:typed_data';
import 'package:camera/camera.dart';

/// Preprocessing utilities for decoding camera frames into normalized model input tensors.
class ImageProcessor {
  static const int inputWidth = 640;
  static const int inputHeight = 640;
  static const int channels = 3;

  static const int tensorWidth512 = 512;
  static const int tensorHeight512 = 512;

  /// Fast single-pass zero-allocation converter from CameraImage (YUV420 or BGRA8888)
  /// directly into target [1, 512, 512, 3] Int8 tensor using pure integer arithmetic.
  /// (r_0_255 - 128).clamp(-128, 127).
  static void cameraImageToInt8Tensor512(
      CameraImage image, Int8List outBuffer) {
    final int srcWidth = image.width;
    final int srcHeight = image.height;
    if (srcWidth <= 0 || srcHeight <= 0 || image.planes.isEmpty) return;
    if (outBuffer.length < tensorWidth512 * tensorHeight512 * 3) return;

    try {
      if (image.format.group == ImageFormatGroup.bgra8888) {
        final Plane plane = image.planes[0];
        final Uint8List bytes = plane.bytes;
        final int bytesLen = bytes.length;
        final int bytesPerRow = plane.bytesPerRow;

        for (int y = 0; y < tensorHeight512; y++) {
          final int srcY = (y * srcHeight) ~/ tensorHeight512;
          final int rowOffset = srcY * bytesPerRow;
          final int destRowOffset = y * tensorWidth512 * 3;

          for (int x = 0; x < tensorWidth512; x++) {
            final int srcX = (x * srcWidth) ~/ tensorWidth512;
            final int pixelIndex = rowOffset + (srcX * 4);

            if (pixelIndex + 2 < bytesLen) {
              final int b = bytes[pixelIndex];
              final int g = bytes[pixelIndex + 1];
              final int r = bytes[pixelIndex + 2];

              final int destIndex = destRowOffset + x * 3;
              outBuffer[destIndex] = (r - 128).clamp(-128, 127);
              outBuffer[destIndex + 1] = (g - 128).clamp(-128, 127);
              outBuffer[destIndex + 2] = (b - 128).clamp(-128, 127);
            }
          }
        }
        return;
      }

      // Android YUV420
      final Plane yPlane = image.planes[0];
      final Uint8List yBytes = yPlane.bytes;
      final int yLen = yBytes.length;
      final int yRowStride = yPlane.bytesPerRow;
      if (yLen == 0) return;

      if (image.planes.length >= 3) {
        // Standard Android 3-plane YUV420
        final Plane uPlane = image.planes[1];
        final Plane vPlane = image.planes[2];
        final Uint8List uBytes = uPlane.bytes;
        final Uint8List vBytes = vPlane.bytes;
        final int uLen = uBytes.length;
        final int vLen = vBytes.length;
        final int uvRowStride = uPlane.bytesPerRow;
        final int uvPixelStride = uPlane.bytesPerPixel ?? 1;

        for (int y = 0; y < tensorHeight512; y++) {
          final int srcY = (y * srcHeight) ~/ tensorHeight512;
          final int uvY = srcY >> 1;
          final int yRowOffset = srcY * yRowStride;
          final int uvRowOffset = uvY * uvRowStride;
          final int destRowOffset = y * tensorWidth512 * 3;

          for (int x = 0; x < tensorWidth512; x++) {
            final int srcX = (x * srcWidth) ~/ tensorWidth512;
            final int uvX = srcX >> 1;

            final int yIndex = (yRowOffset + srcX).clamp(0, yLen - 1);
            final int uvIndex = uvRowOffset + (uvX * uvPixelStride);
            final int safeUIndex = uvIndex.clamp(0, uLen - 1);
            final int safeVIndex = uvIndex.clamp(0, vLen - 1);

            final int yVal = yBytes[yIndex];
            final int uVal = (uLen > 0 && uvIndex < uLen && uvIndex >= 0)
                ? uBytes[safeUIndex]
                : 128;
            final int vVal = (vLen > 0 && uvIndex < vLen && uvIndex >= 0)
                ? vBytes[safeVIndex]
                : 128;

            final int c = yVal - 16;
            final int d = uVal - 128;
            final int e = vVal - 128;

            final int r = ((298 * c + 409 * e + 128) >> 8).clamp(0, 255);
            final int g =
                ((298 * c - 100 * d - 208 * e + 128) >> 8).clamp(0, 255);
            final int b = ((298 * c + 516 * d + 128) >> 8).clamp(0, 255);

            final int destIndex = destRowOffset + x * 3;
            outBuffer[destIndex] = (r - 128).clamp(-128, 127);
            outBuffer[destIndex + 1] = (g - 128).clamp(-128, 127);
            outBuffer[destIndex + 2] = (b - 128).clamp(-128, 127);
          }
        }
      } else if (image.planes.length == 2) {
        // Semi-planar NV12 / NV21
        final Plane uvPlane = image.planes[1];
        final Uint8List uvBytes = uvPlane.bytes;
        final int uvLen = uvBytes.length;
        final int uvRowStride = uvPlane.bytesPerRow;

        for (int y = 0; y < tensorHeight512; y++) {
          final int srcY = (y * srcHeight) ~/ tensorHeight512;
          final int uvY = srcY >> 1;
          final int yRowOffset = srcY * yRowStride;
          final int uvRowOffset = uvY * uvRowStride;
          final int destRowOffset = y * tensorWidth512 * 3;

          for (int x = 0; x < tensorWidth512; x++) {
            final int srcX = (x * srcWidth) ~/ tensorWidth512;
            final int uvX = srcX >> 1;

            final int yIndex = (yRowOffset + srcX).clamp(0, yLen - 1);
            final int uvIndex =
                (uvRowOffset + uvX * 2).clamp(0, uvLen > 1 ? uvLen - 2 : 0);

            final int yVal = yBytes[yIndex];
            final int uVal = uvLen > 1 ? uvBytes[uvIndex] : 128;
            final int vVal = uvLen > 1 ? uvBytes[uvIndex + 1] : 128;

            final int c = yVal - 16;
            final int d = uVal - 128;
            final int e = vVal - 128;

            final int r = ((298 * c + 409 * e + 128) >> 8).clamp(0, 255);
            final int g =
                ((298 * c - 100 * d - 208 * e + 128) >> 8).clamp(0, 255);
            final int b = ((298 * c + 516 * d + 128) >> 8).clamp(0, 255);

            final int destIndex = destRowOffset + x * 3;
            outBuffer[destIndex] = (r - 128).clamp(-128, 127);
            outBuffer[destIndex + 1] = (g - 128).clamp(-128, 127);
            outBuffer[destIndex + 2] = (b - 128).clamp(-128, 127);
          }
        }
      } else {
        // Single plane NV21 fallback
        final int uvStart = srcWidth * srcHeight;
        for (int y = 0; y < tensorHeight512; y++) {
          final int srcY = (y * srcHeight) ~/ tensorHeight512;
          final int uvY = srcY >> 1;
          final int yRowOffset = srcY * yRowStride;
          final int destRowOffset = y * tensorWidth512 * 3;

          for (int x = 0; x < tensorWidth512; x++) {
            final int srcX = (x * srcWidth) ~/ tensorWidth512;
            final int uvX = srcX >> 1;

            final int yIndex = (yRowOffset + srcX).clamp(0, yLen - 1);
            final int uvIndex = (uvStart + uvY * srcWidth + (uvX & ~1))
                .clamp(0, yLen > 1 ? yLen - 2 : 0);

            final int yVal = yBytes[yIndex];
            final int vVal = yLen > 1 ? yBytes[uvIndex] : 128;
            final int uVal = yLen > 1 ? yBytes[uvIndex + 1] : 128;

            final int c = yVal - 16;
            final int d = uVal - 128;
            final int e = vVal - 128;

            final int r = ((298 * c + 409 * e + 128) >> 8).clamp(0, 255);
            final int g =
                ((298 * c - 100 * d - 208 * e + 128) >> 8).clamp(0, 255);
            final int b = ((298 * c + 516 * d + 128) >> 8).clamp(0, 255);

            final int destIndex = destRowOffset + x * 3;
            outBuffer[destIndex] = (r - 128).clamp(-128, 127);
            outBuffer[destIndex + 1] = (g - 128).clamp(-128, 127);
            outBuffer[destIndex + 2] = (b - 128).clamp(-128, 127);
          }
        }
      }
    } catch (_) {}
  }

  /// Fast lens occlusion detection directly from [1, 512, 512, 3] Int8 buffer.
  /// Pure integer math, runs in < 0.05ms without any allocations.
  static bool isLensOccludedInt8(Int8List int8Buffer) {
    if (int8Buffer.length < tensorWidth512 * tensorHeight512 * 3) return false;
    int sumLum = 0;
    int sumLumSq = 0;
    int samples = 0;

    for (int y = 32; y < 480; y += 28) {
      final int rowOffset = y * tensorWidth512 * 3;
      for (int x = 32; x < 480; x += 28) {
        final int idx = rowOffset + x * 3;
        final int r = int8Buffer[idx] + 128;
        final int g = int8Buffer[idx + 1] + 128;
        final int b = int8Buffer[idx + 2] + 128;

        final int lum = (77 * r + 150 * g + 29 * b) >> 8;
        sumLum += lum;
        sumLumSq += lum * lum;
        samples++;
      }
    }

    if (samples == 0) return false;
    final double meanLum = sumLum / samples.toDouble();
    final double variance =
        (sumLumSq / samples.toDouble()) - (meanLum * meanLum);

    // Occlusion: very dark (meanLum < 16, i.e. ~0.06 of 255) or uniform flat blur (variance < 52 && meanLum < 102)
    return meanLum < 16.0 || (variance < 52.0 && meanLum < 102.0);
  }

  /// Converts RGBA bytes [512x512] directly to [1, 512, 512, 3] Int8 buffer.
  static void rgbaToInt8Tensor512(Uint8List rgbaBytes, Int8List outBuffer) {
    final int totalPixels = tensorWidth512 * tensorHeight512;
    if (rgbaBytes.length < totalPixels * 4 ||
        outBuffer.length < totalPixels * 3) {
      return;
    }

    int srcIdx = 0;
    int dstIdx = 0;
    for (int i = 0; i < totalPixels; i++) {
      final int r = rgbaBytes[srcIdx];
      final int g = rgbaBytes[srcIdx + 1];
      final int b = rgbaBytes[srcIdx + 2];
      srcIdx += 4;

      outBuffer[dstIdx++] = (r - 128).clamp(-128, 127);
      outBuffer[dstIdx++] = (g - 128).clamp(-128, 127);
      outBuffer[dstIdx++] = (b - 128).clamp(-128, 127);
    }
  }

  /// Converts a CameraImage (YUV420 or BGRA8888) into a normalized Float32List [1, 640, 640, 3].
  /// Fully hardened against Samsung semi-planar UV buffer bounds and single/multi-plane quirks.
  static Float32List cameraImageToFloat32Array(CameraImage image) {
    final Float32List float32Buffer =
        Float32List(inputWidth * inputHeight * channels);

    final int srcWidth = image.width;
    final int srcHeight = image.height;
    if (srcWidth <= 0 || srcHeight <= 0 || image.planes.isEmpty) {
      return float32Buffer;
    }

    try {
      // 1. Check if BGRA8888 (iOS)
      if (image.format.group == ImageFormatGroup.bgra8888) {
        final Plane plane = image.planes[0];
        final Uint8List bytes = plane.bytes;
        final int bytesLen = bytes.length;
        final int bytesPerRow = plane.bytesPerRow;

        for (int y = 0; y < inputHeight; y++) {
          final int srcY = (y * srcHeight) ~/ inputHeight;
          final int rowOffset = srcY * bytesPerRow;

          for (int x = 0; x < inputWidth; x++) {
            final int srcX = (x * srcWidth) ~/ inputWidth;
            final int pixelIndex = rowOffset + (srcX * 4);

            if (pixelIndex + 2 < bytesLen) {
              final int b = bytes[pixelIndex];
              final int g = bytes[pixelIndex + 1];
              final int r = bytes[pixelIndex + 2];

              final int destIndex = (y * inputWidth + x) * 3;
              float32Buffer[destIndex] = r / 255.0;
              float32Buffer[destIndex + 1] = g / 255.0;
              float32Buffer[destIndex + 2] = b / 255.0;
            }
          }
        }
        return float32Buffer;
      }

      // 2. Android YUV420 (semi-planar YUV_420_888, NV21, or multi-planar)
      final Plane yPlane = image.planes[0];
      final Uint8List yBytes = yPlane.bytes;
      final int yLen = yBytes.length;
      final int yRowStride = yPlane.bytesPerRow;

      if (yLen == 0) return float32Buffer;

      // Handle 3-plane YUV_420_888 (Standard Android)
      if (image.planes.length >= 3) {
        final Plane uPlane = image.planes[1];
        final Plane vPlane = image.planes[2];

        final Uint8List uBytes = uPlane.bytes;
        final Uint8List vBytes = vPlane.bytes;
        final int uLen = uBytes.length;
        final int vLen = vBytes.length;

        final int uvRowStride = uPlane.bytesPerRow;
        final int uvPixelStride = uPlane.bytesPerPixel ?? 1;

        for (int y = 0; y < inputHeight; y++) {
          final int srcY = (y * srcHeight) ~/ inputHeight;
          final int uvY = srcY >> 1;

          for (int x = 0; x < inputWidth; x++) {
            final int srcX = (x * srcWidth) ~/ inputWidth;
            final int uvX = srcX >> 1;

            final int yIndex = (srcY * yRowStride + srcX).clamp(0, yLen - 1);
            final int uvIndex = uvY * uvRowStride + (uvX * uvPixelStride);

            final int safeUIndex = uvIndex.clamp(0, uLen - 1);
            final int safeVIndex = uvIndex.clamp(0, vLen - 1);

            final int yVal = yBytes[yIndex];
            final int uVal = (uLen > 0 && uvIndex < uLen && uvIndex >= 0)
                ? uBytes[safeUIndex]
                : 128;
            final int vVal = (vLen > 0 && uvIndex < vLen && uvIndex >= 0)
                ? vBytes[safeVIndex]
                : 128;

            // ITU-R BT.601 color conversion
            final int c = yVal - 16;
            final int d = uVal - 128;
            final int e = vVal - 128;

            final int r = ((298 * c + 409 * e + 128) >> 8).clamp(0, 255);
            final int g =
                ((298 * c - 100 * d - 208 * e + 128) >> 8).clamp(0, 255);
            final int b = ((298 * c + 516 * d + 128) >> 8).clamp(0, 255);

            final int destIndex = (y * inputWidth + x) * 3;
            float32Buffer[destIndex] = r / 255.0;
            float32Buffer[destIndex + 1] = g / 255.0;
            float32Buffer[destIndex + 2] = b / 255.0;
          }
        }
      } else if (image.planes.length == 2) {
        // Semi-planar NV12 / NV21 (Y in plane 0, interleaved UV in plane 1)
        final Plane uvPlane = image.planes[1];
        final Uint8List uvBytes = uvPlane.bytes;
        final int uvLen = uvBytes.length;
        final int uvRowStride = uvPlane.bytesPerRow;

        for (int y = 0; y < inputHeight; y++) {
          final int srcY = (y * srcHeight) ~/ inputHeight;
          final int uvY = srcY >> 1;

          for (int x = 0; x < inputWidth; x++) {
            final int srcX = (x * srcWidth) ~/ inputWidth;
            final int uvX = srcX >> 1;

            final int yIndex = (srcY * yRowStride + srcX).clamp(0, yLen - 1);
            final int uvIndex = (uvY * uvRowStride + uvX * 2)
                .clamp(0, uvLen > 1 ? uvLen - 2 : 0);

            final int yVal = yBytes[yIndex];
            final int uVal = uvLen > 1 ? uvBytes[uvIndex] : 128;
            final int vVal = uvLen > 1 ? uvBytes[uvIndex + 1] : 128;

            final int c = yVal - 16;
            final int d = uVal - 128;
            final int e = vVal - 128;

            final int r = ((298 * c + 409 * e + 128) >> 8).clamp(0, 255);
            final int g =
                ((298 * c - 100 * d - 208 * e + 128) >> 8).clamp(0, 255);
            final int b = ((298 * c + 516 * d + 128) >> 8).clamp(0, 255);

            final int destIndex = (y * inputWidth + x) * 3;
            float32Buffer[destIndex] = r / 255.0;
            float32Buffer[destIndex + 1] = g / 255.0;
            float32Buffer[destIndex + 2] = b / 255.0;
          }
        }
      } else {
        // Single plane NV21 fallback
        final int uvStart = srcWidth * srcHeight;
        for (int y = 0; y < inputHeight; y++) {
          final int srcY = (y * srcHeight) ~/ inputHeight;
          final int uvY = srcY >> 1;

          for (int x = 0; x < inputWidth; x++) {
            final int srcX = (x * srcWidth) ~/ inputWidth;
            final int uvX = srcX >> 1;

            final int yIndex = (srcY * yRowStride + srcX).clamp(0, yLen - 1);
            final int uvIndex = (uvStart + uvY * srcWidth + (uvX & ~1))
                .clamp(0, yLen > 1 ? yLen - 2 : 0);

            final int yVal = yBytes[yIndex];
            final int vVal = yLen > 1 ? yBytes[uvIndex] : 128;
            final int uVal = yLen > 1 ? yBytes[uvIndex + 1] : 128;

            final int c = yVal - 16;
            final int d = uVal - 128;
            final int e = vVal - 128;

            final int r = ((298 * c + 409 * e + 128) >> 8).clamp(0, 255);
            final int g =
                ((298 * c - 100 * d - 208 * e + 128) >> 8).clamp(0, 255);
            final int b = ((298 * c + 516 * d + 128) >> 8).clamp(0, 255);

            final int destIndex = (y * inputWidth + x) * 3;
            float32Buffer[destIndex] = r / 255.0;
            float32Buffer[destIndex + 1] = g / 255.0;
            float32Buffer[destIndex + 2] = b / 255.0;
          }
        }
      }
    } catch (_) {
      // Fallback: return zeroed buffer rather than throwing RangeError
    }

    return float32Buffer;
  }

  /// Detects whether camera lens is blocked/occluded (e.g. hand/finger over lens or phone face down).
  /// Computes spatial mean and variance across sampled pixels in < 0.2ms.
  static bool isLensOccluded(Float32List rgbBuffer) {
    if (rgbBuffer.length < inputWidth * inputHeight * channels) return false;
    double sumLum = 0.0;
    double sumLumSq = 0.0;
    int samples = 0;

    // Sample 256 pixels across the 640x640 frame
    for (int y = 40; y < 600; y += 35) {
      for (int x = 40; x < 600; x += 35) {
        final int idx = (y * inputWidth + x) * channels;
        if (idx + 2 < rgbBuffer.length) {
          final double r = rgbBuffer[idx];
          final double g = rgbBuffer[idx + 1];
          final double b = rgbBuffer[idx + 2];
          final double lum = 0.299 * r + 0.587 * g + 0.114 * b;
          sumLum += lum;
          sumLumSq += lum * lum;
          samples++;
        }
      }
    }

    if (samples == 0) return false;
    final double meanLum = sumLum / samples;
    final double variance = (sumLumSq / samples) - (meanLum * meanLum);

    // Hand/finger over lens produces either deep darkness (<0.06) or uniform flat blur with near-zero texture variance
    return meanLum < 0.06 || (variance < 0.0008 && meanLum < 0.40);
  }
}
