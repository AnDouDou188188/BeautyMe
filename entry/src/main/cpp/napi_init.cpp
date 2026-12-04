// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ napi_init.cpp —— BeautyMe 颜值测试机 ArkTS ↔ C++ NAPI 桥接层                  ║
// ╠═══════════════════════════════════════════════════════════════════════════╣
// ║ 【文件职责】BeautyMe 全部 native 能力的 NAPI 注册与参数转换：                 ║
// ║   ① 取景渲染管线（手机前后摄 ImageReceiver → RGBA → 预览 surface）           ║
// ║   ② 人脸 AI（SCRFD 检测 + 106 关键点 + 性别年龄 + 几何颜值评分）              ║
// ║   ③ AI 美颜（美肤双边滤波 / 大眼局部放大变形 / 瘦脸局部平移变形 / 美白）      ║
// ║   ④ 静图颜值分析 analyzeFaces（拍照结果评分、满分挑战对比）                   ║
// ║ 【设计原则】v1 精简：USB/UVC、OCR、表格、超分、上色、位置水印、水深、运动     ║
// ║   等旧能力全部移除；YOLO 检测器不再加载（NativeDetectOnRgba 恒返 false，      ║
// ║   管线推理线程空转跳过），ncnn 退出链接。                                     ║
// ╚═══════════════════════════════════════════════════════════════════════════╝
#include <napi/native_api.h>
#include <cstring>
#include <cstdlib>
#include <chrono>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>
#include <atomic>
#include <hilog/log.h>
#include <native_window/external_window.h>
// OpenCV：美颜（bilateralFilter 美肤 / remap 大眼瘦脸变形 / fillPoly 蒙版）用
#include "opencv2/core.hpp"
#include "opencv2/imgproc.hpp"

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x3200
#define LOG_TAG "NAPI"

#include "yolo_detector.h"
#include "yuv_pipeline.h"
#include "OcrBridge.h"
#include "beauty_ops.h"

// ───────── 全局单例与会话级状态 ─────────
// gPipeline：渲染管线全局单例（相机会话级，切换前后摄像头时销毁重建）
static std::unique_ptr<YuvPipeline> gPipeline;
static std::mutex gPipelineMutex;

// yuv_pipeline.cpp 定义的 extern "C" 开关（人脸检测 / 人脸框画面绘制）
extern "C" {
    void SetFaceEnabled(bool enabled);
    // ★ BeautyMe 新增：人脸框画面绘制独立开关（检测/评分不受影响）
    void SetFaceDrawEnabled(bool enabled);
    // ★ BeautyMe 新增：实时美颜四项强度下发（0~100，全 0 = 关闭实时美颜）
    void SetLiveBeauty(float skin, float eye, float slim, float white);
}

// ★ NativeDetectOnRgba：YOLO 检测入口 stub——BeautyMe 不加载任何 YOLO 模型，
//   恒返 false 使管线推理线程跳过本帧（yuv_pipeline.cpp extern 声明需此符号）
bool NativeDetectOnRgba(const uint8_t *rgba, int w, int h, std::vector<Detection> &out) {
    (void) rgba; (void) w; (void) h; (void) out;
    return false;
}

// ═══════════════════════ 取景渲染管线 ═══════════════════════

// ★ CreateYuvReceiver（createYuvReceiver）：创建手机相机路径渲染管线。
//   参数：占位宽/高（相机档位 init 后 updateFrameSize 校正）。
//   返回接收 surfaceId 字符串，失败返回 undefined
static napi_value CreateYuvReceiver(napi_env env, napi_callback_info info) {
    size_t argc = 2; napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t w = 640, h = 480;
    if (argc > 0) napi_get_value_int32(env, args[0], &w);
    if (argc > 1) napi_get_value_int32(env, args[1], &h);
    std::lock_guard<std::mutex> lock(gPipelineMutex);
    if (gPipeline) { gPipeline->Stop(); gPipeline.reset(); }
    gPipeline = std::make_unique<YuvPipeline>();
    std::string sid;
    if (!gPipeline->CreateReceiver(w, h, sid)) {
        gPipeline.reset();
        napi_value u; napi_get_undefined(env, &u); return u;
    }
    napi_value r; napi_create_string_utf8(env, sid.c_str(), sid.size(), &r); return r;
}

// ★ StartPipeline（startPipeline）：启动管线（订阅相机帧回调、拉起工作线程）
static napi_value StartPipeline(napi_env env, napi_callback_info) {
    std::lock_guard<std::mutex> lock(gPipelineMutex);
    if (gPipeline) gPipeline->Start();
    return nullptr;
}

// ★ UpdateFrameSize（updateFrameSize）：相机档位确定后把管线处理尺寸对齐实际预览档位
static napi_value UpdateFrameSizeNapi(napi_env env, napi_callback_info info) {
    size_t argc = 2; napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t w = 0, h = 0;
    if (argc > 0) napi_get_value_int32(env, args[0], &w);
    if (argc > 1) napi_get_value_int32(env, args[1], &h);
    std::lock_guard<std::mutex> lock(gPipelineMutex);
    bool ok = false;
    if (gPipeline) ok = gPipeline->UpdateFrameSize(w, h);
    napi_value r; napi_get_boolean(env, ok, &r); return r;
}

// ★ StopPipeline（stopPipeline）：停止并销毁渲染管线
static napi_value StopPipeline(napi_env env, napi_callback_info) {
    std::lock_guard<std::mutex> lock(gPipelineMutex);
    if (gPipeline) { gPipeline->Stop(); gPipeline.reset(); }
    return nullptr;
}

// ★ AttachPreviewSurface（attachPreviewSurface）：XComponent 预览 surface 绑定到管线
static napi_value AttachPreviewSurface(napi_env env, napi_callback_info info) {
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1) return nullptr;
    char sidStr[64] = {0}; size_t len = 0;
    napi_get_value_string_utf8(env, args[0], sidStr, sizeof(sidStr), &len);
    uint64_t surfaceId = strtoull(sidStr, nullptr, 10);
    OHNativeWindow *window = nullptr;
    if (OH_NativeWindow_CreateNativeWindowFromSurfaceId(surfaceId, &window) != 0 || window == nullptr) {
        OH_LOG_ERROR(LOG_APP, "CreateNativeWindowFromSurfaceId failed");
        return nullptr;
    }
    {
        std::lock_guard<std::mutex> lock(gPipelineMutex);
        if (gPipeline) gPipeline->SetPreviewWindow(window);
    }
    return nullptr;
}

// ★ SetRotationNapi（setRotation）：画面旋转角（0/90/180/270，传感器方向合成值）
static napi_value SetRotationNapi(napi_env env, napi_callback_info info) {
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1) return nullptr;
    int32_t degrees = 0;
    napi_get_value_int32(env, args[0], &degrees);
    std::lock_guard<std::mutex> lock(gPipelineMutex);
    if (gPipeline) gPipeline->SetRotation(degrees);
    return nullptr;
}

// ★ SetMirrorNapi（setMirror）：前置摄像头自拍镜像预览开关
static napi_value SetMirrorNapi(napi_env env, napi_callback_info info) {
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1) return nullptr;
    bool mirror = false;
    napi_get_value_bool(env, args[0], &mirror);
    std::lock_guard<std::mutex> lock(gPipelineMutex);
    if (gPipeline) gPipeline->SetMirror(mirror);
    return nullptr;
}

// ★ ClearSurfaceNapi（clearSurface）：清空预览 surface（黑帧），防切摄像头后画面残留
static napi_value ClearSurfaceNapi(napi_env env, napi_callback_info) {
    std::lock_guard<std::mutex> lock(gPipelineMutex);
    if (gPipeline) gPipeline->ClearSurface();
    return nullptr;
}

// ★ CaptureLatestFrame（captureLatestFrame）：拍照——优先取"干净帧快照"
//   （管线在 实时美颜之后、叠加绘制之前 的拷贝：美颜效果所见即所得，
//   人脸框/水印不会烙进照片）；管线停转等异常回退当前显示帧
static napi_value CaptureLatestFrame(napi_env env, napi_callback_info) {
    std::vector<uint8_t> data;
    {
        std::lock_guard<std::mutex> lock(gPipelineMutex);
        if (gPipeline) {
            gPipeline->RequestCleanSnapshot();
            int sw = 0, sh = 0;
            if (!gPipeline->WaitCleanSnapshot(150, data, sw, sh)) {
                data = gPipeline->GetLatestRgba();
            }
        }
    }
    void *out = nullptr; napi_value buf;
    napi_create_arraybuffer(env, data.size(), &out, &buf);
    if (!data.empty() && out) std::memcpy(out, data.data(), data.size());
    return buf;
}

// ★ GetFrameSize（getFrameSize）：最终显示帧尺寸 [宽, 高]
static napi_value GetFrameSize(napi_env env, napi_callback_info) {
    int w = 0, h = 0;
    { std::lock_guard<std::mutex> lock(gPipelineMutex); if (gPipeline) gPipeline->GetFrameSize(w, h); }
    napi_value arr; napi_create_array_with_length(env, 2, &arr);
    napi_value n1, n2; napi_create_int32(env, w, &n1); napi_create_int32(env, h, &n2);
    napi_set_element(env, arr, 0, n1); napi_set_element(env, arr, 1, n2);
    return arr;
}

// ═══════════════════════ 人脸 AI（检测 + 评分 + 实时 HUD）═══════════════════════

// ★ InitFace（initFace）：异步加载人脸模型集（SCRFD det + 106 关键点 + 性别年龄），
//   返回 Promise<boolean>。参数：det/lm/ga 模型路径（沙箱内），推理线程数
struct FaceInitCtx {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string detPath;
    std::string lmPath;
    std::string gaPath;
    int threads = 3;
    bool ok = false;
};

static void FaceInitExecute(napi_env env, void *data) {
    auto *ctx = static_cast<FaceInitCtx *>(data);
    if (!ocr_bridge::load()) {
        OH_LOG_ERROR(LOG_APP, "face init: ocr bridge load failed");
        ctx->ok = false;
        return;
    }
    ctx->ok = ocr_bridge::faceInit(ctx->detPath, ctx->lmPath, ctx->gaPath, ctx->threads);
}

static void FaceInitComplete(napi_env env, napi_status status, void *data) {
    auto *ctx = static_cast<FaceInitCtx *>(data);
    napi_value result = nullptr;
    napi_get_boolean(env, ctx->ok, &result);
    napi_resolve_deferred(env, ctx->deferred, result);
    napi_delete_async_work(env, ctx->work);
    delete ctx;
}

static napi_value InitFace(napi_env env, napi_callback_info info) {
    size_t argc = 4; napi_value args[4];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    char detPath[1024] = {0};
    char lmPath[1024] = {0};
    char gaPath[1024] = {0};
    size_t len = 0;
    int32_t threads = 3;
    if (argc > 0) napi_get_value_string_utf8(env, args[0], detPath, sizeof(detPath), &len);
    if (argc > 1) napi_get_value_string_utf8(env, args[1], lmPath, sizeof(lmPath), &len);
    if (argc > 2) napi_get_value_string_utf8(env, args[2], gaPath, sizeof(gaPath), &len);
    if (argc > 3) napi_get_value_int32(env, args[3], &threads);

    auto *ctx = new FaceInitCtx();
    ctx->detPath = std::string(detPath);
    ctx->lmPath = std::string(lmPath);
    ctx->gaPath = std::string(gaPath);
    ctx->threads = (int) threads;
    napi_value promise = nullptr;
    napi_create_promise(env, &ctx->deferred, &promise);
    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, "initFace", NAPI_AUTO_LENGTH, &resourceName);
    napi_create_async_work(env, nullptr, resourceName,
                           FaceInitExecute, FaceInitComplete, ctx, &ctx->work);
    napi_queue_async_work(env, ctx->work);
    return promise;
}

// ★ ReleaseFace（releaseFace）：释放人脸模型组
static napi_value ReleaseFace(napi_env env, napi_callback_info) {
    ocr_bridge::faceRelease();
    return nullptr;
}

// ★ SetFaceEnabledNapi（setFaceEnabled）：实时人脸检测开关（预览评分用）
static napi_value SetFaceEnabledNapi(napi_env env, napi_callback_info info) {
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    bool enabled = false;
    if (argc > 0) napi_get_value_bool(env, args[0], &enabled);
    SetFaceEnabled(enabled);
    return nullptr;
}

// ★ SetFaceDrawEnabledNapi（setFaceDrawEnabled）：人脸连线框画面绘制开关
//   （颜值测试机默认 false——全屏干净取景，评分走 ArkTS 玻璃卡片）
static napi_value SetFaceDrawEnabledNapi(napi_env env, napi_callback_info info) {
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    bool enabled = false;
    if (argc > 0) napi_get_value_bool(env, args[0], &enabled);
    SetFaceDrawEnabled(enabled);
    return nullptr;
}

// ★ GetFaceInfoNapi（getFaceInfo）：HUD 实时人脸信息 JSON（ArkTS 500ms 轮询）
static napi_value GetFaceInfoNapi(napi_env env, napi_callback_info) {
    std::string json = "{\"count\":0,\"faces\":[]}";
    {
        std::lock_guard<std::mutex> lock(gPipelineMutex);
        if (gPipeline) json = gPipeline->GetFaceInfoJson();
    }
    napi_value result = nullptr;
    napi_create_string_utf8(env, json.c_str(), json.size(), &result);
    return result;
}

// ═══════════════════════ 静图颜值分析（analyzeFaces）═══════════════════════
// 输出 JSON 与 getFaceInfo 同构：
//   {"count":N,"ready":bool,"dw","dh","faces":[{"i","tid","gender","age",
//    "beauty","comps"[7],"x","y","w","h"}]}

struct AnalyzeFacesCtx {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::vector<uint8_t> in;    // 输入像素（bgra=true 时 BGRA，否则 RGBA）
    int w = 0;
    int h = 0;
    bool bgra = false;
    std::string json;
};

static void AnalyzeFacesExecute(napi_env env, void *data) {
    auto *ctx = static_cast<AnalyzeFacesCtx *>(data);
    int w = ctx->w;
    int h = ctx->h;
    if (w < 2 || h < 2 || ctx->in.size() != static_cast<size_t>(w) * h * 4 ||
        !ocr_bridge::faceIsReady()) {
        ctx->json = "{\"count\":0,\"ready\":false,\"dw\":0,\"dh\":0,\"faces\":[]}";
        return;
    }
    if (ctx->bgra) {
        for (size_t i = 0; i < ctx->in.size(); i += 4) {
            std::swap(ctx->in[i], ctx->in[i + 2]);
        }
    }
    // 长边 >1280 降采样送检（det 内部 letterbox 到 640，几乎无损）
    if (w > 1280 || h > 1280) {
        const double r = 1280.0 / (w > h ? w : h);
        const int nw = std::max(2, (int) ((double) w * r + 0.5));
        const int nh = std::max(2, (int) ((double) h * r + 0.5));
        cv::Mat big(h, w, CV_8UC4, ctx->in.data());
        cv::Mat small;
        cv::resize(big, small, cv::Size(nw, nh), 0, 0, cv::INTER_AREA);
        ctx->in.assign(small.data, small.data + small.total() * 4);
        w = nw;
        h = nh;
    }
    constexpr int kStillMaxFaces = 8;
    constexpr int kFaceFloats = 228;
    std::vector<float> faces(static_cast<size_t>(kStillMaxFaces) * kFaceFloats, 0.0f);
    const int n = ocr_bridge::faceDetect(ctx->in.data(), w, h, faces.data(), kStillMaxFaces);
    std::string json = "{\"count\":" + std::to_string(n) +
                       ",\"ready\":true,\"dw\":" + std::to_string(w) +
                       ",\"dh\":" + std::to_string(h);
    if (n > 0) {
        json += ",\"faces\":[";
        for (int i = 0; i < n; ++i) {
            const float *o = faces.data() + static_cast<size_t>(i) * kFaceFloats;
            const int gender = (int) o[5];
            const float ageF = o[6];
            const float beautyF = o[7];
            const int tid = (int) o[227];
            if (i > 0) json += ",";
            json += "{\"i\":" + std::to_string(i) +
                    ",\"tid\":" + std::to_string(tid) +
                    ",\"gender\":" + std::to_string(gender) +
                    ",\"age\":" + std::to_string(ageF >= 0 ? (int) (ageF + 0.5f) : -1) +
                    ",\"beauty\":" + std::to_string(beautyF >= 0 ? (int) (beautyF + 0.5f) : -1) +
                    ",\"comps\":[";
            for (int ci = 0; ci < 7; ++ci) {
                const float cv = o[220 + ci];
                if (ci > 0) json += ",";
                json += std::to_string(cv >= 0 ? (int) (cv + 0.5f) : -1);
            }
            json += "],\"x\":" + std::to_string((int) o[0]) +
                    ",\"y\":" + std::to_string((int) o[1]) +
                    ",\"w\":" + std::to_string((int) (o[2] - o[0])) +
                    ",\"h\":" + std::to_string((int) (o[3] - o[1])) + "}";
        }
        json += "]";
    }
    json += "}";
    ctx->json = std::move(json);
}

static void AnalyzeFacesComplete(napi_env env, napi_status status, void *data) {
    auto *ctx = static_cast<AnalyzeFacesCtx *>(data);
    napi_value result = nullptr;
    napi_create_string_utf8(env, ctx->json.c_str(), ctx->json.size(), &result);
    napi_resolve_deferred(env, ctx->deferred, result);
    napi_delete_async_work(env, ctx->work);
    delete ctx;
}

// ★ AnalyzeFaces（analyzeFaces）：静图人脸识别 + 颜值打分，Promise<string>
//   参数：像素 ArrayBuffer、宽、高、是否 BGRA 字节序
static napi_value AnalyzeFaces(napi_env env, napi_callback_info info) {
    size_t argc = 4; napi_value args[4];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t w = 0, h = 0;
    bool bgra = false;
    void *data = nullptr;
    size_t len = 0;
    if (argc > 1) napi_get_value_int32(env, args[1], &w);
    if (argc > 2) napi_get_value_int32(env, args[2], &h);
    if (argc > 3) napi_get_value_bool(env, args[3], &bgra);
    if (argc < 3 || w < 2 || h < 2 ||
        napi_get_arraybuffer_info(env, args[0], &data, &len) != napi_ok || !data ||
        len != static_cast<size_t>(w) * h * 4) {
        napi_deferred deferred = nullptr;
        napi_value promise = nullptr;
        napi_value fallback = nullptr;
        napi_create_promise(env, &deferred, &promise);
        napi_create_string_utf8(env, "{\"count\":0,\"ready\":false,\"dw\":0,\"dh\":0,\"faces\":[]}",
                                NAPI_AUTO_LENGTH, &fallback);
        napi_resolve_deferred(env, deferred, fallback);
        return promise;
    }
    auto *ctx = new AnalyzeFacesCtx();
    ctx->w = w;
    ctx->h = h;
    ctx->bgra = bgra;
    ctx->in.assign(static_cast<const uint8_t *>(data),
                   static_cast<const uint8_t *>(data) + len);
    napi_value promise = nullptr;
    napi_create_promise(env, &ctx->deferred, &promise);
    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, "analyzeFaces", NAPI_AUTO_LENGTH, &resourceName);
    napi_create_async_work(env, nullptr, resourceName,
                           AnalyzeFacesExecute, AnalyzeFacesComplete, ctx, &ctx->work);
    napi_queue_async_work(env, ctx->work);
    return promise;
}

// ═══════════════════════ AI 美颜（applyBeauty）═══════════════════════
// 处理流水线（全部端侧本地，人脸 AI 提供 106 关键点定位）：
//   ① 字节序统一：bgra=true 时 BGRA → RGBA
//   ② 人脸检测（长边 >1280 先降采样送检，关键点按比例映射回原分辨率）
//   ③ 美肤：脸部椭圆蒙版内双边滤波（边缘保持去噪祛痘印）按强度混回
//   ④ 美白：脸部蒙版内亮度提升（向 255 收敛，肤色通透）
//   ⑤ 大眼：左右眼环形关键点求中心/半径，局部放大变形（remap 反向采样）
//   ⑥ 瘦脸：下颌 0~32 号关键点向脸部中轴平移变形（耳侧/下巴固定，脸颊最大）
// 输出恒 RGBA_8888，供 ArkTS createPixelMapSync + JPEG 编码保存/对比。

// ★ BeautyApplyCtx：美颜任务上下文——JS 线程拷入输入像素与四项强度（0~100），
//   napi 工作线程执行全流水线，Complete 回调（JS 线程）回传输出像素
//   美颜算子本体在 beauty_ops.cpp（与实时预览路径共享）
struct BeautyApplyCtx {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::vector<uint8_t> in;    // 输入像素（bgra=true 时 BGRA）
    int w = 0;
    int h = 0;
    bool bgra = false;
    float skin = 0.0f;          // 美肤强度 0~100
    float eye = 0.0f;           // 大眼强度 0~100
    float slim = 0.0f;          // 瘦脸强度 0~100
    float white = 0.0f;         // 美白强度 0~100
    std::vector<uint8_t> out;   // 输出像素（恒 RGBA）
    bool ok = false;
    std::string err;            // 失败原因（"no_face"/"not_ready"/"invalid"）
};

// ★ BeautyApplyExecute：美颜执行体（napi 工作线程，秒级耗时，不阻塞 UI）
static void BeautyApplyExecute(napi_env env, void *data) {
    auto *ctx = static_cast<BeautyApplyCtx *>(data);
    ctx->ok = false;
    const int w = ctx->w;
    const int h = ctx->h;
    if (w < 2 || h < 2 || ctx->in.size() != static_cast<size_t>(w) * h * 4) {
        ctx->err = "invalid";
        return;
    }
    if (!ocr_bridge::faceIsReady()) {
        ctx->err = "not_ready";
        return;
    }
    if (ctx->bgra) {
        for (size_t i = 0; i < ctx->in.size(); i += 4) {
            std::swap(ctx->in[i], ctx->in[i + 2]);
        }
    }
    // 全强度为 0：原样直通
    const float skinK = ctx->skin * 0.01f;
    const float eyeK = ctx->eye * 0.01f * 0.45f;
    const float slimK = ctx->slim * 0.01f;
    const float whiteK = ctx->white * 0.01f * 0.35f;
    if (skinK <= 0.0f && eyeK <= 0.0f && slimK <= 0.0f && whiteK <= 0.0f) {
        ctx->out = ctx->in;
        ctx->ok = true;
        return;
    }

    // ② 人脸检测（长边 >1280 降采样送检，关键点映射回原分辨率）
    cv::Mat img(h, w, CV_8UC4, ctx->in.data());
    cv::Mat detImg = img;
    float detScale = 1.0f;
    if (w > 1280 || h > 1280) {
        const double r = 1280.0 / (w > h ? w : h);
        cv::resize(img, detImg, cv::Size(), r, r, cv::INTER_AREA);
        detScale = (float) ((w > h ? w : h) / 1280.0);
    }
    const int dw = detImg.cols;
    const int dh = detImg.rows;
    constexpr int kMaxFaces = 4;
    constexpr int kFaceFloats = 228;
    std::vector<float> faces(static_cast<size_t>(kMaxFaces) * kFaceFloats, 0.0f);
    const int n = ocr_bridge::faceDetect(detImg.data, dw, dh, faces.data(), kMaxFaces);
    if (n <= 0) {
        ctx->err = "no_face";
        return;
    }

    // 关键点映射回原图坐标（每脸 106 点 x,y）
    std::vector<std::vector<float>> ptsAll;
    ptsAll.reserve(n);
    for (int fi = 0; fi < n; ++fi) {
        const float *o = faces.data() + static_cast<size_t>(fi) * kFaceFloats;
        std::vector<float> pts(212, 0.0f);
        for (int k = 0; k < 212; ++k) {
            pts[k] = o[8 + k] * detScale;
        }
        ptsAll.push_back(std::move(pts));
    }

    // ③④⑤⑥ 美肤/美白/大眼/瘦脸（逐脸，算子在 beauty_ops.cpp，
    //   与实时预览路径共享同一实现——拍照与预览效果一致）
    for (int fi = 0; fi < n; ++fi) {
        beauty_ops::ApplyFaceRgba(img.data, w, h, ptsAll[fi].data(),
                                  ctx->skin, ctx->eye, ctx->slim, ctx->white);
    }

    // 输出拷贝
    ctx->out.assign(img.data, img.data + static_cast<size_t>(w) * h * 4);
    ctx->ok = true;
    OH_LOG_INFO(LOG_APP, "applyBeauty: faces=%{public}d skin=%{public}.2f eye=%{public}.2f "
               "slim=%{public}.2f white=%{public}.2f", n, ctx->skin, ctx->eye,
               ctx->slim, ctx->white);
}

// ★ BeautyApplyComplete：完成回调——resolve {buf,w,h}；失败 resolve null
static void BeautyApplyComplete(napi_env env, napi_status status, void *data) {
    auto *ctx = static_cast<BeautyApplyCtx *>(data);
    napi_value result = nullptr;
    if (ctx->ok) {
        napi_create_object(env, &result);
        void *abData = nullptr;
        napi_value ab = nullptr;
        napi_create_arraybuffer(env, ctx->out.size(), &abData, &ab);
        if (!ctx->out.empty()) {
            memcpy(abData, ctx->out.data(), ctx->out.size());
        }
        napi_value wv = nullptr;
        napi_value hv = nullptr;
        napi_create_int32(env, ctx->w, &wv);
        napi_create_int32(env, ctx->h, &hv);
        napi_set_named_property(env, result, "buf", ab);
        napi_set_named_property(env, result, "w", wv);
        napi_set_named_property(env, result, "h", hv);
    } else {
        napi_get_null(env, &result);
    }
    napi_resolve_deferred(env, ctx->deferred, result);
    napi_delete_async_work(env, ctx->work);
    delete ctx;
}

// ★ ApplyBeauty（applyBeauty）：AI 美颜，Promise<{buf,w,h} | null>。
//   参数：像素 ArrayBuffer、宽、高、是否 BGRA、美肤/大眼/瘦脸/美白强度（各 0~100）
static napi_value ApplyBeauty(napi_env env, napi_callback_info info) {
    size_t argc = 8; napi_value args[8];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t w = 0, h = 0;
    bool bgra = false;
    double skin = 0, eye = 0, slim = 0, white = 0;
    void *data = nullptr;
    size_t len = 0;
    if (argc > 1) napi_get_value_int32(env, args[1], &w);
    if (argc > 2) napi_get_value_int32(env, args[2], &h);
    if (argc > 3) napi_get_value_bool(env, args[3], &bgra);
    if (argc > 4) napi_get_value_double(env, args[4], &skin);
    if (argc > 5) napi_get_value_double(env, args[5], &eye);
    if (argc > 6) napi_get_value_double(env, args[6], &slim);
    if (argc > 7) napi_get_value_double(env, args[7], &white);
    if (argc < 3 || w < 2 || h < 2 ||
        napi_get_arraybuffer_info(env, args[0], &data, &len) != napi_ok || !data ||
        len != static_cast<size_t>(w) * h * 4) {
        napi_deferred deferred = nullptr;
        napi_value promise = nullptr;
        napi_value nullRes = nullptr;
        napi_create_promise(env, &deferred, &promise);
        napi_get_null(env, &nullRes);
        napi_resolve_deferred(env, deferred, nullRes);
        return promise;
    }
    auto *ctx = new BeautyApplyCtx();
    ctx->w = w;
    ctx->h = h;
    ctx->bgra = bgra;
    ctx->skin = (float) skin;
    ctx->eye = (float) eye;
    ctx->slim = (float) slim;
    ctx->white = (float) white;
    ctx->in.assign(static_cast<const uint8_t *>(data),
                   static_cast<const uint8_t *>(data) + len);
    napi_value promise = nullptr;
    napi_create_promise(env, &ctx->deferred, &promise);
    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, "applyBeauty", NAPI_AUTO_LENGTH, &resourceName);
    napi_create_async_work(env, nullptr, resourceName,
                           BeautyApplyExecute, BeautyApplyComplete, ctx, &ctx->work);
    napi_queue_async_work(env, ctx->work);
    return promise;
}

// ★ SetLiveBeautyNapi（setLiveBeauty）：实时美颜参数下发（美颜模式滑条 onChange
//   即调，预览每帧即时生效；退出美颜模式传全 0 关闭）
static napi_value SetLiveBeautyNapi(napi_env env, napi_callback_info info) {
    size_t argc = 4; napi_value args[4];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    double skin = 0, eye = 0, slim = 0, white = 0;
    if (argc > 0) napi_get_value_double(env, args[0], &skin);
    if (argc > 1) napi_get_value_double(env, args[1], &eye);
    if (argc > 2) napi_get_value_double(env, args[2], &slim);
    if (argc > 3) napi_get_value_double(env, args[3], &white);
    SetLiveBeauty((float) skin, (float) eye, (float) slim, (float) white);
    return nullptr;
}

// ═══════════════════════ 模块注册 ═══════════════════════
EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        // 取景渲染管线
        {"createYuvReceiver",   nullptr, CreateYuvReceiver,   nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startPipeline",       nullptr, StartPipeline,       nullptr, nullptr, nullptr, napi_default, nullptr},
        {"updateFrameSize",     nullptr, UpdateFrameSizeNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopPipeline",        nullptr, StopPipeline,        nullptr, nullptr, nullptr, napi_default, nullptr},
        {"attachPreviewSurface", nullptr, AttachPreviewSurface, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setRotation",         nullptr, SetRotationNapi,     nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setMirror",           nullptr, SetMirrorNapi,       nullptr, nullptr, nullptr, napi_default, nullptr},
        {"clearSurface",        nullptr, ClearSurfaceNapi,    nullptr, nullptr, nullptr, napi_default, nullptr},
        {"captureLatestFrame",  nullptr, CaptureLatestFrame,  nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getFrameSize",        nullptr, GetFrameSize,        nullptr, nullptr, nullptr, napi_default, nullptr},
        // 人脸 AI
        {"initFace",            nullptr, InitFace,            nullptr, nullptr, nullptr, napi_default, nullptr},
        {"releaseFace",         nullptr, ReleaseFace,         nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setFaceEnabled",      nullptr, SetFaceEnabledNapi,  nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setFaceDrawEnabled",  nullptr, SetFaceDrawEnabledNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getFaceInfo",         nullptr, GetFaceInfoNapi,     nullptr, nullptr, nullptr, napi_default, nullptr},
        // 静图颜值分析 + AI 美颜
        {"analyzeFaces",        nullptr, AnalyzeFaces,        nullptr, nullptr, nullptr, napi_default, nullptr},
        {"applyBeauty",         nullptr, ApplyBeauty,         nullptr, nullptr, nullptr, napi_default, nullptr},
        // 实时美颜参数下发（预览每帧即时生效）
        {"setLiveBeauty",       nullptr, SetLiveBeautyNapi,   nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}
EXTERN_C_END

static napi_module entryModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "entry",
    .nm_priv = nullptr,
    .reserved = { 0 },
};

extern "C" __attribute__((constructor)) void RegisterEntryModule() { napi_module_register(&entryModule); }
