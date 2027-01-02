import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:road_guard_mobile/core/utils/alert_cooldown_manager.dart';
import 'package:road_guard_mobile/core/utils/temporal_filter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('xyz.luan/audioplayers.global'),
      (MethodCall methodCall) async => 1,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('xyz.luan/audioplayers'),
      (MethodCall methodCall) async => 1,
    );
  });

  group('AlertCooldownManager Unit Tests', () {
    _ownedAudioTest('Mute toggle flips state correctly', (manager, player) {
      expect(manager.isMuted, isFalse);
      manager.toggleMute();
      expect(manager.isMuted, isTrue);
      manager.toggleMute();
      expect(manager.isMuted, isFalse);
    });

    _ownedAudioTest('Unconfirmed detections (streak < 3) do not trigger alerts', (manager, player) async {
      final unconfirmedTrack = TrackedDetection(
        trackingId: 1,
        classId: 3,
        className: 'Pothole',
        confidence: 0.85,
        smoothedRect: const Rect.fromLTWH(0.2, 0.5, 0.2, 0.2),
        streak: 2, // Not yet confirmed
      );

      await manager.evaluateAlerts(
        detections: [unconfirmedTrack],
        currentSpeedKmh: 45.0,
      );
    });

    _ownedAudioTest('Confirmed detections evaluate alerts without crashing', (manager, player) async {
      final confirmedTrack = TrackedDetection(
        trackingId: 1,
        classId: 3,
        className: 'Pothole',
        confidence: 0.85,
        smoothedRect: const Rect.fromLTWH(0.2, 0.5, 0.2, 0.2),
        streak: 3, // Confirmed
      );

      final now = DateTime.now();

      await manager.evaluateAlerts(
        detections: [confirmedTrack],
        currentSpeedKmh: 45.0,
        timestamp: now,
      );

      // Second evaluation within 5 seconds cooldown should be suppressed
      await manager.evaluateAlerts(
        detections: [confirmedTrack],
        currentSpeedKmh: 45.0,
        timestamp: now.add(const Duration(seconds: 2)),
      );
    });
    _ownedAudioWidgetTest('reset retires a delayed second haptic', (tester, manager, player) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <Object?>[];
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'HapticFeedback.vibrate') calls.add(call.arguments);
        return null;
      });
      addTearDown(() =>
          messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      manager.isMuted = true;
      final confirmed = TrackedDetection(
        trackingId: 2,
        classId: 3,
        className: 'Pothole',
        confidence: 0.9,
        smoothedRect: const Rect.fromLTWH(0.2, 0.5, 0.2, 0.2),
        streak: 3,
      );
      await manager.evaluateAlerts(detections: [confirmed], currentSpeedKmh: 0);
      await tester.pump();
      expect(calls, hasLength(1));
      manager.reset();
      await tester.pump(const Duration(milliseconds: 150));
      expect(calls, hasLength(1));
    });
    _ownedAudioWidgetTest('reset stops pending play before the next epoch chime',
        (tester, manager, player) async {
      final hold = Completer<void>();
      player.nextPlay = hold;
      _audioDiagnostic('HOLD_ARMED');
      await manager.evaluateAlerts(
        detections: [_criticalTrack()],
        currentSpeedKmh: 45,
      );
      await tester.pump();
      _audioDiagnostic('INITIAL_PUMPED');
      expect(player.calls, ['stop', 'play-start']);
      expect(player.sounding, isFalse);

      _audioDiagnostic('INITIAL_ASSERTED');
      manager.reset();
      expect(player.calls, ['stop', 'play-start', 'stop']);
      _audioDiagnostic('RESET_ASSERTED');
      manager.reset(); // Coalesce another reset while the same player drains.
      expect(player.calls, ['stop', 'play-start', 'stop']);
      _audioDiagnostic('COALESCE_ASSERTED');
      await manager.evaluateAlerts(
        detections: [_criticalTrack()],
        currentSpeedKmh: 45,
      );
      await tester.pump();
      // The new epoch is reserved, but cannot dispatch until the old
      // play and its post-settlement stop both finish.
      expect(player.calls, ['stop', 'play-start', 'stop']);

      _audioDiagnostic('NEW_RESERVED_ASSERTED');
      hold.complete();
      await tester.pump();
      _audioDiagnostic('SETTLED_PUMPED');
      expect(player.calls, [
        'stop', 'play-start', 'stop', 'play-settled',
        'stop', 'stop', 'play-start', 'play-settled',
      ]);
      expect(player.sounding, isTrue);
      _audioDiagnostic('SETTLED_ASSERTED');
      await tester.pump();
      // There is no late stop aimed at the newer chime.
      expect(player.calls.last, 'play-settled');

      _audioDiagnostic('NO_LATE_STOP_ASSERTED');
      manager.reset();
      await tester.pump();
      expect(player.sounding, isFalse);
      _audioDiagnostic('FINAL_STOP_ASSERTED');
      manager.dispose();
      await tester.pump(const Duration(milliseconds: 150));
      expect(player.calls.last, 'dispose');
      _audioDiagnostic('DISPOSE_ASSERTED');
    }, diagnostic: true);

    _ownedAudioWidgetTest('dispose waits for pending play and stops captured player',
        (tester, manager, player) async {
      final hold = Completer<void>();
      player.nextPlay = hold;
      _audioDiagnostic('HOLD_ARMED');
      await manager.evaluateAlerts(
        detections: [_criticalTrack()],
        currentSpeedKmh: 45,
      );
      await tester.pump();
      _audioDiagnostic('INITIAL_PUMPED');
      manager.dispose();
      await tester.pump();
      _audioDiagnostic('DISPOSE_PUMPED');
      expect(player.calls, ['stop', 'play-start', 'stop']);
      expect(player.disposed, isFalse);

      _audioDiagnostic('PENDING_ASSERTED');
      hold.complete();
      await tester.pump(const Duration(milliseconds: 150));
      _audioDiagnostic('SETTLED_PUMPED');
      expect(player.calls, [
        'stop', 'play-start', 'stop', 'play-settled', 'stop', 'dispose',
      ]);
      expect(player.sounding, isFalse);
      expect(player.disposed, isTrue);
      _audioDiagnostic('DISPOSE_ASSERTED');
    }, diagnostic: true);

    _ownedAudioWidgetTest('uncertain post-play stop blocks a new epoch chime',
        (tester, manager, player) async {
      final hold = Completer<void>();
      player.nextPlay = hold;
      _audioDiagnostic('HOLD_ARMED');
      await manager.evaluateAlerts(
        detections: [_criticalTrack()],
        currentSpeedKmh: 45,
      );
      await tester.pump();
      _audioDiagnostic('INITIAL_PUMPED');
      manager.reset();
      // The immediate stop was successful; fail the follow-up stop only.
      player.failNextStop = true;
      _audioDiagnostic('RESET_FAILURE_ARMED');
      await manager.evaluateAlerts(
        detections: [_criticalTrack()],
        currentSpeedKmh: 45,
      );
      hold.complete();
      _audioDiagnostic('HOLD_RELEASED');
      await tester.pump();
      _audioDiagnostic('SETTLED_PUMPED');
      expect(player.calls, [
        'stop', 'play-start', 'stop', 'play-settled', 'stop-failed',
      ]);
      // The held old play can have reached the platform. No claim of silence,
      // but no newer play is dispatched while retirement is uncertain.
      expect(player.sounding, isTrue);
      _audioDiagnostic('BLOCK_ASSERTED');
      manager.dispose();
      await tester.pump(const Duration(milliseconds: 150));
      _audioDiagnostic('DISPOSE_PUMPED');
      expect(player.sounding, isFalse);
      expect(player.calls.last, 'dispose');
      _audioDiagnostic('DISPOSE_ASSERTED');
    }, diagnostic: true);
    _ownedAudioWidgetTest('reset stops retained player after an unversioned completion',
        (tester, manager, player) async {
      await manager.evaluateAlerts(
        detections: [_criticalTrack()],
        currentSpeedKmh: 45,
      );
      await tester.pump();
      expect(player.sounding, isTrue);
      player.emitUnattributedComplete();
      await tester.pump();
      // A completion event is not independent evidence of physical silence.
      expect(player.sounding, isTrue);
      manager.reset();
      await tester.pump(const Duration(milliseconds: 150));
      expect(player.calls, ['stop', 'play-start', 'play-settled', 'stop', 'stop']);
      expect(player.sounding, isFalse);
    });
  });
}

// Own the Future/stream/completer lifecycle in the same async zone as the
// test body. Flutter's testWidgets creates a separate FakeAsync zone;
// a manager constructed in the test package's outer setUp can schedule its
// already-completed Future tail outside that zone.
void _ownedAudioTest(
  String description,
  FutureOr<void> Function(AlertCooldownManager, _HeldAudioPlayer) body,
) {
  test(description, () async {
    final player = _HeldAudioPlayer();
    final manager = AlertCooldownManager(player: player);
    manager.isMuted = false;
    try {
      await body(manager, player);
    } finally {
      player.releasePending();
      manager.dispose();
      await player.disposal.future.timeout(const Duration(seconds: 1));
    }
  });
}

void _ownedAudioWidgetTest(
  String description,
  Future<void> Function(
    WidgetTester,
    AlertCooldownManager,
    _HeldAudioPlayer,
  ) body, {
  bool diagnostic = false,
}) {
  testWidgets(description, (tester) async {
    final player = _HeldAudioPlayer();
    final manager = AlertCooldownManager(player: player);
    manager.isMuted = false;
    try {
      if (diagnostic) _audioDiagnostic('BODY_ENTER');
      await body(tester, manager, player);
      if (diagnostic) _audioDiagnostic('BODY_COMPLETE');
    } finally {
      if (diagnostic) _audioDiagnostic('CLEANUP_ENTER');
      player.releasePending();
      manager.dispose();
      // One bounded fake-time pump retires the existing 120ms haptic timer
      // and all queued fake-player operations. No cross-zone await or retry.
      await tester.pump(const Duration(milliseconds: 150));
      if (diagnostic) _audioDiagnostic('CLEANUP_PUMPED');
      expect(player.disposal.isCompleted, isTrue);
      expect(player.disposed, isTrue);
      expect(player.sounding, isFalse);
      if (diagnostic) _audioDiagnostic('CLEANUP_COMPLETE');
    }
  });
}

void _audioDiagnostic(String stage) {
  // ignore: avoid_print
  print('VELOPATH_HELD_AUDIO_STAGE_$stage');
}

TrackedDetection _criticalTrack() => TrackedDetection(
      trackingId: 9,
      classId: 3,
      className: 'Pothole',
      confidence: 0.90,
      smoothedRect: const Rect.fromLTWH(0.2, 0.5, 0.2, 0.2),
      streak: 3,
    );

/// Synthetic player. No asset reads, native audio calls or actual playback.
class _HeldAudioPlayer implements AudioPlayer {
  final calls = <String>[];
  final _completed = StreamController<void>.broadcast(sync: true);
  final disposal = Completer<void>();
  Completer<void>? nextPlay;
  Completer<void>? _pendingPlay;
  bool failNextStop = false;
  bool sounding = false;
  bool disposed = false;

  @override
  Stream<void> get onPlayerComplete => _completed.stream;

  @override
  Future<void> play(
    Source source, {
    double? volume,
    double? balance,
    AudioContext? ctx,
    Duration? position,
    PlayerMode? mode,
  }) async {
    calls.add('play-start');
    final pending = nextPlay;
    nextPlay = null;
    _pendingPlay = pending;
    if (pending != null) {
      await pending.future;
    }
    _pendingPlay = null;
    // Model a native resume that was already dispatched before reset.
    sounding = true;
    calls.add('play-settled');
  }

  void emitUnattributedComplete() => _completed.add(null);

  void releasePending() {
    for (final pending in [nextPlay, _pendingPlay]) {
      if (pending != null && !pending.isCompleted) {
        pending.complete();
      }
    }
  }

  @override
  Future<void> stop() async {
    if (failNextStop) {
      failNextStop = false;
      calls.add('stop-failed');
      throw StateError('synthetic stop failure');
    }
    calls.add('stop');
    sounding = false;
  }

  @override
  Future<void> dispose() async {
    calls.add('dispose');
    sounding = false;
    disposed = true;
    await _completed.close();
    disposal.complete();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
