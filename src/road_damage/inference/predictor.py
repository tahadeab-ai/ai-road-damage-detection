"""
Road Damage Inference Engine and Schema Serializer.
Supports single-image analysis, batch directory scanning, and video stream processing.
Enforces strictly typed JSON output schemas and bounded frame/resource handling.
"""

from collections.abc import Generator
from dataclasses import dataclass
import json
import logging
from pathlib import Path
import threading
import time
from typing import Any, ClassVar

import numpy as np

try:
    import cv2
except ImportError:
    cv2 = None

try:
    from ultralytics import YOLO
except ImportError:
    YOLO = None

from road_damage.inference.geometry import (
    LatencyTracker,
    clip_box_xyxy,
    validate_frame,
    validate_unit_interval,
)
from road_damage.models.detector import RoadDamageDetector

logger = logging.getLogger(__name__)


@dataclass
class DetectionItem:
    """Detection item matching the project schema."""

    class_name: str
    class_id: int
    confidence: float
    bbox_xyxy: list[int]

    def to_dict(self) -> dict[str, Any]:
        return {
            "class": self.class_name,
            "class_id": self.class_id,
            "confidence": round(self.confidence, 4),
            "bbox_xyxy": self.bbox_xyxy,
        }


@dataclass
class InferenceResult:
    """Inference result for an image conforming strictly to the requested schema."""

    image: str
    image_size: list[int]  # [width, height]
    detections: list[DetectionItem]
    timings_ms: dict[str, float] | None = None

    def to_dict(self, include_timings: bool = False) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "image": self.image,
            "image_size": self.image_size,
            "detections": [det.to_dict() for det in self.detections],
        }
        if include_timings and self.timings_ms is not None:
            payload["timings_ms"] = self.timings_ms
        return payload

    def to_json(self, indent: int | None = 2, include_timings: bool = False) -> str:
        return json.dumps(self.to_dict(include_timings=include_timings), indent=indent)


class RoadDamagePredictor:
    """
    Production-grade predictor for Road Damage Object Detection.
    Converts raw bounding box predictions into standardized JSON structures.
    """

    FRIENDLY_CLASS_NAMES: ClassVar[dict[int, str]] = {
        0: "Longitudinal Crack",
        1: "Transverse Crack",
        2: "Alligator Crack",
        3: "Pothole",
    }

    def __init__(
        self,
        weights_or_model: str | Path | RoadDamageDetector | Any = "yolo11n.pt",
        conf_threshold: float = 0.25,
        iou_threshold: float = 0.45,
        device: str | None = None,
        latency_window: int = 500,
    ):
        self.conf_threshold = validate_unit_interval(conf_threshold, "conf_threshold")
        self.iou_threshold = validate_unit_interval(iou_threshold, "iou_threshold")
        self.device = device
        self.latency_tracker = LatencyTracker(max_samples=latency_window)
        self.detector: RoadDamageDetector | None = None

        if isinstance(weights_or_model, RoadDamageDetector):
            self.detector = weights_or_model
            self.model = self.detector.model
        elif hasattr(weights_or_model, "predict") and callable(weights_or_model.predict):
            self.model = weights_or_model
        elif YOLO is not None:
            if isinstance(weights_or_model, (str, Path)) and not Path(weights_or_model).exists():
                self.detector = RoadDamageDetector(
                    model_name_or_path=str(weights_or_model),
                    device=device,
                )
                self.model = self.detector.model
            else:
                self.model = YOLO(str(weights_or_model))
                if device:
                    self.model.to(device)
        else:
            self.model = None

    def predict_image(
        self,
        image_input: str | Path | np.ndarray,
        conf: float | None = None,
    ) -> InferenceResult:
        """
        Runs inference on an individual image file path or numpy array.
        """
        if self.model is None:
            raise RuntimeError("Model is not initialized. Ensure Ultralytics is installed.")

        threshold = (
            validate_unit_interval(conf, "conf") if conf is not None else self.conf_threshold
        )

        t_total_start = time.perf_counter()

        if isinstance(image_input, (str, Path)):
            if cv2 is None:
                raise ImportError(
                    "OpenCV (cv2) is required for image file loading. "
                    "Please install opencv-python-headless."
                )
            image_path = Path(image_input)
            image_name = image_path.name
            img_bgr = cv2.imread(str(image_path))
            if img_bgr is None:
                raise ValueError(f"Failed to load image from path: {image_path}")
            w, h = validate_frame(img_bgr)
            source: np.ndarray = img_bgr
        elif isinstance(image_input, np.ndarray):
            image_name = "stream_frame.jpg"
            w, h = validate_frame(image_input)
            source = image_input
        else:
            raise TypeError(
                f"image_input must be a str, Path, or numpy.ndarray, got {type(image_input).__name__}"
            )

        t_inf_start = time.perf_counter()
        preprocess_ms = (t_inf_start - t_total_start) * 1000.0

        results = self.model.predict(
            source=source,
            conf=threshold,
            iou=self.iou_threshold,
            verbose=False,
            device=self.device,
        )

        t_post_start = time.perf_counter()
        inference_ms = (t_post_start - t_inf_start) * 1000.0

        detections: list[DetectionItem] = []
        model_names = getattr(self.model, "names", None) or {}
        if results and len(results) > 0:
            boxes = getattr(results[0], "boxes", None)
            if boxes is not None:
                for i in range(len(boxes)):
                    cls_id = int(boxes.cls[i].item())
                    confidence = float(boxes.conf[i].item())
                    if not (0.0 <= confidence <= 1.0):
                        continue
                    clipped = clip_box_xyxy(boxes.xyxy[i].tolist(), w, h)
                    if clipped is None:
                        continue
                    xyxy = [int(round(coord)) for coord in clipped]
                    if xyxy[2] <= xyxy[0] or xyxy[3] <= xyxy[1]:
                        continue

                    class_name = self.FRIENDLY_CLASS_NAMES.get(
                        cls_id,
                        model_names.get(cls_id, f"Class_{cls_id}"),
                    )

                    detections.append(
                        DetectionItem(
                            class_name=class_name,
                            class_id=cls_id,
                            confidence=confidence,
                            bbox_xyxy=xyxy,
                        )
                    )

        t_end = time.perf_counter()
        postprocess_ms = (t_end - t_post_start) * 1000.0
        total_ms = (t_end - t_total_start) * 1000.0
        self.latency_tracker.record(preprocess_ms, inference_ms, postprocess_ms, total_ms)

        timings = {
            "preprocess_ms": round(preprocess_ms, 4),
            "inference_ms": round(inference_ms, 4),
            "postprocess_ms": round(postprocess_ms, 4),
            "total_ms": round(total_ms, 4),
        }

        return InferenceResult(
            image=image_name,
            image_size=[w, h],
            detections=detections,
            timings_ms=timings,
        )

    def predict_directory(
        self,
        directory_path: str | Path,
        extensions: tuple[str, ...] = (".jpg", ".jpeg", ".png"),
        conf: float | None = None,
    ) -> list[InferenceResult]:
        """
        Scans a directory of images and returns a list of InferenceResults.
        """
        dir_path = Path(directory_path)
        if not dir_path.is_dir():
            raise NotADirectoryError(f"Directory not found: {directory_path}")
        if not extensions:
            raise ValueError("extensions must contain at least one file suffix.")

        normalized_exts = {ext.lower() for ext in extensions}
        image_files = [
            p for p in dir_path.iterdir() if p.is_file() and p.suffix.lower() in normalized_exts
        ]
        logger.info("Scanning directory: %s (%d images found)", dir_path, len(image_files))

        return [self.predict_image(img_path, conf=conf) for img_path in sorted(image_files)]

    def predict_stream(
        self,
        video_source: str | int,
        conf: float | None = None,
        max_frames: int | None = None,
        stop_event: threading.Event | None = None,
        skip_corrupt_frames: bool = False,
    ) -> Generator[InferenceResult, None, None]:
        """
        Yields inference results frame-by-frame for continuous video stream or webcam.
        Always releases the underlying VideoCapture handle on completion or error.
        """
        if max_frames is not None and (isinstance(max_frames, bool) or max_frames < 0):
            raise ValueError(f"max_frames must be a non-negative integer or None, got {max_frames!r}")
        if max_frames == 0 or (stop_event is not None and stop_event.is_set()):
            return
        if cv2 is None:
            raise ImportError(
                "OpenCV (cv2) is required for video stream processing. "
                "Please install opencv-python-headless."
            )

        cap = cv2.VideoCapture(video_source)
        frame_idx = 0
        try:
            if not cap.isOpened():
                raise RuntimeError(f"Could not open video source: {video_source}")

            while True:
                if stop_event is not None and stop_event.is_set():
                    break

                ret, frame = cap.read()
                if not ret:
                    break
                if frame is None or not isinstance(frame, np.ndarray) or frame.size == 0:
                    if skip_corrupt_frames:
                        logger.warning("Skipping empty/corrupt frame at index %d", frame_idx)
                        frame_idx += 1
                        continue
                    raise ValueError(f"Video source returned empty/corrupt frame at index {frame_idx}")

                res = self.predict_image(frame, conf=conf)
                res.image = f"frame_{frame_idx:06d}.jpg"
                yield res

                frame_idx += 1
                if max_frames is not None and frame_idx >= max_frames:
                    break
        finally:
            cap.release()
