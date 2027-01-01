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
    if (player != null) {
      _instance._audioPlayer = player;
    }
    return _instance;
  }
  AlertCooldownManager._internal();

  AudioPlayer? _audioPlayer;
  AudioPlayer get audioPlayer => _audioPlayer ??= AudioPlayer();

  final Map<int, DateTime> _lastAlertByClass = {};
  bool _isPlayingAudio = false;
  int _alertEpoch = 0;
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
          if (!isMuted && isMoving && !_isPlayingAudio) {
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

  Future<void> _playChime(int epoch) async {
    if (epoch != _alertEpoch) return;
    try {
      _isPlayingAudio = true;
      final player = audioPlayer;
      await player.stop();
      if (epoch != _alertEpoch) return;
      await player.play(AssetSource('sounds/alert_chime.wav'), volume: 0.85);
      if (epoch != _alertEpoch) return;
      unawaited(player.onPlayerComplete.first.then((_) {
        if (epoch == _alertEpoch) _isPlayingAudio = false;
      }).catchError((Object _) {
        if (epoch == _alertEpoch) _isPlayingAudio = false;
      }));
    } catch (_) {
      if (epoch == _alertEpoch) _isPlayingAudio = false;
    }
  }

  /// Resets cooldowns (e.g., when driving session stops).
  void reset() {
    ++_alertEpoch;
    _lastAlertByClass.clear();
    _isPlayingAudio = false;
  }

  void dispose() {
    reset();
    _audioPlayer?.dispose();
    _audioPlayer = null;
  }
}
