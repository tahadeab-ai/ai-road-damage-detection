"""
Road Damage Detector model wrapper.
Manages YOLO architectures (YOLO11 / YOLOv8), local checkpoints,
safe GitHub Release weights fallback downloading, and ONNX export.
"""

import hashlib
import logging
import os
from pathlib import Path
import re
import shutil
import tempfile
from typing import Any
import urllib.error
import urllib.request

try:
    from ultralytics import YOLO
except ImportError:
    YOLO = None  # Lazy/optional import for environments where ultralytics is installed later

logger = logging.getLogger(__name__)
_REPO_PATTERN = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")


class RoadDamageDetector:
    """
    Production wrapper for Road Damage Object Detection.
    Loads models from local disk or downloads automatically from GitHub Releases.
    """

    DEFAULT_RELEASE_REPO = "tahadeab-ai/ai-road-damage-detection"
    DEFAULT_RELEASE_TAG = "v1.0.0-weights"

    def __init__(
        self,
        model_name_or_path: str = "yolo11n.pt",
        github_repo: str | None = None,
        release_tag: str | None = None,
        device: str | None = None,
        download_timeout: int = 30,
        expected_sha256: str | None = None,
    ):
        self.model_name_or_path = model_name_or_path
        self.github_repo = github_repo or os.getenv("GITHUB_REPOSITORY", self.DEFAULT_RELEASE_REPO)
        self.release_tag = release_tag or os.getenv("RELEASE_TAG", self.DEFAULT_RELEASE_TAG)
        self.device = device
        self.download_timeout = download_timeout
        self.expected_sha256 = expected_sha256
        self.model: Any | None = None
        self._ensure_weights_and_load()

    def _ensure_weights_and_load(self) -> None:
        """Loads model weights, downloading from GitHub Release if missing."""
        weights_path = Path(self.model_name_or_path)

        if (
            not weights_path.exists()
            and not self.model_name_or_path.endswith((".yaml", ".yml"))
            and not self.model_name_or_path.startswith(("yolo11", "yolov8"))
        ):
            logger.info("Checkpoint '%s' not found locally.", self.model_name_or_path)
            self._download_from_github_release(
                weights_path,
                timeout=self.download_timeout,
                expected_sha256=self.expected_sha256,
            )

        if YOLO is None:
            raise ImportError(
                "Ultralytics is not installed. Please install via: pip install ultralytics"
            )

        logger.info("Loading YOLO model: %s", self.model_name_or_path)
        self.model = YOLO(str(self.model_name_or_path))
        if self.device:
            self.model.to(self.device)

    def _download_from_github_release(
        self,
        target_path: Path,
        timeout: int = 30,
        expected_sha256: str | None = None,
        chunk_size: int = 1024 * 1024,
    ) -> bool:
        """Downloads checkpoint asset from GitHub Releases atomically with timeout."""
        if timeout <= 0:
            raise ValueError(f"timeout must be positive, got {timeout}")
        if not _REPO_PATTERN.match(self.github_repo):
            raise ValueError(f"Invalid GitHub repository format: {self.github_repo!r}")

        filename = target_path.name
        if not filename or filename in (".", ".."):
            raise ValueError(f"Invalid target checkpoint filename: {target_path!r}")

        url = f"https://github.com/{self.github_repo}/releases/download/{self.release_tag}/{filename}"
        logger.info("Attempting to download release checkpoint from: %s", url)
        target_path.parent.mkdir(parents=True, exist_ok=True)

        tmp_path: Path | None = None
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "RoadDamageDetector/1.0"})
            digest = hashlib.sha256()
            with tempfile.NamedTemporaryFile(
                dir=str(target_path.parent),
                prefix=f".{filename}.",
                suffix=".tmp",
                delete=False,
            ) as tmp_file:
                tmp_path = Path(tmp_file.name)
                with urllib.request.urlopen(req, timeout=timeout) as response:  # noqa: S310
                    while True:
                        chunk = response.read(chunk_size)
                        if not chunk:
                            break
                        tmp_file.write(chunk)
                        digest.update(chunk)

            if expected_sha256 is not None:
                actual = digest.hexdigest()
                if actual != expected_sha256.strip().lower():
                    raise ValueError(
                        f"SHA-256 mismatch for {filename}: "
                        f"expected {expected_sha256.strip().lower()}, got {actual}"
                    )

            os.replace(tmp_path, target_path)
            tmp_path = None
            logger.info("Successfully downloaded %s to %s", filename, target_path)
            return True
        except (urllib.error.URLError, OSError, TimeoutError, ValueError) as exc:
            logger.warning(
                "Could not fetch '%s' from GitHub Releases (%s). Falling back if available.",
                filename,
                exc,
            )
            return False
        finally:
            if tmp_path is not None and tmp_path.exists():
                tmp_path.unlink(missing_ok=True)

    def export_onnx(
        self,
        output_path: str | Path | None = None,
        dynamic: bool = True,
        opset: int = 17,
        imgsz: int = 640,
    ) -> str:
        """Exports the trained model to optimized ONNX format and optionally moves to output_path."""
        if self.model is None:
            raise RuntimeError("Model is not initialized.")
        if opset <= 0:
            raise ValueError(f"opset must be positive, got {opset}")
        if imgsz <= 0:
            raise ValueError(f"imgsz must be positive, got {imgsz}")

        logger.info("Exporting model to ONNX (dynamic=%s, opset=%d, imgsz=%d)...", dynamic, opset, imgsz)
        exported_path = Path(
            self.model.export(
                format="onnx",
                dynamic=dynamic,
                opset=opset,
                imgsz=imgsz,
                simplify=True,
            )
        )
        if output_path is not None:
            dest = Path(output_path)
            dest.parent.mkdir(parents=True, exist_ok=True)
            if exported_path.resolve() != dest.resolve():
                shutil.move(str(exported_path), str(dest))
            return str(dest)
        return str(exported_path)

    @property
    def class_names(self) -> dict[int, str]:
        """Returns the dictionary mapping class IDs to class names."""
        names = getattr(self.model, "names", None) if self.model is not None else None
        if isinstance(names, dict):
            return names
        return {
            0: "D00_Longitudinal_Crack",
            1: "D10_Transverse_Crack",
            2: "D20_Alligator_Crack",
            3: "D40_Pothole",
        }
