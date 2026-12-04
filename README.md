# BeautyMe — AI Face Beauty & Attractiveness Scoring Camera for HarmonyOS

![Version](https://img.shields.io/badge/version-1.0.0-blue) ![Platform](https://img.shields.io/badge/platform-HarmonyOS%20NEXT-green) ![Offline](https://img.shields.io/badge/inference-100%25%20on--device-orange)

**BeautyMe** is a full-screen, Huawei-camera-style camera app for HarmonyOS NEXT that turns your phone into a **face attractiveness testing machine**. It combines restored on-device face-recognition AI (face detection + 106-point landmarks + gender/age/attractiveness estimation) with a **self-developed AI beauty engine** (skin smoothing, whitening, big eyes, face slimming), wrapped in a minimal three-mode UI: live **Score**, **Beauty**, and the **100-Point Challenge** — a before/after comparison that walks your face up to a perfect 100.

All inference runs **locally on the device**. No network, no cloud, no data leaves your phone.

---

## Features

| Feature | Description |
|---|---|
| Full-screen camera | Front/rear phone cameras only, Huawei-camera-style immersive preview: display-frame aspect cover-fit with zero stretch, pinch to zoom, one-tap flip |
| Live attractiveness score | On-device face AI scores every detected face in near-real-time (500 ms polling); a frosted-glass score chip floats at the top of the preview |
| 7-component score breakdown | Symmetry, eye shape, brow shape, nose shape, mouth shape, facial thirds ("三庭"), eye spacing — each face gets a geometric sub-score per component |
| Gender & age estimation | Estimated per face from the local model, shown alongside the score |
| AI beauty engine | Self-developed, applied at capture: skin smoothing (feathered-oval masked bilateral filter), whitening, big eyes (landmark-driven radial remap), face slimming (jaw/chin shift) — four independent sliders |
| 100-Point Challenge | Three escalating beauty steps ([40,40,40,30] → [70,70,70,55] → [100,100,100,100]); after each capture the before/after faces are compared side-by-side with their scores; stops at ≥100 or keeps the best |
| Score detail overlay | Post-capture result sheet with total score, gender/age and the 7 component chips |
| Gallery save | Captured photos are encoded to JPEG (quality 95) and saved to the system gallery as `Beauty_*.jpg` (direct save with per-photo dialog fallback) |

## Modes

1. **Score (颜值)** — live preview with the floating score chip; capture analyzes and scores the current face.
2. **Beauty (美颜)** — four beauty sliders (skin / whiten / big eyes / slim face); beauty is applied to the captured photo.
3. **Challenge (满分挑战)** — the 100-point journey: three increasingly strong beauty presets applied step-by-step, each capture compared with the original face; reach a perfect 100 or keep your best score.

## AI Capabilities

### Face analysis (restored from the original engine, `libocr.so`)

- **Detection + landmarks**: SCRFD face detector + 106-point landmark model, running on RGBA frames captured from the camera pipeline.
- **Attributes**: gender and age estimation per face.
- **Attractiveness score**: a **purely geometric** score computed from the 106 landmarks (ratios, symmetry, component shapes) — no subjective model, fully deterministic.
- **7 components**: symmetry, eye shape, brow shape, nose shape, mouth shape, facial thirds, eye spacing.

### Beauty engine (self-developed, native C++ / OpenCV)

| Op | Implementation |
|---|---|
| Skin smoothing | `cv::bilateralFilter` inside a feathered face-oval mask built from landmarks (manual even-odd polygon rasterization) |
| Whitening | Blended luminance lift inside the same feathered mask |
| Big eyes | Landmark-anchored radial remap enlarging both eye rings |
| Face slimming | Horizontal shift of cheek/jaw regions toward the face axis |

## Bundled Models

| Model | File | Purpose |
|---|---|---|
| SCRFD 500M | `rawfile/models/det_500m.onnx` | Face detection |
| 2D106det | `rawfile/models/2d106det.onnx` | 106-point face landmarks |
| GenderAge | `rawfile/models/genderage.onnx` | Gender & age estimation |

Models are extracted from rawfile to the app sandbox on first launch (~8.5 MB total).

## Project Structure

```
entry/src/main/
├── cpp/
│   ├── napi_init.cpp          # NAPI bridge: pipeline, face AI, beauty ops
│   ├── yuv_pipeline.cpp/.h    # NV21→RGBA pipeline + face-draw gating
│   ├── OcrBridge.h            # dlopen bridge to libocr.so
│   ├── FaceNet.cpp            # Face engine: detect → landmarks → gender/age/beauty
│   └── types/libentry/        # TS declarations for the native module
├── ets/
│   ├── pages/Index.ets        # Full-screen 3-mode camera UI
│   ├── beauty/BeautyEngine.ets# Face-init / analyze / beauty-apply bridge + JSON parsing
│   ├── camera/CameraService.ets # Phone front/rear camera session management
│   ├── core/MediaController.ets # JPEG encode + gallery save
│   └── common/Types.ets       # Face / score / beauty data contracts
└── module.json5               # CAMERA permission only
```

## Building

1. Open the project in **DevEco Studio** (API 24+ / HarmonyOS NEXT).
2. Let hvigor sync, then build: `devecocli build` (or Build > Build Hap(s)).
3. The signed HAP is emitted to `entry/build/default/outputs/default/`.

## Permissions

- `ohos.permission.CAMERA` — camera preview and capture (requested on first launch).
- Photo saving uses the user-confirming gallery path (no blanket media permission).

## Privacy

All face analysis and beauty processing happens **entirely on-device**. No face data, photos or scores are uploaded, stored remotely, or shared.

## License

MIT
