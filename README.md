<div align="center">

# 🏛️ VeloPath AI (v2.4.0 Turbo)
### Autonomous Road Surface Intelligence & Real-Time Hazard Telemetry Platform
**منصة الذكاء الاصطناعي المستقلة لاكتشاف أضرار الطرق والرصد الحركي اللحظي للبلديات والأساطيل**

<br>

<p align="center">
  <img src="docs/assets/velopath_hero_banner.png" alt="VeloPath AI Hero Banner" width="100%">
</p>

[![Latest release](https://img.shields.io/github/v/release/tahadeab-ai/ai-road-damage-detection?style=for-the-badge&logo=github)](https://github.com/tahadeab-ai/ai-road-damage-detection/releases/latest)
[![Target Platform](https://img.shields.io/badge/Platform-Android_ARM64_%7C_Linux_Edge_%7C_Colab-FF6B00.svg?style=for-the-badge&logo=android)](https://github.com/tahadeab-ai/ai-road-damage-detection/releases)
[![Neural engine](https://img.shields.io/badge/Engine-Rust_%2B_TFLite-DEA584.svg?style=for-the-badge&logo=rust)](rust_core/)
[![Mobile Framework](https://img.shields.io/badge/Mobile-Flutter_3.29_Cyber_HUD-02569B.svg?style=for-the-badge&logo=flutter)](mobile_app/)
[![Python CI](https://github.com/tahadeab-ai/ai-road-damage-detection/actions/workflows/lint_and_test.yaml/badge.svg?branch=main&event=push)](https://github.com/tahadeab-ai/ai-road-damage-detection/actions/workflows/lint_and_test.yaml)
[![RDD2022 training notebooks](https://img.shields.io/badge/Dataset-RDD2022-10B981.svg?style=for-the-badge)](notebooks/)

<br>

### ⚡ Published Android APKs

| Build Variant | Version | Target Architecture | Direct 1-Click Download | SHA-256 Checksum |
| :--- | :---: | :---: | :---: | :---: |
| 🚀 **VeloPath AI Turbo** | **`v2.4.0`** | `android-arm64` | [📥 **Download VeloPath-AI-v2.4.0-turbo.apk**](https://github.com/tahadeab-ai/ai-road-damage-detection/releases/download/v2.4.0/VeloPath-AI-v2.4.0-turbo.apk) | [Checksum](https://github.com/tahadeab-ai/ai-road-damage-detection/releases/download/v2.4.0/VeloPath-AI-v2.4.0-turbo.apk.sha256) |
| 🛡️ **VeloPath AI Stable Baseline** | **`v2.3.1`** | `android-arm64` | [📥 **Download VeloPath-AI-v2.3.1-stable.apk**](https://github.com/tahadeab-ai/ai-road-damage-detection/releases/download/v2.3.1-stable-checkpoint/VeloPath-AI-v2.3.1-stable.apk) | [Checksum](https://github.com/tahadeab-ai/ai-road-damage-detection/releases/download/v2.3.1-stable-checkpoint/VeloPath-AI-v2.3.1-stable.apk.sha256) |
| 📦 **RoadGuard AI v1.1.1 (Legacy)** | **`v1.1.1`** | `android-arm64` | [📥 **Download roadguard-ai-v1.1.1.apk**](https://github.com/tahadeab-ai/ai-road-damage-detection/releases/download/v1.1.1/roadguard-ai-v1.1.1.apk) | `a8cebfc9...` |

🤗 **Pretrained TFLite Models:** [tahadhiab/velopath-road-damage-yolo11](https://huggingface.co/tahadhiab/velopath-road-damage-yolo11) (`road_damage_yolo11n_float16.tflite`, `yolo11n_int8.tflite`)

</div>

---

## 📋 Executive Overview

**VeloPath AI** is an edge-first prototype for road-damage detection and inspection telemetry.

The repository includes [RDD2022 training and evaluation notebooks](notebooks/), a Flutter Android app with local TFLite inference, and a Rust edge component. The Android engine selects a model from its packaged assets and reads the active tensor type and shape at runtime. Optional telemetry synchronization is separate from local inference. Road-distance and severity estimates are illustrative, not validated measurements.

### 🌟 Key Highlights in v2.4.0 Turbo:
- **Local camera preprocessing**: The Android camera path prepares frames for the local TFLite model. See the validation notes below for the limits of the available performance evidence.
- **Interactive `🧪 TEST` Deterministic Sample Verification Mode**: Built-in cockpit button cycling between **Sample 1 (`Pothole D40`)**, **Sample 2 (`Longitudinal Cracks D00`)**, and the live camera stream for immediate indoor demonstrations.
- **Spectral Road Surface Gate & Lens Occlusion Banners**: Live safety gating that pauses inference on non-road indoor objects and warns the driver when the windshield or camera lens is occluded.
- **Dual-Tier Glassmorphic Obsidian HUD**: A two-tier layout with live speedometer, frame-time latency telemetry, language switcher (AR/EN), GPS lock indicator, and quick control dock.

- **Current source, local history export**: Hazards with unavailable GPS fixes retain their incident records but export null GeoJSON geometry and blank CSV coordinate/address fields. Legacy records at (0,0) without recorded fix provenance are treated as unlocated; newly recorded valid origin and zero-axis fixes remain valid. Existing stored rows are not rewritten. This is a data representation rule, not proof of physical GPS accuracy.

---

## 🇸🇦 الملخص التنفيذي بالعربية (Executive Summary in Arabic)

**نظام VeloPath AI** هو منظومة ذكاء اصطناعي هندسية متكاملة مصممة لرصد وتقييم جودة البنية التحتية لشبكات الطرق آلياً وفي الوقت الفعلي، وتحويل كاميرات الهواتف الذكية وكاميرات المركبات البلدية إلى وحدات مسح ذكية عالية الدقة تعمل بالكامل على حافة المعالجة المحلية (Edge Computing) دون الحاجة للاتصال بالإنترنت أثناء القيادة.

### أبرز الميزات التقنية في الإصدار الحديث (v2.4.0 Turbo):
1. **معالجة إطارات الكاميرا محليًا**: يجهّز التطبيق الإطارات لنموذج TFLite. لم يُوثّق قياس أداء قابل لإعادة الإنتاج لهذا الإصدار على هاتف فعلي.
2. **وضع الاختبار والتحقق الحركي المدمج (`🧪 TEST Mode`)**:
   - زر تفاعلي في قمرة القيادة العلوية يتيح التبديل اللحظي بين عينة الحفرة الحقيقية (`Sample 1: Pothole D40`)، وعينة الشروخ الطولية (`Sample 2: Cracks D00`)، وبث الكاميرا المباشر للتحقق المعملي في أي وقت.
3. **بوابة سطح الطريق الذكية والتنبيه بحجب العدسة**:
   - كشف فوري لحجب العدسة (`⚠️ CAMERA LENS OCCLUDED`) وإيقاف الرصد عند توجيه الكاميرا داخل المباني أو على أرضيات غير ممهدة مع تنبيه كهرماني أنيق (`SURFACE GATE: NON-ROAD SCENE`).
4. **قمرة قيادة أوتوموتيف مظلمة وثنائية اللغة**:
   - واجهة مستخدم سايبر سينمائية من الزجاج الأسود البركاني (`#0B0F17`) وخطوط الليزر السماوية (`#00F0FF`) تدعم التبديل الفوري بين اللغتين العربية والإنجليزية، وتتكامل مع قواعد بيانات بلديات المدن الذكية (`PostGIS / OpenAPI 3.1`).

---

## 📱 Visual Cockpit & Mobile Application Showcase

<p align="center">
  <img src="docs/assets/app_showcase_grid.png" alt="VeloPath AI Mobile Cockpit 4-Panel Showcase" width="100%">
</p>

### 1. Panel 1: Live Cyber-Automotive HUD (`DRIVE / BENCH`)
- **HUD Telemetry Bar**: Shows real-time speed in km/h, active operational mode (`DRIVE` with automated road gating or `BENCH` for desktop inspection), GPS coordinate precision lock, and FPS throughput ticker.
- **Cockpit diagnostics**: Two-tier glassmorphic card architecture rendering pipeline diagnostics, frame latency, memory allocation indicators, and an audio alert mute toggle.

### 2. Panel 2: `🧪 S1: POTHOLE` Sample Verification Mode
- **Deterministic Indoor Neural Test**: Injects an authentic RDD2022 pothole image directly into the active inference engine.
- **Overlay example**: The archived image illustrates a D40 bounding box and the distance and severity fields. It is not a validation of confidence, metric distance, or severity.

### 3. Panel 3: `🧪 S2: CRACKS` Sample Verification Mode
- **Longitudinal Surface Fracture Detection**: Injects high-resolution road fracture sample detecting longitudinal cracks (`D00`) with class-aware non-maximum suppression (NMS) and severity metric estimation.

### 4. Panel 4: Municipal Fleet Telemetry & Road Surface Health Index
- **Aggregated Health Metrics**: Computes an instantaneous road surface health rating (`0% to 100%`) based on spatial defect density.
- **RDD2022 Breakdown**: Displays confirmed, spatio-temporally deduplicated counts across all 4 RDD damage classes and speed breakers with SQLite WAL offline synchronization.

---

## 🏗️ System Architecture

```mermaid
flowchart TD
    subgraph CloudFactory ["1. Cloud AI Factory (Google Colab & RDD2022)"]
        A["RDD2022 Multinational Dataset (Japan, India, Czech)"] --> B["Ultralytics YOLO11n Custom Anchor Tuning"]
        B --> C["TFLite export and quantization"]
        C --> D["Packaged TFLite model assets"]
    end

    subgraph EdgeEngine ["2. On-Device High-Speed Edge Engine (Flutter + Rust Core)"]
        E["Android camera frames"] --> F["Frame preprocessing"]
        F --> G["Local TFLite inference"]
        G --> H["Class-aware NMS"]
        H --> I["Inverse Perspective Mapping (IPM)<br>Ground Plane Metric Coordinates (Xm, Ym)"]
        I --> J["Spatio-Temporal ByteTrack + 2D Kalman Filter"]
        J --> K["1–10 Physical Severity Index Scoring"]
    end

    subgraph EdgeCLI ["3. Industrial Edge CLI (rust_core/velopath_webcam_cli)"]
        L["Local USB Webcam / IP RTSP Dashcam Stream"] --> M["Native Rust SIMD Preprocessing & Crossbeam Ring Buffer"]
        M --> N["ANSI Terminal Real-Time HUD Ticker"]
    end

    subgraph MunicipalSync ["4. Municipal Telemetry & GIS Sync (enterprise_api_spec/)"]
        K --> O["Local SQLite WAL Ring Buffer (15m / 8s Spatial Deduplication)"]
        O --> P["GeoJSON Batch Sync Worker"]
        P --> Q["PostgreSQL / PostGIS Spatial Database<br>GIST Indexing & City Pothole Heatmap"]
    end

    CloudFactory -. Model Delivery .-> EdgeEngine
    EdgeEngine --> Presentation["Flutter Cyber HUD (AR Bounding Boxes & Telemetry)"]
```

---

## 📊 RDD2022 Damage Taxonomy & Severity Matrix

The project uses RDD2022 road-damage labels and adds an app-specific speed-breaker category:

| Class Code | Damage Description | Visual Indicator | Physical Characteristics | Severity Weight | Maintenance Priority |
| :---: | :--- | :---: | :--- | :---: | :---: |
| **`D00`** | **Longitudinal Crack** | `Amber #F59E0B` | Linear crack parallel to travel direction; joint failure | **$2.5 \times L_m$** | Medium (Seal within 30 days) |
| **`D10`** | **Transverse Crack** | `Orange #F97316` | Thermal expansion crack perpendicular to travel | **$3.0 \times L_m$** | Medium (Seal within 30 days) |
| **`D20`** | **Alligator Crack** | `Laser Cyan #00F0FF` | Interconnected fatigue cracking; base structure fatigue | **$5.0 \times A_{m^2}$** | High (Overlay required) |
| **`D40`** | **Pothole** | `Crimson #EF4444` | Structural bowl-shaped cavity; immediate vehicle hazard | **$10.0 \times A_{m^2}$** | **Critical (Emergency patch &lt; 48h)** |
| **`SB`** | **Speed Breaker** | `Emerald #10B981` | Traffic calming installation; profile elevation | **Informative** | Municipal Asset Inventory |

---

## Performance evidence

The tracked [experiment summary](docs/experiments_summary.json) describes a Tesla T4 model experiment. It is not a benchmark of Android camera-to-display latency. The former handset latency chart is an archived illustration without linked raw frame logs, an APK hash, or a repeatable measurement protocol; it does not establish a frame rate or memory-allocation guarantee for the published APK.

For a comparable handset run, record the APK and model hashes, tensor/backend and device, Android version, frame source and resolution, warm-up and window length, and device thermal state. Report preprocessing, inference, and camera-to-display latency separately (median and P95), plus delivered FPS and dropped frames. Disclose whether the sample was prerecorded or live.

---

## 🏛️ Repository Structure

```text
ai-road-damage-detection/
├── .github/workflows/          # Cloud CI/CD & Automated Release Publisher workflows
│   ├── lint_and_test.yaml      # Python unit test matrix
│   ├── mobile_ci_cd.yaml       # Flutter mobile test suite & universal APK verification
│   └── publish_releases.yml    # Manual/path-triggered release builder
├── configs/                    # Neural training & dataset manifest configurations
├── docs/                       # Architecture specifications, benchmarks & visual assets
│   └── assets/                 # Hero banners, performance graphs & 4-panel app showcase
├── enterprise_api_spec/        # OpenAPI 3.1 specification + PostGIS SQL spatial schema
├── mobile_app/                 # VeloPath AI Flutter 3.29 Cyber-Automotive Mobile Client
│   ├── android/                # Android NDK JNI bindings & manifest permissions
│   ├── assets/models/          # YOLO11n INT8 TFLite model, manifests & labels
│   ├── assets/samples/         # Verified deterministic sample images (Pothole & Cracks)
│   └── lib/                    # Clean Architecture (Bloc, Domain, Data, Presentation)
├── notebooks/                  # Google Colab training and model export notebooks
├── rust_core/                  # Native Rust SIMD Engine & Standalone Webcam CLI
│   ├── velopath_engine/        # Shared C ABI FFI library (libvelopath_engine.so)
│   └── velopath_webcam_cli/    # Industrial zero-GUI edge runner for USB/RTSP cams
├── scripts/                    # Automation utilities & Dart 3.7+ pubcache compatibility patcher
│   └── patch_tflite_pubcache.py# Automatic pub cache patcher for modern Dart SDKs
├── src/road_damage/            # Core Python RDD2022 training, evaluation & metrics package
├── tests/                      # Python unit & integration test suite
├── .gitignore                  # Production Git ignore rules
├── pyproject.toml              # Modern Python packaging configuration
├── requirements.txt            # Python development dependencies
└── README.md                   # Flagship Enterprise Documentation
```

---

## 🚀 Quick-Start Guides

### 1. Direct Android Installation (Ready in 30 Seconds)
1. Download the published **[VeloPath-AI-v2.4.0-turbo.apk](https://github.com/tahadeab-ai/ai-road-damage-detection/releases/download/v2.4.0/VeloPath-AI-v2.4.0-turbo.apk)** directly to your Android device (Android 10+).
2. Or install directly via ADB:
   ```bash
   adb install -r VeloPath-AI-v2.4.0-turbo.apk
   ```
3. Grant Camera and Location permissions, then tap **`BENCH`** or **`🧪 TEST`** in the top cockpit to immediately verify neural detections indoors!

### 2. Building Mobile App from Source
```bash
# 1. Clone repository
git clone https://github.com/tahadeab-ai/ai-road-damage-detection.git
cd ai-road-damage-detection/mobile_app

# 2. Install dependencies & apply Dart 3.7+ compatibility patch
flutter pub get
python3 ../scripts/patch_tflite_pubcache.py

# 3. Build optimized ARM64 release APK
flutter build apk --release --target-platform android-arm64 --split-per-abi
```

### 3. Running Industrial Rust Webcam / RTSP CLI
```bash
cd ai-road-damage-detection/rust_core
cargo run -p velopath_webcam_cli --release -- --camera-id 0 --confidence 0.35
```

### 4. Python Real-Time Inference CLI, CPU Tests & Docker

Install the lightweight CPU-only dependencies (no CUDA/PyTorch download required for tests and validation):
```bash
pip install -r requirements-cpu.txt "pytest>=7.0.0,<10" "ruff>=0.4.0,<1"
pip install --no-deps -e .
```

Run the CPU pipeline readiness check, lint, unit tests, and validators:
```bash
road-damage-infer --healthcheck
# or: python -m road_damage.inference --healthcheck
ruff check src/ tests/ scripts/validate_onnx.py scripts/validate_video_tracking.py scripts/test_scene_classifier.py scripts/test_tracker_and_filter.py
pytest tests/ -v
python scripts/validate_onnx.py
python scripts/validate_video_tracking.py
python scripts/test_scene_classifier.py
python scripts/test_tracker_and_filter.py
```

Run inference (requires installing `ultralytics`/`torch` via `pip install -e .` and providing local weights):
```bash
road-damage-infer --image path/to/frame.jpg --weights path/to/best.pt --conf 0.25 --iou 0.45 --include-timings
road-damage-infer --dir path/to/images/ --weights path/to/best.pt --output-json results.json
road-damage-infer --video path/to/video.mp4 --weights path/to/best.pt --max-frames 300
```

Build and run the multi-stage Docker images (CPU default, optional GPU target):
```bash
# Hardened CPU runtime (non-root user, healthcheck)
docker build --target runtime-cpu -t velopath-road-damage:cpu .
docker run --rm velopath-road-damage:cpu

# Optional GPU runtime (requires NVIDIA Container Toolkit)
docker build --target runtime-gpu -t velopath-road-damage:gpu .
docker compose --profile gpu up velopath-inference-gpu
```

**Environment Variables (verified in `src/road_damage/`):**

| Variable | Default | Used By | Purpose |
| :--- | :--- | :--- | :--- |
| `MODEL_WEIGHTS` | `yolo11n.pt` | `inference/cli.py` | Default `--weights` checkpoint path or model name |
| `CONF_THRESHOLD` | `0.25` | `inference/cli.py` | Default `--conf` threshold in `[0.0, 1.0]` |
| `IOU_THRESHOLD` | `0.45` | `inference/cli.py` | Default `--iou` NMS threshold in `[0.0, 1.0]` |
| `DEVICE` | unset | `inference/cli.py` | Default `--device` (e.g., `cpu`, `cuda:0`) |
| `GITHUB_REPOSITORY` | `tahadeab-ai/ai-road-damage-detection` | `models/detector.py`, `utils/github_release.py` | GitHub repo (`owner/repo`) for checkpoint downloads/releases |
| `RELEASE_TAG` | `v1.0.0-weights` | `models/detector.py` | Release tag for checkpoint fallback downloads |
| `GITHUB_TOKEN` | unset | `utils/github_release.py` | Auth token for publishing release assets |

### 5. Cloud AI Training Pipeline on Google Colab
Open [`notebooks/VeloPath_Colab_Master_Pipeline.ipynb`](notebooks/VeloPath_Colab_Master_Pipeline.ipynb) in Google Colab to run the end-to-end cloud pipeline: RDD2022 dataset download $\to$ YOLO11n fine-tuning $\to$ validation $\to$ INT8 quantization $\to$ direct mobile assets export.

---

## 📄 License & Author

Repository source code is licensed under the **Apache License 2.0** (see [`LICENSE`](LICENSE)). Third-party dependencies and datasets carry separate terms (e.g., Ultralytics YOLO is AGPL-3.0 / commercial; RDD2022 is CC BY-SA 4.0). See [Contributing and attribution](CONTRIBUTING.md) for details on datasets, model weights, and release assets.

**Architect & Principal Engineer:**  
**Taha Mohamed Dhiab** ([@tahadeab-ai](https://github.com/tahadeab-ai))  
*Autonomous Vehicular Computer Vision & Edge Systems*

---

**Author:** Taha Dhiab (`tahadeab60@gmail.com`) · [GitHub](https://github.com/tahadeab-ai) · [Hugging Face](https://huggingface.co/tahadhiab) · [LinkedIn](https://www.linkedin.com/in/taha-dhiab)
