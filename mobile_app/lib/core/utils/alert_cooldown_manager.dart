import 'dart:async';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/services.dart';
import 'temporal_filter.dart';

/// Singleton Audio & Haptic Cooldown Manager.
/// Eliminates continuous chime looping and alert noise spam.
class AlertCooldownManager {
  static final AlertCooldownManager _instance =
      AlertCooldownManager._internal();
  factory AlertCooldownManager({AudioPlayer? player}) {
    // An injected player belongs to an isolated manager (e.g. a unit test).
    // Production calls without injection still share the singleton.
    return player == null ? _instance : AlertCooldownManager._internal(player);
  }
  AlertCooldownManager._internal([this._audioPlayer]);

  AudioPlayer? _audioPlayer;
  AudioPlayer get audioPlayer => _audioPlayer ??= AudioPlayer();

  final Map<int, DateTime> _lastAlertByClass = {};
  bool _isPlayingAudio = false;
  int _alertEpoch = 0;
  Future<void> _audioTail = Future<void>.value();
  _ChimeOwner? _chimeOwner;
  AudioPlayer? _retiringPlayer;
  // An uncertain native stop/disposal must not admit another chime.
  bool _audioBlocked = false;
  bool isMuted = false;

  static const Duration classCooldown = Duration(milliseconds: 5000);
  static const double minAlertSpeedKmh = 8.0;

  /// Toggles global audio alert mute.
  void toggleMute() {
    isMuted = !isMuted;
  }

  /// Evaluates confirmed detections and triggers appropriate sensory alerts.
  Future<void> evaluateAlerts({
    required List<TrackedDetection> detections,
    required double currentSpeedKmh,
    DateTime? timestamp,
  }) async {
    final now = timestamp ?? DateTime.now();
    final epoch = _alertEpoch;

    // 1. Movement Gate: Suppress audio alarms if vehicle is stationary or parking (< 8 km/h)
    final bool isMoving = currentSpeedKmh >= minAlertSpeedKmh;

    for (final track in detections) {
      // Must be confirmed across >= 3 frames to avoid transient sensor noise
      if (epoch != _alertEpoch) return;
      if (!track.isConfirmed) continue;

      final lastAlert = _lastAlertByClass[track.classId];
      final bool onCooldown =
          lastAlert != null && now.difference(lastAlert) < classCooldown;

      // Tier 1: Moderate confidence (0.50 - 0.69) -> Silent visual HUD + gentle haptic
      if (track.confidence >= 0.50 && track.confidence < 0.70) {
        if (!onCooldown) {
          _lastAlertByClass[track.classId] = now;
          unawaited(_safeHaptic(HapticFeedback.lightImpact));
        }
      }
      // Tier 2: High severity (>= 0.70 on critical hazard) -> Chime + double haptic
      else if (track.confidence >= 0.70 && track.isCritical) {
        if (!onCooldown) {
          _lastAlertByClass[track.classId] = now;

          // Double haptic pulse
          unawaited(_safeHaptic(HapticFeedback.heavyImpact));
          unawaited(
              Future<void>.delayed(const Duration(milliseconds: 120), () async {
            if (epoch == _alertEpoch) {
              await _safeHaptic(HapticFeedback.heavyImpact);
            }
          }));

          // Play sound if not muted, vehicle moving, and audio channel free
          if (!isMuted && isMoving && !_isPlayingAudio && !_audioBlocked) {
            unawaited(_playChime(epoch));
          }
        }
      }
    }
  }

  Future<void> _safeHaptic(Future<void> Function() dispatch) async {
    try {
      await dispatch();
    } catch (_) {}
  }

  bool _owns(_ChimeOwner owner) =>
      identical(_chimeOwner, owner) && owner.epoch == _alertEpoch;

  Future<void> _queueAudio(Future<void> Function() effect) {
    // No timeout can release a player whose native operation is unsettled.
    final next = _audioTail.then((_) async {
      try {
        await effect();
      } catch (_) {
        _audioBlocked = true;
      }
    });
    _audioTail = next;
    return next;
  }

  Future<bool> _stopSafely(AudioPlayer player) async {
    try {
      await player.stop();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _cancelComplete(_ChimeOwner owner) async {
    final subscription = owner.completion;
    owner.completion = null;
    try {
      await subscription?.cancel();
    } catch (_) {}
  }

  void _finishChime(_ChimeOwner owner) {
    if (!_owns(owner)) return;
    _chimeOwner = null;
    _isPlayingAudio = false;
    unawaited(_cancelComplete(owner));
  }

  Future<void> _stopFailedChime(_ChimeOwner owner) async {
    if (!_owns(owner)) return;
    final player = owner.player;
    if (player != null && !await _stopSafely(player)) {
      _audioBlocked = true;
    }
    _finishChime(owner);
  }

  Future<void> _playChime(int epoch) {
    if (epoch != _alertEpoch || _audioBlocked || _isPlayingAudio) {
      return Future<void>.value();
    }
    final owner = _ChimeOwner(epoch);
    _chimeOwner = owner;
    // Reserve before the first await, including while an old stop drains.
    _isPlayingAudio = true;
    return _queueAudio(() async {
      if (!_owns(owner) || _audioBlocked) {
        _finishChime(owner);
        return;
      }
      try {
        final player = audioPlayer;
        owner.player = player;
        if (!await _stopSafely(player)) {
          _audioBlocked = true;
          _finishChime(owner);
          return;
        }
        if (!_owns(owner)) return;
        // Subscribe before play so a short chime cannot complete unnoticed.
        owner.completion = player.onPlayerComplete.listen((_) {
          if (!_owns(owner)) return;
          owner.completed = true;
          if (owner.playSettled && !owner.failed) {
            _finishChime(owner);
          }
        }, onError: (Object _) {
          if (!_owns(owner) || owner.failed) return;
          owner.failed = true;
          if (owner.playSettled) {
            unawaited(_queueAudio(() => _stopFailedChime(owner)));
          }
        });
        await player.play(AssetSource('sounds/alert_chime.wav'), volume: 0.85);
        owner.playSettled = true;
        if (!_owns(owner)) return;
        if (owner.failed) {
          await _stopFailedChime(owner);
        } else if (owner.completed) {
          _finishChime(owner);
        }
      } catch (_) {
        await _stopFailedChime(owner);
      }
    });
  }

  /// Resets cooldowns (e.g., when driving session stops).
  void reset() {
    ++_alertEpoch;
    _lastAlertByClass.clear();
    final owner = _chimeOwner;
    _chimeOwner = null;
    _isPlayingAudio = false;
    final cancelled =
        owner == null ? Future<void>.value() : _cancelComplete(owner);
    // The SDK completion stream is not versioned. Even if it signaled a
    // completion, Stop must address the retained player, not trust the flag.
    final player = owner?.player ?? _audioPlayer;
    if (player == null || identical(_retiringPlayer, player)) {
      // No player yet, or this exact player already has an ordered retirement.
      unawaited(cancelled);
      return;
    }
    _retiringPlayer = player;
    // Request stop immediately: audioplayers synchronously changes its
    // desiredState before awaiting the platform. This can suppress a pending
    // resume, but cannot retract a resume already dispatched to the platform.
    final immediateStop = _stopSafely(player);
    unawaited(_queueAudio(() async {
      await cancelled;
      await immediateStop;
      // Reassert stop only on this captured player, after its old play
      // operation settles and before any newer queued chime can start.
      if (!await _stopSafely(player)) {
        _audioBlocked = true;
      }
      if (identical(_retiringPlayer, player)) {
        _retiringPlayer = null;
      }
    }));
  }

  void dispose() {
    reset();
    final player = _audioPlayer;
    _audioPlayer = null;
    if (player != null) {
      unawaited(_queueAudio(() async {
        try {
          await player.dispose();
          _audioBlocked = false;
        } catch (_) {
          _audioBlocked = true;
        }
      }));
    }
  }
}

class _ChimeOwner {
  _ChimeOwner(this.epoch);
  final int epoch;
  AudioPlayer? player;
  StreamSubscription<void>? completion;
  bool playSettled = false;
  bool completed = false;
  bool failed = false;
}
