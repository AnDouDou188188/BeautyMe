# 颜值评分器 · FaceAiTest · AI 颜值评分相机

**中文** | [English](#english)

![Version](https://img.shields.io/badge/version-3.1.1-blue) ![Platform](https://img.shields.io/badge/platform-mobile-green) ![Offline](https://img.shields.io/badge/inference-on--device-orange)

<img src="docs/store/icon_216.png" width="96" alt="FaceAiTest icon" />

---

## 中文

**颜值评分器（FaceAiTest）** 是一款全屏、类系统相机风格的移动端相机应用，把手机变成一台**颜值评分相机**。它内置端侧人脸 AI（人脸检测 + 106 关键点 + 性别/年龄/颜值评估）与自研 AI 美颜引擎，并提供三种模式：实时**颜值评分**、**美颜**、**颜值挑战**（前后对比）。

所有推理均在**设备本地**完成，无网络、无云端，人脸数据不出手机。

### 截图（1080 × 1920，9:16，已裁除状态栏）

| 实时取景 · 相似明星 | 颜值评分 · 7 维 | AI 气质 |
|---|---|---|
| ![取景](docs/store/screenshots/01_live_scan.jpg) | ![7维](docs/store/screenshots/02_score_7dim.jpg) | ![气质](docs/store/screenshots/03_score_vibe.jpg) |

| 相似明星 · 人脸相似 | 相似排行榜 | 美颜面板 |
|---|---|---|
| ![相似](docs/store/screenshots/04_similarity_result.jpg) | ![排行](docs/store/screenshots/05_similarity_ranking.jpg) | ![美颜](docs/store/screenshots/06_beauty_panel.jpg) |

| 颜值挑战 · 前后对比 |
|---|
| ![对比](docs/store/screenshots/07_challenge_compare.jpg) |

> 截图为真机 1080 × 2440 截图，已裁除顶部状态栏与底部手势条，主体等比居中为 **1080 × 1920（9:16，满足 AGC 最低尺寸与宽高比要求）**，输出到 `docs/store/screenshots/`（7 张，JPG，单张 199~317 KB <5 MB）。
> 介绍视频：`docs/store/video/app_demo_real.mp4`（1080 × 1920，9:16，MP4/H.264，约 57 秒，约 15.8 MB）。



### 核心功能

| 功能 | 说明 |
|---|---|
| 全屏相机 | 支持前置/后置摄像头，沉浸式预览、双指缩放、一键翻转 |
| 相册导入评分 | 点图库图标选照片，端侧识别全部人脸并绘制淡虚线 106 点连线框；默认选中主脸，点任意人脸切换详情（详情特写不含连线），可一键返回相机 |
| 眼镜/墨镜提示 | 端侧眼周反光与亮度判定：疑似眼镜/墨镜时提示「建议摘下眼镜后重试」，并说明识别与评分可能不准 |
| 实时颜值评分 | 端侧每约 500ms 检测并评分画面中的人脸；单行信息胶囊显示「分数 · 性别年龄 · 距离 · 瞳距」 |
| 7 分项评分 | 对称、眼形、眉形、鼻形、嘴形、三庭、肤质，逐项几何打分 |
| 性别 / 年龄 | 本地模型逐脸估计，随分数展示 |
| 人脸详情卡 | 点击人脸弹出实时特写（随跟踪刷新）+ 总分 + 距离/瞳距/瞳距脸宽；「7 维评分 / AI 气质 / AI 心情」三个页签轻点即切 |
| AI 气质评估 | 基于笑容、眼神、亲和、自信、温柔 5 个维度综合计算，标注优势 / 均衡 / 待提升，并给出对应培养建议（娱乐参考，非心理测评） |
| AI 心情评估 | 基于愉悦度、放松度、专注度、精气神、从容感、亲和度 6 个维度综合计算，给出心情预判与调节建议（AI 评估 · 娱乐参考 · 非心理测评） |
| AI 美颜引擎 | 光滑 / 大眼 / 瘦脸三项独立滑杆，自然级几何预算，边缘羽化蒙版，观感不下重手 |
| 颜值挑战 | 点击瞬间冻结画面，从同一原图多方案择优；挑战后展示主体脸前后分数对比与分项明细，**总分与 7 个分项同步提升** |
| 挑战预检 | 开始前检测人脸不完整 / 闭眼 / 多脸 / 距离异常 / 光线过暗过曝 / 人脸过小过大 / 识别质量差，问题一次性列全并拦截 |
| 保持亮屏 | 相机预览期间关闭自动锁屏，评分/挑战过程中屏幕不会熄灭 |
| 照片AI生成标识 | 结果页图片左下角显示「照片AI生成」，美颜实时预览信息条同步显示；应用不提供保存 / 导出，仅可在应用内查看 |

### 三种模式

1. **颜值** —— 实时预览 + 浮动信息胶囊；点击快门拍摄并评分，点击人脸展开详情卡。
2. **美颜** —— 光滑 / 大眼 / 瘦脸三项滑杆，实时应用到拍摄照片。
3. **颜值挑战** —— 冻结点击瞬间画面，端侧多方案择优输出，前后对比并行展示 7 分项变化。

### AI 能力

**人脸分析**
- **检测 + 关键点**：SCRFD 人脸检测 + 106 点关键点，在相机 RGBA 帧上运行。
- **属性**：逐脸性别、年龄估计。
- **颜值分**：基于 106 关键点的几何评分（比例、对称、各部件形态），确定性强。
- **7 分项**：对称、眼形、眉形、鼻形、嘴形、三庭、肤质。

**美颜引擎（自研 · 原生 C++ / OpenCV）**

| 算子 | 实现 |
|---|---|
| 光滑 | 两级导向滤波（GuidedFilter）+ 频域细节保留，羽化椭圆蒙版内应用 |
| 大眼 | 基于眼睛关键点环的径向重映射，自然放大 |
| 瘦脸 | 颊/颌区域沿面部中轴向内位移，几何预算夹紧于自然级 |

### 模型

| 模型 | 文件 | 用途 |
|---|---|---|
| SCRFD 500M | `rawfile/models/det_500m.onnx` | 人脸检测 |
| 2D106det | `rawfile/models/2d106det.onnx` | 106 点关键点 |
| GenderAge | `rawfile/models/genderage.onnx` | 性别 / 年龄 |

模型首次启动时从 rawfile 解压到应用沙箱（合计约 8.5 MB）。

### 工程结构

```
entry/src/main/
├── cpp/
│   ├── napi_init.cpp          # NAPI 桥：管线、人脸 AI、美颜算子、颜值挑战
│   ├── yuv_pipeline.cpp/.h    # NV21→RGBA 管线 + 人脸绘制/睁眼度
│   ├── beauty_ops.cpp/.h      # 导向滤波、美颜、理想脸重塑与几何预算
│   ├── FaceBridge.*           # dlopen libface.so 桥
│   └── types/libentry/        # 原生模块 TS 声明
├── ets/
│   ├── pages/Index.ets        # 全屏三模式相机 UI
│   ├── beauty/BeautyEngine.ets# 人脸初始化 / 分析 / 美颜 / 挑战桥
│   ├── camera/CameraService.ets # 前后摄像头会话管理
│   └── common/Types.ets       # Face / Score / Beauty 数据契约
└── module.json5               # 仅 CAMERA 权限
```

### 构建

1. 用 **DevEco Studio**（API 26）打开工程并同步。
2. 调试构建：`devecocli build`。
3. 发布构建：`devecocli build --build-mode release --assemble-type assembleApp --signing-config default_release`。
4. 产物输出到 `build/outputs/default/`。

### 权限

- `ohos.permission.CAMERA` —— 相机预览与拍摄（用户同意隐私政策后、首次取景时申请）。
- 应用不保存 / 导出 AI 生成图片，结果仅在应用内展示，因此无需存储或媒体权限。

### 隐私

- 首次启动全屏弹出《隐私政策与权限说明》：点「同意并继续」前不申请任何权限、不加载模型、不启动相机；点「不同意并退出」立即退出应用；同意标志本地持久化。
- 隐私政策在线版（GitHub Pages）：**https://andoudou188188.github.io/BeautyMe/privacy.html**
- 所有人脸分析与美颜处理均在**设备本地**完成，不上传、不远程存储、不共享任何人脸数据、照片或评分。
- 结果页图片左下角显示「照片AI生成」显式标识（美颜实时预览信息条同步显示）；应用不提供保存 / 导出，不写入文件元数据。

### 相似明星数据库规则

「相似明星」内置库由 `tools/celeb_db_builder.py` 生成，内容规则集中在 `tools/celeb_policy.py`：

- **只收录娱乐圈 / 演艺圈中的知名明星**：以 `tools/celeb_famous.txt` 知名明星白名单为准
  （演员、歌手、导演、模特、主持人、偶像、相声喜剧等大众普遍认识的明星）；
  不在这份名册中的路人/小透明、政治、历史、军事、宗教、体育、科学、商业等其他领域人物一律不入库。
- **永久排除**：劣迹艺人（违法 / 涉毒 / 偷税 / 失德）、被调查或落马人物、敏感人物，
  以及网站 / 赛事 / 定理等非人物词条。
- **构建开始即清理**：点击「开始构建」时，先按白名单删除库内非知名明星及其照片，
  并同步更新 `celebs.db` / `manifest.json` / `version.json` / `build_stats.json` 与内置 rawfile 库，保证各处数量一致。
- **清理与体检**：`python tools/celeb_db_audit.py`（只体检）/ `--apply`（按黑名单+知名白名单清理）/
  `--apply --classify`（再按百科简介只保留娱乐圈明星）。
- **规模与补差**：目标规模 = 知名明星白名单人数（当前 872 位，含中国内地/港台及欧美、日韩、印度、泰国等知名正面明星），库内现有 740 位（已全部为知名娱乐圈明星），
  缺口 132 位由构建脚本仅按白名单补足；统计结果写入 `celeb-data/build_stats.json`。
- 库文件 `celeb-data/celebs.db` 使用 RC4 加密，密钥在 Python / C++ 两侧均以掩码形式存放，仓库中不出现明文。


### 应用市场材料

- 提审清单与文案：`docs/AGC提审材料.md`
- 商店素材：`docs/store/`（图标 216 / 1024、7 张 1080×1920 截图、1080×1920 介绍视频）
- 发布说明：`docs/HUAWEI_APPGALLERY_RELEASE.md`


---

## English

**FaceAiTest (颜值评分器)** is a full-screen, system-camera-style mobile camera app that turns your phone into an **AI face-score camera**. It ships with on-device face AI (face detection + 106 landmarks + gender/age/beauty estimation) and a self-developed beautification engine, offering three modes: live **Face Score**, **Beauty**, and **Beauty Challenge** (before/after comparison).

All inference runs **on-device**: no network, no cloud, and no face data ever leaves the phone.

### Screenshots (1080 × 1920, 9:16, status bar cropped)

| Live scan · similar celebrity | Face score · 7 sub-scores | AI vibe |
|---|---|---|
| ![Scan](docs/store/screenshots/01_live_scan.jpg) | ![7dim](docs/store/screenshots/02_score_7dim.jpg) | ![Vibe](docs/store/screenshots/03_score_vibe.jpg) |

| Similarity result | Similarity ranking | Beauty panel |
|---|---|---|
| ![Similar](docs/store/screenshots/04_similarity_result.jpg) | ![Rank](docs/store/screenshots/05_similarity_ranking.jpg) | ![Beauty](docs/store/screenshots/06_beauty_panel.jpg) |

| Challenge · before/after |
|---|
| ![Compare](docs/store/screenshots/07_challenge_compare.jpg) |

> Captured on a real device at 1080 × 2440, status bar and gesture bar cropped, then centered to **1080 × 1920 (9:16)** in `docs/store/screenshots/` (7 JPGs, 199–317 KB each), ready for app-store submission.
> Demo video: `docs/store/video/app_demo_real.mp4` (1080 × 1920, 9:16, MP4/H.264, ~57 s, ~15.8 MB).



### Features

| Feature | Description |
|---|---|
| Full-screen camera | Front/rear cameras, immersive preview, pinch zoom, one-tap flip |
| Live face score | Detects and scores faces about every 500 ms on-device; a single-line capsule shows score, gender/age, distance and interpupillary distance |
| 7 sub-scores | Symmetry, eyes, brows, nose, mouth, facial thirds, skin quality — each scored geometrically |
| Gender / age | Per-face estimation by local models, shown alongside the score |
| Face detail card | Tap a face for a live close-up (tracking), total score and distance / IPD / IPD-to-face-width; switch between the "7 sub-scores / AI vibe / AI mood" tabs with a tap |
| AI vibe assessment | Five heuristic dimensions — smile, eye focus, approachability, confidence, gentleness — marked as strength / balanced / to improve, with practical cultivation tips (entertainment only, not a psychological test) |
| AI mood assessment | Six dimensions — pleasantness, relaxation, focus, vitality, composure, approachability — with a mood prediction and practical tips (AI-generated, entertainment only, not a psychological test) |
| Beauty engine | Independent smoothing / eye-enlarge / face-slim sliders with natural-level geometry budgets and feathered masks |
| Beauty challenge | Freezes the tapped frame and picks the best result from multiple on-device candidates; shows before/after scores and sub-score changes, with **all 7 sub-scores rising together with the total** |
| Challenge pre-check | Detects incomplete face, closed eyes, multiple faces, bad distance, under/over-exposure, face too small/large or poor detection quality, lists all issues and blocks the start |
| Keep screen on | Prevents auto-lock during preview, scoring and challenges |
| AI-generated photo label | Results show a "照片AI生成" (photo AI-generated) label at the lower-left corner, and the live beauty info bar shows the same label; results are view-only in-app — no saving or exporting |

### Modes

1. **Face Score** — live preview with a floating info capsule; tap the shutter to score, tap a face to open details.
2. **Beauty** — three sliders (smooth / big eyes / slim face) applied to captured photos.
3. **Beauty Challenge** — freeze the tapped frame, pick the best on-device candidate, and show before/after with all 7 sub-score changes.

### AI capabilities

**Face analysis**
- **Detection + landmarks**: SCRFD face detection + 106 landmarks on camera RGBA frames.
- **Attributes**: per-face gender and age estimation.
- **Beauty score**: deterministic geometric scoring (proportions, symmetry, part shapes) from the 106 landmarks.
- **7 sub-scores**: symmetry, eyes, brows, nose, mouth, facial thirds, skin quality.

**Beauty engine (in-house · native C++ / OpenCV)**

| Operator | Implementation |
|---|---|
| Smooth | Two-level guided filter + frequency detail preservation inside a feathered elliptical mask |
| Big eyes | Radial remapping around the eye-landmark ring, natural enlargement |
| Slim face | Cheek/jaw displacement toward the facial midline, clamped to a natural geometry budget |

### Models

| Model | File | Purpose |
|---|---|---|
| SCRFD 500M | `rawfile/models/det_500m.onnx` | Face detection |
| 2D106det | `rawfile/models/2d106det.onnx` | 106 landmarks |
| GenderAge | `rawfile/models/genderage.onnx` | Gender / age |

Models are unpacked from rawfile into the app sandbox on first launch (about 8.5 MB total).

### Project structure

```
entry/src/main/
├── cpp/
│   ├── napi_init.cpp          # NAPI bridge: pipeline, face AI, beauty ops, challenge
│   ├── yuv_pipeline.cpp/.h    # NV21→RGBA pipeline + face drawing/eye-openness
│   ├── beauty_ops.cpp/.h      # Guided filter, beauty, ideal-face warp, geometry budget
│   ├── FaceBridge.*           # dlopen bridge to libface.so
│   └── types/libentry/        # Native module TS declarations
├── ets/
│   ├── pages/Index.ets        # Full-screen three-mode camera UI
│   ├── beauty/BeautyEngine.ets# Face init / analysis / beauty / challenge bridge
│   ├── camera/CameraService.ets # Front/rear camera session management
│   ├── core/MediaController.ets # JPEG encoding + gallery saving
│   └── common/Types.ets       # Face / Score / Beauty data contracts
└── module.json5               # CAMERA permission only
```

### Build

1. Open the project in **DevEco Studio** (API 26) and sync.
2. Debug build: `devecocli build`.
3. Release build: `devecocli build --build-mode release --assemble-type assembleApp --signing-config default_release`.
4. Artifacts are written to `build/outputs/default/`.

### Permissions

- `ohos.permission.CAMERA` — camera preview and capture (requested after the user accepts the privacy policy, on first preview).
- The app offers no saving or exporting of AI-generated images — results are shown in-app only — so no storage or media permission is required.

### Privacy

- A full-screen Privacy Policy & Permissions dialog appears on first launch: no permission is requested, no model is loaded and no camera is started until "Agree & Continue" is tapped. "Decline & Exit" closes the app immediately. Consent is stored locally.
- Online privacy policy (GitHub Pages): **https://andoudou188188.github.io/BeautyMe/privacy.html**
- All face analysis and beautification run **on-device**; no face data, photos or scores are uploaded, stored remotely or shared.
- Result images carry a "照片AI生成" (photo AI-generated) visible label at the lower-left corner (live beauty preview also shows it in the info bar); results are view-only in-app, never written to the gallery or file metadata.

---

## License

MIT

