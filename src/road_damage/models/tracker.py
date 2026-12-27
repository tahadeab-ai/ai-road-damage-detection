#!/usr/bin/env python3
"""
RoadGuard AI — Direction-Agnostic, Delta-t Aware Spatio-Temporal Hazard Tracker
Provides robust object tracking across dynamic vehicle maneuvers (curved roads, lane changes).
Maintains persistent Track IDs, applies timestamp-based velocity smoothing independent of FPS,
and enforces a 4-state lifecycle to eliminate duplicate incident logging.
"""

from enum import Enum
import math
import time
from typing import Any

import numpy as np


class TrackState(Enum):
    TENTATIVE = "tentative"    # New track candidate, requires K hits to confirm
    CONFIRMED = "confirmed"    # Active verified hazard, triggers HUD alert
    LOGGED = "logged"          # Incident recorded and queued for sync; suppressed from re-logging
    LOST = "lost"              # Target dropped after M consecutive misses


class TrackedHazard:
    """Represents an active, persistent hazard track across video frames."""

    def __init__(
        self,
        track_id: int,
        initial_bbox: list[float],
        class_id: int,
        confidence: float,
        timestamp: float,
    ):
        self.track_id = track_id
        self.class_id = class_id
        self.confidence = float(confidence)
        self.bbox = [float(v) for v in initial_bbox]  # [x1, y1, x2, y2] in normalized or pixel coords
        self.centroid = self._calc_centroid(self.bbox)
        self.velocity = np.array([0.0, 0.0], dtype=np.float32)  # [vx, vy] per second
        self.last_timestamp = float(timestamp)
        self.first_timestamp = float(timestamp)

        self.hit_count = 1
        self.miss_count = 0
        self.state = TrackState.TENTATIVE
        self.has_logged_incident = False

    @staticmethod
    def _calc_centroid(bbox: list[float]) -> np.ndarray:
        return np.array([(bbox[0] + bbox[2]) / 2.0, (bbox[1] + bbox[3]) / 2.0], dtype=np.float32)

    def predict(self, current_timestamp: float) -> np.ndarray:
        """Predicts updated centroid using delta-t velocity extrapolation."""
        dt = float(current_timestamp) - self.last_timestamp
        if not math.isfinite(dt) or dt <= 0.0:
            return self.centroid.copy()
        return self.centroid + (self.velocity * dt)

    def update(
        self,
        detection: dict[str, Any],
        current_timestamp: float,
        alpha_pos: float = 0.7,
        alpha_vel: float = 0.3,
        min_hits_to_confirm: int = 3,
    ) -> None:
        """
        Updates track state using newly associated detection.
        Applies delta-t aware Exponential Moving Average smoothing.
        """
        ts = float(current_timestamp)
        dt = ts - self.last_timestamp
        new_bbox = [float(v) for v in detection["bbox"]]
        new_centroid = self._calc_centroid(new_bbox)

        # Only update velocity and timestamp when time advances monotonically
        if math.isfinite(dt) and dt > 0.0:
            safe_dt = max(1e-3, dt)
            instant_velocity = (new_centroid - self.centroid) / safe_dt
            if np.all(np.isfinite(instant_velocity)):
                self.velocity = (alpha_vel * instant_velocity) + ((1.0 - alpha_vel) * self.velocity)
            self.last_timestamp = ts

        # Smoothed bounding box & centroid
        self.centroid = (alpha_pos * new_centroid) + ((1.0 - alpha_pos) * self.centroid)
        self.bbox = [
            (alpha_pos * new_bbox[i]) + ((1.0 - alpha_pos) * self.bbox[i])
            for i in range(4)
        ]

        # Update confidence (EMA)
        self.confidence = (alpha_pos * float(detection["confidence"])) + (
            (1.0 - alpha_pos) * self.confidence
        )
        self.hit_count += 1
        self.miss_count = 0

        # State transition: Tentative -> Confirmed
        if self.state == TrackState.TENTATIVE and self.hit_count >= min_hits_to_confirm:
            self.state = TrackState.CONFIRMED

    def mark_missed(self, max_misses: int = 10) -> None:
        """Increments miss counter; transitions to LOST if max_misses exceeded."""
        self.miss_count += 1
        if self.miss_count >= max_misses:
            self.state = TrackState.LOST


class HazardTracker:
    """
    Direction-agnostic, delta-t aware hazard tracking engine.
    Associates detections across frames using IoU + normalized centroid distance.
    Prevents duplicate incident reporting through stateful tracking.
    """

    def __init__(
        self,
        iou_weight: float = 0.6,
        dist_weight: float = 0.4,
        max_dist_threshold: float = 0.25,  # Normalized distance threshold (25% of frame)
        min_iou_threshold: float = 0.20,
        min_hits_to_confirm: int = 3,
        max_misses_to_drop: int = 8,
        association_threshold: float = 0.70,
    ):
        if iou_weight < 0.0 or dist_weight < 0.0 or (iou_weight + dist_weight) <= 0.0:
            raise ValueError("iou_weight and dist_weight must be non-negative with positive sum.")
        if not math.isfinite(max_dist_threshold) or max_dist_threshold <= 0.0:
            raise ValueError(f"max_dist_threshold must be > 0, got {max_dist_threshold!r}")
        if not math.isfinite(min_iou_threshold) or not (0.0 <= min_iou_threshold <= 1.0):
            raise ValueError(f"min_iou_threshold must be in [0, 1], got {min_iou_threshold!r}")
        if isinstance(min_hits_to_confirm, bool) or min_hits_to_confirm < 1:
            raise ValueError(f"min_hits_to_confirm must be >= 1, got {min_hits_to_confirm!r}")
        if isinstance(max_misses_to_drop, bool) or max_misses_to_drop < 1:
            raise ValueError(f"max_misses_to_drop must be >= 1, got {max_misses_to_drop!r}")
        if not math.isfinite(association_threshold) or not (0.0 < association_threshold <= 1.0):
            raise ValueError(f"association_threshold must be in (0, 1], got {association_threshold!r}")

        self.iou_weight = iou_weight
        self.dist_weight = dist_weight
        self.max_dist_threshold = max_dist_threshold
        self.min_iou_threshold = min_iou_threshold
        self.min_hits_to_confirm = min_hits_to_confirm
        self.max_misses_to_drop = max_misses_to_drop
        self.association_threshold = association_threshold

        self.next_track_id = 1
        self.tracks: dict[int, TrackedHazard] = {}

    @staticmethod
    def _compute_iou(b1: list[float], b2: list[float]) -> float:
        x1 = max(b1[0], b2[0])
        y1 = max(b1[1], b2[1])
        x2 = min(b1[2], b2[2])
        y2 = min(b1[3], b2[3])

        inter = max(0.0, x2 - x1) * max(0.0, y2 - y1)
        area1 = max(0.0, b1[2] - b1[0]) * max(0.0, b1[3] - b1[1])
        area2 = max(0.0, b2[2] - b2[0]) * max(0.0, b2[3] - b2[1])
        union = area1 + area2 - inter

        if union <= 0.0:
            return 0.0
        return float(inter / union)

    @staticmethod
    def _is_valid_detection(detection: dict[str, Any]) -> bool:
        bbox = detection.get("bbox")
        conf = detection.get("confidence")
        if bbox is None or len(bbox) != 4 or conf is None:
            return False
        if "class_id" not in detection:
            return False
        if not math.isfinite(float(conf)):
            return False
        coords = [float(v) for v in bbox]
        if not all(math.isfinite(v) for v in coords):
            return False
        return coords[2] > coords[0] and coords[3] > coords[1]

    def _association_cost(
        self,
        track: TrackedHazard,
        detection: dict[str, Any],
        current_timestamp: float,
    ) -> float:
        """
        Computes composite association distance [0.0 = perfect match, 1.0 = completely disjoint].
        Combines bounding box IoU and centroid Euclidean distance.
        Completely agnostic of movement direction (supports turns, lane changes, curbs).
        """
        if track.class_id != detection["class_id"]:
            return 1.0

        det_bbox = detection["bbox"]
        iou = self._compute_iou(track.bbox, det_bbox)

        predicted_centroid = track.predict(current_timestamp)
        det_centroid = np.array(
            [(det_bbox[0] + det_bbox[2]) / 2.0, (det_bbox[1] + det_bbox[3]) / 2.0],
            dtype=np.float32,
        )

        dist = float(np.linalg.norm(predicted_centroid - det_centroid))
        if dist > self.max_dist_threshold and iou < self.min_iou_threshold:
            return 1.0

        cost = (self.dist_weight * min(1.0, dist / self.max_dist_threshold)) + (
            self.iou_weight * (1.0 - iou)
        )
        return float(cost)

    def process_frame(
        self,
        detections: list[dict[str, Any]],
        timestamp: float | None = None,
    ) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
        """
        Processes a new batch of raw detections.
        Returns:
          1. Active confirmed tracks for UI HUD rendering.
          2. Newly logged incidents ready for offline queue storage (emitted EXACTLY ONCE per hazard).
        """
        if timestamp is None:
            timestamp = time.monotonic()
        elif not math.isfinite(float(timestamp)):
            raise ValueError(f"timestamp must be finite, got {timestamp!r}")

        valid_detections = [det for det in detections if self._is_valid_detection(det)]

        # Step 1: Compute pairwise association cost matrix
        track_ids = list(self.tracks.keys())
        cost_matrix = [
            [self._association_cost(self.tracks[tid], det, timestamp) for det in valid_detections]
            for tid in track_ids
        ]

        assigned_tracks: set[int] = set()
        assigned_dets: set[int] = set()

        # Step 2: Greedy assignment (lowest cost first)
        if track_ids and valid_detections:
            costs: list[tuple[float, int, int]] = []
            for t_idx in range(len(track_ids)):
                for d_idx in range(len(valid_detections)):
                    c = cost_matrix[t_idx][d_idx]
                    if c < self.association_threshold:
                        costs.append((c, t_idx, d_idx))

            costs.sort(key=lambda x: x[0])

            for _, t_idx, d_idx in costs:
                tid = track_ids[t_idx]
                if tid not in assigned_tracks and d_idx not in assigned_dets:
                    self.tracks[tid].update(
                        valid_detections[d_idx],
                        timestamp,
                        min_hits_to_confirm=self.min_hits_to_confirm,
                    )
                    assigned_tracks.add(tid)
                    assigned_dets.add(d_idx)

        # Step 3: Unmatched existing tracks -> Mark missed
        for tid in track_ids:
            if tid not in assigned_tracks:
                self.tracks[tid].mark_missed(self.max_misses_to_drop)

        # Step 4: Unmatched detections -> Initialize new tentative tracks
        for d_idx, det in enumerate(valid_detections):
            if d_idx not in assigned_dets:
                new_track = TrackedHazard(
                    track_id=self.next_track_id,
                    initial_bbox=det["bbox"],
                    class_id=det["class_id"],
                    confidence=det["confidence"],
                    timestamp=timestamp,
                )
                if self.min_hits_to_confirm == 1:
                    new_track.state = TrackState.CONFIRMED
                self.tracks[self.next_track_id] = new_track
                self.next_track_id += 1

        # Step 5: Lifecycle management & incident extraction
        active_hud_alerts: list[dict[str, Any]] = []
        new_incidents_to_log: list[dict[str, Any]] = []

        dead_track_ids: list[int] = []
        for tid, track in self.tracks.items():
            if track.state == TrackState.LOST:
                dead_track_ids.append(tid)
                continue

            if track.state in (TrackState.CONFIRMED, TrackState.LOGGED):
                active_hud_alerts.append(
                    {
                        "track_id": track.track_id,
                        "class_id": track.class_id,
                        "confidence": round(track.confidence, 3),
                        "bbox": [round(x, 3) for x in track.bbox],
                        "hit_count": track.hit_count,
                        "state": track.state.value,
                    }
                )

            if track.state == TrackState.CONFIRMED and not track.has_logged_incident:
                track.has_logged_incident = True
                track.state = TrackState.LOGGED
                new_incidents_to_log.append(
                    {
                        "incident_id": f"INC-{track.track_id}-{int(track.first_timestamp)}",
                        "track_id": track.track_id,
                        "class_id": track.class_id,
                        "confidence": round(track.confidence, 3),
                        "bbox": [round(x, 3) for x in track.bbox],
                        "timestamp": track.first_timestamp,
                        "duration_tracked_sec": round(
                            max(0.0, timestamp - track.first_timestamp), 3
                        ),
                    }
                )

        for tid in dead_track_ids:
            del self.tracks[tid]

        return active_hud_alerts, new_incidents_to_log
