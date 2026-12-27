"""CPU-only contract tests for CLI entrypoint, config files, and validator scripts."""

import json
from pathlib import Path
from typing import Any

import cv2
import numpy as np
import pytest
import yaml

from road_damage.inference import cli
from road_damage.inference.predictor import DetectionItem, InferenceResult

REPO_ROOT = Path(__file__).resolve().parent.parent


class _StubPredictor:
    def __init__(self, **_kwargs: Any):
        self.calls: list[str] = []

    def predict_image(self, image_input: Any, conf: float | None = None) -> InferenceResult:
        self.calls.append(f"image:{image_input}")
        return InferenceResult(
            image=Path(image_input).name if isinstance(image_input, (str, Path)) else "frame.jpg",
            image_size=[64, 48],
            detections=[
                DetectionItem(
                    class_name="Pothole",
                    class_id=3,
                    confidence=0.91,
                    bbox_xyxy=[10, 12, 30, 36],
                )
            ],
            timings_ms={"preprocess_ms": 0.1, "inference_ms": 0.2, "postprocess_ms": 0.1, "total_ms": 0.4},
        )

    def predict_directory(self, directory_path: Any, conf: float | None = None) -> list[InferenceResult]:
        return [self.predict_image(Path(directory_path) / "frame.png", conf=conf)]

    def predict_stream(
        self,
        video_source: Any,
        conf: float | None = None,
        max_frames: int | None = None,
        stop_event: Any = None,
    ):
        yield self.predict_image("frame_000000.jpg", conf=conf)


def test_cli_healthcheck_passes_without_gpu(capsys: pytest.CaptureFixture[str]) -> None:
    rc = cli.main(["--healthcheck"])
    captured = capsys.readouterr()
    assert rc == 0
    payload = json.loads(captured.out)
    assert payload["status"] == "ok"


def test_cli_image_json_and_timings(
    tmp_path: Path,
    capsys: pytest.CaptureFixture[str],
) -> None:
    img_path = tmp_path / "road.png"
    assert cv2.imwrite(str(img_path), np.zeros((48, 64, 3), dtype=np.uint8))
    out_json = tmp_path / "result.json"

    rc = cli.main(
        [
            "--image",
            str(img_path),
            "--include-timings",
            "--output-json",
            str(out_json),
        ],
        predictor_factory=lambda **kw: _StubPredictor(**kw),
    )
    assert rc == 0
    assert out_json.is_file()
    data = json.loads(out_json.read_text(encoding="utf-8"))
    assert len(data) == 1
    assert data[0]["image"] == "road.png"
    assert "timings_ms" in data[0]


def test_cli_rejects_malformed_arguments(capsys: pytest.CaptureFixture[str]) -> None:
    assert cli.main(["--conf", "1.5", "--image", "x.jpg"]) != 0
    assert cli.main(["--iou", "-0.2", "--image", "x.jpg"]) != 0
    assert cli.main(["--max-frames", "-3", "--video", "0"]) != 0
    assert cli.main([]) != 0


def test_cli_env_defaults_and_graceful_runtime_error(
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    monkeypatch.setenv("CONF_THRESHOLD", "0.55")
    monkeypatch.setenv("IOU_THRESHOLD", "0.40")
    monkeypatch.setenv("MODEL_WEIGHTS", "custom.pt")
    monkeypatch.setenv("DEVICE", "cpu")

    seen: dict[str, Any] = {}

    def _factory(**kwargs: Any) -> _StubPredictor:
        seen.update(kwargs)
        return _StubPredictor(**kwargs)

    rc = cli.main(["--image", "demo.jpg"], predictor_factory=_factory)
    assert rc == 0
    assert seen["conf_threshold"] == pytest.approx(0.55)
    assert seen["iou_threshold"] == pytest.approx(0.40)
    assert seen["weights_or_model"] == "custom.pt"
    assert seen["device"] == "cpu"

    # Malformed env var returns clean error code
    monkeypatch.setenv("CONF_THRESHOLD", "not-a-float")
    assert cli.main(["--healthcheck"]) != 0


def test_configs_reference_existing_repo_paths() -> None:
    meta = json.loads((REPO_ROOT / "configs" / "model_metadata.json").read_text(encoding="utf-8"))
    assert not meta["provenance"]["training_config_file"].startswith("ai/")
    assert not meta["provenance"]["dataset_binding"].startswith("ai/")
    assert (REPO_ROOT / meta["provenance"]["training_config_file"]).is_file()
    assert (REPO_ROOT / meta["provenance"]["dataset_binding"]).is_file()

    train_cfg = yaml.safe_load((REPO_ROOT / "configs" / "training_config.yaml").read_text(encoding="utf-8"))
    assert (REPO_ROOT / train_cfg["dataset"]["config_path"]).is_file()

    exp_cfg = yaml.safe_load((REPO_ROOT / "configs" / "experiments_config.yaml").read_text(encoding="utf-8"))
    assert (REPO_ROOT / exp_cfg["dataset_binding"]["config"]).is_file()
