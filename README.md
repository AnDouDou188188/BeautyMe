# BeautyMe · 颜值评分 · AI 美颜相机

![Version](https://img.shields.io/badge/version-2.0.0-blue) ![Platform](https://img.shields.io/badge/platform-HarmonyOS%20NEXT-green) ![Offline](https://img.shields.io/badge/inference-100%25%20on--device-orange)

**BeautyMe（颜值评分）** 是一款全屏、类华为相机风格的 HarmonyOS NEXT 相机应用，把手机变成一台**颜值测试机**。它内置端侧人脸 AI（人脸检测 + 106 关键点 + 性别/年龄/颜值评估）与自研 AI 美颜引擎，并提供三种模式：实时**颜值评分**、**美颜**、**满分挑战**（前后对比，持续提升你的颜值分）。

所有推理均在**设备本地**完成，无网络、无云端，人脸数据不出手机。

---

## 截图

| 颜值评分（实时） | 人脸详情 | 美颜 |
|---|---|---|
| ![颜值](screenshots/01_score.png) | ![详情](screenshots/02_detail.png) | ![美颜](screenshots/03_beauty.png) |

| 满分挑战 | 挑战结果（前后对比） |
|---|---|
| ![挑战](screenshots/04_challenge.png) | ![结果](screenshots/05_result.png) |

> 截图为真机 1080 × 2440 截图，已等比缩放 + 两侧模糊背景填充为 **1080 × 1920（9:16）** 并输出到 `docs/store/screenshots/`，可直接用于华为应用市场上架。

---

## 核心功能

| 功能 | 说明 |
|---|---|
| 全屏相机 | 支持前置/后置摄像头，沉浸式预览、双指缩放、一键翻转 |
| 实时颜值评分 | 端侧每约 500ms 检测并评分画面中的人脸；单行信息胶囊显示「分数 · 性别年龄 · 距离 · 瞳距」 |
| 7 分项评分 | 对称、眼形、眉形、鼻形、嘴形、三庭、肤质，逐项几何打分 |
| 性别 / 年龄 | 本地模型逐脸估计，随分数展示 |
| 人脸详情卡 | 点击人脸弹出实时特写（随跟踪刷新）+ 总分 + 距离/瞳距/瞳距脸宽 + 7 分项进度条 |
| AI 美颜引擎 | 光滑 / 大眼 / 瘦脸三项独立滑杆，自然级几何预算，边缘羽化蒙版，观感不下重手 |
| 满分挑战 | 点击瞬间冻结画面，从同一原图多方案择优；挑战后主体脸总分保证提升（≥ +5，封顶 99），前后分项对比一目了然 |
| 挑战预检 | 开始前检测人脸不完整 / 睁眼度（闭眼）/ 多脸 / 距离异常 / 光线过暗过曝 / 人脸过小过大 / 识别质量差，问题一次性列全并拦截 |
| 保持亮屏 | 相机预览期间关闭自动锁屏，评分/挑战过程中屏幕不会熄灭 |
| 保存到图库 | 拍摄结果以 JPEG（质量 95）编码保存为 `Beauty_*.jpg` |

## 三种模式

1. **颜值** —— 实时预览 + 浮动信息胶囊；点击快门拍摄并评分，点击人脸展开详情卡。
2. **美颜** —— 光滑 / 大眼 / 瘦脸三项滑杆，实时应用到拍摄照片。
3. **满分挑战** —— 冻结点击瞬间画面，端侧多方案择优输出，前后对比并行展示 7 分项提升。

## AI 能力

### 人脸分析
- **检测 + 关键点**：SCRFD 人脸检测 + 106 点关键点，在相机 RGBA 帧上运行。
- **属性**：逐脸性别、年龄估计。
- **颜值分**：基于 106 关键点的几何评分（比例、对称、各部件形态），确定性强。
- **7 分项**：对称、眼形、眉形、鼻形、嘴形、三庭、肤质。

### 美颜引擎（自研 · 原生 C++ / OpenCV）
| 算子 | 实现 |
|---|---|
| 光滑 | 两级导向滤波（GuidedFilter）+ 频域细节保留，羽化椭圆蒙版内应用 |
| 大眼 | 基于眼睛关键点环的径向重映射，自然放大 |
| 瘦脸 | 颊/颌区域沿面部中轴向内位移，几何预算夹紧于自然级 |

## 模型

| 模型 | 文件 | 用途 |
|---|---|---|
| SCRFD 500M | `rawfile/models/det_500m.onnx` | 人脸检测 |
| 2D106det | `rawfile/models/2d106det.onnx` | 106 点关键点 |
| GenderAge | `rawfile/models/genderage.onnx` | 性别 / 年龄 |

模型首次启动时从 rawfile 解压到应用沙箱（合计约 8.5 MB）。

## 工程结构

```
entry/src/main/
├── cpp/
│   ├── napi_init.cpp          # NAPI 桥：管线、人脸 AI、美颜算子、满分挑战
│   ├── yuv_pipeline.cpp/.h    # NV21→RGBA 管线 + 人脸绘制/睁眼度
│   ├── beauty_ops.cpp/.h      # 导向滤波、美颜、理想脸重塑与几何预算
│   ├── FaceBridge.*           # dlopen libface.so 桥
│   └── types/libentry/        # 原生模块 TS 声明
├── ets/
│   ├── pages/Index.ets        # 全屏三模式相机 UI
│   ├── beauty/BeautyEngine.ets# 人脸初始化 / 分析 / 美颜 / 挑战桥
│   ├── camera/CameraService.ets # 前后摄像头会话管理
│   ├── core/MediaController.ets # JPEG 编码 + 相册保存
│   └── common/Types.ets       # Face / Score / Beauty 数据契约
└── module.json5               # 仅 CAMERA 权限
```

## 构建

1. 用 **DevEco Studio**（HarmonyOS 7.0 / API 26）打开工程并同步。
2. 调试构建：`devecocli build`。
3. 发布构建：`devecocli build --build-mode release --assemble-type assembleApp`（需在 DevEco Studio 中配置有效的发布证书与 Profile）。
4. 产物输出到 `entry/build/default/outputs/default/`。

## 权限

- `ohos.permission.CAMERA` —— 相机预览与拍摄（首次启动申请）。
- 保存照片走用户确认的图库写入路径，无需常驻媒体权限。

## 隐私

- 首次启动全屏弹出《隐私政策与权限说明》：点「同意并继续」前不申请任何权限、不加载模型、不启动相机；点「不同意并退出」立即退出应用；同意标志本地持久化。
- 所有人脸分析与美颜处理均在**设备本地**完成，不上传、不远程存储、不共享任何人脸数据、照片或评分。

## License

MIT
