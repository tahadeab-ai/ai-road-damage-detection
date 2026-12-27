"""
Visualizer utility for Road Damage Bounding Boxes.
Draws color-coded bounding boxes, labels, and generates comparison panels.
"""

import logging
from pathlib import Path
from typing import ClassVar

import numpy as np

try:
    import cv2
except ImportError:
    cv2 = None

from road_damage.inference.geometry import clip_box_xyxy, validate_frame
from road_damage.inference.predictor import InferenceResult

logger = logging.getLogger(__name__)


class RoadDamageVisualizer:
    """
    Renders styled bounding boxes and labels for Road Damage classes.
    """

    CLASS_COLORS: ClassVar[dict[int, tuple[int, int, int]]] = {
        0: (255, 191, 0),   # D00: Deep Sky Blue / Cyan (BGR)
        1: (50, 205, 50),   # D10: Lime Green (BGR)
        2: (0, 140, 255),   # D20: Orange (BGR)
        3: (34, 34, 220),   # D40: Crimson Red (BGR)
    }

    @classmethod
    def draw_detections(
        cls,
        image: str | Path | np.ndarray,
        inference_result: InferenceResult,
        output_path: str | Path | None = None,
        line_thickness: int = 2,
    ) -> np.ndarray:
        """
        Overlays detection bounding boxes and confidence tags onto the image.
        """
        if cv2 is None:
            raise ImportError(
                "OpenCV (cv2) is required for visualization. Install opencv-python-headless."
            )
        if line_thickness < 1:
            raise ValueError(f"line_thickness must be >= 1, got {line_thickness}")

        if isinstance(image, (str, Path)):
            canvas = cv2.imread(str(image))
            if canvas is None:
                raise ValueError(f"Unable to read image at: {image}")
        else:
            validate_frame(image)
            canvas = image.copy()

        img_h, img_w = int(canvas.shape[0]), int(canvas.shape[1])

        for det in inference_result.detections:
            clipped = clip_box_xyxy(det.bbox_xyxy, img_w, img_h)
            if clipped is None:
                continue
            x1, y1, x2, y2 = (int(round(coord)) for coord in clipped)
            x1 = max(0, min(x1, img_w - 1))
            y1 = max(0, min(y1, img_h - 1))
            x2 = max(0, min(x2, img_w - 1))
            y2 = max(0, min(y2, img_h - 1))
            if x2 <= x1 or y2 <= y1:
                continue

            color = cls.CLASS_COLORS.get(det.class_id, (0, 255, 255))
            cv2.rectangle(canvas, (x1, y1), (x2, y2), color, line_thickness)

            label = f"{det.class_name} {det.confidence:.2f}"
            font = cv2.FONT_HERSHEY_SIMPLEX
            font_scale = 0.5
            thickness = 1
            (text_w, text_h), baseline = cv2.getTextSize(label, font, font_scale, thickness)
            banner_h = text_h + baseline + 4

            if y1 >= banner_h:
                tag_y1 = y1 - banner_h
                tag_y2 = y1
            else:
                tag_y1 = y1
                tag_y2 = min(img_h - 1, y1 + banner_h)

            tag_x2 = min(img_w - 1, x1 + text_w + 6)
            text_y = max(text_h + 1, tag_y2 - baseline - 2)

            cv2.rectangle(canvas, (x1, tag_y1), (tag_x2, tag_y2), color, -1)
            cv2.putText(
                canvas,
                label,
                (min(img_w - 1, x1 + 3), min(img_h - 1, text_y)),
                font,
                font_scale,
                (255, 255, 255),
                thickness,
                lineType=cv2.LINE_AA,
            )

        if output_path is not None:
            out_p = Path(output_path)
            out_p.parent.mkdir(parents=True, exist_ok=True)
            if not cv2.imwrite(str(out_p), canvas):
                raise OSError(f"Failed to write annotated image to: {out_p}")
            logger.info("Annotated image saved to: %s", out_p)

        return canvas
