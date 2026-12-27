"""Inference prediction, preprocessing/postprocessing, CLI, and JSON schema modules."""

from road_damage.inference import cli
from road_damage.inference.geometry import (
    LatencyTracker,
    LetterboxInfo,
    class_aware_nms,
    clip_box_xyxy,
    compute_iou,
    decode_yolo_predictions,
    letterbox_image,
    unscale_boxes_xyxy,
    validate_frame,
)
from road_damage.inference.predictor import (
    DetectionItem,
    InferenceResult,
    RoadDamagePredictor,
)

__all__ = [
    "DetectionItem",
    "InferenceResult",
    "LatencyTracker",
    "LetterboxInfo",
    "RoadDamagePredictor",
    "class_aware_nms",
    "cli",
    "clip_box_xyxy",
    "compute_iou",
    "decode_yolo_predictions",
    "letterbox_image",
    "unscale_boxes_xyxy",
    "validate_frame",
]
