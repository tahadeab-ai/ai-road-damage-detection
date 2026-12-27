"""Command-line entrypoint for Road Damage Detection inference and CPU healthchecks."""

import argparse
from collections.abc import Callable, Sequence
import json
import os
from pathlib import Path
import signal
import sys
import threading
from typing import Any

import numpy as np

from road_damage.inference.geometry import (
    decode_yolo_predictions,
    validate_unit_interval,
)
from road_damage.inference.predictor import RoadDamagePredictor
from road_damage.models.tracker import HazardTracker


def _env_float(name: str, default: float) -> float:
    raw = os.getenv(name)
    if raw is None or raw == "":
        return default
    try:
        value = float(raw)
    except ValueError as exc:
        raise ValueError(f"Environment variable {name} must be a valid float, got {raw!r}") from exc
    return validate_unit_interval(value, name)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="road-damage-infer",
        description="Run road-damage object detection on images, directories, or video streams.",
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--healthcheck", action="store_true", help="Run CPU pipeline readiness check.")
    mode.add_argument("--image", type=str, help="Path to a single input image.")
    mode.add_argument("--dir", dest="directory", type=str, help="Directory of input images.")
    mode.add_argument("--video", type=str, help="Video file path, RTSP URL, or camera index.")

    parser.add_argument(
        "--weights",
        type=str,
        default=os.getenv("MODEL_WEIGHTS", "yolo11n.pt"),
        help="Model checkpoint path or name (env: MODEL_WEIGHTS).",
    )
    parser.add_argument(
        "--conf",
        type=float,
        default=None,
        help="Confidence threshold in [0, 1] (env: CONF_THRESHOLD).",
    )
    parser.add_argument(
        "--iou",
        type=float,
        default=None,
        help="IoU threshold in [0, 1] (env: IOU_THRESHOLD).",
    )
    parser.add_argument(
        "--device",
        type=str,
        default=os.getenv("DEVICE") or None,
        help="Inference device e.g. 'cpu' or 'cuda:0' (env: DEVICE).",
    )
    parser.add_argument(
        "--max-frames",
        type=int,
        default=None,
        help="Maximum frames to process in --video mode.",
    )
    parser.add_argument(
        "--output-json",
        type=str,
        default=None,
        help="Optional output path for JSON results.",
    )
    parser.add_argument(
        "--include-timings",
        action="store_true",
        help="Include measured stage latency timings (ms) in JSON output.",
    )
    return parser


def _run_healthcheck() -> dict[str, Any]:
    """Verifies CPU inference pipeline primitives without downloading model weights."""
    synthetic = np.zeros((1, 8, 4), dtype=np.float32)
    decoded = decode_yolo_predictions(synthetic, conf_threshold=0.5, iou_threshold=0.5)
    tracker = HazardTracker()
    alerts, incidents = tracker.process_frame(decoded, timestamp=0.0)
    return {
        "status": "ok",
        "mode": "cpu_ready",
        "decoded_count": len(decoded),
        "active_tracks": len(alerts),
        "incidents": len(incidents),
    }


def _parse_video_source(raw: str) -> str | int:
    return int(raw) if raw.isdigit() else raw


def main(
    argv: Sequence[str] | None = None,
    predictor_factory: Callable[..., Any] | None = None,
) -> int:
    parser = build_parser()
    try:
        args = parser.parse_args(argv)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 2

    try:
        conf = (
            validate_unit_interval(args.conf, "conf")
            if args.conf is not None
            else _env_float("CONF_THRESHOLD", 0.25)
        )
        iou = (
            validate_unit_interval(args.iou, "iou")
            if args.iou is not None
            else _env_float("IOU_THRESHOLD", 0.45)
        )
        if args.max_frames is not None and args.max_frames < 0:
            raise ValueError(f"max_frames must be >= 0, got {args.max_frames}")

        if args.healthcheck:
            print(json.dumps(_run_healthcheck()))
            return 0

        if not any((args.image, args.directory, args.video)):
            parser.print_usage(sys.stderr)
            print("Error: specify one of --healthcheck, --image, --dir, or --video.", file=sys.stderr)
            return 2

        factory = predictor_factory or RoadDamagePredictor
        predictor = factory(
            weights_or_model=args.weights,
            conf_threshold=conf,
            iou_threshold=iou,
            device=args.device,
        )

        stop_event = threading.Event()
        prev_sigint = None
        prev_sigterm = None
        in_main_thread = threading.current_thread() is threading.main_thread()

        if in_main_thread:
            def _handle_stop(_signum: int, _frame: Any) -> None:
                stop_event.set()

            prev_sigint = signal.getsignal(signal.SIGINT)
            signal.signal(signal.SIGINT, _handle_stop)
            if hasattr(signal, "SIGTERM"):
                prev_sigterm = signal.getsignal(signal.SIGTERM)
                signal.signal(signal.SIGTERM, _handle_stop)

        try:
            if args.image:
                results = [predictor.predict_image(args.image, conf=conf)]
            elif args.directory:
                results = predictor.predict_directory(args.directory, conf=conf)
            else:
                source = _parse_video_source(args.video)
                results = list(
                    predictor.predict_stream(
                        source,
                        conf=conf,
                        max_frames=args.max_frames,
                        stop_event=stop_event,
                    )
                )
        finally:
            if in_main_thread:
                if prev_sigint is not None:
                    signal.signal(signal.SIGINT, prev_sigint)
                if prev_sigterm is not None and hasattr(signal, "SIGTERM"):
                    signal.signal(signal.SIGTERM, prev_sigterm)

        payload = [res.to_dict(include_timings=args.include_timings) for res in results]
        output_text = json.dumps(payload, indent=2)
        if args.output_json:
            out_path = Path(args.output_json)
            out_path.parent.mkdir(parents=True, exist_ok=True)
            out_path.write_text(output_text, encoding="utf-8")
        else:
            print(output_text)
        return 0
    except (ValueError, TypeError, FileNotFoundError, NotADirectoryError, RuntimeError, OSError, ImportError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
