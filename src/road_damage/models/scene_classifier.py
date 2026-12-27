#!/usr/bin/env python3
"""
RoadGuard AI V1.1 — Scene Classifier & Temporal Hysteresis Engine
Pre-filters camera frames before YOLO damage detection to prevent false alarms
on indoor walls, floors, ceilings, furniture, and non-road scenes.
"""

from enum import Enum
import math
from typing import Any

import numpy as np


class SceneState(Enum):
    CHECKING = "checking_scene"
    ROAD = "road_detected"
    NON_ROAD = "road_not_detected"
    UNCERTAIN = "uncertain"


class SceneClassifier:
    """
    Lightweight scene classifier wrapper with temporal hysteresis and periodic execution.
    Target Model: MobileNetV3-Small (Binary: 0=ROAD, 1=NON_ROAD).
    """

    def __init__(
        self,
        periodic_interval: int = 5,
        road_threshold: float = 0.65,
        non_road_threshold: float = 0.70,
        hysteresis_frames: int = 3,
    ):
        if isinstance(periodic_interval, bool) or periodic_interval < 1:
            raise ValueError(f"periodic_interval must be >= 1, got {periodic_interval!r}")
        if isinstance(hysteresis_frames, bool) or hysteresis_frames < 1:
            raise ValueError(f"hysteresis_frames must be >= 1, got {hysteresis_frames!r}")
        if not math.isfinite(road_threshold) or not (0.0 <= road_threshold <= 1.0):
            raise ValueError(f"road_threshold must be in [0, 1], got {road_threshold!r}")
        if not math.isfinite(non_road_threshold) or not (0.0 <= non_road_threshold <= 1.0):
            raise ValueError(f"non_road_threshold must be in [0, 1], got {non_road_threshold!r}")

        self.periodic_interval = periodic_interval
        self.road_threshold = road_threshold
        self.non_road_threshold = non_road_threshold
        self.hysteresis_frames = hysteresis_frames

        self.current_state = SceneState.CHECKING
        self.frame_counter = 0
        self.last_road_prob = 1.0

        self._consecutive_road_votes = 0
        self._consecutive_non_road_votes = 0

    def evaluate_frame(
        self,
        frame_rgb: np.ndarray | None = None,
        mock_road_prob: float | None = None,
    ) -> dict[str, Any]:
        """
        Evaluates current camera frame.
        Can receive raw RGB/grayscale/RGBA image or explicit probability for unit testing.
        """
        self.frame_counter += 1

        if (self.frame_counter % self.periodic_interval != 0) and self.current_state != SceneState.CHECKING:
            return {
                "state": self.current_state,
                "is_road": self.current_state == SceneState.ROAD,
                "road_prob": self.last_road_prob,
                "skipped_inference": True,
            }

        if mock_road_prob is not None:
            prob_val = float(mock_road_prob)
            if not math.isfinite(prob_val):
                raise ValueError(f"mock_road_prob must be finite, got {mock_road_prob!r}")
            road_prob = float(np.clip(prob_val, 0.0, 1.0))
        elif frame_rgb is not None:
            road_prob = self._infer_heuristic_or_model(frame_rgb)
        else:
            road_prob = self.last_road_prob

        self.last_road_prob = road_prob

        if road_prob >= self.road_threshold:
            self._consecutive_road_votes += 1
            self._consecutive_non_road_votes = 0
        elif road_prob <= (1.0 - self.non_road_threshold):
            self._consecutive_non_road_votes += 1
            self._consecutive_road_votes = 0
        else:
            self._consecutive_road_votes = max(0, self._consecutive_road_votes - 1)
            self._consecutive_non_road_votes = max(0, self._consecutive_non_road_votes - 1)

        if self._consecutive_road_votes >= self.hysteresis_frames:
            self.current_state = SceneState.ROAD
        elif self._consecutive_non_road_votes >= self.hysteresis_frames:
            self.current_state = SceneState.NON_ROAD
        elif self.current_state == SceneState.CHECKING:
            self.current_state = SceneState.ROAD if road_prob >= 0.50 else SceneState.NON_ROAD

        return {
            "state": self.current_state,
            "is_road": self.current_state == SceneState.ROAD,
            "road_prob": self.last_road_prob,
            "skipped_inference": False,
        }

    def _infer_heuristic_or_model(self, frame_rgb: np.ndarray) -> float:
        """
        Fast heuristic fallback when ONNX runtime model is not loaded.
        Distinguishes asphalt/road textures from pure indoor walls/floors.
        """
        if not isinstance(frame_rgb, np.ndarray) or frame_rgb.size == 0:
            raise ValueError("frame_rgb must be a non-empty numpy ndarray.")
        if frame_rgb.ndim == 2:
            rgb_u8_scale = np.repeat(frame_rgb[:, :, np.newaxis], 3, axis=2)
        elif frame_rgb.ndim == 3 and frame_rgb.shape[2] >= 3:
            rgb_u8_scale = frame_rgb[:, :, :3]
        elif frame_rgb.ndim == 3 and frame_rgb.shape[2] == 1:
            rgb_u8_scale = np.repeat(frame_rgb, 3, axis=2)
        else:
            raise ValueError(f"Unsupported frame_rgb shape: {frame_rgb.shape}")

        arr_f = rgb_u8_scale.astype(np.float32)
        if np.issubdtype(frame_rgb.dtype, np.floating) and float(np.nanmax(arr_f)) <= 1.0:
            norm = np.clip(arr_f, 0.0, 1.0)
            arr_255 = norm * 255.0
        else:
            arr_255 = np.clip(arr_f, 0.0, 255.0)
            norm = arr_255 / 255.0

        hsv = self._rgb_to_hsv_fast(norm)
        sat_mean = float(np.mean(hsv[:, :, 1]))
        val_mean = float(np.mean(hsv[:, :, 2]))

        if sat_mean > 0.45 or val_mean < 0.08:
            return 0.15

        h = arr_255.shape[0]
        lower_half = arr_255[int(h * 0.4) :, :, :]
        std_dev = float(np.std(lower_half))

        if std_dev < 15.0:
            return 0.10

        return 0.88

    @staticmethod
    def _rgb_to_hsv_fast(rgb: np.ndarray) -> np.ndarray:
        norm = rgb.astype(np.float32)
        if np.issubdtype(rgb.dtype, np.integer) or float(np.nanmax(norm)) > 1.0:
            norm = norm / 255.0
        r, g, b = norm[:, :, 0], norm[:, :, 1], norm[:, :, 2]
        max_c = np.maximum(np.maximum(r, g), b)
        min_c = np.minimum(np.minimum(r, g), b)
        delta = max_c - min_c

        sat = np.zeros_like(max_c)
        nonzero = max_c > 1e-5
        sat[nonzero] = delta[nonzero] / max_c[nonzero]

        val = max_c
        return np.stack([np.zeros_like(val), sat, val], axis=-1)
