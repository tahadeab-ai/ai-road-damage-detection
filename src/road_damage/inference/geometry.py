"""CPU-safe preprocessing, coordinate invariants, NMS, and latency instrumentation."""

from collections import deque
from collections.abc import Sequence
from dataclasses import dataclass
import math
import time
from typing import Any

import numpy as np

try:
    import cv2
except ImportError:
    cv2 = None


@dataclass(frozen=True)
class LetterboxInfo:
    """Metadata required to invert letterbox resizing back to source frame coordinates."""

    orig_size: tuple[int, int]    # (width, height)
    new_size: tuple[int, int]     # (width, height) before padding
    scale: float
    pad_x: float
    pad_y: float
    target_size: tuple[int, int]  # (width, height)


def validate_unit_interval(value: float, name: str) -> float:
    """Validates that a numeric threshold is finite and within [0.0, 1.0]."""
    val = float(value)
    if not math.isfinite(val) or not (0.0 <= val <= 1.0):
        raise ValueError(f"{name} must be a finite float in [0.0, 1.0], got {value!r}")
    return val


def validate_frame(frame: np.ndarray) -> tuple[int, int]:
    """Validates an image ndarray and returns (width, height)."""
    if not isinstance(frame, np.ndarray):
        raise ValueError(f"Expected numpy ndarray frame, got {type(frame).__name__}")
    if frame.size == 0:
        raise ValueError("Input frame is empty.")
    if frame.ndim not in (2, 3):
        raise ValueError(f"Expected 2D or 3D image frame, got {frame.ndim} dimensions.")
    height, width = int(frame.shape[0]), int(frame.shape[1])
    if width <= 0 or height <= 0:
        raise ValueError(f"Frame dimensions must be positive, got ({width}, {height}).")
    if frame.ndim == 3 and frame.shape[2] not in (1, 3, 4):
        raise ValueError(f"Unsupported channel count: {frame.shape[2]} (expected 1, 3, or 4).")
    return width, height


def letterbox_image(
    image: np.ndarray,
    target_size: tuple[int, int] = (640, 640),
    color: tuple[int, int, int] = (114, 114, 114),
    scale_up: bool = True,
) -> tuple[np.ndarray, LetterboxInfo]:
    """Resizes an image preserving aspect ratio and pads symmetrically to target_size (W, H)."""
    orig_w, orig_h = validate_frame(image)
    target_w, target_h = int(target_size[0]), int(target_size[1])
    if target_w <= 0 or target_h <= 0:
        raise ValueError(f"target_size dimensions must be positive, got {target_size!r}")
    if cv2 is None:
        raise ImportError("OpenCV (cv2) is required for letterbox resizing.")

    scale = min(target_w / orig_w, target_h / orig_h)
    if not scale_up:
        scale = min(scale, 1.0)

    new_w = max(1, min(target_w, round(orig_w * scale)))
    new_h = max(1, min(target_h, round(orig_h * scale)))

    resized = (
        cv2.resize(image, (new_w, new_h), interpolation=cv2.INTER_LINEAR)
        if (new_w, new_h) != (orig_w, orig_h)
        else image.copy()
    )

    dw = target_w - new_w
    dh = target_h - new_h
    left = dw // 2
    right = dw - left
    top = dh // 2
    bottom = dh - top

    if image.ndim == 2 or image.shape[2] == 1:
        border_val: int | tuple[int, ...] = int(color[0])
    elif image.shape[2] == 4:
        border_val = (int(color[0]), int(color[1]), int(color[2]), 255)
    else:
        border_val = (int(color[0]), int(color[1]), int(color[2]))

    padded = cv2.copyMakeBorder(
        resized,
        top,
        bottom,
        left,
        right,
        cv2.BORDER_CONSTANT,
        value=border_val,
    )

    if image.ndim == 3 and image.shape[2] == 1 and padded.ndim == 2:
        padded = padded[:, :, np.newaxis]

    info = LetterboxInfo(
        orig_size=(orig_w, orig_h),
        new_size=(new_w, new_h),
        scale=float(scale),
        pad_x=float(left),
        pad_y=float(top),
        target_size=(target_w, target_h),
    )
    return padded, info


def clip_box_xyxy(
    box: Sequence[float],
    width: int,
    height: int,
) -> list[float] | None:
    """Clips [x1, y1, x2, y2] to [0, width] x [0, height]; returns None if invalid/degenerate."""
    if len(box) != 4 or width <= 0 or height <= 0:
        return None
    x1, y1, x2, y2 = (float(v) for v in box)
    if not all(math.isfinite(v) for v in (x1, y1, x2, y2)):
        return None

    cx1 = max(0.0, min(x1, float(width)))
    cy1 = max(0.0, min(y1, float(height)))
    cx2 = max(0.0, min(x2, float(width)))
    cy2 = max(0.0, min(y2, float(height)))
    if cx2 <= cx1 or cy2 <= cy1:
        return None
    return [cx1, cy1, cx2, cy2]


def unscale_boxes_xyxy(
    boxes_xyxy: np.ndarray,
    info: LetterboxInfo,
    clip: bool = True,
) -> np.ndarray:
    """Maps letterbox-space [x1, y1, x2, y2] boxes back to original image coordinates."""
    arr = np.asarray(boxes_xyxy, dtype=np.float32)
    if arr.ndim != 2 or arr.shape[1] != 4:
        raise ValueError(f"boxes_xyxy must have shape (N, 4), got {arr.shape}")
    if arr.shape[0] == 0:
        return np.empty((0, 4), dtype=np.float32)
    if info.scale <= 0.0 or not math.isfinite(info.scale):
        raise ValueError(f"Letterbox scale must be positive and finite, got {info.scale}")

    out = arr.copy()
    out[:, [0, 2]] = (out[:, [0, 2]] - info.pad_x) / info.scale
    out[:, [1, 3]] = (out[:, [1, 3]] - info.pad_y) / info.scale

    if clip:
        orig_w, orig_h = info.orig_size
        out[:, [0, 2]] = np.clip(out[:, [0, 2]], 0.0, float(orig_w))
        out[:, [1, 3]] = np.clip(out[:, [1, 3]], 0.0, float(orig_h))
    return out


def compute_iou(box1: Sequence[float] | np.ndarray, box2: Sequence[float] | np.ndarray) -> float:
    """Computes IoU between two [x1, y1, x2, y2] boxes, guarding inverted/degenerate boxes."""
    x1 = max(float(box1[0]), float(box2[0]))
    y1 = max(float(box1[1]), float(box2[1]))
    x2 = min(float(box1[2]), float(box2[2]))
    y2 = min(float(box1[3]), float(box2[3]))

    inter_area = max(0.0, x2 - x1) * max(0.0, y2 - y1)
    area1 = max(0.0, float(box1[2]) - float(box1[0])) * max(0.0, float(box1[3]) - float(box1[1]))
    area2 = max(0.0, float(box2[2]) - float(box2[0])) * max(0.0, float(box2[3]) - float(box2[1]))
    union = area1 + area2 - inter_area
    if union <= 0.0:
        return 0.0
    return float(inter_area / union)


def _compute_iou_vectorized(box: np.ndarray, others: np.ndarray) -> np.ndarray:
    x1 = np.maximum(box[0], others[:, 0])
    y1 = np.maximum(box[1], others[:, 1])
    x2 = np.minimum(box[2], others[:, 2])
    y2 = np.minimum(box[3], others[:, 3])

    inter = np.maximum(0.0, x2 - x1) * np.maximum(0.0, y2 - y1)
    area_box = max(0.0, float(box[2] - box[0])) * max(0.0, float(box[3] - box[1]))
    area_others = np.maximum(0.0, others[:, 2] - others[:, 0]) * np.maximum(
        0.0, others[:, 3] - others[:, 1]
    )
    union = area_box + area_others - inter
    return np.where(union > 0.0, inter / union, 0.0)


def class_aware_nms(
    boxes_xyxy: np.ndarray,
    scores: np.ndarray,
    class_ids: np.ndarray | None = None,
    iou_threshold: float = 0.50,
    max_det: int = 300,
) -> np.ndarray:
    """Performs NMS (class-aware when class_ids is provided) and returns kept indices."""
    validate_unit_interval(iou_threshold, "iou_threshold")
    if max_det < 0:
        raise ValueError(f"max_det must be >= 0, got {max_det}")

    boxes = np.asarray(boxes_xyxy, dtype=np.float32)
    confs = np.asarray(scores, dtype=np.float32)
    if boxes.shape[0] == 0 or confs.shape[0] == 0 or max_det == 0:
        return np.empty((0,), dtype=np.int64)
    if boxes.ndim != 2 or boxes.shape[1] != 4:
        raise ValueError(f"boxes_xyxy must have shape (N, 4), got {boxes.shape}")
    if confs.shape[0] != boxes.shape[0]:
        raise ValueError("boxes_xyxy and scores must have the same length.")

    cls_arr = None
    if class_ids is not None:
        cls_arr = np.asarray(class_ids, dtype=np.int64)
        if cls_arr.shape[0] != boxes.shape[0]:
            raise ValueError("boxes_xyxy and class_ids must have the same length.")

    order = np.argsort(confs)[::-1]
    keep: list[int] = []

    while order.size > 0 and len(keep) < max_det:
        current = int(order[0])
        keep.append(current)
        if order.size == 1:
            break

        rest = order[1:]
        ious = _compute_iou_vectorized(boxes[current], boxes[rest])
        if cls_arr is not None:
            same_class = cls_arr[rest] == cls_arr[current]
            keep_mask = (~same_class) | (ious < iou_threshold)
        else:
            keep_mask = ious < iou_threshold
        order = rest[keep_mask]

    return np.asarray(keep, dtype=np.int64)


def decode_yolo_predictions(
    raw_output: np.ndarray,
    conf_threshold: float = 0.45,
    iou_threshold: float = 0.50,
    img_size: tuple[int, int] = (640, 640),
    letterbox_info: LetterboxInfo | None = None,
    class_aware: bool = True,
    max_det: int = 300,
) -> list[dict[str, Any]]:
    """Decodes anchor-free YOLO output [1, 4+C, N] with filtering, clipping, and NMS."""
    validate_unit_interval(conf_threshold, "conf_threshold")
    validate_unit_interval(iou_threshold, "iou_threshold")
    if max_det < 0:
        raise ValueError(f"max_det must be >= 0, got {max_det}")

    img_w, img_h = int(img_size[0]), int(img_size[1])
    if img_w <= 0 or img_h <= 0:
        raise ValueError(f"img_size dimensions must be positive, got {img_size!r}")

    tensor = np.asarray(raw_output, dtype=np.float32)
    if tensor.ndim != 3 or tensor.shape[0] != 1 or tensor.shape[1] < 5:
        raise ValueError(
            f"Expected 3D YOLO output tensor with shape (1, 4+C, N), got {tensor.shape}"
        )
    if tensor.shape[2] == 0 or max_det == 0:
        return []

    predictions = tensor[0].T  # (N, 4 + C)
    finite_mask = np.all(np.isfinite(predictions), axis=1)
    predictions = predictions[finite_mask]
    if predictions.shape[0] == 0:
        return []

    boxes_xywh = predictions[:, :4]
    class_scores = predictions[:, 4:]
    max_scores = np.max(class_scores, axis=1)
    class_ids = np.argmax(class_scores, axis=1)

    conf_mask = max_scores >= conf_threshold
    if not np.any(conf_mask):
        return []

    boxes_xywh = boxes_xywh[conf_mask]
    scores = max_scores[conf_mask]
    cls_ids = class_ids[conf_mask]

    xc = boxes_xywh[:, 0]
    yc = boxes_xywh[:, 1]
    bw = boxes_xywh[:, 2]
    bh = boxes_xywh[:, 3]

    x1 = (xc - bw / 2.0) * img_w
    y1 = (yc - bh / 2.0) * img_h
    x2 = (xc + bw / 2.0) * img_w
    y2 = (yc + bh / 2.0) * img_h
    decoded_xyxy = np.stack([x1, y1, x2, y2], axis=1)

    if letterbox_info is not None:
        decoded_xyxy = unscale_boxes_xyxy(decoded_xyxy, letterbox_info, clip=True)
        bound_w, bound_h = letterbox_info.orig_size
    else:
        decoded_xyxy[:, [0, 2]] = np.clip(decoded_xyxy[:, [0, 2]], 0.0, float(img_w))
        decoded_xyxy[:, [1, 3]] = np.clip(decoded_xyxy[:, [1, 3]], 0.0, float(img_h))
        bound_w, bound_h = img_w, img_h

    valid_mask = (decoded_xyxy[:, 2] > decoded_xyxy[:, 0]) & (
        decoded_xyxy[:, 3] > decoded_xyxy[:, 1]
    )
    if not np.any(valid_mask):
        return []

    decoded_xyxy = decoded_xyxy[valid_mask]
    scores = scores[valid_mask]
    cls_ids = cls_ids[valid_mask]

    keep = class_aware_nms(
        decoded_xyxy,
        scores,
        class_ids=cls_ids if class_aware else None,
        iou_threshold=iou_threshold,
        max_det=max_det,
    )

    results: list[dict[str, Any]] = []
    for idx in keep:
        clipped = clip_box_xyxy(decoded_xyxy[idx].tolist(), bound_w, bound_h)
        if clipped is None:
            continue
        results.append(
            {
                "class_id": int(cls_ids[idx]),
                "confidence": float(scores[idx]),
                "bbox": [round(coord, 2) for coord in clipped],
            }
        )
    return results


class LatencyTracker:
    """Bounded rolling-window latency recorder using monotonic perf_counter timings."""

    def __init__(self, max_samples: int = 500):
        if max_samples <= 0:
            raise ValueError(f"max_samples must be positive, got {max_samples}")
        self.max_samples = max_samples
        self._preprocess_ms: deque[float] = deque(maxlen=max_samples)
        self._inference_ms: deque[float] = deque(maxlen=max_samples)
        self._postprocess_ms: deque[float] = deque(maxlen=max_samples)
        self._total_ms: deque[float] = deque(maxlen=max_samples)

    @staticmethod
    def now() -> float:
        return time.perf_counter()

    def record(
        self,
        preprocess_ms: float,
        inference_ms: float,
        postprocess_ms: float,
        total_ms: float,
    ) -> None:
        self._preprocess_ms.append(max(0.0, float(preprocess_ms)))
        self._inference_ms.append(max(0.0, float(inference_ms)))
        self._postprocess_ms.append(max(0.0, float(postprocess_ms)))
        self._total_ms.append(max(0.0, float(total_ms)))

    @staticmethod
    def _stats(samples: deque[float]) -> dict[str, float]:
        arr = np.asarray(samples, dtype=np.float64)
        return {
            "mean": round(float(np.mean(arr)), 4),
            "p50": round(float(np.percentile(arr, 50)), 4),
            "p95": round(float(np.percentile(arr, 95)), 4),
            "min": round(float(np.min(arr)), 4),
            "max": round(float(np.max(arr)), 4),
        }

    def summary(self) -> dict[str, Any]:
        count = len(self._total_ms)
        if count == 0:
            return {"count": 0}
        return {
            "count": count,
            "preprocess_ms": self._stats(self._preprocess_ms),
            "inference_ms": self._stats(self._inference_ms),
            "postprocess_ms": self._stats(self._postprocess_ms),
            "total_ms": self._stats(self._total_ms),
        }
