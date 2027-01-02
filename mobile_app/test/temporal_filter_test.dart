import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:road_guard_mobile/core/utils/temporal_filter.dart';
import 'package:road_guard_mobile/core/utils/nms_utils.dart';
import 'package:road_guard_mobile/features/detection/domain/models/detection_result.dart';

void main() {
  group('TemporalFilter Unit Tests', () {
    late TemporalFilter filter;

    setUp(() {
      filter = TemporalFilter(
        iouThreshold: 0.35,
        emaAlpha: 0.50,
        persistenceMs: 350,
        confirmationStreak: 3,
      );
    });

    test('Single frame detection initializes new candidate track', () {
      final initialDetections = [
        const DetectionResult(
          classId: 3,
          className: 'Pothole',
          confidence: 0.85,
          normalizedRect: Rect.fromLTWH(0.2, 0.4, 0.3, 0.2),
        ),
      ];

      final tracks = filter.processFrame(initialDetections);
      expect(tracks.length, equals(1));
      expect(tracks.first.trackingId, equals(1));
      expect(tracks.first.classId, equals(3));
      expect(tracks.first.streak, equals(1));
      expect(tracks.first.isConfirmed, isFalse);
      expect(tracks.first.opacity, equals(1.0));
    });

    test('Consecutive frame detections confirm hazard after 3 frames', () {
      final now = DateTime.now();

      // Frame 1
      filter.processFrame([
        const DetectionResult(
          classId: 3,
          className: 'Pothole',
          confidence: 0.80,
          normalizedRect: Rect.fromLTWH(0.2, 0.4, 0.3, 0.2),
        ),
      ], timestamp: now);

      expect(filter.activeTracked.first.isConfirmed, isFalse);

      // Frame 2
      filter.processFrame([
        const DetectionResult(
          classId: 3,
          className: 'Pothole',
          confidence: 0.82,
          normalizedRect: Rect.fromLTWH(0.21, 0.41, 0.3, 0.2),
        ),
      ], timestamp: now.add(const Duration(milliseconds: 33)));

      expect(filter.activeTracked.first.streak, equals(2));
      expect(filter.activeTracked.first.isConfirmed, isFalse);

      // Frame 3 (Confirmation Gate)
      filter.processFrame([
        const DetectionResult(
          classId: 3,
          className: 'Pothole',
          confidence: 0.85,
          normalizedRect: Rect.fromLTWH(0.20, 0.40, 0.3, 0.2),
        ),
      ], timestamp: now.add(const Duration(milliseconds: 66)));

      expect(filter.activeTracked.first.streak, equals(3));
      expect(filter.activeTracked.first.isConfirmed, isTrue);
      expect(filter.activeTracked.first.isCritical, isTrue);
    });

    // Both boxes survive the production 0.35 NMS cutoff but are close
    // enough for the existing dual association rule. A second box from
    // one frame must not advance a newly born track's hit count.
    const nearbyA = DetectionResult(
      classId: 3,
      className: 'Pothole',
      confidence: 0.90,
      normalizedRect: Rect.fromLTWH(0.20, 0.40, 0.20, 0.20),
    );
    const nearbyB = DetectionResult(
      classId: 3,
      className: 'Pothole',
      confidence: 0.80,
      normalizedRect: Rect.fromLTWH(0.32, 0.40, 0.20, 0.20),
    );

    test('same-frame nearby detections cannot confirm on the next frame', () {
      final now = DateTime.utc(2026, 1, 2);
      final pair = NmsUtils.performNMS(
        [nearbyA, nearbyB],
        iouThreshold: 0.35,
      );
      expect(pair.length, 2);
      final iou = NmsUtils.calculateIoU(
          nearbyA.normalizedRect, nearbyB.normalizedRect);
      expect(iou, closeTo(0.25, 0.0001));
      expect(iou, greaterThan(0.12));
      expect((nearbyA.normalizedRect.center -
              nearbyB.normalizedRect.center).distance, lessThan(0.22));

      final first = filter.processFrame(pair, timestamp: now);
      expect(first.map((track) => track.streak).toList(), [1, 1]);
      expect(first.every((track) => track.isCandidate), isTrue);
      final firstId = first.first.trackingId;

      final second = filter.processFrame([nearbyA],
          timestamp: now.add(const Duration(milliseconds: 33)));
      expect(second.singleWhere((track) => track.trackingId == firstId).streak,
          2);
      expect(second.any((track) => track.isConfirmed || track.isCritical),
          isFalse);

      final third = filter.processFrame([nearbyA],
          timestamp: now.add(const Duration(milliseconds: 66)));
      final confirmed = third.where((track) => track.isConfirmed).toList();
      expect(confirmed.length, 1);
      expect(confirmed.single.trackingId, firstId);
      expect(confirmed.single.streak, 3);
      expect(confirmed.single.isCritical, isTrue);
    });

    test('two persistent nearby defects retain distinct one-hit-per-frame tracks',
        () {
      final now = DateTime.utc(2026, 1, 2);
      final pair = NmsUtils.performNMS(
        [nearbyA, nearbyB],
        iouThreshold: 0.35,
      );
      expect(pair.length, 2);

      for (var frame = 0; frame < 3; frame++) {
        final tracks = filter.processFrame(pair,
            timestamp: now.add(Duration(milliseconds: 33 * frame)));
        expect(tracks.map((track) => track.trackingId).toList(), [1, 2]);
        expect(tracks.map((track) => track.streak).toList(),
            [frame + 1, frame + 1]);
        expect(tracks.every((track) => track.isConfirmed == (frame == 2)),
            isTrue);
      }
      expect(filter.activeTracked.every((track) => track.isCritical), isTrue);
    });

    test('EMA smoothing blends coordinates between consecutive frames', () {
      final now = DateTime.now();

      // Frame 1: left = 0.20
      filter.processFrame([
        const DetectionResult(
          classId: 1,
          className: 'Transverse Crack',
          confidence: 0.75,
          normalizedRect: Rect.fromLTWH(0.20, 0.50, 0.40, 0.10),
        ),
      ], timestamp: now);

      // Frame 2: left = 0.30, with emaAlpha = 0.50 -> expected left = 0.20 * 0.5 + 0.30 * 0.5 = 0.25
      filter.processFrame([
        const DetectionResult(
          classId: 1,
          className: 'Transverse Crack',
          confidence: 0.78,
          normalizedRect: Rect.fromLTWH(0.30, 0.50, 0.40, 0.10),
        ),
      ], timestamp: now.add(const Duration(milliseconds: 33)));

      final track = filter.activeTracked.first;
      expect(track.smoothedRect.left, closeTo(0.25, 0.001));
    });

    test(
        'Persistence buffer preserves tracks with decaying opacity on dropped frame',
        () {
      final now = DateTime.now();

      // Frame 1
      filter.processFrame([
        const DetectionResult(
          classId: 2,
          className: 'Alligator Crack',
          confidence: 0.70,
          normalizedRect: Rect.fromLTWH(0.3, 0.5, 0.2, 0.2),
        ),
      ], timestamp: now);

      // Frame 2: Dropped frame (empty detections) at +150ms
      final tracks = filter.processFrame([],
          timestamp: now.add(const Duration(milliseconds: 150)));
      expect(tracks.length, equals(1));
      expect(tracks.first.opacity, lessThan(1.0));
      expect(tracks.first.opacity, greaterThan(0.0));

      // Frame 3: Expired after persistenceMs (e.g. +400ms)
      final expiredTracks = filter.processFrame([],
          timestamp: now.add(const Duration(milliseconds: 400)));
      expect(expiredTracks, isEmpty);
    });
  });
}
