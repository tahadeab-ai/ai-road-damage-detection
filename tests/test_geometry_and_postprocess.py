"""CPU-only tests for letterbox preprocessing, box invariants, NMS, and timing helpers."""

import numpy as np
import pytest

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


@pytest.mark.parametrize(
    "shape",
    [
        (480, 640, 3),   # landscape BGR
        (640, 360, 3),   # wide landscape
        (800, 400, 3),   # portrait
        (641, 319, 3),   # odd dimensions (tests rounding safety)
        (480, 640),      # grayscale 2D
        (480, 640, 4),   # RGBA 4-channel
    ],
)
def test_letterbox_preserves_aspect_ratio_and_target_shape(shape: tuple[int, ...]) -> None:
    frame = np.full(shape, 42, dtype=np.uint8)
    target = (640, 640)

    out, info = letterbox_image(frame, target_size=target)

    expected_shape = (640, 640) if len(shape) == 2 else (640, 640, shape[2])
    assert out.shape == expected_shape
    assert out.dtype == np.uint8
    assert info.orig_size == (shape[1], shape[0])
    assert info.target_size == target
    expected_scale = min(target[0] / shape[1], target[1] / shape[0])
    assert pytest.approx(info.scale, rel=1e-4) == expected_scale
    assert info.new_size[0] <= target[0]
    assert info.new_size[1] <= target[1]
    assert info.pad_x >= 0.0
    assert info.pad_y >= 0.0


def test_letterbox_rejects_invalid_inputs() -> None:
    with pytest.raises(ValueError, match="empty"):
        letterbox_image(np.empty((0, 0, 3), dtype=np.uint8))

    with pytest.raises(ValueError, match="positive"):
        letterbox_image(np.zeros((100, 100, 3), dtype=np.uint8), target_size=(0, 640))

    with pytest.raises(ValueError, match="numpy ndarray"):
        validate_frame("not-an-array")  # type: ignore[arg-type]

    with pytest.raises(ValueError, match="dimensions"):
        validate_frame(np.zeros((1, 2, 3, 4), dtype=np.uint8))

    with pytest.raises(ValueError, match="channel"):
        validate_frame(np.zeros((10, 10, 5), dtype=np.uint8))


def test_letterbox_unscale_roundtrip_and_edge_clipping() -> None:
    # 1280x720 landscape -> 640x640 letterbox: scale=0.5, new=(640, 360), pad_y=140
    frame = np.zeros((720, 1280, 3), dtype=np.uint8)
    _, info = letterbox_image(frame, target_size=(640, 640))
    assert pytest.approx(info.scale, rel=1e-5) == 0.5
    assert pytest.approx(info.pad_x, abs=1e-4) == 0.0
    assert pytest.approx(info.pad_y, abs=1e-4) == 140.0

    # Box inside content + box overhanging edges into padding
    boxes_lb = np.array(
        [
            [100.0, 200.0, 300.0, 350.0],
            [-20.0, 100.0, 700.0, 550.0],
        ],
        dtype=np.float32,
    )
    unscaled = unscale_boxes_xyxy(boxes_lb, info, clip=True)

    np.testing.assert_allclose(unscaled[0], [200.0, 120.0, 600.0, 420.0], atol=1e-3)
    np.testing.assert_allclose(unscaled[1], [0.0, 0.0, 1280.0, 720.0], atol=1e-3)


def test_unscale_empty_and_bad_shape() -> None:
    info = LetterboxInfo(
        orig_size=(1280, 720),
        new_size=(640, 360),
        scale=0.5,
        pad_x=0.0,
        pad_y=140.0,
        target_size=(640, 640),
    )
    empty = unscale_boxes_xyxy(np.empty((0, 4), dtype=np.float32), info)
    assert empty.shape == (0, 4)

    with pytest.raises(ValueError, match="shape"):
        unscale_boxes_xyxy(np.zeros((2, 3), dtype=np.float32), info)


def test_clip_box_xyxy_edge_and_degenerate_cases() -> None:
    assert clip_box_xyxy([-5.0, -2.0, 650.0, 490.0], 640, 480) == [0.0, 0.0, 640.0, 480.0]
    assert clip_box_xyxy([100.0, 100.0, 100.0, 200.0], 640, 480) is None
    assert clip_box_xyxy([200.0, 100.0, 100.0, 200.0], 640, 480) is None
    assert clip_box_xyxy([float("nan"), 10.0, 50.0, 50.0], 640, 480) is None
    assert clip_box_xyxy([10.0, 10.0, float("inf"), 50.0], 640, 480) is None


def test_compute_iou_handles_inverted_and_disjoint_boxes() -> None:
    assert compute_iou([10, 10, 50, 50], [10, 10, 50, 50]) == pytest.approx(1.0)
    assert compute_iou([0, 0, 10, 10], [20, 20, 30, 30]) == 0.0
    assert compute_iou([50, 50, 10, 10], [10, 10, 50, 50]) == 0.0


def test_class_aware_nms_preserves_distinct_classes() -> None:
    boxes = np.array(
        [
            [100.0, 100.0, 200.0, 200.0],  # class 1, high conf
            [102.0, 102.0, 198.0, 198.0],  # class 1, lower conf -> suppress
            [100.0, 100.0, 200.0, 200.0],  # class 3, overlapping -> KEEP
        ],
        dtype=np.float32,
    )
    scores = np.array([0.90, 0.70, 0.80], dtype=np.float32)
    class_ids = np.array([1, 1, 3], dtype=np.int64)

    keep = class_aware_nms(boxes, scores, class_ids, iou_threshold=0.5)
    assert keep.tolist() == [0, 2]

    empty_keep = class_aware_nms(
        np.empty((0, 4), dtype=np.float32),
        np.empty((0,), dtype=np.float32),
        np.empty((0,), dtype=np.int64),
    )
    assert empty_keep.shape == (0,)


def test_decode_yolo_predictions_empty_nan_clipping_and_letterbox() -> None:
    # 1. Empty detections
    zeros = np.zeros((1, 8, 8400), dtype=np.float32)
    assert decode_yolo_predictions(zeros, conf_threshold=0.45) == []

    # 2. NaN/Inf anchors ignored, edge box clipped, class-aware NMS preserves overlap
    preds = np.zeros((1, 8, 16), dtype=np.float32)
    # NaN anchor
    preds[0, 0, 0] = np.nan
    preds[0, 7, 0] = 0.99
    # Edge-crossing pothole (class 3)
    preds[0, 0:4, 1] = [0.02, 0.98, 0.10, 0.10]
    preds[0, 7, 1] = 0.88
    # Duplicate pothole (class 3) -> suppressed
    preds[0, 0:4, 2] = [0.02, 0.98, 0.10, 0.10]
    preds[0, 7, 2] = 0.65
    # Distinct class (class 0) same location -> retained with class_aware=True
    preds[0, 0:4, 3] = [0.02, 0.98, 0.10, 0.10]
    preds[0, 4, 3] = 0.82
    # Degenerate zero-width box -> filtered
    preds[0, 0:4, 4] = [0.5, 0.5, 0.0, 0.2]
    preds[0, 5, 4] = 0.95

    results = decode_yolo_predictions(
        preds,
        conf_threshold=0.45,
        iou_threshold=0.50,
        img_size=(640, 640),
        class_aware=True,
    )
    assert len(results) == 2
    assert results[0]["class_id"] == 3
    assert results[1]["class_id"] == 0
    for det in results:
        x1, y1, x2, y2 = det["bbox"]
        assert 0.0 <= x1 < x2 <= 640.0
        assert 0.0 <= y1 < y2 <= 640.0

    # 3. Letterbox inverse scaling into 1280x720 source frame
    lb_info = LetterboxInfo(
        orig_size=(1280, 720),
        new_size=(640, 360),
        scale=0.5,
        pad_x=0.0,
        pad_y=140.0,
        target_size=(640, 640),
    )
    lb_preds = np.zeros((1, 8, 4), dtype=np.float32)
    # Center of 640x640 letterbox -> center of 1280x720 frame
    lb_preds[0, 0:4, 0] = [0.5, 0.5, 0.25, 0.25]
    lb_preds[0, 7, 0] = 0.91
    mapped = decode_yolo_predictions(
        lb_preds,
        conf_threshold=0.5,
        img_size=(640, 640),
        letterbox_info=lb_info,
    )
    assert len(mapped) == 1
    assert mapped[0]["bbox"] == [480.0, 200.0, 800.0, 520.0]


def test_decode_yolo_predictions_validates_inputs() -> None:
    with pytest.raises(ValueError, match="3D"):
        decode_yolo_predictions(np.zeros((8, 10), dtype=np.float32))

    with pytest.raises(ValueError, match="conf_threshold"):
        decode_yolo_predictions(np.zeros((1, 8, 10), dtype=np.float32), conf_threshold=1.5)

    with pytest.raises(ValueError, match="iou_threshold"):
        decode_yolo_predictions(np.zeros((1, 8, 10), dtype=np.float32), iou_threshold=-0.1)


def test_latency_tracker_summary_uses_real_recorded_samples() -> None:
    tracker = LatencyTracker(max_samples=4)
    assert tracker.summary()["count"] == 0

    for idx, val in enumerate([10.0, 20.0, 30.0, 40.0, 50.0]):
        tracker.record(
            preprocess_ms=1.0,
            inference_ms=val,
            postprocess_ms=2.0,
            total_ms=val + 3.0,
        )
        assert tracker.summary()["count"] == min(idx + 1, 4)

    summary = tracker.summary()
    assert summary["count"] == 4
    # Window keeps last 4 values: [20, 30, 40, 50]
    assert summary["inference_ms"]["mean"] == pytest.approx(35.0)
    assert summary["inference_ms"]["min"] == pytest.approx(20.0)
    assert summary["inference_ms"]["max"] == pytest.approx(50.0)
    assert summary["inference_ms"]["p95"] >= summary["inference_ms"]["p50"]
