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

    _ownedAudioTest('Unconfirmed detections (streak < 3) do not trigger alerts',
        (manager, player) async {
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

    _ownedAudioTest('Confirmed detections evaluate alerts without crashing',
        (manager, player) async {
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
    _ownedAudioWidgetTest('reset retires a delayed second haptic',
        (tester, manager, player) async {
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
    _ownedAudioWidgetTest('completion cancellation settles in the owner zone',
        (tester, manager, player) async {
      final stream = player.onPlayerComplete;
      expect(identical(stream, player.onPlayerComplete), isTrue);
      expect(stream.isBroadcast, isTrue);
      var firstEvents = 0;
      var secondEvents = 0;
      var thirdEvents = 0;
      final first = stream.listen((_) => firstEvents++);
      final second = stream.listen((_) => secondEvents++);
      player.emitUnattributedComplete();
      expect([firstEvents, secondEvents], [1, 1]);

      var firstCancelled = false;
      unawaited(first.cancel().then<void>((_) {
        firstCancelled = true;
      }));
      await tester.pump();
      expect(firstCancelled, isTrue);
      player.emitUnattributedComplete();
      expect([firstEvents, secondEvents], [1, 2]);

      final third = stream.listen((_) => thirdEvents++);
      player.emitUnattributedComplete();
      expect([firstEvents, secondEvents, thirdEvents], [1, 3, 1]);
      var secondCancelled = false;
      var thirdCancelled = false;
      unawaited(second.cancel().then<void>((_) {
        secondCancelled = true;
      }));
      unawaited(third.cancel().then<void>((_) {
        thirdCancelled = true;
      }));
      await tester.pump();
      expect([secondCancelled, thirdCancelled], [true, true]);
      player.emitUnattributedComplete();
      expect([firstEvents, secondEvents, thirdEvents], [1, 3, 1]);

      var closedEvents = 0;
      stream.listen((_) {}, onDone: () => closedEvents++);
      manager.dispose();
      await tester.pump();
      expect(closedEvents, 1);
      expect(player.disposal.isCompleted, isTrue);
      expect(player.disposed, isTrue);
    });

    _ownedAudioWidgetTest(
        'reset stops pending play before the next epoch chime',
        (tester, manager, player) async {
      final hold = Completer<void>();
      player.nextPlay = hold;
      await manager.evaluateAlerts(
        detections: [_criticalTrack()],
        currentSpeedKmh: 45,
      );
      await tester.pump();
      expect(player.calls, ['stop', 'play-start']);
      expect(player.sounding, isFalse);

      manager.reset();
      expect(player.calls, ['stop', 'play-start', 'stop']);
      manager.reset(); // Coalesce another reset while the same player drains.
      expect(player.calls, ['stop', 'play-start', 'stop']);
      await manager.evaluateAlerts(
        detections: [_criticalTrack()],
        currentSpeedKmh: 45,
      );
      await tester.pump();
      // The new epoch is reserved, but cannot dispatch until the old
      // play and its post-settlement stop both finish.
      expect(player.calls, ['stop', 'play-start', 'stop']);

      hold.complete();
      await tester.pump();
      expect(player.calls, [
        'stop',
        'play-start',
        'stop',
        'play-settled',
        'stop',
        'stop',
        'play-start',
        'play-settled',
      ]);
      expect(player.sounding, isTrue);
      await tester.pump();
      // There is no late stop aimed at the newer chime.
      expect(player.calls.last, 'play-settled');

      manager.reset();
      await tester.pump();
      expect(player.sounding, isFalse);
      manager.dispose();
      await tester.pump(const Duration(milliseconds: 150));
      expect(player.calls.last, 'dispose');
    });

    _ownedAudioWidgetTest(
        'dispose waits for pending play and stops captured player',
        (tester, manager, player) async {
      final hold = Completer<void>();
      player.nextPlay = hold;
      await manager.evaluateAlerts(
        detections: [_criticalTrack()],
        currentSpeedKmh: 45,
      );
      await tester.pump();
      manager.dispose();
      await tester.pump();
      expect(player.calls, ['stop', 'play-start', 'stop']);
      expect(player.disposed, isFalse);

      hold.complete();
      await tester.pump(const Duration(milliseconds: 150));
      expect(player.calls, [
        'stop',
        'play-start',
        'stop',
        'play-settled',
        'stop',
        'dispose',
      ]);
      expect(player.sounding, isFalse);
      expect(player.disposed, isTrue);
    });

    _ownedAudioWidgetTest('uncertain post-play stop blocks a new epoch chime',
        (tester, manager, player) async {
      final hold = Completer<void>();
      player.nextPlay = hold;
      await manager.evaluateAlerts(
        detections: [_criticalTrack()],
        currentSpeedKmh: 45,
      );
      await tester.pump();
      manager.reset();
      // The immediate stop was successful; fail the follow-up stop only.
      player.failNextStop = true;
      await manager.evaluateAlerts(
        detections: [_criticalTrack()],
        currentSpeedKmh: 45,
      );
      hold.complete();
      await tester.pump();
      expect(player.calls, [
        'stop',
        'play-start',
        'stop',
        'play-settled',
        'stop-failed',
      ]);
      // The held old play can have reached the platform. No claim of silence,
      // but no newer play is dispatched while retirement is uncertain.
      expect(player.sounding, isTrue);
      manager.dispose();
      await tester.pump(const Duration(milliseconds: 150));
      expect(player.sounding, isFalse);
      expect(player.calls.last, 'dispose');
    });
    _ownedAudioWidgetTest(
        'reset stops retained player after an unversioned completion',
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
      expect(
          player.calls, ['stop', 'play-start', 'play-settled', 'stop', 'stop']);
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
  ) body,
) {
  testWidgets(description, (tester) async {
    final player = _HeldAudioPlayer();
    final manager = AlertCooldownManager(player: player);
    manager.isMuted = false;
    try {
      await body(tester, manager, player);
    } finally {
      player.releasePending();
      manager.dispose();
      // One bounded fake-time pump retires the existing 120ms haptic timer
      // and all queued fake-player operations. No cross-zone await or retry.
      await tester.pump(const Duration(milliseconds: 150));
      expect(player.disposal.isCompleted, isTrue);
      expect(player.disposed, isTrue);
      expect(player.sounding, isFalse);
    }
  });
}

TrackedDetection _criticalTrack() => TrackedDetection(
      trackingId: 9,
      classId: 3,
      className: 'Pothole',
      confidence: 0.90,
      smoothedRect: const Rect.fromLTWH(0.2, 0.5, 0.2, 0.2),
      streak: 3,
    );

/// Broadcast-like fake stream with one real synchronous controller per
/// listener. Each cancellation returns an explicit Future in the listener's
/// current test zone instead of Dart's shared root-zone nullFuture.
class _ZoneOwnedCompletionStream<T> extends Stream<T> {
  final _active = <StreamController<T>>{};
  bool _closed = false;
  bool _emitting = false;
  Future<void>? _closeFuture;

  @override
  bool get isBroadcast => true;

  @override
  StreamSubscription<T> listen(
    void Function(T event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    late final StreamController<T> controller;
    controller = StreamController<T>(
      sync: true,
      onCancel: () {
        _active.remove(controller);
        return Future<void>.value();
      },
    );
    final subscription = controller.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
    if (_closed) {
      // Allocate the done receipt before a synchronous cancel/close can
      // switch StreamController.done to Dart's shared root-zone nullFuture.
      final done = controller.done;
      scheduleMicrotask(() => unawaited(_closeController(controller, done)));
    } else {
      _active.add(controller);
    }
    return subscription;
  }

  void emit(T event) {
    if (_closed || _emitting) {
      throw StateError('Synthetic completion stream unavailable');
    }
    _emitting = true;
    try {
      for (final controller in List.of(_active)) {
        if (_active.contains(controller)) {
          controller.add(event);
        }
      }
    } finally {
      _emitting = false;
    }
  }

  Future<void> _closeController(
    StreamController<T> controller,
    Future<void> done,
  ) async {
    // Preserve the exact preallocated controller receipt, and wait for its
    // actual onCancel/done settlement. Do not synthesize completion.
    if (!identical(controller.close(), done)) {
      throw StateError('Synthetic completion close receipt changed');
    }
    await done;
  }

  Future<void> close() {
    if (_emitting) {
      throw StateError('Synthetic completion stream is emitting');
    }
    final prior = _closeFuture;
    if (prior != null) return prior;
    _closed = true;
    return _closeFuture = Future.wait<void>(
      List.of(_active).map((controller) {
        final done = controller.done;
        return _closeController(controller, done);
      }),
    ).then<void>((_) {});
  }
}

/// Synthetic player. No asset reads, native audio calls or actual playback.
class _HeldAudioPlayer implements AudioPlayer {
  final calls = <String>[];
  final _completed = _ZoneOwnedCompletionStream<void>();
  final disposal = Completer<void>();
  Completer<void>? nextPlay;
  Completer<void>? _pendingPlay;
  bool failNextStop = false;
  bool sounding = false;
  bool disposed = false;

  @override
  Stream<void> get onPlayerComplete => _completed;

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

  void emitUnattributedComplete() => _completed.emit(null);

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
