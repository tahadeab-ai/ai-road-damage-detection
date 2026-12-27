"""CPU-only tests for RoadDamagePredictor, video stream lifecycle, and visualizer."""

import threading
from pathlib import Path
from types import SimpleNamespace
from typing import Any

import cv2
import numpy as np
import pytest

from road_damage.inference import predictor as predictor_mod
from road_damage.inference.predictor import (
    DetectionItem,
    InferenceResult,
    RoadDamagePredictor,
)
from road_damage.utils.visualizer import RoadDamageVisualizer


class _TensorStub:
    def __init__(self, data: Any):
        self._data = data

    def item(self) -> Any:
        return self._data

    def tolist(self) -> Any:
        return list(self._data)


class _BoxesStub:
    def __init__(self, items: list[tuple[int, float, list[float]]]):
        self.cls = [_TensorStub(i[0]) for i in items]
        self.conf = [_TensorStub(i[1]) for i in items]
        self.xyxy = [_TensorStub(i[2]) for i in items]

    def __len__(self) -> int:
        return len(self.cls)


class _MockModelBackend:
    def __init__(
        self,
        items: list[tuple[int, float, list[float]]] | None = None,
        names: dict[int, str] | None = None,
        raise_on_predict: Exception | None = None,
        boxes_none: bool = False,
    ):
        self.items = items if items is not None else []
        self.names = names
        self.raise_on_predict = raise_on_predict
        self.boxes_none = boxes_none
        self.calls: list[dict[str, Any]] = []

    def predict(self, **kwargs: Any) -> list[Any]:
        self.calls.append(kwargs)
        if self.raise_on_predict is not None:
            raise self.raise_on_predict
        boxes = None if self.boxes_none else _BoxesStub(self.items)
        return [SimpleNamespace(boxes=boxes)]


class _FakeVideoCapture:
    def __init__(self, frames: list[tuple[bool, np.ndarray | None]], opened: bool = True):
        self._frames = list(frames)
        self._opened = opened
        self.released = False
        self.read_count = 0

    def isOpened(self) -> bool:
        return self._opened

    def read(self) -> tuple[bool, np.ndarray | None]:
        self.read_count += 1
        if not self._frames:
            return False, None
        return self._frames.pop(0)

    def release(self) -> None:
        self.released = True


def test_predictor_validates_thresholds() -> None:
    backend = _MockModelBackend()
    with pytest.raises(ValueError, match="conf_threshold"):
        RoadDamagePredictor(weights_or_model=backend, conf_threshold=1.2)
    with pytest.raises(ValueError, match="conf_threshold"):
        RoadDamagePredictor(weights_or_model=backend, conf_threshold=float("nan"))
    with pytest.raises(ValueError, match="iou_threshold"):
        RoadDamagePredictor(weights_or_model=backend, iou_threshold=-0.1)


def test_predictor_clips_boxes_filters_invalid_and_records_timings() -> None:
    backend = _MockModelBackend(
        items=[
            (3, 0.91, [-15.0, -10.0, 700.0, 500.0]),       # clipped to [0, 0, 640, 480]
            (0, 0.85, [100.0, 100.0, 100.0, 200.0]),       # degenerate -> dropped
            (1, 0.77, [float("nan"), 10.0, 50.0, 50.0]),   # NaN -> dropped
            (9, 0.66, [10.0, 20.0, 60.0, 80.0]),           # unknown class when names=None
        ],
        names=None,
    )
    predictor = RoadDamagePredictor(weights_or_model=backend, conf_threshold=0.25, iou_threshold=0.45)
    frame = np.zeros((480, 640, 3), dtype=np.uint8)

    result = predictor.predict_image(frame)

    assert result.image_size == [640, 480]
    assert len(result.detections) == 2
    assert result.detections[0].bbox_xyxy == [0, 0, 640, 480]
    assert result.detections[0].class_name == "Pothole"
    assert result.detections[1].class_name == "Class_9"
    assert result.timings_ms is not None
    assert result.timings_ms["total_ms"] >= 0.0
    assert predictor.latency_tracker.summary()["count"] == 1
    # Backward-compatible schema by default
    assert "timings_ms" not in result.to_dict()
    assert "timings_ms" in result.to_dict(include_timings=True)


def test_predictor_handles_empty_boxes_none_and_malformed_frames() -> None:
    predictor = RoadDamagePredictor(weights_or_model=_MockModelBackend(boxes_none=True))
    res = predictor.predict_image(np.zeros((100, 100, 3), dtype=np.uint8))
    assert res.detections == []

    with pytest.raises(ValueError, match="empty"):
        predictor.predict_image(np.empty((0, 0, 3), dtype=np.uint8))

    with pytest.raises(TypeError, match="image_input"):
        predictor.predict_image(12345)  # type: ignore[arg-type]


def test_predictor_file_input_passes_loaded_array_no_double_read(tmp_path: Path) -> None:
    img_path = tmp_path / "sample.png"
    img = np.full((120, 160, 3), 80, dtype=np.uint8)
    assert cv2.imwrite(str(img_path), img)

    backend = _MockModelBackend(items=[(3, 0.9, [10.0, 10.0, 50.0, 50.0])])
    predictor = RoadDamagePredictor(weights_or_model=backend)
    res = predictor.predict_image(img_path)

    assert res.image == "sample.png"
    assert res.image_size == [160, 120]
    assert isinstance(backend.calls[0]["source"], np.ndarray)


def test_predict_directory_case_insensitive_and_errors(tmp_path: Path) -> None:
    (tmp_path / "a.JPG").write_bytes(b"")
    img = np.zeros((32, 32, 3), dtype=np.uint8)
    assert cv2.imwrite(str(tmp_path / "b.PNG"), img)
    assert cv2.imwrite(str(tmp_path / "c.jpg"), img)
    (tmp_path / "a.JPG").unlink()

    predictor = RoadDamagePredictor(weights_or_model=_MockModelBackend())
    results = predictor.predict_directory(tmp_path, extensions=(".JPG", ".png"))
    assert [r.image for r in results] == ["b.PNG", "c.jpg"]

    with pytest.raises(NotADirectoryError):
        predictor.predict_directory(tmp_path / "missing")


def test_predict_stream_releases_capture_on_failure_and_respects_max_frames_zero(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # 1. Failed isOpened() still releases capture handle
    bad_cap = _FakeVideoCapture([], opened=False)
    monkeypatch.setattr(predictor_mod.cv2, "VideoCapture", lambda _src: bad_cap)
    predictor = RoadDamagePredictor(weights_or_model=_MockModelBackend())
    with pytest.raises(RuntimeError, match="Could not open video source"):
        list(predictor.predict_stream("bad.mp4"))
    assert bad_cap.released is True

    # 2. max_frames=0 yields 0 frames and does not read or open stream
    zero_cap = _FakeVideoCapture([(True, np.zeros((64, 64, 3), dtype=np.uint8))], opened=True)
    open_called = False

    def _fail_if_opened(_src: Any) -> _FakeVideoCapture:
        nonlocal open_called
        open_called = True
        return zero_cap

    monkeypatch.setattr(predictor_mod.cv2, "VideoCapture", _fail_if_opened)
    assert list(predictor.predict_stream("ok.mp4", max_frames=0)) == []
    assert open_called is False
    assert zero_cap.read_count == 0

    # 3. Negative max_frames rejected
    with pytest.raises(ValueError, match="max_frames"):
        list(predictor.predict_stream("ok.mp4", max_frames=-1))


def test_predict_stream_graceful_stop_event_and_exception_cleanup(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    frame = np.zeros((64, 64, 3), dtype=np.uint8)
    cap = _FakeVideoCapture([(True, frame), (True, frame), (True, frame)], opened=True)
    monkeypatch.setattr(predictor_mod.cv2, "VideoCapture", lambda _src: cap)

    stop_event = threading.Event()
    predictor = RoadDamagePredictor(weights_or_model=_MockModelBackend())
    emitted: list[InferenceResult] = []
    for res in predictor.predict_stream("stream.mp4", stop_event=stop_event):
        emitted.append(res)
        stop_event.set()
    assert len(emitted) == 1
    assert emitted[0].image == "frame_000000.jpg"
    assert cap.released is True

    # Exception during inference still releases capture
    err_cap = _FakeVideoCapture([(True, frame)], opened=True)
    monkeypatch.setattr(predictor_mod.cv2, "VideoCapture", lambda _src: err_cap)
    failing_predictor = RoadDamagePredictor(
        weights_or_model=_MockModelBackend(raise_on_predict=RuntimeError("boom"))
    )
    with pytest.raises(RuntimeError, match="boom"):
        list(failing_predictor.predict_stream("stream.mp4"))
    assert err_cap.released is True


def test_visualizer_clamps_top_edge_label_and_checks_imwrite(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    frame = np.zeros((100, 120, 3), dtype=np.uint8)
    result = InferenceResult(
        image="edge.png",
        image_size=[120, 100],
        detections=[
            DetectionItem(
                class_name="Pothole",
                class_id=3,
                confidence=0.95,
                bbox_xyxy=[-10, 0, 200, 150],
            )
        ],
    )
    out_file = tmp_path / "out.png"
    annotated = RoadDamageVisualizer.draw_detections(frame, result, output_path=out_file)
    assert annotated.shape == frame.shape
    assert out_file.is_file()
    # Original input frame must not be mutated
    assert int(frame.sum()) == 0

    monkeypatch.setattr(cv2, "imwrite", lambda _p, _img: False)
    with pytest.raises(OSError, match="Failed to write"):
        RoadDamageVisualizer.draw_detections(frame, result, output_path=tmp_path / "fail.png")
