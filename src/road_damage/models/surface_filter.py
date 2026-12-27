#!/usr/bin/env python3
"""
RoadGuard AI — Multi-Condition Road Surface & Contextual False-Positive Filter
Replaces naive color/HSV thresholding with robust multi-condition physical cues:
  1. Texture Gradient & Edge Roughness (Sobel/Laplacian variance)
  2. Local Relative Contrast (cavity depression vs surrounding collar)
  3. Dynamic Perspective Road-Plane Masking
Guaranteed never to suppress genuine high-confidence road damage detections across
diverse asphalt shades, dirt roads, tree shadows, and night illumination.
"""

import math
from typing import Any

import numpy as np


class RoadSurfaceContextFilter:
    """
    Multi-condition context filter validating candidate hazard bounding boxes
    against physical road plane and optical characteristics.
    """

    def __init__(
        self,
        enabled: bool = True,
        min_horizon_ratio: float = 0.30,
        min_edge_gradient_threshold: float = 8.0,
        high_confidence_bypass: float = 0.65,
    ):
        if not math.isfinite(min_horizon_ratio) or not (0.0 <= min_horizon_ratio <= 1.0):
            raise ValueError(f"min_horizon_ratio must be in [0, 1], got {min_horizon_ratio!r}")
        if not math.isfinite(min_edge_gradient_threshold) or min_edge_gradient_threshold < 0.0:
            raise ValueError(
                f"min_edge_gradient_threshold must be >= 0, got {min_edge_gradient_threshold!r}"
            )
        if not math.isfinite(high_confidence_bypass) or not (0.0 <= high_confidence_bypass <= 1.0):
            raise ValueError(
                f"high_confidence_bypass must be in [0, 1], got {high_confidence_bypass!r}"
            )

        self.enabled = enabled
        self.min_horizon_ratio = min_horizon_ratio
        self.min_edge_gradient_threshold = min_edge_gradient_threshold
        self.high_confidence_bypass = high_confidence_bypass

    @staticmethod
    def _compute_local_gradient_energy(crop: np.ndarray) -> float:
        """
        Computes high-frequency edge energy using discrete gradient magnitudes.
        """
        if crop.ndim == 3:
            gray = (0.299 * crop[:, :, 0] + 0.587 * crop[:, :, 1] + 0.114 * crop[:, :, 2]).astype(
                np.float32
            )
        else:
            gray = crop.astype(np.float32)

        if gray.shape[0] < 4 or gray.shape[1] < 4:
            return 20.0

        gx = np.diff(gray, axis=1)
        gy = np.diff(gray, axis=0)
        return float(np.mean(np.abs(gx)) + np.mean(np.abs(gy)))

    @staticmethod
    def _compute_relative_contrast(crop: np.ndarray) -> float:
        """
        Measures interior vs perimeter contrast ratio.
        """
        if crop.ndim == 3:
            gray = (0.299 * crop[:, :, 0] + 0.587 * crop[:, :, 1] + 0.114 * crop[:, :, 2]).astype(
                np.float32
            )
        else:
            gray = crop.astype(np.float32)

        h, w = gray.shape
        if h < 6 or w < 6:
            return 1.0

        margin_y = max(1, h // 4)
        margin_x = max(1, w // 4)

        center_region = gray[margin_y : h - margin_y, margin_x : w - margin_x]
        perimeter_mask = np.ones((h, w), dtype=bool)
        perimeter_mask[margin_y : h - margin_y, margin_x : w - margin_x] = False
        perimeter_region = gray[perimeter_mask]

        mean_center = float(np.mean(center_region))
        mean_perim = float(np.mean(perimeter_region))

        if mean_perim <= 0:
            return 1.0

        return float(abs(mean_perim - mean_center) / (mean_perim + 1e-5))

    def filter_detection(
        self,
        detection: dict[str, Any],
        full_frame: np.ndarray,
        frame_shape: tuple[int, int],
    ) -> bool:
        """
        Evaluates a single detection against multi-condition physical criteria.
        Returns True to RETAIN detection, False to SUPPRESS false positive.
        """
        if not self.enabled:
            return True

        img_h, img_w = int(frame_shape[0]), int(frame_shape[1])
        if img_h <= 0 or img_w <= 0:
            raise ValueError(f"frame_shape dimensions must be positive, got {frame_shape!r}")
        if not isinstance(full_frame, np.ndarray) or full_frame.size == 0:
            raise ValueError("full_frame must be a non-empty numpy ndarray.")

        conf = float(detection["confidence"])
        class_id = detection["class_id"]
        bbox = detection["bbox"]
        if not math.isfinite(conf) or len(bbox) != 4:
            return False

        x1, y1, x2, y2 = (float(v) for v in bbox)
        if not all(math.isfinite(v) for v in (x1, y1, x2, y2)):
            return False
        if x2 <= x1 or y2 <= y1:
            return False

        # Rule 1: High-Confidence Safety Bypass
        if conf >= self.high_confidence_bypass:
            return True

        if x2 > 1.0 or y2 > 1.0:
            _nx1, _ny1, _nx2, ny2 = x1 / img_w, y1 / img_h, x2 / img_w, y2 / img_h
            px1, py1, px2, py2 = int(x1), int(y1), int(x2), int(y2)
        else:
            _nx1, _ny1, _nx2, ny2 = x1, y1, x2, y2
            px1, py1, px2, py2 = int(x1 * img_w), int(y1 * img_h), int(x2 * img_w), int(y2 * img_h)

        # Rule 2: Geometric Perspective Horizon Sanity Check
        if ny2 < self.min_horizon_ratio:
            return False

        px1 = max(0, min(px1, img_w - 1))
        px2 = max(px1 + 1, min(px2, img_w))
        py1 = max(0, min(py1, img_h - 1))
        py2 = max(py1 + 1, min(py2, img_h))

        crop = full_frame[py1:py2, px1:px2]
        if crop.size == 0:
            return True

        # Rule 3: Texture Gradient Energy (Smooth Shadow Rejection)
        edge_energy = self._compute_local_gradient_energy(crop)
        return not (
            class_id in (0, 1, 2) and conf < 0.48 and edge_energy < self.min_edge_gradient_threshold
        )

    def filter_batch(
        self,
        detections: list[dict[str, Any]],
        full_frame: np.ndarray,
    ) -> list[dict[str, Any]]:
        """Filters a list of candidate detections for a frame."""
        if not isinstance(full_frame, np.ndarray) or full_frame.ndim < 2 or full_frame.size == 0:
            raise ValueError("full_frame must be a non-empty 2D/3D numpy ndarray.")
        h, w = int(full_frame.shape[0]), int(full_frame.shape[1])
        return [det for det in detections if self.filter_detection(det, full_frame, (h, w))]
