use crate::types::RoadRoiConfig;
use fast_image_resize as fr;

/// Frame buffer formats supported by the zero-copy pre-processor
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameFormat {
    Rgb8,
    Bgra8,
    Yuv420SemiPlanar, // NV12 / NV21
}

/// Raw frame view from camera input
pub struct RawFrame<'a> {
    pub width: u32,
    pub height: u32,
    pub format: FrameFormat,
    pub data: &'a [u8],
}

/// Pre-allocated tensor buffer for model input
#[derive(Debug, Clone)]
pub struct LetterboxResult {
    /// Planar or interleaved RGB float values normalized to [0.0, 1.0]
    pub float_data: Vec<f32>,
    /// Quantized uint8/int8 values for direct quantized runtime input
    pub uint8_data: Vec<u8>,
    pub tensor_width: u32,
    pub tensor_height: u32,
    /// Offset and scale used for inverse mapping bounding boxes back to source frame
    pub pad_x: f32,
    pub pad_y: f32,
    pub scale: f32,
    pub roi: RoadRoiConfig,
}

/// Convert YUV420 semi-planar (NV21 / NV12) to standard RGB8 in a single vectorized pass
pub fn yuv420_to_rgb(
    y_plane: &[u8],
    uv_plane: &[u8],
    width: usize,
    height: usize,
    is_nv21: bool,
    out_rgb: &mut [u8],
) {
    let frame_size = width * height;
    assert!(out_rgb.len() >= frame_size * 3);

    for j in 0..height {
        let y_row_start = j * width;
        let uv_row_start = (j / 2) * width;
        let out_row_start = j * width * 3;

        for i in 0..width {
            let y = y_plane[y_row_start + i] as f32;
            let uv_idx = uv_row_start + (i & !1);
            let (u, v) = if is_nv21 {
                (uv_plane[uv_idx + 1] as f32, uv_plane[uv_idx] as f32)
            } else {
                (uv_plane[uv_idx] as f32, uv_plane[uv_idx + 1] as f32)
            };

            // ITU-R BT.601 conversion formula
            let c = y - 16.0;
            let d = u - 128.0;
            let e = v - 128.0;

            let r = (298.082 * c + 408.583 * e + 128.0) / 256.0;
            let g = (298.082 * c - 100.291 * d - 208.120 * e + 128.0) / 256.0;
            let b = (298.082 * c + 516.412 * d + 128.0) / 256.0;

            let out_idx = out_row_start + i * 3;
            out_rgb[out_idx] = r.clamp(0.0, 255.0) as u8;
            out_rgb[out_idx + 1] = g.clamp(0.0, 255.0) as u8;
            out_rgb[out_idx + 2] = b.clamp(0.0, 255.0) as u8;
        }
    }
}

fn validate_roi_config(roi: &RoadRoiConfig) -> Result<(), String> {
    if roi.target_width == 0 || roi.target_height == 0 {
        return Err("Target tensor dimensions must be positive non-zero".to_string());
    }
    let crops = [
        ("top_crop", roi.top_crop),
        ("bottom_crop", roi.bottom_crop),
        ("left_crop", roi.left_crop),
        ("right_crop", roi.right_crop),
    ];
    for (name, value) in crops {
        if !value.is_finite() || !(0.0..1.0).contains(&value) {
            return Err(format!("ROI {name} must be finite and in [0.0, 1.0), got {value}"));
        }
    }
    if roi.top_crop + roi.bottom_crop >= 1.0 {
        return Err(format!(
            "ROI top_crop + bottom_crop must be < 1.0, got {}",
            roi.top_crop + roi.bottom_crop
        ));
    }
    if roi.left_crop + roi.right_crop >= 1.0 {
        return Err(format!(
            "ROI left_crop + right_crop must be < 1.0, got {}",
            roi.left_crop + roi.right_crop
        ));
    }
    Ok(())
}

/// Pre-processes a raw RGB image buffer with Road ROI Cropping & SIMD Letterbox Resizing
pub fn preprocess_frame_with_roi(
    rgb_buffer: &[u8],
    src_width: u32,
    src_height: u32,
    roi: &RoadRoiConfig,
) -> Result<LetterboxResult, String> {
    if src_width == 0 || src_height == 0 {
        return Err("Source dimensions must be positive non-zero".to_string());
    }
    validate_roi_config(roi)?;

    let expected_rgb_len = (src_width as usize)
        .checked_mul(src_height as usize)
        .and_then(|pixels| pixels.checked_mul(3))
        .ok_or_else(|| "Source frame dimensions overflow buffer size".to_string())?;
    if rgb_buffer.len() < expected_rgb_len {
        return Err(format!(
            "Source RGB buffer too short: expected at least {expected_rgb_len} bytes for {src_width}x{src_height} RGB8, got {}",
            rgb_buffer.len()
        ));
    }

    // 1. Calculate Road ROI pixel bounding coordinates (Guardrail #3)
    let crop_top = (((src_height as f32) * roi.top_crop).floor() as u32)
        .min(src_height.saturating_sub(1));
    let crop_bottom = (((src_height as f32) * (1.0 - roi.bottom_crop)).ceil() as u32)
        .clamp(crop_top + 1, src_height);
    let crop_left = (((src_width as f32) * roi.left_crop).floor() as u32)
        .min(src_width.saturating_sub(1));
    let crop_right = (((src_width as f32) * (1.0 - roi.right_crop)).ceil() as u32)
        .clamp(crop_left + 1, src_width);

    let cropped_w = crop_right - crop_left;
    let cropped_h = crop_bottom - crop_top;
    let cropped_len = (cropped_w as usize)
        .checked_mul(cropped_h as usize)
        .and_then(|pixels| pixels.checked_mul(3))
        .ok_or_else(|| "Cropped frame dimensions overflow buffer size".to_string())?;

    // 2. Extract cropped sub-buffer (explicitly guarded against short buffers)
    let mut cropped_rgb = Vec::with_capacity(cropped_len);
    for row in crop_top..crop_bottom {
        let row_start = ((row as usize) * (src_width as usize) + (crop_left as usize)) * 3;
        let row_end = row_start + (cropped_w as usize) * 3;
        let slice = rgb_buffer.get(row_start..row_end).ok_or_else(|| {
            format!(
                "Source RGB buffer too short while slicing row {row}: need bytes {row_start}..{row_end}, len={}",
                rgb_buffer.len()
            )
        })?;
        cropped_rgb.extend_from_slice(slice);
    }

    // 3. Compute letterbox scaling & floor-clamped padding for target resolution
    let target_w = roi.target_width;
    let target_h = roi.target_height;
    let target_len = (target_w as usize)
        .checked_mul(target_h as usize)
        .and_then(|pixels| pixels.checked_mul(3))
        .ok_or_else(|| "Target tensor dimensions overflow buffer size".to_string())?;

    let scale_x = (target_w as f32) / (cropped_w as f32);
    let scale_y = (target_h as f32) / (cropped_h as f32);
    let scale = scale_x.min(scale_y);
    if !scale.is_finite() || scale <= 0.0 {
        return Err(format!("Invalid letterbox scale factor: {scale}"));
    }

    let scaled_w = ((cropped_w as f32) * scale)
        .round()
        .clamp(1.0, target_w as f32) as u32;
    let scaled_h = ((cropped_h as f32) * scale)
        .round()
        .clamp(1.0, target_h as f32) as u32;

    // Floor division guarantees start_x + scaled_w <= target_w and start_y + scaled_h <= target_h
    // even when (target - scaled) is odd (matches Python geometry.py convention).
    let start_x = ((target_w - scaled_w) / 2) as usize;
    let start_y = ((target_h - scaled_h) / 2) as usize;
    let pad_x = start_x as f32;
    let pad_y = start_y as f32;

    // 4. Resize with fast_image_resize SIMD acceleration when dimensions change
    let dst_buffer = if cropped_w == scaled_w && cropped_h == scaled_h {
        cropped_rgb
    } else {
        let src_image =
            fr::images::Image::from_vec_u8(cropped_w, cropped_h, cropped_rgb, fr::PixelType::U8x3)
                .map_err(|e| e.to_string())?;
        let mut dst_image = fr::images::Image::new(scaled_w, scaled_h, fr::PixelType::U8x3);
        let mut resizer = fr::Resizer::new();
        resizer
            .resize(&src_image, &mut dst_image, None)
            .map_err(|e| e.to_string())?;
        dst_image.into_vec()
    };

    // 5. Place scaled image into centered padded target tensor buffer (114 letterbox gray pad)
    let mut uint8_data = vec![114u8; target_len];
    let mut float_data = vec![114.0 / 255.0; target_len];

    let row_bytes = (scaled_w as usize) * 3;
    let target_w_usize = target_w as usize;
    for y in 0..(scaled_h as usize) {
        let src_row = y * row_bytes;
        let dst_row = ((start_y + y) * target_w_usize + start_x) * 3;

        for x in 0..row_bytes {
            let val = dst_buffer[src_row + x];
            uint8_data[dst_row + x] = val;
            float_data[dst_row + x] = (val as f32) / 255.0;
        }
    }

    Ok(LetterboxResult {
        float_data,
        uint8_data,
        tensor_width: target_w,
        tensor_height: target_h,
        pad_x,
        pad_y,
        scale,
        roi: *roi,
    })
}

/// Zero-Backpressure Ring Buffer for high-frequency camera frames
/// Uses crossbeam-channel with bounded capacity = 2 and a drop-oldest policy
pub struct FrameRingBuffer<T> {
    sender: crossbeam_channel::Sender<T>,
    receiver: crossbeam_channel::Receiver<T>,
}

impl<T> FrameRingBuffer<T> {
    pub fn new(capacity: usize) -> Self {
        let (sender, receiver) = crossbeam_channel::bounded(capacity);
        Self { sender, receiver }
    }

    pub fn push(&self, item: T) {
        if self.sender.is_full() {
            // Drop oldest frame to ensure zero backpressure lag
            let _ = self.receiver.try_recv();
        }
        let _ = self.sender.try_send(item);
    }

    pub fn pop(&self) -> Option<T> {
        self.receiver.try_recv().ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn full_roi(target_width: u32, target_height: u32) -> RoadRoiConfig {
        RoadRoiConfig {
            top_crop: 0.0,
            bottom_crop: 0.0,
            left_crop: 0.0,
            right_crop: 0.0,
            target_width,
            target_height,
        }
    }

    #[test]
    fn test_preprocess_odd_padding_stays_in_bounds_and_floors_offset() {
        // 5x3 -> 4x4: scale = 0.8, scaled = (4, 2) (even); try 6x5 -> 4x4:
        // scale = min(4/6, 4/5) = 2/3, scaled_w = 4, scaled_h = round(3.333) = 3 -> pad_h = 1 (odd!)
        let src_w = 6u32;
        let src_h = 5u32;
        let rgb = vec![200u8; (src_w * src_h * 3) as usize];
        let res = preprocess_frame_with_roi(&rgb, src_w, src_h, &full_roi(4, 4))
            .expect("odd-padding letterbox must not panic");

        assert_eq!(res.tensor_width, 4);
        assert_eq!(res.tensor_height, 4);
        assert_eq!(res.uint8_data.len(), 4 * 4 * 3);
        assert_eq!(res.float_data.len(), 4 * 4 * 3);
        assert_eq!(res.pad_x, 0.0);
        // floor(1 / 2) == 0, NOT round(0.5) == 1 (which previously overflowed row 3)
        assert_eq!(res.pad_y, 0.0);
        // Top 3 rows contain resized frame content (~200), final row retains 114 letterbox pad
        assert_eq!(res.uint8_data[0], 200);
        let bottom_row_start = 3 * 4 * 3;
        assert!(res.uint8_data[bottom_row_start..].iter().all(|&b| b == 114));

        // Transpose case: 5x6 -> 4x4 triggers odd pad_w = 1
        let rgb_tall = vec![180u8; (5 * 6 * 3) as usize];
        let res_tall = preprocess_frame_with_roi(&rgb_tall, 5, 6, &full_roi(4, 4))
            .expect("odd horizontal padding must not panic");
        assert_eq!(res_tall.pad_x, 0.0);
        assert_eq!(res_tall.pad_y, 0.0);
        // Rightmost column (x=3) retains 114 letterbox gray pad
        for y in 0..4usize {
            let idx = (y * 4 + 3) * 3;
            assert_eq!(&res_tall.uint8_data[idx..idx + 3], &[114, 114, 114]);
        }
    }

    #[test]
    fn test_preprocess_odd_padding_nonzero_floor() {
        // 10x7 -> 10x10: scale = 1.0, scaled = (10, 7) -> pad_h = 3 (odd) -> floor(3/2) = 1
        let rgb = vec![220u8; (10 * 7 * 3) as usize];
        let res = preprocess_frame_with_roi(&rgb, 10, 7, &full_roi(10, 10))
            .expect("odd nonzero padding must succeed");
        assert_eq!(res.pad_x, 0.0);
        assert_eq!(res.pad_y, 1.0);
        // Row 0 is top pad (114), rows 1..=7 are content (220), rows 8..=9 are bottom pad (114)
        assert!(res.uint8_data[..10 * 3].iter().all(|&b| b == 114));
        assert!(res.uint8_data[10 * 3..8 * 10 * 3].iter().all(|&b| b == 220));
        assert!(res.uint8_data[8 * 10 * 3..].iter().all(|&b| b == 114));
    }

    #[test]
    fn test_preprocess_short_rgb_buffer_returns_error() {
        let roi = full_roi(8, 8);
        // 1 byte short
        let short_by_one = vec![50u8; 8 * 8 * 3 - 1];
        let err = preprocess_frame_with_roi(&short_by_one, 8, 8, &roi)
            .expect_err("buffer 1 byte short must be rejected");
        assert!(err.contains("too short"), "unexpected error: {err}");

        // Empty buffer
        let err_empty = preprocess_frame_with_roi(&[], 8, 8, &roi)
            .expect_err("empty buffer must be rejected");
        assert!(err_empty.contains("too short"), "unexpected error: {err_empty}");

        // Half-height buffer even with top/bottom crop must still fail explicitly
        let roi_cropped = RoadRoiConfig {
            top_crop: 0.25,
            bottom_crop: 0.25,
            left_crop: 0.0,
            right_crop: 0.0,
            target_width: 8,
            target_height: 8,
        };
        let half = vec![50u8; 8 * 4 * 3];
        let err_crop = preprocess_frame_with_roi(&half, 8, 8, &roi_cropped)
            .expect_err("short source buffer must be rejected even when ROI is cropped");
        assert!(err_crop.contains("too short"), "unexpected error: {err_crop}");
    }

    #[test]
    fn test_preprocess_rejects_invalid_dimensions_and_roi() {
        let buf = vec![0u8; 16 * 16 * 3];
        assert!(preprocess_frame_with_roi(&buf, 0, 16, &full_roi(8, 8)).is_err());
        assert!(preprocess_frame_with_roi(&buf, 16, 16, &full_roi(0, 8)).is_err());

        let bad_sum = RoadRoiConfig {
            top_crop: 0.6,
            bottom_crop: 0.4,
            ..full_roi(8, 8)
        };
        assert!(preprocess_frame_with_roi(&buf, 16, 16, &bad_sum).is_err());

        let nan_crop = RoadRoiConfig {
            left_crop: f32::NAN,
            ..full_roi(8, 8)
        };
        assert!(preprocess_frame_with_roi(&buf, 16, 16, &nan_crop).is_err());
    }
}
