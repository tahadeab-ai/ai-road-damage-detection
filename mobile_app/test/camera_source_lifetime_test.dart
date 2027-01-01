import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:road_guard_mobile/core/lifecycle/camera_source_lifetime.dart';

void main() {
  test('resume waits for both old stop and disposal, then retires stale source',
      () async {
    final lifetime = CameraSourceLifetime();
    final old = lifetime.generation;
    final stopped = Completer<void>();
    final disposed = Completer<void>();
    final calls = <String>[];
    expect(lifetime.canAcquire(old), isTrue);
    lifetime.pause();
    final retiring = lifetime.retire(
      stop: () {
        calls.add('stop');
        return stopped.future;
      },
      dispose: () {
        calls.add('dispose');
        return disposed.future;
      },
    );
    lifetime.resume();
    final fresh = lifetime.generation;
    expect(fresh, isNot(old));
    expect(lifetime.canAcquire(fresh), isFalse);
    expect(lifetime.canAcquire(old), isFalse);
    expect(calls, ['stop']);
    stopped.complete();
    await pumpEventQueue();
    expect(calls, ['stop', 'dispose']);
    expect(lifetime.canAcquire(fresh), isFalse);
    disposed.complete();
    expect(await retiring, isTrue);
    expect(await lifetime.drain(), isTrue);
    expect(lifetime.canAcquire(fresh), isTrue);
    expect(lifetime.canAcquire(old), isFalse);
  });

  test('failed stop still attempts dispose and latches uncertainty', () async {
    final lifetime = CameraSourceLifetime();
    lifetime.pause();
    var disposeCalls = 0;
    expect(
        await lifetime.retire(
          stop: () async {
            throw StateError('synthetic stop');
          },
          dispose: () async {
            disposeCalls++;
          },
        ),
        isFalse);
    expect(disposeCalls, 1);
    lifetime.resume();
    expect(await lifetime.drain(), isFalse);
    expect(lifetime.retirementUncertain, isTrue);
    expect(lifetime.canAcquire(lifetime.generation), isFalse);
  });

  test('failed dispose permanently denies acquisition even on resume',
      () async {
    final lifetime = CameraSourceLifetime();
    var stopCalls = 0;
    expect(
        await lifetime.retire(
          stop: () async {
            stopCalls++;
          },
          dispose: () async {
            throw StateError('synthetic dispose');
          },
        ),
        isFalse);
    expect(stopCalls, 1);
    lifetime.pause();
    lifetime.resume();
    expect(await lifetime.drain(), isFalse);
    expect(lifetime.canAcquire(lifetime.generation), isFalse);
    expect(lifetime.isCurrent(lifetime.generation), isFalse);
  });

  test('queued retirements drain in order and cannot release another fence',
      () async {
    final lifetime = CameraSourceLifetime();
    final first = Completer<void>();
    final second = Completer<void>();
    final calls = <String>[];
    final retiring1 = lifetime.retire(
      stop: () {
        calls.add('stop1');
        return first.future;
      },
      dispose: () async {
        calls.add('dispose1');
      },
    );
    final retiring2 = lifetime.retire(
      stop: () {
        calls.add('stop2');
        return second.future;
      },
      dispose: () async {
        calls.add('dispose2');
      },
    );
    expect(calls, ['stop1']);
    first.complete();
    expect(await retiring1, isTrue);
    await pumpEventQueue();
    expect(calls, ['stop1', 'dispose1', 'stop2']);
    expect(lifetime.canAcquire(lifetime.generation), isFalse);
    second.complete();
    expect(await retiring2, isTrue);
    expect(await lifetime.drain(), isTrue);
    expect(calls, ['stop1', 'dispose1', 'stop2', 'dispose2']);
    expect(lifetime.canAcquire(lifetime.generation), isTrue);
  });

  test('close during pending retirement cannot be revived by a resume',
      () async {
    final lifetime = CameraSourceLifetime();
    final pending = Completer<void>();
    final retiring = lifetime.retire(
      stop: () => pending.future,
      dispose: () async {},
    );
    lifetime.close();
    lifetime.resume();
    expect(lifetime.canAcquire(lifetime.generation), isFalse);
    pending.complete();
    expect(await retiring, isTrue);
    expect(await lifetime.drain(), isTrue);
    expect(lifetime.foreground, isFalse);
    expect(lifetime.canAcquire(lifetime.generation), isFalse);
  });

  test('retirement fence exists before even synchronous callbacks begin',
      () async {
    final lifetime = CameraSourceLifetime();
    final generation = lifetime.generation;
    expect(lifetime.canAcquire(generation), isTrue);
    expect(
        await lifetime.retire(
          stop: () {
            expect(lifetime.canAcquire(generation), isFalse);
            return Future<void>.value();
          },
          dispose: () {
            expect(lifetime.canAcquire(generation), isFalse);
            return Future<void>.value();
          },
        ),
        isTrue);
    expect(lifetime.canAcquire(generation), isTrue);
  });
}
