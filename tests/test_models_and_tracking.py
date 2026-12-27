"""CPU-only regression tests for detector wrapper, tracker, scene classifier, and surface filter."""

from pathlib import Path
from typing import Any

import numpy as np
import pytest

from road_damage.models import detector as detector_mod
from road_damage.models.detector import RoadDamageDetector
from road_damage.models.scene_classifier import SceneClassifier, SceneState
from road_damage.models.surface_filter import RoadSurfaceContextFilter
from road_damage.models.tracker import HazardTracker


def test_tracker_honors_min_hits_to_confirm_and_validates_config() -> None:
    with pytest.raises(ValueError, match="max_dist_threshold"):
        HazardTracker(max_dist_threshold=0.0)
    with pytest.raises(ValueError, match="min_hits_to_confirm"):
        HazardTracker(min_hits_to_confirm=0)
    with pytest.raises(ValueError, match="max_misses_to_drop"):
        HazardTracker(max_misses_to_drop=0)

    tracker = HazardTracker(min_hits_to_confirm=2)
    det = [{"class_id": 3, "confidence": 0.9, "bbox": [0.2, 0.4, 0.3, 0.5]}]
    _, logged1 = tracker.process_frame(det, timestamp=1.0)
    _, logged2 = tracker.process_frame(det, timestamp=1.1)
    _, logged3 = tracker.process_frame(det, timestamp=1.2)

    assert len(logged1) == 0
    assert len(logged2) == 1
    assert len(logged3) == 0


def test_tracker_handles_non_monotonic_timestamp_and_inverted_iou() -> None:
    assert HazardTracker._compute_iou([0.5, 0.5, 0.2, 0.2], [0.1, 0.1, 0.6, 0.6]) == 0.0

    tracker = HazardTracker(min_hits_to_confirm=2)
    det1 = [{"class_id": 0, "confidence": 0.8, "bbox": [0.2, 0.4, 0.3, 0.5]}]
    det2 = [{"class_id": 0, "confidence": 0.8, "bbox": [0.22, 0.42, 0.32, 0.52]}]
    tracker.process_frame(det1, timestamp=10.0)
    # Timestamp moves backwards -> must not explode velocity or corrupt last_timestamp
    tracker.process_frame(det2, timestamp=9.0)
    track = tracker.tracks[1]
    assert np.all(np.isfinite(track.velocity))
    assert track.last_timestamp == 10.0


def test_scene_classifier_validates_config_nan_and_frame_variants() -> None:
    with pytest.raises(ValueError, match="periodic_interval"):
        SceneClassifier(periodic_interval=0)
    with pytest.raises(ValueError, match="hysteresis_frames"):
        SceneClassifier(hysteresis_frames=0)

    clf = SceneClassifier(periodic_interval=1, hysteresis_frames=2)
    with pytest.raises(ValueError, match="finite"):
        clf.evaluate_frame(mock_road_prob=float("nan"))

    # Grayscale uniform frame -> NON_ROAD
    gray = np.full((64, 64), 120, dtype=np.uint8)
    r_gray = clf.evaluate_frame(frame_rgb=gray)
    assert r_gray["state"] == SceneState.NON_ROAD

    # Textured float32 [0, 1] low-saturation asphalt RGB frame -> ROAD probability stays high
    rng = np.random.default_rng(7)
    base = rng.uniform(0.2, 0.8, size=(64, 64, 1)).astype(np.float32)
    float_road = np.repeat(base, 3, axis=2)
    r_float = clf.evaluate_frame(frame_rgb=float_road)
    assert r_float["road_prob"] > 0.5

    # RGBA frame supported
    rgba = np.zeros((64, 64, 4), dtype=np.uint8)
    r_rgba = clf.evaluate_frame(frame_rgb=rgba)
    assert 0.0 <= r_rgba["road_prob"] <= 1.0


def test_surface_filter_rejects_malformed_and_zero_dim_inputs() -> None:
    with pytest.raises(ValueError, match="min_horizon_ratio"):
        RoadSurfaceContextFilter(min_horizon_ratio=1.5)

    filt = RoadSurfaceContextFilter()
    frame = np.full((100, 100, 3), 100, dtype=np.uint8)

    with pytest.raises(ValueError, match="positive"):
        filt.filter_detection(
            {"class_id": 0, "confidence": 0.4, "bbox": [10, 50, 40, 80]},
            frame,
            (0, 100),
        )

    assert (
        filt.filter_detection(
            {"class_id": 0, "confidence": 0.4, "bbox": [50, 60, 40, 80]},
            frame,
            (100, 100),
        )
        is False
    )
    assert (
        filt.filter_detection(
            {"class_id": 0, "confidence": float("nan"), "bbox": [10, 50, 40, 80]},
            frame,
            (100, 100),
        )
        is False
    )
    assert (
        filt.filter_detection(
            {"class_id": 0, "confidence": 0.4, "bbox": [float("inf"), 50, 40, 80]},
            frame,
            (100, 100),
        )
        is False
    )


def test_detector_default_repo_and_atomic_download_cleanup(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    assert RoadDamageDetector.DEFAULT_RELEASE_REPO == "tahadeab-ai/ai-road-damage-detection"

    class _FakeYOLO:
        def __init__(self, path: str):
            self.path = path
            self.names = {0: "D00", 3: "D40"}

        def export(self, **kwargs: Any) -> str:
            exported = tmp_path / "model.onnx"
            exported.write_bytes(b"fake-onnx")
            return str(exported)

    weights = tmp_path / "custom_best.pt"
    weights.write_bytes(b"dummy")
    monkeypatch.setattr(detector_mod, "YOLO", _FakeYOLO)

    det = RoadDamageDetector(model_name_or_path=str(weights))
    target_onnx = tmp_path / "nested" / "out.onnx"
    result_path = det.export_onnx(output_path=target_onnx, imgsz=640, opset=17)
    assert Path(result_path) == target_onnx
    assert target_onnx.read_bytes() == b"fake-onnx"

    # Simulated download failure leaves no partial file behind
    missing = tmp_path / "broken_ckpt.pt"

    def _boom(*args: Any, **kwargs: Any) -> Any:
        raise TimeoutError("timed out")

    monkeypatch.setattr(detector_mod.urllib.request, "urlopen", _boom)
    det._download_from_github_release(missing, timeout=1)
    assert not missing.exists()
    assert list(tmp_path.glob("*.tmp")) == []
