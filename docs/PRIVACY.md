# 隐私政策 / Privacy Policy

**应用名称 / App**: 颜值评分器（FaceAiTest）
**应用包名 / Package**: com.beauty.ayf
**生效日期 / Effective Date**: 2026-12-15
**开发者 / Developer**: AnDouDou188188
**联系方式 / Contact**: 18881810008
**在线版网页 / Web version**: https://andoudou188188.github.io/BeautyMe/privacy.html

---

## 中文版

### 一、总则

「颜值评分器（FaceAiTest）」是一款运行在移动设备上的端侧 AI 颜值评分、美颜与「相似明星」趣味相机应用：通过手机摄像头实时取景，在设备本地运行人脸检测、106 点关键点、性别/年龄估计与颜值评分模型，并提供光滑、大眼、瘦脸等美颜效果、「颜值挑战」前后对比，以及与本机内置明星库的人脸特征比对。

我们深知个人信息与面部图像对您的重要性。本应用遵循「最小必要」原则：

- **不注册账号、不收集身份信息、不追踪用户；**
- **全部人脸分析、美颜与明星比对均在设备本地完成，不上传、不远程存储、不共享任何人脸图像、评分或拍摄内容；**
- **本应用没有业务服务器，也不接入任何广告、统计或第三方分析 SDK。联网仅用于从公开仓库下载明星库与明星照片。**

请您在使用本应用前，仔细阅读并充分理解本政策的全部内容。

### 二、我们申请的系统权限及用途

| 权限 | 用途 | 申请时机 |
|---|---|---|
| 相机（`ohos.permission.CAMERA`） | 实时预览画面，并在设备本地进行人脸检测、关键点定位、性别/年龄估计、颜值评分、美颜处理与相似明星比对 | 用户进入相机功能、首次需要取景时由系统弹窗申请 |
| 联网（`ohos.permission.INTERNET`） | 仅用于从公开代码仓库下载/更新「明星人脸库」与明星照片缩略图 | 用户主动检查/更新明星库或首次加载在线明星照片时使用；不联网也可使用内置明星库 |

说明：

1. 本应用**仅申请相机与联网两项权限**，不申请麦克风、位置、通讯录、存储等权限。
2. AI 结果仅在应用内展示，**不保存到系统相册、不提供下载 / 导出**，因此无需媒体或存储权限。
3. 若您拒绝相机授权，应用仍可正常打开，但无法取景、评分与美颜；您可随时在系统「设置 → 应用 → 颜值评分器 → 权限」中重新开启。

### 三、我们如何处理信息

| 数据类型 | 使用目的 | 处理方式 |
|---|---|---|
| 相机画面 | 实时预览，以及在设备本地进行人脸检测、关键点、性别/年龄估计、颜值评分、美颜与相似明星比对 | 帧数据仅在设备内存中参与本地推理，**不保存、不上传** |
| 人脸特征点与评分结果 | 在屏幕上实时展示总分、7 个分项、距离/瞳距等信息 | 仅本地计算与展示，**不上传、不建立用户人脸库** |
| 相似明星比对结果 | 在设备本地计算您的人脸特征与内置明星样本的相似度 | 比对全程在设备本地完成；**您的人脸图像与特征不会上传**，仅显示匹配到的明星信息 |
| 明星库与明星照片 | 供「相似明星」功能离线比对与展示 | 从公开仓库下载后缓存在应用沙箱；内容为已公开的公众人物资料，不含您的个人信息 |
| AI 结果图片 | 在您按下快门或发起颜值挑战时生成 | 仅在应用内展示，**不保存到相册、不导出** |
| 相册选择的照片 | 您主动从系统图库选择照片做颜值评分或相似明星比对 | 仅在设备本地读取与分析，不上传、不修改原图；为下次快速打开，最近一张会复制到应用沙箱（重新选择时覆盖，卸载即删除） |
| 应用设置 | 记住美颜滑杆、模式、隐私同意状态等偏好 | 保存在设备本地应用沙箱，卸载即清除 |

特别说明：

- 本应用的人脸分析用于**娱乐性的颜值评分、美颜效果与相似明星趣味比对**，**不用于身份识别、身份验证或任何生物特征身份库建设**；不采集、不存储可用于识别特定自然人身份的用户人脸模板。
- 「相似明星」结果仅表示模型在人脸特征上的相似程度，**不构成对您或任何公众人物身份的认定**。
- 性别、年龄为由模型估计的属性值，仅随评分展示，不作为任何身份判断依据。

### 四、网络与第三方 SDK

- 本应用仅在您检查/更新明星库、或加载在线明星照片时发起网络请求，目标为公开代码仓库（GitHub 及其公开镜像）中的明星库与照片文件。
- 网络请求**不携带**相机画面、您的人脸图像或特征、评分结果、相册照片、设备标识符或任何账号信息。
- 本应用**不集成**广告、统计分析、崩溃上报等任何第三方 SDK。
- 本应用不读取、不收集设备标识符（IMEI/OAID/SN 等）、位置、通讯录、短信、通话记录等信息。

### 五、信息的存储、共享与披露

- 本应用不设服务器，不向开发者或任何第三方传输、存储您的个人信息。
- 我们不会出售、出租或共享您的个人信息；法律法规另有规定的除外。
- 本应用不保存、不导出结果图片，开发者无法访问任何图片内容。

### 六、您的权利

- 您可随时在系统设置中关闭相机权限；关闭后取景、评分与美颜功能将不可用，其他界面仍可正常打开。
- 本应用不向系统相册写入任何内容，无需清理相册。
- 卸载应用即可清除应用产生的全部本地数据（设置、缓存等）。

### 七、未成年人保护

本应用不面向未成年人单独提供服务，也不收集任何年龄或身份信息。未成年人应在监护人指导下使用；如监护人认为未成年人使用本应用可能影响其权益，可通过文末方式与我们联系。

### 八、本政策的更新

如本政策发生重大变更，我们将在应用更新说明与本页面中同步告知。若您继续使用本应用，即视为您接受更新后的政策。

### 九、联系我们

如对本隐私政策有任何疑问、意见或建议，请通过以下方式联系开发者：

- 电话：18881810008
- GitHub：https://github.com/AnDouDou188188/BeautyMe

---

## English Version

### 1. Overview

FaceAiTest (颜值评分器) is an on-device AI face-scoring, beauty and celebrity look-alike camera app for mobile devices. It uses the phone camera for live preview, runs face detection, 106-point landmarks, gender/age estimation and beauty scoring entirely on the device, and offers smoothing, eye enlargement, face slimming, a before/after "appearance challenge", and on-device comparison against a built-in celebrity face database.

We follow a data-minimization principle:

- **No account, no identity collection, no user tracking;**
- **All face analysis, beauty processing and celebrity matching run locally on your device; no face image, score or capture is ever uploaded, stored remotely or shared;**
- **The app has no business backend and integrates no advertising, analytics or third-party SDKs. Network access is used only to download the celebrity database and photos from a public repository.**

Please read this policy carefully before using the app.

### 2. Permissions We Request

| Permission | Purpose | When |
|---|---|---|
| Camera (`ohos.permission.CAMERA`) | Live preview, and on-device face detection, landmarks, gender/age estimation, beauty scoring, beautification and celebrity matching | Requested by the system when the camera feature is first used |
| Network (`ohos.permission.INTERNET`) | Used only to download/update the celebrity database and celebrity photo thumbnails from a public repository | When you check/update the celebrity database or load online celebrity photos; the built-in database works offline |

Notes:

1. The app requests **only the camera and network permissions** — no microphone, location, contacts or storage permissions.
2. AI results are shown in the app only; they are **not saved to the gallery and cannot be downloaded or exported**, so no media/storage permission is required.
3. If you deny camera access, the app still opens but cannot preview, score or beautify. You can re-enable it in Settings → Apps → 颜值评分器 → Permissions.

### 3. How Information Is Processed

| Data | Purpose | Processing |
|---|---|---|
| Camera frames | Live preview and on-device face detection, landmarks, gender/age estimation, scoring, beautification and celebrity matching | Processed in memory only for local inference; **never saved or uploaded** |
| Landmarks and scores | Real-time display of total score, 7 sub-scores, distance and interpupillary distance | Computed and displayed locally only; no user face database, no identity recognition, no upload |
| Celebrity matching result | Compare your on-device face features with built-in celebrity samples | Comparison happens entirely on-device; **your face image and features are never uploaded**, only the matched celebrity info is displayed |
| Celebrity database and photos | Offline matching and display | Downloaded from a public repository and cached in the app sandbox; contains publicly available information about public figures, not your personal data |
| AI result images | Created when you press the shutter or start a challenge | Displayed in the app only; **not saved to the gallery and not exported** |
| Photos picked from gallery | Chosen by you for scoring or celebrity matching | Read and analyzed locally only; never uploaded or modified. The most recent photo is copied into the app sandbox for quick re-opening (overwritten on next pick, removed on uninstall) |
| App settings | Remember slider, mode and privacy-consent preferences | Stored locally in the app sandbox; cleared on uninstall |

Important:

- Face analysis is used for **entertainment-oriented beauty scoring, beautification and celebrity look-alike comparison only**. It is **not used for identification, authentication or building any biometric identity database**, and no user face template capable of identifying a person is collected or stored.
- A celebrity match only reflects feature similarity; it **does not identify you or any public figure**.
- Gender and age are model-estimated attributes shown alongside the score; they are not used for identity determination.

### 4. Network and Third-Party SDKs

- The app accesses the network only when you check/update the celebrity database or load online celebrity photos, targeting the celebrity database and photo files in a public repository (GitHub and its public mirrors).
- Network requests carry **no** camera frames, face images or features, scores, gallery photos, device identifiers or account information.
- The app integrates **no advertising, analytics or crash-reporting SDKs**.
- The app does not read or collect device identifiers (IMEI/OAID/SN), location, contacts, SMS or call logs.

### 5. Storage, Sharing & Disclosure

The app has no backend server and does not transmit or store your personal information to the developer or any third party. We never sell, rent or share your personal information except as required by law. The app does not save or export result images, so the developer cannot access any image content.

### 6. Your Rights

- You can disable the camera permission at any time in system settings; preview, scoring and beautification will become unavailable, while other screens still open.
- The app writes nothing to the system gallery, so there is nothing to clean up.
- Uninstalling the app clears all local app data (settings, cache, etc.).

### 7. Minors

The app does not target minors specifically and collects no age or identity information. Minors should use it under guardian guidance. Guardians may contact us using the details below.

### 8. Policy Updates

Material changes will be announced in the app release notes and on this page. Continued use of the app constitutes acceptance of the updated policy.

### 9. Contact

- Phone: 18881810008
- GitHub: https://github.com/AnDouDou188188/BeautyMe

