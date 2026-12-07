// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ YuvPipeline —— BeautyMe 渲染管线核心实现（yuv_pipeline.cpp）                  ║
// ╠═══════════════════════════════════════════════════════════════════════════╣
// ║ 【职责】相机帧进入后的全部"看"与"算"：                                       ║
// ║   转换（NV21→RGBA/旋转/镜像）→ 实时美颜（美肤/美白/大眼/瘦脸）→             ║
// ║   人脸检测入队（SCRFD + 106 点 + 性别年龄颜值）→ 人脸连线框叠加绘制 →        ║
// ║   预览推流（XComponent surface）                                             ║
// ║                                                                              ║
// ║ 【帧入口】CameraService → ImageReceiver(CreateReceiver 的 surface)          ║
// ║   → OnImageArrival(ReadLatestImage) → ProcessFrame(NV21→RGBA→旋转镜像)     ║
// ║   → ProcessCommonTail（美颜→干净快照→人脸入队→连线框→上屏）                 ║
// ║                                                                              ║
// ║ 【线程模型】（busy-skip：忙时丢帧不积压，永远处理最新画面）                  ║
// ║   ① 相机/渲染线程：OnImageArrival（事件驱动）                                ║
// ║   ② FaceWorkerLoop：SCRFD 人脸检测（启用时才入队推理）                       ║
// ║   人脸模型推理在 libface.so 侧（face_bridge / FaceBridge.h 桥接）            ║
// ║                                                                              ║
// ║ 【坐标系约定】                                                               ║
// ║   rgbaBuf_ = 最终显示帧（displayWidth_×displayHeight_，内存序 RGBA），       ║
// ║   所有叠加绘制/懒快照都在它上面进行；                                        ║
// ║   width_/height_ = 相机原始输出尺寸（旋转前）；rotation 90/270 时二者互换。  ║
// ╚═══════════════════════════════════════════════════════════════════════════╝
#include "yuv_pipeline.h"
#include "FaceBridge.h"
#include <hilog/log.h>
#include <native_buffer/native_buffer.h>
#include <libyuv/convert.h>
#include <sys/mman.h>
#include <libyuv/convert_argb.h>
#include <libyuv/convert_from_argb.h>
#include <libyuv/scale.h>
#include <libyuv/rotate_argb.h>
#include <cstring>
#include <vector>
#include <cmath>
#include <algorithm>
#include <utility>
#include <chrono>
#include <exception>
#include <libyuv/scale_argb.h>
// ★ BeautyMe：实时美颜算子（每帧人脸区域美肤/美白/大眼/瘦脸）
#include "beauty_ops.h"

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x3200
#define LOG_TAG "YuvPipeline"

// ★ 人脸识别画面总开关（SCRFD 检测 + 106 点连线框 + HUD）
static std::atomic<bool> g_face_enabled(false);
// ★ BeautyMe：人脸检测结果画面绘制开关（检测/评分照常，仅不往画面上画连线框——
//   需要干净的全屏取景时可关闭，评分信息由 ArkTS 侧玻璃卡片展示）
static std::atomic<bool> g_face_draw_enabled(false);
// ★ BeautyMe 实时美颜四项强度（0~100，ArkTS 滑条经 setLiveBeauty 实时下发；
//   管线每帧在人脸区域应用美肤/美白/大眼/瘦脸——预览所见即所得）
static std::atomic<float> g_live_skin(0.0f);
static std::atomic<float> g_live_eye(0.0f);
static std::atomic<float> g_live_slim(0.0f);
static std::atomic<float> g_live_white(0.0f);

// ★ 渲染节流间隔（ms，≈25fps 上限，丢弃过密帧降低功耗）
static constexpr int kRenderIntervalMs = 40;

extern "C" {
    // ★ 人脸识别开关：关闭时工作线程不再入队，已画结果过期自动消失
    void SetFaceEnabled(bool enabled) {
        g_face_enabled.store(enabled);
        OH_LOG_INFO(LOG_APP, "[face] enabled=%{public}d", (int)enabled);
    }

    // ★ BeautyMe：人脸框/标注画面绘制独立开关（检测与评分不受影响）
    void SetFaceDrawEnabled(bool enabled) {
        g_face_draw_enabled.store(enabled);
        OH_LOG_INFO(LOG_APP, "[face] draw=%{public}d", (int)enabled);
    }

    // ★ BeautyMe：实时美颜参数下发（ArkTS 滑条 onChange 即调；全 0 = 关闭实时美颜，
    //   管线每帧跳过人脸区域处理，零开销）
    void SetLiveBeauty(float skin, float eye, float slim, float white) {
        g_live_skin.store(skin);
        g_live_eye.store(eye);
        g_live_slim.store(slim);
        g_live_white.store(white);
    }
}

// ═══════════════ YuvPipeline 类实现 ═══════════════
// 生命周期：CreateReceiver（配置）→ Start（起线程）→ 帧处理 → Stop（join 线程并释放资源）
static YuvPipeline *gActivePipeline = nullptr;

// ★ 析构：停管线 + 销毁预览窗口
YuvPipeline::~YuvPipeline() {
    Stop();
    {
        std::lock_guard<std::mutex> lock(previewWindowMutex_);
        if (previewWindow_) {
            OH_NativeWindow_DestroyNativeWindow(previewWindow_);
            previewWindow_ = nullptr;
        }
    }
}

// ★ 设置渲染旋转角（0/90/180/270，非法值回退 0）：仅接受 90 的倍数——
//   libyuv ARGBRotate 只支持这四档；改变后立即按新方向重算显示尺寸
void YuvPipeline::SetRotation(int degrees) {
    degrees = ((degrees % 360) + 360) % 360;
    if (degrees != 0 && degrees != 90 && degrees != 180 && degrees != 270) {
        OH_LOG_WARN(LOG_APP, "SetRotation: invalid %{public}d, fallback to 0", degrees);
        degrees = 0;
    }
    rotationDegrees_ = degrees;
    UpdateDisplaySize();
}

// ★ 前置摄像头镜像：对齐 Android 平台行为（前摄预览默认水平镜像/自拍镜像视图）。
//   ImageReceiver 输出不会自动镜像，需在渲染侧手动翻转
void YuvPipeline::SetMirror(bool mirror) {
    mirror_.store(mirror);
    OH_LOG_INFO(LOG_APP, "SetMirror: %{public}d", (int)mirror);
}

// ★ 重算显示尺寸并扩容显示帧缓冲：
//   90°/270° 旋转会把宽高互换（displayWidth_/displayHeight_），rgbaBuf_ 随之重分配
void YuvPipeline::UpdateDisplaySize() {
    if (rotationDegrees_ == 90 || rotationDegrees_ == 270) {
        displayWidth_ = height_;
        displayHeight_ = width_;
    } else {
        displayWidth_ = width_;
        displayHeight_ = height_;
    }
    if (displayWidth_ > 0 && displayHeight_ > 0) {
        rgbaBuf_.resize((size_t)displayWidth_ * displayHeight_ * 4);
    }
}

// ★ 创建手机相机帧接收器（ImageReceiver）：相机输出的 NV21 帧进入本管线的入口。
//   ArkTS 拿返回的 surfaceId 交给 CameraService 完成绑定；capacity=8 缓冲抗抖动。
//   注：入参宽高只是初始占位，实际档位确定后需 UpdateFrameSize 对齐
bool YuvPipeline::CreateReceiver(int width, int height, std::string &outSurfaceId) {
    width_ = width; height_ = height;
    tempBuf_.resize((size_t)width * height * 4);
    UpdateDisplaySize();

    OH_ImageReceiverOptions *options = nullptr;
    OH_ImageReceiverOptions_Create(&options);
    Image_Size size;
    size.width = static_cast<uint32_t>(width);
    size.height = static_cast<uint32_t>(height);
    OH_ImageReceiverOptions_SetSize(options, size);
    OH_ImageReceiverOptions_SetCapacity(options, 8);
    OH_ImageReceiverNative_Create(options, &receiver_);
    OH_ImageReceiverOptions_Release(options);
    uint64_t surfaceId = 0;
    OH_ImageReceiverNative_GetReceivingSurfaceId(receiver_, &surfaceId);
    outSurfaceId = std::to_string(surfaceId);
    return true;
}

// ★ 启动管线（手机相机路径）：注册帧到达回调、拉起人脸工作线程。
//   幂等：无 receiver 或已在运行则直接返回
void YuvPipeline::Start() {
    if (!receiver_ || running_) return;
    gActivePipeline = this;

    OH_ImageReceiverNative_On(receiver_, [](OH_ImageReceiverNative *) {
        if (gActivePipeline) gActivePipeline->OnImageArrival();
    });
    running_ = true;

    // ★ 人脸识别工作线程（启用时才真正入队推理，平时在条件变量上休眠）
    faceBusy_.store(false);
    faceRunning_.store(true);
    faceThread_ = std::thread(&YuvPipeline::FaceWorkerLoop, this);

    OH_LOG_INFO(LOG_APP, "Pipeline started");
}

// ★ 停止管线并全量释放（Stop 后可 Start 复用）。
//   先 join 人脸工作线程，再注销相机回调，最后清空预览 surface 并释放 ImageReceiver。
//   注：callbackMutex_ 由调用方（NAPI 层）持有，保证清资源期间无并发帧处理
void YuvPipeline::Stop() {
    running_ = false;

    // ★ 停人脸工作线程
    faceRunning_.store(false);
    faceCv_.notify_all();
    if (faceThread_.joinable()) {
        faceThread_.join();
    }
    faceBusy_.store(false);
    {
        std::lock_guard<std::mutex> lock(faceInfoMutex_);
        faceResults_.clear();
    }

    if (receiver_) {
        OH_ImageReceiverNative_Off(receiver_);
    }

    std::lock_guard<std::mutex> cbLock(callbackMutex_);

    ClearSurface();

    if (receiver_) {
        OH_ImageReceiverNative_Release(receiver_);
        receiver_ = nullptr;
    }
    if (gActivePipeline == this) gActivePipeline = nullptr;

    OH_LOG_INFO(LOG_APP, "Pipeline stopped (fully released)");
}

// ★ 设置预览输出窗口（ArkTS XComponent 的 NativeWindow）：
//   重复设置时销毁旧窗口；窗口格式固定 RGBA_8888，几何尺寸对齐当前显示帧
void YuvPipeline::SetPreviewWindow(OHNativeWindow *win) {
    std::lock_guard<std::mutex> lock(previewWindowMutex_);
    if (previewWindow_ && previewWindow_ != win) {
        OH_NativeWindow_DestroyNativeWindow(previewWindow_);
    }
    previewWindow_ = win;
    if (win) {
        OH_NativeWindow_NativeWindowHandleOpt(win, SET_FORMAT, NATIVEBUFFER_PIXEL_FMT_RGBA_8888);
        OH_NativeWindow_NativeWindowHandleOpt(win, SET_BUFFER_GEOMETRY, displayWidth_, displayHeight_);
    }
}

// ★ 懒快照：直接在相机互斥锁下拷贝当前帧（return by value）。
//   唯一消费方是"拍照"（CaptureLatestFrame，低频操作）——按需拷贝零损耗
std::vector<uint8_t> YuvPipeline::GetLatestRgba() {
    std::lock_guard<std::mutex> lock(callbackMutex_);
    return rgbaBuf_;
}

// ★ 干净快照（无人脸连线框的原帧）请求-等待对（拍照用）：
//   Request 置位请求并作废旧帧 → 下一帧渲染在叠加前拷贝 cleanSnapBuf_ →
//   Wait 条件变量阻塞等新帧（超时兜底），保证拍到的永远是"美颜后、叠加前"画面
void YuvPipeline::RequestCleanSnapshot() {
    {
        // 清掉上一次未消费的旧帧，防止等待方拿到过期画面
        std::lock_guard<std::mutex> lock(cleanSnapMutex_);
        cleanSnapReady_ = false;
    }
    cleanSnapRequested_.store(true);
}

// ★ 等待干净快照就绪（超时返回 false）；宽高随快照一并输出
bool YuvPipeline::WaitCleanSnapshot(int timeoutMs, std::vector<uint8_t> &out,
                                    int &w, int &h) {
    std::unique_lock<std::mutex> lock(cleanSnapMutex_);
    if (!cleanSnapCv_.wait_for(lock, std::chrono::milliseconds(timeoutMs),
                               [this] { return cleanSnapReady_; })) {
        return false;
    }
    out = cleanSnapBuf_;
    cleanSnapReady_ = false;
    w = displayWidth_;
    h = displayHeight_;
    return !out.empty();
}

// ★ 返回当前显示帧尺寸（旋转后的最终输出宽高）
void YuvPipeline::GetFrameSize(int &w, int &h) {
    w = displayWidth_;
    h = displayHeight_;
}

// ★ 相机帧到达回调：回调互斥锁串行化 → ReadLatestImage 取
//   最新帧 → 按 kRenderIntervalMs（默认 40ms ≈ 25fps）限频丢弃过密帧 → ProcessFrame
void YuvPipeline::OnImageArrival() {
    std::lock_guard<std::mutex> lock(callbackMutex_);
    if (!running_ || !receiver_) return;

    // ★ ReadLatestImage 一次取最新帧（框架内部丢弃积压旧帧）：
    //   事件回调里必有新帧，ReadLatestImage 不会失败
    OH_ImageNative *image = nullptr;
    if (OH_ImageReceiverNative_ReadLatestImage(receiver_, &image) != IMAGE_SUCCESS || image == nullptr) {
        return;
    }

    auto now = std::chrono::steady_clock::now();
    auto elapsedMs = std::chrono::duration_cast<std::chrono::milliseconds>(
                        now - lastRenderTime_).count();
    if (elapsedMs < kRenderIntervalMs) {
        OH_ImageNative_Release(image);
        return;
    }
    lastRenderTime_ = now;

    ProcessFrame(image);
    OH_ImageNative_Release(image);
}

// ★ 手机相机帧处理主体（相机路径核心）：
//   NV21→ARGB（libyuv SIMD）→ 通道交换（BGRA→RGBA）→ 旋转/镜像 → ProcessCommonTail 汇合
void YuvPipeline::ProcessFrame(OH_ImageNative *image) {
    uint32_t *typesPtr = nullptr;
    size_t typeSize = 0;
    Image_ErrorCode err = OH_ImageNative_GetComponentTypes(image, &typesPtr, &typeSize);
    if (err != IMAGE_SUCCESS || typeSize == 0) return;

    OH_NativeBuffer *yBuf = nullptr;
    if (OH_ImageNative_GetByteBuffer(image, 0, &yBuf) != IMAGE_SUCCESS || yBuf == nullptr) return;

    int32_t yStride = 0;
    OH_ImageNative_GetRowStride(image, 0, &yStride);
    if (yStride <= 0) yStride = width_;

    size_t yBufSize = 0;
    OH_ImageNative_GetBufferSize(image, 0, &yBufSize);

    void *yPtr = nullptr;
    OH_NativeBuffer_Map(yBuf, &yPtr);
    if (yPtr == nullptr) return;

    const uint8_t *yPlane = static_cast<const uint8_t *>(yPtr);
    const uint8_t *uvPlane = nullptr;
    int32_t uvStride = yStride;
    OH_NativeBuffer *uvBuf = nullptr;
    void *uvPtr = nullptr;

    size_t nv21FullSize = (size_t)yStride * height_ * 3 / 2;
    bool singleBuffer = (yBufSize >= nv21FullSize);

    if (singleBuffer) {
        // ★ 高度对齐补位布局（如 1080 行补齐到 1088）：UV 平面实际起始于
        //   yStride×对齐高，按 yStride×height_ 会读进 Y 平面末尾 → 颜色错乱。
        //   完整 NV21 buffer 的 UV 起始 = 总大小×2/3；取较大者且要求按 stride
        //   对齐，兼容紧凑（1440x1440）与补位（1920x1080→1088）两种布局
        size_t uvOffset = (size_t)yStride * height_;
        size_t uvFromTotal = yBufSize / 3 * 2;
        if (uvFromTotal > uvOffset && uvFromTotal % (size_t)yStride == 0) {
            uvOffset = uvFromTotal;
        }
        uvPlane = yPlane + uvOffset;
    } else if (typeSize >= 2) {
        if (OH_ImageNative_GetByteBuffer(image, 1, &uvBuf) == IMAGE_SUCCESS && uvBuf) {
            OH_ImageNative_GetRowStride(image, 1, &uvStride);
            OH_NativeBuffer_Map(uvBuf, &uvPtr);
            if (uvPtr) uvPlane = static_cast<const uint8_t *>(uvPtr);
        }
    }

    if (!uvPlane) {
        OH_NativeBuffer_Unmap(yBuf);
        return;
    }

    libyuv::NV21ToARGB(yPlane, yStride, uvPlane, uvStride,
                       tempBuf_.data(), width_ * 4, width_, height_);

    // ★ libyuv SIMD 原地交换：FOURCC_ARGB(mem BGRA) → mem RGBA，
    //   ARGBShuffleRow_C 注释明确支持 in-place
    libyuv::ARGBToBGRA(tempBuf_.data(), width_ * 4,
                       tempBuf_.data(), width_ * 4, width_, height_);

    if (uvPtr) OH_NativeBuffer_Unmap(uvBuf);
    OH_NativeBuffer_Unmap(yBuf);

    if (rotationDegrees_ == 0) {
        memcpy(rgbaBuf_.data(), tempBuf_.data(), (size_t)width_ * height_ * 4);
    } else {
        libyuv::RotationMode mode = libyuv::kRotate0;
        if (rotationDegrees_ == 90)       mode = libyuv::kRotate90;
        else if (rotationDegrees_ == 180) mode = libyuv::kRotate180;
        else if (rotationDegrees_ == 270) mode = libyuv::kRotate270;

        libyuv::ARGBRotate(tempBuf_.data(), width_ * 4,
                           rgbaBuf_.data(), displayWidth_ * 4,
                           width_, height_, mode);
    }

    // ★ 前置摄像头镜像：旋转到正立后再水平翻转（ARGBMirror 不支持原地，经 tempBuf_ 中转）
    if (mirror_.load()) {
        libyuv::ARGBMirror(rgbaBuf_.data(), displayWidth_ * 4,
                           tempBuf_.data(), displayWidth_ * 4,
                           displayWidth_, displayHeight_);
        memcpy(rgbaBuf_.data(), tempBuf_.data(),
               (size_t)displayWidth_ * displayHeight_ * 4);
    }

    ProcessCommonTail();
}

// ★ 帧处理公共尾部：实时美颜 → 干净快照抓取 → 人脸检测入队 →
//   人脸连线框叠加绘制 → 预览推流
void YuvPipeline::ProcessCommonTail() {
    // ★ BeautyMe 实时美颜：四项强度任一 >0 时，按最近一次人脸检测结果
    //   在每帧的人脸区域应用美肤/美白/大眼/瘦脸（beauty_ops ROI 实现，
    //   毫秒级）。置于检测入队/叠加绘制之前 → 预览、检测评分、拍照
    //   看到的都是美颜后的画面（所见即所得）
    {
        const float sk = g_live_skin.load(std::memory_order_relaxed);
        const float ey = g_live_eye.load(std::memory_order_relaxed);
        const float sl = g_live_slim.load(std::memory_order_relaxed);
        const float wh = g_live_white.load(std::memory_order_relaxed);
        if (sk > 0.0f || ey > 0.0f || sl > 0.0f || wh > 0.0f) {
            std::vector<FaceDrawInfo> snap;
            int fw = 0, fh = 0;
            {
                std::lock_guard<std::mutex> lock(faceInfoMutex_);
                snap = faceResults_;
                fw = faceResW_;
                fh = faceResH_;
            }
            if (!snap.empty() && fw > 0 && fh > 0 &&
                displayWidth_ > 0 && displayHeight_ > 0) {
                // 关键点坐标对齐当前显示尺寸（分辨率切换瞬间防越界）
                const float sx = (float) displayWidth_ / (float) fw;
                const float sy = (float) displayHeight_ / (float) fh;
            // ★ 异常边界：相机回调线程上任何 cv::Exception 未捕获都会
            //   std::terminate 直接杀进程（见 dfx-report-cpp_crash），此处
            //   兜底记录并跳过当帧，不阻断预览推流
            // ★ 耗时统计：每 30 帧输出一次美颜均/峰值耗时（验证实时性能）
            const auto bt0 = std::chrono::steady_clock::now();
            // ★ 新鲜度门控：人脸检测是异步的（约 10fps），检测结果滞后当前帧
            //   1~4 帧。点位过期（>150ms）时脸已移位——按旧坐标贴变形蒙版
            //   就是"扭曲气泡"贴错位置（画面扭曲的主因之一），宁缺勿错跳过
            const auto nowB = std::chrono::steady_clock::now();
            try {
                for (size_t fi = 0; fi < snap.size(); ++fi) {
                    if (std::chrono::duration_cast<std::chrono::milliseconds>(
                            nowB - snap[fi].ts).count() > 150) {
                        continue;
                    }
                    float pts[212];
                    for (int k = 0; k < 212; ++k) {
                        pts[k] = snap[fi].pts[k] * ((k & 1) ? sy : sx);
                    }
                    beauty_ops::ApplyFaceRgba(rgbaBuf_.data(), displayWidth_,
                                              displayHeight_, pts, sk, ey, sl, wh);
                }
            } catch (const std::exception &e) {
                OH_LOG_ERROR(LOG_APP, "[beauty] live apply failed: %{public}s", e.what());
            }
            {
                static int sBtFrames = 0;
                static double sBtTotalMs = 0.0;
                static double sBtMaxMs = 0.0;
                const double ms = std::chrono::duration<double, std::milli>(
                    std::chrono::steady_clock::now() - bt0).count();
                sBtTotalMs += ms;
                if (ms > sBtMaxMs) sBtMaxMs = ms;
                if (++sBtFrames >= 30) {
                    OH_LOG_INFO(LOG_APP, "[beauty] apply %d faces: avg=%.2fms max=%.2fms (%df)",
                                (int) snap.size(), sBtTotalMs / sBtFrames, sBtMaxMs, sBtFrames);
                    sBtFrames = 0;
                    sBtTotalMs = 0.0;
                    sBtMaxMs = 0.0;
                }
            }
            }
        }
    }

    // ★ 拍照干净帧抓取点：实时美颜之后、叠加绘制之前——
    //   请求方（napi captureLatestFrame）在条件变量上同步等待，
    //   保证照片"美颜所见即所得、人脸框不烙进照片"
    if (cleanSnapRequested_.exchange(false)) {
        std::lock_guard<std::mutex> lock(cleanSnapMutex_);
        cleanSnapBuf_ = rgbaBuf_;
        cleanSnapReady_ = true;
        cleanSnapCv_.notify_all();
    }

    // ★ 人脸识别触发：干净帧入队，worker 忙时跳过本帧不积压
    if (g_face_enabled.load() && !faceBusy_.load() && face_bridge::faceIsReady()) {
        std::lock_guard<std::mutex> lock(faceMutex_);
        faceInPending_ = rgbaBuf_;
        faceInW_ = displayWidth_;
        faceInH_ = displayHeight_;
        facePending_ = true;
        faceBusy_.store(true);
        faceCv_.notify_all();
    }

    // ★ 人脸 106 关键点连线框（画在美颜后的最终画面上）
    DrawFaceOverlay();

    // （懒快照：不再每帧整帧拷贝，拍照时 GetLatestRgba 按需取）
    PushToSurface();
}

// ★ 相机输出分辨率变更（切档位/切镜头）：重配缓冲、保留旋转角、清空过期的
//   人脸坐标、同步预览 surface geometry
bool YuvPipeline::UpdateFrameSize(int width, int height) {
    if (width <= 0 || height <= 0) return false;
    if (width == width_ && height == height_) return true;
    OH_LOG_INFO(LOG_APP, "UpdateFrameSize: %{public}dx%{public}d -> %{public}dx%{public}d "
                 "(rotation=%{public}d preserved)",
                 width_, height_, width, height, rotationDegrees_);
    width_ = width;
    height_ = height;
    tempBuf_.resize((size_t)width * height_ * 4);
    UpdateDisplaySize();

    // ★ 分辨率变化 → 旧人脸坐标失效，清空结果快照
    {
        std::lock_guard<std::mutex> lock(faceInfoMutex_);
        faceResults_.clear();
    }

    // ★ 尺寸变化后同步预览 surface 的 buffer geometry
    {
        std::lock_guard<std::mutex> lock(previewWindowMutex_);
        if (previewWindow_ && displayWidth_ > 0 && displayHeight_ > 0) {
            OH_NativeWindow_NativeWindowHandleOpt(previewWindow_,
                SET_BUFFER_GEOMETRY, displayWidth_, displayHeight_);
        }
    }
    return true;
}

// ★ 带混合的实心矩形填充（人脸彩色外框用；越界自动裁剪）
static void fillRectAlpha(uint8_t *rgba, int W, int H, int x0, int y0, int w, int h,
                          uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    if (w <= 0 || h <= 0) return;
    int x1 = std::min(x0 + w, W), y1 = std::min(y0 + h, H);
    int sx = std::max(x0, 0), sy = std::max(y0, 0);
    for (int y = sy; y < y1; ++y) {
        uint8_t *row = rgba + (y * W + sx) * 4;
        for (int x = sx; x < x1; ++x, row += 4) {
            if (a >= 255) { row[0]=r; row[1]=g; row[2]=b; row[3]=255; }
            else {
                row[0] = (uint8_t)((row[0] * (255 - a) + r * a) / 255);
                row[1] = (uint8_t)((row[1] * (255 - a) + g * a) / 255);
                row[2] = (uint8_t)((row[2] * (255 - a) + b * a) / 255);
                row[3] = 255;
            }
        }
    }
}

// ★ 预览推流核心：请求 surface buffer → mmap → 尺寸不一致时 CenterCrop+缩放 →
//   按 buffer 格式写 NV12 或 RGBA（stride 对齐按行拷贝）→ Flush 上屏
bool YuvPipeline::PushPixelsToSurface(const uint8_t *src, int srcW, int srcH) {
    std::lock_guard<std::mutex> lock(previewWindowMutex_);
    if (!previewWindow_ || !src || srcW <= 0 || srcH <= 0) return false;

    OHNativeWindowBuffer *buffer = nullptr;
    int fenceFd = -1;
    int ret = OH_NativeWindow_NativeWindowRequestBuffer(previewWindow_, &buffer, &fenceFd);
    if (ret != 0 || buffer == nullptr) {
        return false;
    }

    BufferHandle *handle = OH_NativeWindow_GetBufferHandleFromNative(buffer);
    if (handle == nullptr) {
        OH_NativeWindow_NativeWindowAbortBuffer(previewWindow_, buffer);
        return false;
    }

    int dstW = (int)handle->width;
    int dstH = (int)handle->height;
    int dstStride = (int)handle->stride;
    if (dstW <= 0 || dstH <= 0 || dstStride <= 0) {
        OH_NativeWindow_NativeWindowAbortBuffer(previewWindow_, buffer);
        return false;
    }

    size_t rgbaNeedSize = (size_t)dstStride * dstH;
    size_t nv12TotalSize = rgbaNeedSize + rgbaNeedSize / 2;

    size_t mapSize = (size_t)handle->size;
    if (mapSize == 0) {
        mapSize = (handle->format == 12) ? nv12TotalSize : rgbaNeedSize;
    }

    void *mapped = mmap(nullptr, mapSize, PROT_READ | PROT_WRITE, MAP_SHARED, handle->fd, 0);
    if (mapped == MAP_FAILED) {
        OH_NativeWindow_NativeWindowAbortBuffer(previewWindow_, buffer);
        return false;
    }

    const uint8_t *srcPixels = src;
    if (dstW != srcW || dstH != srcH) {
        size_t need = (size_t)dstW * dstH * 4;
        if (scaledRgbaBuf_.size() != need) scaledRgbaBuf_.resize(need);

        // CenterCrop 逻辑，保持不变以保证填满
        float srcAspect = (float)srcW / srcH;
        float dstAspect = (float)dstW / dstH;

        int cropX = 0, cropY = 0, cropW = srcW, cropH = srcH;

        if (srcAspect > dstAspect) {
            cropW = (int)(srcH * dstAspect);
            cropX = (srcW - cropW) / 2;
        } else {
            cropH = (int)(srcW / dstAspect);
            cropY = (srcH - cropH) / 2;
        }

        const uint8_t* cropPtr = src + (cropY * srcW + cropX) * 4;

        libyuv::ARGBScale(cropPtr, srcW * 4, cropW, cropH,
                          scaledRgbaBuf_.data(), dstW * 4, dstW, dstH,
                          libyuv::kFilterBilinear);

        srcPixels = scaledRgbaBuf_.data();
    }

    bool wroteOk = false;
    if (handle->format == 12 && mapSize >= nv12TotalSize) {
        uint8_t *yPlane = (uint8_t *)mapped;
        uint8_t *uvPlane = yPlane + rgbaNeedSize;
        libyuv::ARGBToNV12(srcPixels, dstW * 4, yPlane, dstStride,
                           uvPlane, dstStride, dstW, dstH);
        wroteOk = true;
    } else if (mapSize >= rgbaNeedSize) {
        uint8_t *dst = (uint8_t *)mapped;
        if (dstStride == dstW * 4) {
            memcpy(dst, srcPixels, (size_t)dstW * dstH * 4);
        } else {
            for (int y = 0; y < dstH; ++y) {
                memcpy(dst + (size_t)y * dstStride,
                       srcPixels + (size_t)y * dstW * 4,
                       (size_t)dstW * 4);
            }
        }
        wroteOk = true;
    }

    munmap(mapped, mapSize);

    if (!wroteOk) {
        OH_NativeWindow_NativeWindowAbortBuffer(previewWindow_, buffer);
        return false;
    }

    Region region = {nullptr, 0};
    ret = OH_NativeWindow_NativeWindowFlushBuffer(previewWindow_, buffer, fenceFd, region);
    if (ret != 0) return false;
    return true;
}

// ★ 每帧预览推流入口（PushPixelsToSurface 的显示帧特化）
bool YuvPipeline::PushToSurface() {
    return PushPixelsToSurface(rgbaBuf_.data(), displayWidth_, displayHeight_);
}

// ★ 停止时清屏：推一帧纯黑（alpha=255）到预览 surface，避免残留最后一帧画面
void YuvPipeline::ClearSurface() {
    if (displayWidth_ <= 0 || displayHeight_ <= 0) return;
    size_t sz = (size_t)displayWidth_ * displayHeight_ * 4;
    if (blackBuf_.size() != sz) {
        blackBuf_.assign(sz, 0);
        for (size_t i = 3; i < sz; i += 4) blackBuf_[i] = 255;
    }
    PushPixelsToSurface(blackBuf_.data(), displayWidth_, displayHeight_);
}

// ═══════════ 人脸识别：SCRFD 检测 + 106 关键点连线框 ═══════════

// face_detect_rgba 每脸输出 float 数：
//   [0..3]box + [4]score + [5]gender + [6]age + [7]beauty + [8..219]106点xy
//   + [220..226]颜值分项（对称/眼形/眉形/鼻形/嘴形/三庭/肤质）
//   + [227]trackId（libface 跨帧跟踪 id，同一张脸持续存在时不变）
static constexpr int kFaceFloats = 228;
static constexpr int kMaxFaceDraw = 4;      // 最多绘制/上报的人脸数
static constexpr int kFaceStaleMs = 600;    // 结果过期阈值（超时不画不报，自动消失；
                                             // 过长会滞留旧坐标，与移动中的人脸错位）

// 像素 alpha 混合写入（越界由调用方裁剪）
static inline void blendPxRgba(uint8_t *p, uint8_t r, uint8_t g, uint8_t b, int a) {
    if (a <= 0) return;
    if (a > 255) a = 255;
    const int ia = 255 - a;
    p[0] = (uint8_t)((r * a + p[0] * ia + 127) / 255);
    p[1] = (uint8_t)((g * a + p[1] * ia + 127) / 255);
    p[2] = (uint8_t)((b * a + p[2] * ia + 127) / 255);
}

// Bresenham 直线（th×th 方块笔刷 + alpha 混合）—— 连线框辉光底衬
static void drawLineRgba(uint8_t *rgba, int W, int H,
                         float x0f, float y0f, float x1f, float y1f,
                         int th, uint8_t r, uint8_t g, uint8_t b, int a) {
    int x0 = (int)(x0f + 0.5f), y0 = (int)(y0f + 0.5f);
    int x1 = (int)(x1f + 0.5f), y1 = (int)(y1f + 0.5f);
    const int dx = std::abs(x1 - x0), dy = -std::abs(y1 - y0);
    const int sx = x0 < x1 ? 1 : -1, sy = y0 < y1 ? 1 : -1;
    int err = dx + dy;
    const int half = th / 2;
    while (true) {
        for (int oy = -half; oy <= half; ++oy) {
            const int py = y0 + oy;
            if (py < 0 || py >= H) continue;
            for (int ox = -half; ox <= half; ++ox) {
                const int px = x0 + ox;
                if (px < 0 || px >= W) continue;
                blendPxRgba(rgba + ((size_t)py * W + px) * 4, r, g, b, a);
            }
        }
        if (x0 == x1 && y0 == y1) break;
        const int e2 = err * 2;
        if (e2 >= dy) { err += dy; x0 += sx; }
        if (e2 <= dx) { err += dx; y0 += sy; }
    }
}

// ★ Xiaolin Wu 抗锯齿直线（alpha 混合）—— 106 点连线框的精细笔画，
//   消除 Bresenham 方块笔画的锯齿感
static void drawLineAA(uint8_t *rgba, int W, int H,
                       float x0, float y0, float x1, float y1,
                       uint8_t r, uint8_t g, uint8_t b, int a) {
    auto plot = [&](int x, int y, int alpha) {
        if (x < 0 || x >= W || y < 0 || y >= H) return;
        blendPxRgba(rgba + ((size_t)y * W + x) * 4, r, g, b, alpha);
    };
    if (std::fabs(x1 - x0) < 0.01f && std::fabs(y1 - y0) < 0.01f) {
        plot((int)(x0 + 0.5f), (int)(y0 + 0.5f), a);
        return;
    }
    auto fpart = [](float v) { return v - std::floor(v); };
    auto rfpart = [&fpart](float v) { return 1.0f - fpart(v); };
    const bool steep = std::fabs(y1 - y0) > std::fabs(x1 - x0);
    if (steep) {
        std::swap(x0, y0);
        std::swap(x1, y1);
    }
    if (x0 > x1) {
        std::swap(x0, x1);
        std::swap(y0, y1);
    }
    const float dx = x1 - x0, dy = y1 - y0;
    const float grad = std::fabs(dx) < 1e-6f ? 1.0f : dy / dx;
    // 端点
    float xend = std::floor(x0), yend = y0 + grad * (xend - x0);
    float xgap = rfpart(x0 + 0.5f);
    const int xpxl1 = (int)xend;
    const float intery0 = yend + grad;
    if (steep) {
        plot((int)std::floor(yend), xpxl1, (int)(rfpart(yend) * xgap * a));
        plot((int)std::floor(yend) + 1, xpxl1, (int)(fpart(yend) * xgap * a));
    } else {
        plot(xpxl1, (int)std::floor(yend), (int)(rfpart(yend) * xgap * a));
        plot(xpxl1, (int)std::floor(yend) + 1, (int)(fpart(yend) * xgap * a));
    }
    xend = std::floor(x1);
    yend = y1 + grad * (xend - x1);
    xgap = fpart(x1 + 0.5f);
    const int xpxl2 = (int)xend;
    if (steep) {
        plot((int)std::floor(yend), xpxl2, (int)(rfpart(yend) * xgap * a));
        plot((int)std::floor(yend) + 1, xpxl2, (int)(fpart(yend) * xgap * a));
    } else {
        plot(xpxl2, (int)std::floor(yend), (int)(rfpart(yend) * xgap * a));
        plot(xpxl2, (int)std::floor(yend) + 1, (int)(fpart(yend) * xgap * a));
    }
    // 主体
    float intery = intery0;
    if (steep) {
        for (int x = xpxl1 + 1; x < xpxl2; ++x) {
            plot((int)std::floor(intery), x, (int)(rfpart(intery) * a));
            plot((int)std::floor(intery) + 1, x, (int)(fpart(intery) * a));
            intery += grad;
        }
    } else {
        for (int x = xpxl1 + 1; x < xpxl2; ++x) {
            plot(x, (int)std::floor(intery), (int)(rfpart(intery) * a));
            plot(x, (int)std::floor(intery) + 1, (int)(fpart(intery) * a));
            intery += grad;
        }
    }
}

// 106 点连线表（离线实证，索引 → pts[i*2] / pts[i*2+1]）
static const int kFaceOval[] = {           // 脸轮廓闭环
    1, 9, 10, 11, 12, 13, 14, 15, 16, 2, 3, 4, 5, 6, 7, 8,
    0, 24, 23, 22, 21, 20, 19, 18, 32, 31, 30, 29, 28, 27, 26, 25, 17
};
static const int kFaceEyeR[] = {35, 41, 40, 42, 39, 37, 33, 36};   // 右眼环
static const int kFaceEyeL[] = {93, 96, 94, 95, 89, 90, 87, 91};   // 左眼环
static const int kFaceBrowRLo[] = {43, 44, 45, 47, 46};            // 右眉下沿
static const int kFaceBrowRUp[] = {48, 49, 51, 50};                // 右眉上沿
static const int kFaceBrowLLo[] = {101, 100, 99, 98, 97};          // 左眉下沿
static const int kFaceBrowLUp[] = {105, 104, 103, 102};            // 左眉上沿
static const int kFaceNoseRing[] = {75, 76, 77, 78, 79, 80, 85, 84, 83, 82, 81};  // 鼻翼环
static const int kFaceNoseBridge[] = {72, 73, 74, 86};             // 鼻梁
static const int kFaceMouthOut[] = {52, 65, 64, 63, 71, 67, 68, 61, 58, 59, 53, 56, 55};  // 嘴外圈
static const int kFaceMouthIn[] = {66, 62, 70, 69, 57, 60, 54};    // 嘴内圈

// 折线绘制：closed=true 首尾相连；辉光底衬（方块笔刷低透明度）+ 抗锯齿精细线双层笔画
static void drawFacePoly(uint8_t *rgba, int W, int H, const FaceDrawInfo &f,
                         const int *idx, int n, bool closed, int th,
                         uint8_t r, uint8_t g, uint8_t b, int a) {
    const int segs = closed ? n : n - 1;
    for (int i = 0; i < segs; ++i) {
        const int ai = idx[i];
        const int ci = closed ? idx[(i + 1) % n] : idx[i + 1];
        const float ax = f.pts[ai * 2], ay = f.pts[ai * 2 + 1];
        const float cx = f.pts[ci * 2], cy = f.pts[ci * 2 + 1];
        // 端点含 NaN（runLandmarks 越界标记的无效点）时跳过该段：
        // 眉被遮挡时避免画出"拉向窗角"的直线
        if (std::isnan(ax) || std::isnan(ay) || std::isnan(cx) || std::isnan(cy)) {
            continue;
        }
        if (th > 1) {
            drawLineRgba(rgba, W, H, ax, ay, cx, cy, th, r, g, b, 48);
        }
        drawLineAA(rgba, W, H, ax, ay, cx, cy, r, g, b, a);
    }
}

// ★ 人脸工作线程：等待新帧 → SCRFD 检测 + 106 点 + 性别年龄推理 → 结果快照
//   相机线程忙时跳过（faceBusy_），永远处理最新画面；结果带时间戳供过期剔除
void YuvPipeline::FaceWorkerLoop() {
    OH_LOG_INFO(LOG_APP, "[face] worker loop started");
    faceOutBuf_.resize((size_t)kMaxFaceDraw * kFaceFloats);
    while (faceRunning_.load()) {
        std::unique_lock<std::mutex> lk(faceMutex_);
        faceCv_.wait(lk, [this] { return facePending_ || !faceRunning_.load(); });
        if (!faceRunning_.load()) break;
        faceWork_.swap(faceInPending_);
        facePending_ = false;
        const int w = faceInW_, h = faceInH_;
        lk.unlock();

        if (w > 0 && h > 0 && (size_t)w * h * 4 <= faceWork_.size()) {
            const int n = face_bridge::faceDetect(faceWork_.data(), w, h,
                                                  faceOutBuf_.data(), kMaxFaceDraw);
            std::vector<FaceDrawInfo> snap;
            snap.reserve((size_t)(n > 0 ? n : 0));
            const auto now = std::chrono::steady_clock::now();
            for (int i = 0; i < n; ++i) {
                const float *fl = faceOutBuf_.data() + (size_t)i * kFaceFloats;
                FaceDrawInfo d = {};
                d.trackId = (int)fl[227];   // 跨帧跟踪 id（libface g_tracks 分配）
                d.box[0] = fl[0]; d.box[1] = fl[1]; d.box[2] = fl[2]; d.box[3] = fl[3];
                d.score = fl[4];
                d.gender = (int)fl[5];
                d.age = fl[6];
                d.beauty = fl[7];
                for (int k = 0; k < 212; ++k) d.pts[k] = fl[8 + k];
                for (int k = 0; k < 7; ++k) d.comp[k] = fl[220 + k];
                d.ts = now;
                snap.push_back(d);
            }
            {
                std::lock_guard<std::mutex> il(faceInfoMutex_);
                // ★ 关键点/框跨检测 EMA（按 trackId）：检测 ~10fps、渲染 25fps，
                //   原始点位逐次"跳变"——连线框与人脸框位移不平滑（不圆滑）的
                //   根源。发布前按 tid EMA（新值权重 0.5：快跟随+平滑），
                //   上次状态超过 400ms（丢检/遮挡/后台唤醒）直接复位不插值。
                //   pts 全 0 的失败帧不作为 EMA 基准（会把点拽向画面左上角）
                const auto nowEm = std::chrono::steady_clock::now();
                for (auto it = ptsEma_.begin(); it != ptsEma_.end();) {
                    if (std::chrono::duration_cast<std::chrono::milliseconds>(
                            nowEm - it->second.ts).count() > 1000) {
                        it = ptsEma_.erase(it);
                    } else {
                        ++it;
                    }
                }
                for (auto &d : snap) {
                    auto it = ptsEma_.find(d.trackId);
                    if (it != ptsEma_.end() &&
                        std::chrono::duration_cast<std::chrono::milliseconds>(
                            nowEm - it->second.ts).count() <= 400) {
                        PtsEma &e = it->second;
                        constexpr float a = 0.5f;
                        const bool prevOk = !(e.pts[0] == 0.0f && e.pts[1] == 0.0f);
                        for (int k = 0; k < 212; ++k) {
                            const float nv = d.pts[k];
                            d.pts[k] = (prevOk && std::isfinite(e.pts[k]) &&
                                        std::isfinite(nv) && !(nv == 0.0f && e.pts[k] != 0.0f))
                                           ? e.pts[k] * (1.0f - a) + nv * a
                                           : nv;
                        }
                        for (int k = 0; k < 4; ++k) {
                            d.box[k] = e.box[k] * (1.0f - a) + d.box[k] * a;
                        }
                    }
                    PtsEma &e = ptsEma_[d.trackId];
                    for (int k = 0; k < 212; ++k) e.pts[k] = d.pts[k];
                    for (int k = 0; k < 4; ++k) e.box[k] = d.box[k];
                    e.ts = nowEm;
                }
                faceResults_ = std::move(snap);
                faceResW_ = w;
                faceResH_ = h;
            }
        }
        faceBusy_.store(false);
    }
    OH_LOG_INFO(LOG_APP, "[face] worker loop exited");
}

// ★ 人脸连线框绘制（画在美颜后的最终画面上）：
//   轮廓/眉/鼻梁绿、眼/鼻环/嘴青、每人脸彩色外框；多人脸按 trackId 独立配色。
//   评分信息（性别/年龄/颜值/分项）由 ArkTS 侧玻璃卡片展示，不往画面上画文字
void YuvPipeline::DrawFaceOverlay() {
    if (!g_face_enabled.load() || !g_face_draw_enabled.load()) return;
    if (displayWidth_ <= 0 || displayHeight_ <= 0 || rgbaBuf_.empty()) return;

    std::vector<FaceDrawInfo> snap;
    int fw = 0, fh = 0;
    {
        std::lock_guard<std::mutex> lock(faceInfoMutex_);
        const auto now = std::chrono::steady_clock::now();
        std::vector<FaceDrawInfo> keep;
        keep.reserve(faceResults_.size());
        for (const auto &f : faceResults_) {
            if (std::chrono::duration_cast<std::chrono::milliseconds>(
                    now - f.ts).count() <= kFaceStaleMs) {
                keep.push_back(f);
            }
        }
        faceResults_ = std::move(keep);
        snap = faceResults_;
        fw = faceResW_;
        fh = faceResH_;
    }
    if (snap.empty() || fw <= 0 || fh <= 0) return;

    uint8_t *buf = rgbaBuf_.data();
    const int W = displayWidth_, H = displayHeight_;
    const float sx = (float)W / (float)fw, sy = (float)H / (float)fh;
    const int th = std::max(2, W / 720);    // 辉光底衬粗细
    // ★ 每人脸独立配色（按人脸序号取 6 色循环，与 ETS 端 FACE_PALETTE 完全一致）：
    //   连线框/外框同色，多脸时一眼区分谁是谁；
    //   特征色 = 主色各通道 +55 提亮（保留色相）
    static const uint8_t kFacePalette[][3] = {
        {0, 235, 178}, {255, 159, 64}, {80, 170, 255},
        {255, 100, 170}, {188, 140, 255}, {255, 215, 80}
    };

    for (size_t fi = 0; fi < snap.size(); ++fi) {
        // ★ 按跨帧跟踪 id 取色（(tid-1)%6），不再用数组下标：检测按置信度排序，
        //   下标随脸间分值波动跳变 → 同一张脸颜色跨帧闪烁；
        //   trackId 是 libface 按框 IoU 关联出的稳定身份（离场 3s 回收）。
        //   兜底：trackId 无效（<=0，理论不出现）时退回数组下标
        const int cIdx = (snap[fi].trackId > 0 ? snap[fi].trackId - 1 : (int)fi) % 6;
        const uint8_t R1 = kFacePalette[cIdx][0];
        const uint8_t G1 = kFacePalette[cIdx][1];
        const uint8_t B1 = kFacePalette[cIdx][2];
        const uint8_t R2 = (uint8_t)std::min(255, (int)R1 + 55);
        const uint8_t G2 = (uint8_t)std::min(255, (int)G1 + 55);
        const uint8_t B2 = (uint8_t)std::min(255, (int)B1 + 55);
        // 坐标缩放到当前显示尺寸
        FaceDrawInfo f = snap[fi];
        f.box[0] *= sx; f.box[1] *= sy; f.box[2] *= sx; f.box[3] *= sy;
        for (int k = 0; k < 212; ++k) f.pts[k] *= (k & 1) ? sy : sx;

        drawFacePoly(buf, W, H, f, kFaceOval, (int)(sizeof(kFaceOval) / sizeof(int)),
                     true, th, R1, G1, B1, 235);
        drawFacePoly(buf, W, H, f, kFaceEyeR, 8, true, th, R2, G2, B2, 225);
        drawFacePoly(buf, W, H, f, kFaceEyeL, 8, true, th, R2, G2, B2, 225);
        drawFacePoly(buf, W, H, f, kFaceBrowRLo, 5, false, th, R1, G1, B1, 225);
        drawFacePoly(buf, W, H, f, kFaceBrowRUp, 4, false, th, R1, G1, B1, 200);
        drawFacePoly(buf, W, H, f, kFaceBrowLLo, 5, false, th, R1, G1, B1, 225);
        drawFacePoly(buf, W, H, f, kFaceBrowLUp, 4, false, th, R1, G1, B1, 200);
        drawFacePoly(buf, W, H, f, kFaceNoseRing, 11, true, th, R2, G2, B2, 215);
        drawFacePoly(buf, W, H, f, kFaceNoseBridge, 4, false, th, R1, G1, B1, 225);
        drawFacePoly(buf, W, H, f, kFaceMouthOut, 13, true, th, R2, G2, B2, 225);
        drawFacePoly(buf, W, H, f, kFaceMouthIn, 6, true, th, R2, G2, B2, 195);

        // ★ 每人脸彩色外框（连线框同色）
        {
            const int bth = std::max(2, th / 2);
            const int bx0 = (int)f.box[0] - bth;
            const int by0 = (int)f.box[1] - bth;
            const int bw = (int)(f.box[2] - f.box[0]) + bth * 2;
            const int bh = (int)(f.box[3] - f.box[1]) + bth * 2;
            fillRectAlpha(buf, W, H, bx0, by0, bw, bth, R1, G1, B1, 130);
            fillRectAlpha(buf, W, H, bx0, by0 + bh - bth, bw, bth, R1, G1, B1, 130);
            fillRectAlpha(buf, W, H, bx0, by0, bth, bh, R1, G1, B1, 130);
            fillRectAlpha(buf, W, H, bx0 + bw - bth, by0, bth, bh, R1, G1, B1, 130);
        }
    }
}

// ★ HUD 人脸信息 JSON：{count, faces:[{i,tid,gender,age,beauty,comps,x,y,w,h}]}
//   tid=跨帧跟踪 id（同脸不变）；过期结果自动剔除；坐标缩放到当前显示尺寸
std::string YuvPipeline::GetFaceInfoJson() {
    std::vector<FaceDrawInfo> snap;
    int fw = 0, fh = 0;
    {
        std::lock_guard<std::mutex> lock(faceInfoMutex_);
        const auto now = std::chrono::steady_clock::now();
        std::vector<FaceDrawInfo> keep;
        keep.reserve(faceResults_.size());
        for (const auto &f : faceResults_) {
            if (std::chrono::duration_cast<std::chrono::milliseconds>(
                    now - f.ts).count() <= kFaceStaleMs) {
                keep.push_back(f);
            }
        }
        faceResults_ = std::move(keep);
        snap = faceResults_;
        fw = faceResW_;
        fh = faceResH_;
    }
    std::string json = "{\"count\":" + std::to_string(snap.size()) +
                       // ★ dw/dh：display 像素尺寸，ETS 端把 box 归一化后映射到屏幕坐标
                       ",\"dw\":" + std::to_string(displayWidth_) +
                       ",\"dh\":" + std::to_string(displayHeight_);
    if (!snap.empty() && fw > 0 && fh > 0) {
        const float sx = (float)displayWidth_ / (float)fw;
        const float sy = (float)displayHeight_ / (float)fh;
        json += ",\"faces\":[";
        bool first = true;
        for (size_t fi = 0; fi < snap.size(); ++fi) {
            const FaceDrawInfo &f = snap[fi];
            const float x = f.box[0] * sx;
            const float y = f.box[1] * sy;
            const float w = (f.box[2] - f.box[0]) * sx;
            const float h = (f.box[3] - f.box[1]) * sy;
            if (!first) json += ",";
            first = false;
            // ★ i：数组序号（兼容保留）；tid：跨帧跟踪 id（libface 稳定身份，
            //   同脸不变）——ETS 配色/详情面板/箭头跟随一律按 tid 认脸，
            //   不再用会随置信度排序跳变的数组下标
            json += "{\"i\":" + std::to_string(fi) +
                    ",\"tid\":" + std::to_string(f.trackId) +
                    ",\"gender\":" + std::to_string(f.gender) +
                    ",\"age\":" + std::to_string(f.age >= 0 ? (int)(f.age + 0.5f) : -1) +
                    ",\"beauty\":" + std::to_string(f.beauty >= 0 ? (int)(f.beauty + 0.5f) : -1) +
                    ",\"comps\":[" +
                    std::to_string((int)(f.comp[0] + 0.5f)) + "," +
                    std::to_string((int)(f.comp[1] + 0.5f)) + "," +
                    std::to_string((int)(f.comp[2] + 0.5f)) + "," +
                    std::to_string((int)(f.comp[3] + 0.5f)) + "," +
                    std::to_string((int)(f.comp[4] + 0.5f)) + "," +
                    std::to_string((int)(f.comp[5] + 0.5f)) + "," +
                    std::to_string((int)(f.comp[6] + 0.5f)) + "]" +
                    ",\"x\":" + std::to_string((int)x) +
                    ",\"y\":" + std::to_string((int)y) +
                    ",\"w\":" + std::to_string((int)w) +
                    ",\"h\":" + std::to_string((int)h) + "}";
        }
        json += "]";
    } else {
        json += ",\"faces\":[]";
    }
    return json + "}";
}
