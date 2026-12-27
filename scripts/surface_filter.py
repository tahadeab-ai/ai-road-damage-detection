"""Re-export shim for canonical surface filter in road_damage.models.surface_filter."""

from pathlib import Path
import sys

_SRC = str(Path(__file__).resolve().parent.parent / "src")
if _SRC not in sys.path:
    sys.path.insert(0, _SRC)

from road_damage.models.surface_filter import RoadSurfaceContextFilter  # noqa: E402

__all__ = ["RoadSurfaceContextFilter"]
