"""Re-export shim for canonical scene classifier in road_damage.models.scene_classifier."""

from pathlib import Path
import sys

_SRC = str(Path(__file__).resolve().parent.parent / "src")
if _SRC not in sys.path:
    sys.path.insert(0, _SRC)

from road_damage.models.scene_classifier import SceneClassifier, SceneState  # noqa: E402

__all__ = ["SceneClassifier", "SceneState"]
