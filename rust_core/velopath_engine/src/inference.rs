use crate::types::{BoundingBox, DefectClass, RawDetection};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExecutionTier {
    Tier1NnapiCoreMlQnn,
    Tier2GpuDelegate,
    Tier3XnnpackCpu,
    Tier4SafeDiagnostic,
}

impl ExecutionTier {
    pub fn description(&self) -> &'static str {
        match self {
            ExecutionTier::Tier1NnapiCoreMlQnn => "Tier 1: Hardware NPU/DSP (NNAPI / CoreML / QNN)",
            ExecutionTier::Tier2GpuDelegate => "Tier 2: GPU Acceleration (OpenGL / Metal)",
            ExecutionTier::Tier3XnnpackCpu => "Tier 3: Multi-Threaded SIMD CPU (XNNPACK)",
            ExecutionTier::Tier4SafeDiagnostic => "Tier 4: Safe Diagnostic Mode (No-Crash Fallback)",
        }
    }
}

#[derive(Debug, Clone)]
pub struct ModelManifest {
    pub input_shape: [usize; 4], // [1, 640, 640, 3] or [1, 384, 512, 3]
    pub num_classes: usize,      // 4
    pub class_labels: [&'static str; 4],
    pub conf_threshold: f32,
    pub iou_threshold: f32,
}

impl Default for ModelManifest {
    fn default() -> Self {
        Self {
            input_shape: [1, 640, 640, 3],
            num_classes: 4,
            class_labels: ["D00", "D10", "D20", "D40"],
            conf_threshold: 0.25,
            iou_threshold: 0.45,
        }
    }
}

/// Vectorized Class-Aware Non-Maximum Suppression (NMS) in pure Rust (< 0.3ms)
pub fn class_aware_nms(
    mut candidates: Vec<RawDetection>,
    iou_threshold: f32,
) -> Vec<RawDetection> {
    if candidates.is_empty() {
        return Vec::new();
    }

    // Sort descending by confidence score
    candidates.sort_by(|a, b| b.confidence.partial_cmp(&a.confidence).unwrap_or(std::cmp::Ordering::Equal));

    let mut selected = Vec::with_capacity(candidates.len());
    let mut suppressed = vec![false; candidates.len()];

    for i in 0..candidates.len() {
        if suppressed[i] {
            continue;
        }

        let current = &candidates[i];
        selected.push(current.clone());

        for j in (i + 1)..candidates.len() {
            if suppressed[j] {
                continue;
            }

            // Class-aware: only suppress detections belonging to the SAME defect class
            if candidates[j].class == current.class {
                let iou = current.bbox.iou(&candidates[j].bbox);
                if iou >= iou_threshold {
                    suppressed[j] = true;
                }
            }
        }
    }

    selected
}

/// Validates and decodes raw anchor-free YOLO outputs in canonical channel-major layout
/// `[1, 4 + num_classes, num_anchors]` (matching `configs/model_metadata.json` and
/// `mobile_app/assets/models/model_manifest.json`) into normalized `RawDetection` candidates.
///
/// Channel layout per anchor `a` in `0..num_anchors`:
/// - `0 * num_anchors + a`: `x_center` (normalized)
/// - `1 * num_anchors + a`: `y_center` (normalized)
/// - `2 * num_anchors + a`: `width` (normalized)
/// - `3 * num_anchors + a`: `height` (normalized)
/// - `(4 + c) * num_anchors + a`: score for class `c`
pub fn try_decode_yolo_tensor(
    tensor_data: &[f32],
    num_classes: usize,
    num_anchors: usize,
    conf_threshold: f32,
) -> Result<Vec<RawDetection>, String> {
    if num_classes == 0 {
        return Err("num_classes must be >= 1".to_string());
    }
    if !conf_threshold.is_finite() || !(0.0..=1.0).contains(&conf_threshold) {
        return Err(format!(
            "conf_threshold must be finite and in [0.0, 1.0], got {conf_threshold}"
        ));
    }

    let channels = 4usize
        .checked_add(num_classes)
        .ok_or_else(|| "Channel count overflow".to_string())?;
    let expected_len = channels
        .checked_mul(num_anchors)
        .ok_or_else(|| "Tensor size overflow".to_string())?;

    if tensor_data.len() != expected_len {
        return Err(format!(
            "Invalid YOLO tensor length: expected {expected_len} elements for shape [1, {channels}, {num_anchors}], got {}",
            tensor_data.len()
        ));
    }
    if num_anchors == 0 {
        return Ok(Vec::new());
    }

    let mut detections = Vec::new();
    let ch_cx = &tensor_data[0..num_anchors];
    let ch_cy = &tensor_data[num_anchors..2 * num_anchors];
    let ch_w = &tensor_data[2 * num_anchors..3 * num_anchors];
    let ch_h = &tensor_data[3 * num_anchors..4 * num_anchors];

    for a in 0..num_anchors {
        let cx = ch_cx[a];
        let cy = ch_cy[a];
        let w = ch_w[a];
        let h = ch_h[a];
        if !(cx.is_finite() && cy.is_finite() && w.is_finite() && h.is_finite()) {
            continue;
        }

        // Find max class confidence (strict `>` preserves lowest class index on ties, matching np.argmax)
        let mut max_conf = f32::NEG_INFINITY;
        let mut best_class = 0usize;
        let mut all_scores_finite = true;
        for c in 0..num_classes {
            let score = tensor_data[(4 + c) * num_anchors + a];
            if !score.is_finite() {
                all_scores_finite = false;
                break;
            }
            if score > max_conf {
                max_conf = score;
                best_class = c;
            }
        }
        if !all_scores_finite || max_conf < conf_threshold {
            continue;
        }

        if let Some(defect_class) = DefectClass::from_id(best_class) {
            let xmin = (cx - w / 2.0).clamp(0.0, 1.0);
            let ymin = (cy - h / 2.0).clamp(0.0, 1.0);
            let xmax = (cx + w / 2.0).clamp(0.0, 1.0);
            let ymax = (cy + h / 2.0).clamp(0.0, 1.0);
            if xmax <= xmin || ymax <= ymin {
                continue;
            }

            detections.push(RawDetection {
                class: defect_class,
                confidence: max_conf,
                bbox: BoundingBox::new(ymin, xmin, ymax, xmax),
            });
        }
    }

    Ok(detections)
}

/// Decodes raw anchor-free YOLO outputs in channel-major layout `[1, 4 + num_classes, num_anchors]`.
/// Returns an empty `Vec` if validation fails; use [`try_decode_yolo_tensor`] to inspect errors.
pub fn decode_yolo_tensor(
    tensor_data: &[f32],
    num_classes: usize,
    num_anchors: usize,
    conf_threshold: f32,
) -> Vec<RawDetection> {
    try_decode_yolo_tensor(tensor_data, num_classes, num_anchors, conf_threshold)
        .unwrap_or_default()
}

/// Trait representing an abstract hardware-accelerated inference backend
pub trait InferenceBackend: Send + Sync {
    fn execution_tier(&self) -> ExecutionTier;
    fn run_inference(&self, input_tensor: &[f32]) -> Result<Vec<RawDetection>, String>;
}

/// Mock/Diagnostic Safe Inference Engine for CI and environments without mobile NPU delegates
pub struct DiagnosticInferenceBackend {
    manifest: ModelManifest,
}

impl DiagnosticInferenceBackend {
    pub fn new(manifest: ModelManifest) -> Self {
        Self { manifest }
    }
}

impl InferenceBackend for DiagnosticInferenceBackend {
    fn execution_tier(&self) -> ExecutionTier {
        ExecutionTier::Tier4SafeDiagnostic
    }

    fn run_inference(&self, _input_tensor: &[f32]) -> Result<Vec<RawDetection>, String> {
        // Safe diagnostic fallback: returns empty list cleanly without panicking
        Ok(Vec::new())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn set_anchor(
        tensor: &mut [f32],
        num_anchors: usize,
        anchor_idx: usize,
        box_xywh: [f32; 4],
        scores: [f32; 4],
    ) {
        for (ch, val) in box_xywh.into_iter().enumerate() {
            tensor[ch * num_anchors + anchor_idx] = val;
        }
        for (cls, score) in scores.into_iter().enumerate() {
            tensor[(4 + cls) * num_anchors + anchor_idx] = score;
        }
    }

    #[test]
    fn test_decode_yolo_tensor_channel_major_8x8400_python_parity() {
        // Exact synthetic [1, 8, 8400] fixture matching scripts/validate_onnx.py & geometry.py
        let num_anchors = 8400usize;
        let mut tensor = vec![0.0f32; 8 * num_anchors];

        // 1. Primary pothole (D40 -> class 3) at anchor 100
        set_anchor(&mut tensor, num_anchors, 100, [0.300, 0.450, 0.120, 0.160], [0.010, 0.020, 0.010, 0.890]);
        // 2. Overlapping duplicate pothole at anchor 101 (suppressed by class-aware NMS @ IoU 0.50)
        set_anchor(&mut tensor, num_anchors, 101, [0.305, 0.452, 0.118, 0.158], [0.0, 0.0, 0.0, 0.720]);
        // 3. Independent transverse crack (D10 -> class 1) at anchor 500
        set_anchor(&mut tensor, num_anchors, 500, [0.650, 0.750, 0.250, 0.080], [0.020, 0.940, 0.010, 0.010]);
        // 4. Below-threshold noise at anchor 800
        set_anchor(&mut tensor, num_anchors, 800, [0.100, 0.100, 0.050, 0.050], [0.250, 0.150, 0.0, 0.0]);

        let raw = try_decode_yolo_tensor(&tensor, 4, num_anchors, 0.45)
            .expect("valid [1, 8, 8400] channel-major tensor");
        assert_eq!(raw.len(), 3);

        let kept = class_aware_nms(raw, 0.50);
        assert_eq!(kept.len(), 2);

        // Highest score first: D10 (0.94) -> 640px bbox [336.0, 454.4, 496.0, 505.6]
        assert_eq!(kept[0].class, DefectClass::D10);
        assert!((kept[0].confidence - 0.94).abs() < 1e-5);
        assert!((kept[0].bbox.xmin * 640.0 - 336.0).abs() < 1e-2);
        assert!((kept[0].bbox.ymin * 640.0 - 454.4).abs() < 1e-2);
        assert!((kept[0].bbox.xmax * 640.0 - 496.0).abs() < 1e-2);
        assert!((kept[0].bbox.ymax * 640.0 - 505.6).abs() < 1e-2);

        // Second: D40 (0.89) -> 640px bbox [153.6, 236.8, 230.4, 339.2]
        assert_eq!(kept[1].class, DefectClass::D40);
        assert!((kept[1].confidence - 0.89).abs() < 1e-5);
        assert!((kept[1].bbox.xmin * 640.0 - 153.6).abs() < 1e-2);
        assert!((kept[1].bbox.ymin * 640.0 - 236.8).abs() < 1e-2);
        assert!((kept[1].bbox.xmax * 640.0 - 230.4).abs() < 1e-2);
        assert!((kept[1].bbox.ymax * 640.0 - 339.2).abs() < 1e-2);
    }

    #[test]
    fn test_decode_yolo_tensor_filters_nan_inf_edge_and_degenerate() {
        let num_anchors = 16usize;
        let mut tensor = vec![0.0f32; 8 * num_anchors];

        // NaN box coordinate -> skipped
        set_anchor(&mut tensor, num_anchors, 0, [f32::NAN, 0.5, 0.2, 0.2], [0.0, 0.0, 0.0, 0.99]);
        // Inf class score -> skipped
        set_anchor(&mut tensor, num_anchors, 1, [0.5, 0.5, 0.2, 0.2], [0.0, f32::INFINITY, 0.0, 0.80]);
        // Edge-crossing box clipped cleanly to [0.0, 1.0]
        set_anchor(&mut tensor, num_anchors, 2, [0.02, 0.98, 0.10, 0.10], [0.0, 0.0, 0.0, 0.88]);
        // Overlapping distinct class (D00) -> retained by class-aware NMS
        set_anchor(&mut tensor, num_anchors, 3, [0.02, 0.98, 0.10, 0.10], [0.82, 0.0, 0.0, 0.0]);
        // Zero-width degenerate box -> skipped
        set_anchor(&mut tensor, num_anchors, 4, [0.5, 0.5, 0.0, 0.2], [0.0, 0.95, 0.0, 0.0]);

        let raw = try_decode_yolo_tensor(&tensor, 4, num_anchors, 0.45).expect("valid tensor");
        let kept = class_aware_nms(raw, 0.50);
        assert_eq!(kept.len(), 2);
        assert_eq!(kept[0].class, DefectClass::D40);
        assert_eq!(kept[0].bbox, BoundingBox::new(0.93, 0.0, 1.0, 0.07));
        assert_eq!(kept[1].class, DefectClass::D00);
    }

    #[test]
    fn test_decode_yolo_tensor_validates_length_and_params() {
        // Empty anchors with empty slice is valid
        assert_eq!(try_decode_yolo_tensor(&[], 4, 0, 0.45).unwrap().len(), 0);
        // Truncated tensor rejected
        assert!(try_decode_yolo_tensor(&[0.0; 7], 4, 1, 0.45).is_err());
        assert!(decode_yolo_tensor(&[0.0; 7], 4, 1, 0.45).is_empty());
        // Oversized/mismatched tensor rejected
        assert!(try_decode_yolo_tensor(&[0.0; 9], 4, 1, 0.45).is_err());
        // Invalid params rejected
        assert!(try_decode_yolo_tensor(&[], 0, 0, 0.45).is_err());
        assert!(try_decode_yolo_tensor(&[0.0; 8], 4, 1, f32::NAN).is_err());
        assert!(try_decode_yolo_tensor(&[0.0; 8], 4, 1, 1.5).is_err());
    }

    #[test]
    fn test_decode_yolo_tensor_does_not_misread_anchor_major_layout() {
        // Put a single detection encoded in legacy anchor-major order for num_anchors=4:
        // [cx, cy, w, h, d00, d10, d20, d40] at slots 0..8, zeros elsewhere.
        let num_anchors = 4usize;
        let mut anchor_major = vec![0.0f32; 8 * num_anchors];
        anchor_major[0..8].copy_from_slice(&[0.5, 0.5, 0.2, 0.2, 0.0, 0.0, 0.0, 0.95]);

        // Under channel-major decoding, slot 7 is cy of anchor 3 (score channels 16..32 are 0.0).
        let decoded = decode_yolo_tensor(&anchor_major, 4, num_anchors, 0.45);
        assert!(decoded.is_empty());
    }
}
