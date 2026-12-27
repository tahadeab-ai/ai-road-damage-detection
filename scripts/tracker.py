"""Re-export shim for canonical tracker implementation in road_damage.models.tracker."""

from pathlib import Path
import sys

_SRC = str(Path(__file__).resolve().parent.parent / "src")
if _SRC not in sys.path:
    sys.path.insert(0, _SRC)

from road_damage.models.tracker import HazardTracker, TrackedHazard, TrackState  # noqa: E402

__all__ = ["HazardTracker", "TrackState", "TrackedHazard"]
