import 'dart:async';

/// Local camera lifetime fence. A new foreground generation is not evidence
/// that a previous controller stopped or disposed successfully.
class CameraSourceLifetime {
  bool _foreground = true;
  bool _closed = false;
  bool _uncertain = false;
  int _generation = 0;
  Future<bool>? _pendingRetirement;

  int get generation => _generation;
  bool get foreground => _foreground;
  bool get retirementUncertain => _uncertain;

  bool isCurrent(int generation) =>
      !_closed && _foreground && !_uncertain && generation == _generation;

  bool canAcquire(int generation) =>
      isCurrent(generation) && _pendingRetirement == null;

  void pause() {
    _foreground = false;
    ++_generation;
  }

  void resume() {
    if (!_closed) _foreground = true;
  }

  void close() {
    _closed = true;
    pause();
  }

  /// Retire only the controller supplied by the caller. Both operations are
  /// attempted even if stopping fails. Any uncertainty permanently closes
  /// acquisition for this lifetime; a resume cannot clear it.
  Future<bool> retire({
    required Future<void> Function() stop,
    required Future<void> Function() dispose,
  }) {
    final previous = _pendingRetirement;
    final settled = Completer<bool>();
    final future = settled.future;
    // Fence is established before either platform callback is invoked.
    _pendingRetirement = future;
    unawaited(_settle(previous, settled, stop, dispose));
    return future;
  }

  Future<void> _settle(
    Future<bool>? previous,
    Completer<bool> settled,
    Future<void> Function() stop,
    Future<void> Function() dispose,
  ) async {
    if (previous != null) await previous;
    var successful = true;
    try {
      await stop();
    } catch (_) {
      successful = false;
      _uncertain = true;
    }
    try {
      await dispose();
    } catch (_) {
      successful = false;
      _uncertain = true;
    }
    if (identical(_pendingRetirement, settled.future)) {
      _pendingRetirement = null;
    }
    settled.complete(successful && !_uncertain);
  }

  /// Wait for all known outstanding retirements, including any queued
  /// retirement, and report false if ownership was ever uncertain.
  Future<bool> drain() async {
    while (_pendingRetirement != null) {
      await _pendingRetirement!;
    }
    return !_uncertain;
  }
}
