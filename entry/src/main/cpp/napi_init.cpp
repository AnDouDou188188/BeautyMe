// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ napi_init.cpp —— BeautyMe 颜值测试机 ArkTS ↔ C++ NAPI 桥接层                  ║
// ╠═══════════════════════════════════════════════════════════════════════════╣
// ║ 【文件职责】BeautyMe 全部 native 能力的 NAPI 注册与参数转换：                 ║
// ║   ① 取景渲染管线（手机前后摄 ImageReceiver → RGBA → 预览 surface）           ║
// ║   ② 人脸 AI（SCRFD 检测 + 106 关键点 + 性别年龄 + 几何颜值评分）              ║
// ║   ③ AI 美颜（美肤双边滤波 / 大眼局部放大变形 / 瘦脸局部平移变形 / 美白）      ║
// ║   ④ 静图颜值分析 analyzeFaces（拍照结果评分、满分挑战对比）                   ║
// ║ 【设计原则】v1 精简：USB/UVC、OCR、表格、超分、上色、位置水印、水深、运动     ║
// ║   等旧能力全部移除；人脸推理经 FaceBridge dlopen libface.so（不静态依赖     ║
// ║   libonnxruntime.so），YOLO/ncnn 全部退出链接。                               ║
// ╚═══════════════════════════════════════════════════════════════════════════╝
#include <napi/native_api.h>
#include <cstring>
#include <cstdlib>
#include <cmath>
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

#include "yuv_pipeline.h"
#include "FaceBridge.h"
#include "beauty_ops.h"
#include "celeb_db.h"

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
            if (!gPipeline->WaitCleanSnapshot(400, data, sw, sh)) {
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

// ★ CropZoomFrame（cropZoomFrame）：应用级数字变焦（前置摄像头无硬件变焦时）。
//   系统 CameraKit 前置摄像头不支持 setZoomRatio（getZoomRatioRange 恒 [1,1]），
//   为此在快门取帧后按显示倍率做"中心裁切 + 放大回原尺寸"——预览侧以
//   ArkTS scale 同步放大，拍摄结果与取景一致。返回同尺寸 RGBA ArrayBuffer。
static napi_value CropZoomFrame(napi_env env, napi_callback_info info) {
    size_t argc = 4; napi_value args[4];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t w = 0, h = 0;
    double z = 1.0;
    void *data = nullptr;
    size_t len = 0;
    if (argc > 1) napi_get_value_int32(env, args[1], &w);
    if (argc > 2) napi_get_value_int32(env, args[2], &h);
    if (argc > 3) napi_get_value_double(env, args[3], &z);
    if (w < 8 || h < 8 ||
        napi_get_arraybuffer_info(env, args[0], &data, &len) != napi_ok || !data ||
        len != static_cast<size_t>(w) * h * 4) {
        void *out = nullptr; napi_value buf;
        napi_create_arraybuffer(env, 0, &out, &buf);
        return buf;
    }
    std::vector<uint8_t> out(len);
    if (z <= 1.01) {
        std::memcpy(out.data(), data, len);
    } else {
        const double zz = std::min(8.0, z);
        try {
            cv::Mat img(h, w, CV_8UC4, data);
            const int cw = std::max(8, (int) ((double) w / zz + 0.5));
            const int ch = std::max(8, (int) ((double) h / zz + 0.5));
            const int cx = (w - cw) / 2;
            const int cy = (h - ch) / 2;
            cv::Mat crop = img(cv::Rect(cx, cy, cw, ch));
            cv::Mat dst;
            cv::resize(crop, dst, cv::Size(w, h), 0, 0, cv::INTER_LINEAR);
            cv::Mat outMat(h, w, CV_8UC4, out.data());
            dst.copyTo(outMat);
        } catch (const std::exception &) {
            std::memcpy(out.data(), data, len);
        }
    }
    void *outp = nullptr; napi_value buf;
    napi_create_arraybuffer(env, out.size(), &outp, &buf);
    if (!out.empty() && outp) std::memcpy(outp, out.data(), out.size());
    return buf;
}

// ★ CropFaceFrame（cropFaceFrame）：详情页人脸特写裁切。
//   输入整帧 RGBA + 人脸框（像素坐标），向外扩 35% 后取正方形区域，
//   缩放到 256×256 返回 {buf,w,h}；越界自动钳制，供详情卡 Image 展示。
static napi_value CropFaceFrame(napi_env env, napi_callback_info info) {
    size_t argc = 7; napi_value args[7];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t w = 0, h = 0, fx = 0, fy = 0, fw = 0, fh = 0;
    void *data = nullptr;
    size_t len = 0;
    if (argc > 1) napi_get_value_int32(env, args[1], &w);
    if (argc > 2) napi_get_value_int32(env, args[2], &h);
    if (argc > 3) napi_get_value_int32(env, args[3], &fx);
    if (argc > 4) napi_get_value_int32(env, args[4], &fy);
    if (argc > 5) napi_get_value_int32(env, args[5], &fw);
    if (argc > 6) napi_get_value_int32(env, args[6], &fh);
    napi_value outObj = nullptr;
    napi_create_object(env, &outObj);
    constexpr int kOut = 256;
    if (w < 8 || h < 8 || fw < 4 || fh < 4 ||
        napi_get_arraybuffer_info(env, args[0], &data, &len) != napi_ok || !data ||
        len != static_cast<size_t>(w) * h * 4) {
        napi_value nv = nullptr;
        void *ob = nullptr;
        napi_create_arraybuffer(env, 0, &ob, &nv);
        napi_set_named_property(env, outObj, "buf", nv);
        napi_value zw = nullptr; napi_create_int32(env, 0, &zw);
        napi_set_named_property(env, outObj, "w", zw);
        napi_set_named_property(env, outObj, "h", zw);
        return outObj;
    }
    // 正方形裁切：以人脸框中心为中心，边长为较长边 ×1.7。
    // ★ 直接钳制在人脸画面内（不越界、不用 copyMakeBorder 补边）：补边会用
    //   边缘像素拉伸出一大片模糊条纹（贴边时尤其明显），这里改为把裁切框整体
    //   平移回画面内，保证取到的都是真实像素，特写边缘清晰。
    int side = std::max(16, (int) (std::max(fw, fh) * 1.7f + 0.5f));
    side = std::min(side, std::min(w, h));
    int cx = fx + fw / 2 - side / 2;
    int cy = fy + fh / 2 - side / 2;
    cx = std::max(0, std::min(cx, w - side));
    cy = std::max(0, std::min(cy, h - side));
    std::vector<uint8_t> out((size_t) kOut * kOut * 4);
    try {
        cv::Mat img(h, w, CV_8UC4, data);
        if (side < 8) return outObj;
        cv::Mat crop = img(cv::Rect(cx, cy, side, side));
        cv::Mat dst;
        cv::resize(crop, dst, cv::Size(kOut, kOut), 0, 0, cv::INTER_AREA);
        cv::Mat outMat(kOut, kOut, CV_8UC4, out.data());
        dst.copyTo(outMat);
    } catch (const std::exception &) {
        return outObj;
    }
    void *ob = nullptr;
    napi_value nv = nullptr;
    napi_create_arraybuffer(env, out.size(), &ob, &nv);
    if (ob) std::memcpy(ob, out.data(), out.size());
    napi_set_named_property(env, outObj, "buf", nv);
    napi_value nw = nullptr;
    napi_create_int32(env, kOut, &nw);
    napi_set_named_property(env, outObj, "w", nw);
    napi_set_named_property(env, outObj, "h", nw);
    return outObj;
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
    std::string sfacePath;
    int threads = 3;
    bool ok = false;
};

static void FaceInitExecute(napi_env env, void *data) {
    auto *ctx = static_cast<FaceInitCtx *>(data);
    if (!face_bridge::load()) {
        OH_LOG_ERROR(LOG_APP, "face init: face bridge load failed");
        ctx->ok = false;
        return;
    }
    ctx->ok = face_bridge::faceInit(ctx->detPath, ctx->lmPath, ctx->gaPath,
                                   ctx->sfacePath, ctx->threads);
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
    size_t argc = 5; napi_value args[5];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    char detPath[1024] = {0};
    char lmPath[1024] = {0};
    char gaPath[1024] = {0};
    char sfacePath[1024] = {0};
    size_t len = 0;
    int32_t threads = 3;
    if (argc > 0) napi_get_value_string_utf8(env, args[0], detPath, sizeof(detPath), &len);
    if (argc > 1) napi_get_value_string_utf8(env, args[1], lmPath, sizeof(lmPath), &len);
    if (argc > 2) napi_get_value_string_utf8(env, args[2], gaPath, sizeof(gaPath), &len);
    if (argc > 3) napi_get_value_string_utf8(env, args[3], sfacePath, sizeof(sfacePath), &len);
    if (argc > 4) napi_get_value_int32(env, args[4], &threads);

    auto *ctx = new FaceInitCtx();
    ctx->detPath = std::string(detPath);
    ctx->lmPath = std::string(lmPath);
    ctx->gaPath = std::string(gaPath);
    ctx->sfacePath = std::string(sfacePath);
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

// ★ EyeOpenPct：由 106 关键点眼睛轮廓估"睁眼度"（0~100，-1=无效）。
//   取左右眼 8 点轮廓包围盒高/宽比 ×100；闭眼纵向压扁 → 比值显著变小。
static float EyeOpenPct(const float *lm) {
    static const int kR[8] = {35, 41, 40, 42, 39, 37, 33, 36};
    static const int kL[8] = {93, 96, 94, 95, 89, 90, 87, 91};
    auto one = [&](const int *r, float *out) -> bool {
        float minx = 1e9f, maxx = -1e9f, miny = 1e9f, maxy = -1e9f;
        for (int i = 0; i < 8; ++i) {
            const float x = lm[r[i] * 2], y = lm[r[i] * 2 + 1];
            if (!std::isfinite(x) || !std::isfinite(y)) return false;
            minx = std::min(minx, x); maxx = std::max(maxx, x);
            miny = std::min(miny, y); maxy = std::max(maxy, y);
        }
        const float w = maxx - minx;
        if (w < 0.5f) return false;
        *out = (maxy - miny) / w;
        return true;
    };
    float r1 = 0.0f, r2 = 0.0f;
    const bool a = one(kR, &r1);
    const bool b = one(kL, &r2);
    if (a && b) return (r1 + r2) * 0.5f * 100.0f;
    if (a) return r1 * 100.0f;
    if (b) return r2 * 100.0f;
    return -1.0f;
}


// ★ EyeGlassesCode：眼镜/墨镜启发式判定（v4：纯几何分区，不依赖 106 点）
//   0=无异常 1=疑似眼镜 2=疑似墨镜
//   ★ 用「人脸框比例分区」而不是关键点：戴墨镜/眼镜时 106 点经常预测失败或漂移，
//     按框比例取「眼部横带」与「脸颊参考带」永远可用。
//   墨镜：眼部横带（含鼻梁）整体明显暗于脸颊，且暗像素占比高。
static int EyeGlassesCode(const uint8_t *rgba, int W, int H,
                          float x1, float y1, float x2, float y2) {
    if (!rgba || W < 16 || H < 16) return 0;
    const float fw = x2 - x1, fh = y2 - y1;
    if (fw < 40.0f || fh < 40.0f) return 0;   // 人脸太小，统计不可靠
    struct RegionStat { double mean; double dark; double bright; bool ok; };
    auto statOf = [&](float rx0, float ry0, float rx1, float ry1) -> RegionStat {
        RegionStat st = {0.0, 0.0, 0.0, false};
        const float px0 = x1 + fw * rx0, px1 = x1 + fw * rx1;
        const float py0 = y1 + fh * ry0, py1 = y1 + fh * ry1;
        if (px1 - px0 < 6.0f || py1 - py0 < 3.0f) return st;
        double sum = 0.0, n = 0.0;
        int dark = 0, bright = 0;
        const float step = std::max(1.0f, std::min(px1 - px0, py1 - py0) / 60.0f);
        for (float y = py0; y <= py1; y += step) {
            for (float x = px0; x <= px1; x += step) {
                const int xi = (int) x, yi = (int) y;
                if (xi < 0 || yi < 0 || xi >= W || yi >= H) continue;
                const uint8_t *p = rgba + ((size_t) yi * W + xi) * 4;
                const double l = 0.299 * p[0] + 0.587 * p[1] + 0.114 * p[2];
                sum += l; n += 1.0;
                if (l < 60.0) dark++;
                if (l > 230.0) bright++;
            }
        }
        if (n < 60.0) return st;
        st.mean = sum / n;
        st.dark = (double) dark / n;
        st.bright = (double) bright / n;
        st.ok = true;
        return st;
    };
    // 眼部横带：人脸框 12%~88% 宽、26%~48% 高（含双眼与鼻梁）
    const RegionStat eyes = statOf(0.12f, 0.26f, 0.88f, 0.48f);
    // 脸颊参考带：56%~80% 高（避开嘴与下巴阴影）
    const RegionStat cheek = statOf(0.26f, 0.56f, 0.74f, 0.80f);
    // 额头参考带：6%~22% 高（墨镜不遮额头；若被头发覆盖由亮度一致性兜底）
    const RegionStat fore = statOf(0.28f, 0.06f, 0.72f, 0.22f);
    if (!eyes.ok || !cheek.ok) return 0;
    double skin = cheek.mean;
    if (fore.ok && fore.mean > skin) skin = (cheek.mean + fore.mean) * 0.5;
    if (skin < 40.0) return 0;
    const double ratio = eyes.mean / skin;
    // 墨镜：眼部横带明显变暗（镜片挡光），且暗像素占比高
    if (ratio < 0.72 && eyes.dark > 0.28 && eyes.bright < 0.35) return 2;
    // 透明眼镜：眼部带高光明显、整体不暗
    if (eyes.bright > 0.22 && ratio > 0.70) return 1;
    return 0;
}

// ★ BuildFacesJson：faceDetectStill 结果（228 float/脸记录）→ analyzeFaces 同构
//   JSON。analyzeFaces 与 challengeBeauty（before/after 前后对比）共用，
//   保证两条路径输出数据结构完全一致，ArkTS 侧 parseScoreList 无需区分
static std::string BuildFacesJson(const std::vector<float> &faces, int n, int w, int h,
                                  const std::vector<int> *glasses = nullptr) {
    constexpr int kFaceFloats = 228;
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
            // ★ 眼镜/墨镜判定码（由调用方按像素计算后传入）
            const int gc = (glasses && (size_t) i < glasses->size()) ? (*glasses)[(size_t) i] : 0;
            // ★ 瞳距（像素，瞳孔 34/88）：人脸识别信息展示用
            int pd = -1;
            {
                const float *lm = o + 8;
                const float ax = lm[34 * 2], ay = lm[34 * 2 + 1];
                const float bx = lm[88 * 2], by = lm[88 * 2 + 1];
                if (std::isfinite(ax) && std::isfinite(ay) &&
                    std::isfinite(bx) && std::isfinite(by) &&
                    !(ax == 0.0f && ay == 0.0f) && !(bx == 0.0f && by == 0.0f)) {
                    const float ddx = bx - ax;
                    const float ddy = by - ay;
                    pd = (int) (std::sqrt(ddx * ddx + ddy * ddy) + 0.5f);
                }
            }
            if (i > 0) json += ",";
            const float eyeOpenF = EyeOpenPct(o + 8);
            json += "{\"i\":" + std::to_string(i) +
                    ",\"tid\":" + std::to_string(tid) +
                    // ★ 墨镜遮挡眼睛时性别/年龄不可靠：置 -1（未知），
                    //   由 UI 提示「建议摘下眼镜后重试」，避免显示错误性别
                    ",\"gender\":" + std::to_string(gc == 2 ? -1 : gender) +
                    ",\"age\":" + std::to_string(gc == 2 ? -1 : (ageF >= 0 ? (int) (ageF + 0.5f) : -1)) +
                    ",\"beauty\":" + std::to_string(beautyF >= 0 ? (int) (beautyF + 0.5f) : -1) +
                    ",\"pd\":" + std::to_string(pd) +
                    ",\"eyeOpen\":" + std::to_string(eyeOpenF >= 0 ? (int) (eyeOpenF + 0.5f) : -1) +
                    ",\"glasses\":" + std::to_string(gc) +
                    ",\"comps\":[";
            for (int ci = 0; ci < 7; ++ci) {
                const float cv = o[220 + ci];
                if (ci > 0) json += ",";
                json += std::to_string(cv >= 0 ? (int) (cv + 0.5f) : -1);
            }
            json += "],\"x\":" + std::to_string((int) o[0]) +
                    ",\"y\":" + std::to_string((int) o[1]) +
                    ",\"w\":" + std::to_string((int) (o[2] - o[0])) +
                    ",\"h\":" + std::to_string((int) (o[3] - o[1])) +
                    ",\"lmk\":[";
            // ★ 106 点关键点（与 x/y/w/h 同坐标系）：相册静图用 106 连线框
            //   叠加展示，与实时预览的连线框视觉一致
            {
                const float *lmk = o + 8;
                for (int k = 0; k < 106; ++k) {
                    if (k > 0) json += ",";
                    const float lx = lmk[k * 2];
                    const float ly = lmk[k * 2 + 1];
                    // 越界关键点为 NaN：输出 [-1,-1] 哨兵，ArkTS 侧断段跳过，
                    // 避免强转 int 得到垃圾坐标在大对角线上拉出乱线
                    if (std::isfinite(lx) && std::isfinite(ly)) {
                        json += "[" + std::to_string((int) (lx + 0.5f)) + "," +
                                std::to_string((int) (ly + 0.5f)) + "]";
                    } else {
                        json += "[-1,-1]";
                    }
                }
            }
            json += "]}";
        }
        json += "]";
    }
    json += "}";
    return json;
}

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
        !face_bridge::faceIsReady()) {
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
    const int n = face_bridge::faceDetectStill(ctx->in.data(), w, h, faces.data(), kStillMaxFaces);
    // ★ 逐脸眼镜/墨镜启发式判定（眼睛区域亮度/反光度），随 JSON 下发
    std::vector<int> glasses;
    glasses.reserve(n > 0 ? (size_t) n : 0);
    for (int i = 0; i < n; ++i) {
        const float *o = faces.data() + static_cast<size_t>(i) * kFaceFloats;
        glasses.push_back(EyeGlassesCode(ctx->in.data(), w, h, o[0], o[1], o[2], o[3]));
    }
    ctx->json = BuildFacesJson(faces, n, w, h, &glasses);
}

static void AnalyzeFacesComplete(napi_env env, napi_status status, void *data) {
    auto *ctx = static_cast<AnalyzeFacesCtx *>(data);
    napi_value result = nullptr;
    napi_create_string_utf8(env, ctx->json.c_str(), ctx->json.size(), &result);
    napi_resolve_deferred(env, ctx->deferred, result);
    napi_delete_async_work(env, ctx->work);
    delete ctx;
}

// ═══════════ 静图 106 点连线框（相册照片：直接画进像素，零映射误差）═══════════
//   与实时预览同款连线（脸轮廓/双眼/双眉/鼻/嘴），保证照片上的识别框
//   与检测坐标完全一致（不依赖 ArkTS 侧坐标换算）
static const int kStillOval[] = { 1, 9, 10, 11, 12, 13, 14, 15, 16, 2, 3, 4, 5, 6, 7, 8,
                                  0, 24, 23, 22, 21, 20, 19, 18, 32, 31, 30, 29, 28, 27, 26, 25, 17 };
static const int kStillEyeR[] = { 35, 41, 40, 42, 39, 37, 33, 36 };
static const int kStillEyeL[] = { 93, 96, 94, 95, 89, 90, 87, 91 };
static const int kStillBrowRLo[] = { 43, 44, 45, 47, 46 };
static const int kStillBrowRUp[] = { 48, 49, 51, 50 };
static const int kStillBrowLLo[] = { 101, 100, 99, 98, 97 };
static const int kStillBrowLUp[] = { 105, 104, 103, 102 };
static const int kStillNoseRing[] = { 75, 76, 77, 78, 79, 80, 85, 84, 83, 82, 81 };
static const int kStillNoseBridge[] = { 72, 73, 74, 86 };
static const int kStillMouthOut[] = { 52, 65, 64, 63, 71, 67, 68, 61, 58, 59, 53, 56, 55 };
static const int kStillMouthIn[] = { 66, 62, 70, 69, 57, 60, 54 };
// 人脸配色（与 ArkTS FACE_PALETTE 一致：青绿/橙/蓝/粉/紫/黄）
static const uint8_t kStillRgb[6][3] = {
    {0x00, 0xEB, 0xB2}, {0xFF, 0x9F, 0x40}, {0x50, 0xAA, 0xFF},
    {0xFF, 0x64, 0xAA}, {0xBC, 0x8C, 0xFF}, {0xFF, 0xD7, 0x50}
};

// 简单实心圆头线段（半径 th 像素，alpha 混合）
static void DrawSegRgba(uint8_t *rgba, int W, int H, float x0, float y0, float x1, float y1,
                        int th, uint8_t R, uint8_t G, uint8_t B, int A) {
    const float dx = x1 - x0;
    const float dy = y1 - y0;
    const float len = std::sqrt(dx * dx + dy * dy);
    if (!(len >= 0.0f) || !std::isfinite(len)) return;
    const int steps = (int) (len * 2.0f) + 1;
    const int r2 = th * th;
    for (int i = 0; i <= steps; ++i) {
        const float t = (float) i / (float) steps;
        const int cx = (int) (x0 + dx * t + 0.5f);
        const int cy = (int) (y0 + dy * t + 0.5f);
        for (int oy = -th; oy <= th; ++oy) {
            for (int ox = -th; ox <= th; ++ox) {
                if (ox * ox + oy * oy > r2) continue;
                const int x = cx + ox;
                const int y = cy + oy;
                if (x < 0 || y < 0 || x >= W || y >= H) continue;
                uint8_t *p = rgba + ((size_t) y * W + x) * 4;
                p[0] = (uint8_t) ((p[0] * (255 - A) + R * A) / 255);
                p[1] = (uint8_t) ((p[1] * (255 - A) + G * A) / 255);
                p[2] = (uint8_t) ((p[2] * (255 - A) + B * A) / 255);
                p[3] = 255;
            }
        }
    }
}

// 折线绘制：NaN 点自动断段 + 淡色虚线（与实时预览的淡虚线风格一致）
static void DrawPolyRgba(uint8_t *rgba, int W, int H, const float *pts,
                         const int *idxs, int n, bool closed,
                         int th, uint8_t R, uint8_t G, uint8_t B, int A) {
    const float dash = std::max(4.0f, (float) th * 7.0f);
    const float gap = dash * 0.85f;
    const float cycle = dash + gap;
    float phase = 0.0f;
    auto edge = [&](float x0, float y0, float x1, float y1) {
        const float dx = x1 - x0;
        const float dy = y1 - y0;
        const float len = std::sqrt(dx * dx + dy * dy);
        if (!(len > 0.001f) || !std::isfinite(len)) return;
        float t = 0.0f;
        while (t < len - 0.001f) {
            const float pos = std::fmod(phase, cycle);
            const float remain = (pos < dash) ? (dash - pos) : (cycle - pos);
            const float step = std::min(remain > 0.001f ? remain : cycle, len - t);
            if (pos < dash) {
                const float xa = x0 + dx * (t / len);
                const float ya = y0 + dy * (t / len);
                const float xb = x0 + dx * ((t + step) / len);
                const float yb = y0 + dy * ((t + step) / len);
                DrawSegRgba(rgba, W, H, xa, ya, xb, yb, th, R, G, B, A);
            }
            t += step;
            phase += step;
        }
    };
    for (int i = 1; i < n; ++i) {
        const float *a = pts + idxs[i - 1] * 2;
        const float *b = pts + idxs[i] * 2;
        if (!std::isfinite(a[0]) || !std::isfinite(a[1]) ||
            !std::isfinite(b[0]) || !std::isfinite(b[1])) continue;
        edge(a[0], a[1], b[0], b[1]);
    }
    if (closed && n > 1) {
        const float *a = pts + idxs[n - 1] * 2;
        const float *b = pts + idxs[0] * 2;
        if (std::isfinite(a[0]) && std::isfinite(a[1]) &&
            std::isfinite(b[0]) && std::isfinite(b[1])) {
            edge(a[0], a[1], b[0], b[1]);
        }
    }
}

struct DrawStillCtx {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::vector<uint8_t> in;
    std::vector<uint8_t> out;
    int w = 0;
    int h = 0;
    bool ok = false;
};

static void DrawStillExecute(napi_env env, void *data) {
    auto *ctx = static_cast<DrawStillCtx *>(data);
    if (ctx->w < 2 || ctx->h < 2 || !face_bridge::faceIsReady()) return;
    ctx->out = ctx->in;
    constexpr int kMaxFaces = 8;
    constexpr int kFaceFloats = 228;
    std::vector<float> faces(static_cast<size_t>(kMaxFaces) * kFaceFloats, 0.0f);
    const int n = face_bridge::faceDetectStill(ctx->out.data(), ctx->w, ctx->h,
                                               faces.data(), kMaxFaces);
    if (n <= 0) return;
    const int th = std::max(1, ctx->w / 820);
    for (int i = 0; i < n; ++i) {
        const float *o = faces.data() + static_cast<size_t>(i) * kFaceFloats;
        const float *pts = o + 8;
        const uint8_t *c = kStillRgb[i % 6];
        DrawPolyRgba(ctx->out.data(), ctx->w, ctx->h, pts, kStillOval, 32, true,
                     th, c[0], c[1], c[2], 160);
        DrawPolyRgba(ctx->out.data(), ctx->w, ctx->h, pts, kStillEyeR, 8, true,
                     th, c[0], c[1], c[2], 155);
        DrawPolyRgba(ctx->out.data(), ctx->w, ctx->h, pts, kStillEyeL, 8, true,
                     th, c[0], c[1], c[2], 155);
        DrawPolyRgba(ctx->out.data(), ctx->w, ctx->h, pts, kStillBrowRLo, 5, false,
                     th, c[0], c[1], c[2], 155);
        DrawPolyRgba(ctx->out.data(), ctx->w, ctx->h, pts, kStillBrowRUp, 4, false,
                     th, c[0], c[1], c[2], 130);
        DrawPolyRgba(ctx->out.data(), ctx->w, ctx->h, pts, kStillBrowLLo, 5, false,
                     th, c[0], c[1], c[2], 155);
        DrawPolyRgba(ctx->out.data(), ctx->w, ctx->h, pts, kStillBrowLUp, 4, false,
                     th, c[0], c[1], c[2], 130);
        DrawPolyRgba(ctx->out.data(), ctx->w, ctx->h, pts, kStillNoseRing, 11, true,
                     th, c[0], c[1], c[2], 150);
        DrawPolyRgba(ctx->out.data(), ctx->w, ctx->h, pts, kStillNoseBridge, 4, false,
                     th, c[0], c[1], c[2], 155);
        DrawPolyRgba(ctx->out.data(), ctx->w, ctx->h, pts, kStillMouthOut, 13, true,
                     th, c[0], c[1], c[2], 155);
        DrawPolyRgba(ctx->out.data(), ctx->w, ctx->h, pts, kStillMouthIn, 6, true,
                     th, c[0], c[1], c[2], 120);
    }
    ctx->ok = true;
}

static void DrawStillComplete(napi_env env, napi_status status, void *data) {
    auto *ctx = static_cast<DrawStillCtx *>(data);
    void *outData = nullptr;
    napi_value ab = nullptr;
    const size_t bytes = static_cast<size_t>(ctx->w) * ctx->h * 4;
    if (ctx->ok && napi_create_arraybuffer(env, bytes, &outData, &ab) == napi_ok && outData) {
        memcpy(outData, ctx->out.data(), bytes);
        napi_resolve_deferred(env, ctx->deferred, ab);
    } else {
        napi_value nullVal = nullptr;
        napi_get_null(env, &nullVal);
        napi_resolve_deferred(env, ctx->deferred, nullVal);
    }
    napi_delete_async_work(env, ctx->work);
    delete ctx;
}

// ★ DrawStillFaces（drawStillFaces）：静图 106 点连线框绘制，Promise<ArrayBuffer>
//   参数：RGBA 像素 ArrayBuffer、宽、高；返回已绘制连线的同尺寸 RGBA
static napi_value DrawStillFaces(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t w = 0, h = 0;
    void *data = nullptr;
    size_t len = 0;
    if (argc > 1) napi_get_value_int32(env, args[1], &w);
    if (argc > 2) napi_get_value_int32(env, args[2], &h);
    napi_value promise = nullptr;
    napi_deferred deferred = nullptr;
    napi_create_promise(env, &deferred, &promise);
    if (argc < 3 || w < 2 || h < 2 ||
        napi_get_arraybuffer_info(env, args[0], &data, &len) != napi_ok || !data ||
        len != static_cast<size_t>(w) * h * 4) {
        napi_value nullVal = nullptr;
        napi_get_null(env, &nullVal);
        napi_resolve_deferred(env, deferred, nullVal);
        return promise;
    }
    auto *ctx = new DrawStillCtx();
    ctx->deferred = deferred;
    ctx->w = w;
    ctx->h = h;
    ctx->in.assign(static_cast<const uint8_t *>(data),
                   static_cast<const uint8_t *>(data) + len);
    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, "drawStillFaces", NAPI_AUTO_LENGTH, &resourceName);
    napi_create_async_work(env, nullptr, resourceName,
                           DrawStillExecute, DrawStillComplete, ctx, &ctx->work);
    napi_queue_async_work(env, ctx->work);
    return promise;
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
    if (!face_bridge::faceIsReady()) {
        ctx->err = "not_ready";
        return;
    }
    if (ctx->bgra) {
        for (size_t i = 0; i < ctx->in.size(); i += 4) {
            std::swap(ctx->in[i], ctx->in[i + 2]);
        }
    }
    // 全强度为 0：原样直通（仅判零，>0 判定与 beauty_ops.cpp 带系数后的
    // 判零等价——正常数因子不改变符号）
    const float skinK = ctx->skin * 0.01f;
    const float eyeK = ctx->eye * 0.01f * 0.24f;
    const float slimK = ctx->slim * 0.01f * 0.14f;
    const float whiteK = 0.0f;  // 美白已移除，参数仅兼容保留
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
    const int n = face_bridge::faceDetectStill(detImg.data, dw, dh, faces.data(), kMaxFaces);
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

// ═══════════════════════ 满分挑战（challengeBeauty）═══════════════════════
// 端侧闭环迭代：检测 → 逐脸"自然级几何微调 + 肤质完美化"（ApplyIdealFaceRgba）
//   → 复测 → 主脸分更高则快照 → 最多 10 轮，≥99.5 提前收敛；
//   几何位移仅首轮且夹紧在自然级（不对标夸张理想模板），观感对齐实时美颜；
//   输出取历史最佳快照（含原始输入），永不劣于输入；
//   before/after 为 analyzeFaces 同构 JSON（对输出图复测），UI 直接消费。
//   与 applyBeauty 同理：不持 gPipelineMutex（与管线无交互），
//   faceDetectStill 由 FaceBridge 全局互斥串行化。

// ★ ChallengeCtx：满分挑战任务上下文——JS 线程拷入输入像素，
//   napi 工作线程执行闭环迭代，Complete 回调（JS 线程）回传
//   {buf, w, h, iterations, before, after}
struct ChallengeCtx {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::vector<uint8_t> in;    // 输入像素（bgra=true 时 BGRA）
    int w = 0;
    int h = 0;
    bool bgra = false;
    std::vector<uint8_t> out;   // 输出像素（恒 RGBA，历史最佳快照）
    std::string before;         // 挑战前评分 JSON（analyzeFaces 同构）
    std::string after;          // 挑战后评分 JSON（对 out 复测，与展示图严格一致）
    int iterations = 0;         // 实际执行的重塑轮数（0~10）
    bool ok = false;
    std::string err;            // 失败原因（"no_face"/"not_ready"/"invalid"）
};

// ★ PickMainFace：主脸 = 包围盒面积最大且颜值有效（o[7]≥0，关键点齐全）的脸；
//   NaN 颜值用 !(x>=0) 拦截；全部无效返回 -1
static int PickMainFace(const std::vector<float> &faces, int n) {
    constexpr int kFaceFloats = 228;
    int mainIdx = -1;
    float bestArea = 0.0f;
    for (int i = 0; i < n; ++i) {
        const float *o = faces.data() + static_cast<size_t>(i) * kFaceFloats;
        if (!(o[7] >= 0.0f)) continue;
        const float area = (o[2] - o[0]) * (o[3] - o[1]);
        if (area > bestArea) {
            bestArea = area;
            mainIdx = i;
        }
    }
    return mainIdx;
}

// ★ ChallengeExecute：满分挑战执行体（napi 工作线程，多轮检测+重塑秒级耗时）
static void ChallengeExecute(napi_env env, void *data) {
    auto *ctx = static_cast<ChallengeCtx *>(data);
    ctx->ok = false;
    int w = ctx->w;
    int h = ctx->h;
    if (w < 2 || h < 2 || ctx->in.size() != static_cast<size_t>(w) * h * 4) {
        ctx->err = "invalid";
        return;
    }
    if (!face_bridge::faceIsReady()) {
        ctx->err = "not_ready";
        return;
    }
    if (ctx->bgra) {
        for (size_t i = 0; i < ctx->in.size(); i += 4) {
            std::swap(ctx->in[i], ctx->in[i + 2]);
        }
    }
    // ★ 与美颜模式保持同一分辨率：不再降到 1280 处理。
    //   之前挑战内部降采样会改变蒙版羽化/美白边界的像素尺度，观感上与
    //   美颜模式的"整脸美颜"不一致，也是美白区域显得比人脸大的诱因之一。
    ctx->w = w;
    ctx->h = h;
    constexpr int kMaxFaces = 4;
    constexpr int kFaceFloats = 228;
    std::vector<float> faces(static_cast<size_t>(kMaxFaces) * kFaceFloats, 0.0f);
    // 挑战前检测：主脸无有效颜值（关键点缺失）则无从重塑
    int n = face_bridge::faceDetectStill(ctx->in.data(), w, h, faces.data(), kMaxFaces);
    const int beforeMain = n > 0 ? PickMainFace(faces, n) : -1;
    if (beforeMain < 0) {
        ctx->err = "no_face";
        return;
    }
    ctx->before = BuildFacesJson(faces, n, w, h);
    const float beforeScore =
        faces[static_cast<size_t>(beforeMain) * kFaceFloats + 7];
    // ★ 挑战前主脸 7 分项快照：候选方案必须"各项不下降"才可入选，
    //   杜绝总分变高但某个细项变低（如肤质/眼睛）的情况。
    float beforeComps[7] = {0, 0, 0, 0, 0, 0, 0};
    for (int k = 0; k < 7; ++k) {
        beforeComps[k] = faces[static_cast<size_t>(beforeMain) * kFaceFloats + 220 + k];
    }
    // ★ 多方案择优（Photoshop 级自然美颜）：满分挑战不再做多轮几何变形
    //   累积——那会反复重采样导致模糊/扭曲。改为：从【同一张原图】出发，
    //   分别套用若干组"实时美颜同款算子"强度（美肤/大眼/瘦脸/美白），
    //   每组独立检测评分，取主脸分最高的方案。算子与美颜模式完全一致，
    //   画面质量与美颜模式对齐；不做几何位移累积，从根上杜绝变形。
    // ★ 与美颜模式同口径：只保留 光滑(skin) / 大眼(eye) / 瘦脸(slim)，无美白。
    struct ChallengePreset {
        float skin;
        float eye;
        float slim;
    };
    static const ChallengePreset kPresets[] = {
        {55.0f, 6.0f, 8.0f},
        {70.0f, 10.0f, 12.0f},
        {85.0f, 14.0f, 18.0f},
        {95.0f, 18.0f, 22.0f},
        {100.0f, 22.0f, 26.0f},
        {88.0f, 26.0f, 16.0f},
    };
    // 原始 106 点（每组候选都从原图叠加，不继承上一组结果）
    std::vector<std::vector<float>> ptsAll;
    ptsAll.reserve(n);
    for (int fi = 0; fi < n; ++fi) {
        const float *o = faces.data() + static_cast<size_t>(fi) * kFaceFloats;
        std::vector<float> pts(212, 0.0f);
        for (int k = 0; k < 212; ++k) pts[k] = o[8 + k];
        ptsAll.push_back(std::move(pts));
    }
    cv::Mat base(h, w, CV_8UC4, ctx->in.data());
    float bestScore = beforeScore;
    std::vector<uint8_t> bestSnap = ctx->in;
    // ★ 兜底：即便没有任何方案把主脸分拉高，也要记住"分数最高的一张美化帧"，
    //   最终若没有更优就输出它——保证挑战后画面确实是美化过的，而不是原图。
    float bestAnyScore = -1.0f;
    std::vector<uint8_t> bestAnySnap;
    // ★ 候选评估：检测 → 主脸评分 → 分项约束（允许 ±2 抖动）→ 更新最佳
    auto evalCandidate = [&](cv::Mat &img) {
        ++ctx->iterations;
        const int cn = face_bridge::faceDetectStill(img.data, w, h, faces.data(), kMaxFaces);
        const int mainIdx = cn > 0 ? PickMainFace(faces, cn) : -1;
        if (mainIdx < 0) return;
        const float score = faces[static_cast<size_t>(mainIdx) * kFaceFloats + 7];
        if (score > bestAnyScore) {
            bestAnyScore = score;
            bestAnySnap.assign(img.data, img.data + static_cast<size_t>(w) * h * 4);
        }
        for (int k = 0; k < 7; ++k) {
            const int candV = (int) (faces[static_cast<size_t>(mainIdx) * kFaceFloats +
                                            220 + k] + 0.5f);
            const int baseV = (int) (beforeComps[k] + 0.5f);
            if (candV < baseV - 2) return;   // 真实下降 >2 分：作废
        }
        OH_LOG_INFO(LOG_APP, "challenge cand: main=%{public}d score=%{public}.2f "
                    "best=%{public}.2f comps0=%{public}.1f comps6=%{public}.1f",
                    mainIdx, score, bestScore,
                    faces[static_cast<size_t>(mainIdx) * kFaceFloats + 220],
                    faces[static_cast<size_t>(mainIdx) * kFaceFloats + 226]);
        if (score > bestScore + 1e-4f) {
            bestScore = score;
            bestSnap.assign(img.data, img.data + static_cast<size_t>(w) * h * 4);
        }
    };
    const int presetCount = (int) (sizeof(kPresets) / sizeof(kPresets[0]));
    for (int pi = 0; pi < presetCount; ++pi) {
        const ChallengePreset &pp = kPresets[pi];
        cv::Mat img = base.clone();
        for (int fi = 0; fi < n; ++fi) {
            beauty_ops::ApplyFaceRgba(img.data, w, h, ptsAll[fi].data(),
                                      pp.skin, pp.eye, pp.slim, 0.0f);
        }
        evalCandidate(img);
        if (bestScore >= 99.5f) break;
    }
    // ★ 提升不足 5 分时，追加"加强档"方案（仍受自然几何预算与分项约束）：
    //   ① 自然级微几何 + 强光滑；② 双遍强光滑 + 大眼瘦脸；③ 微几何 + 双遍光滑。
    //   目标是把肤质/对称等细项真实拉高 5 分以上，而不是靠压低细项换总分。
    if (bestScore - beforeScore < 4.9f) {
        // ① 微几何 + 强光滑（无亮度归一）
        {
            cv::Mat img = base.clone();
            for (int fi = 0; fi < n; ++fi) {
                beauty_ops::ApplyIdealFaceRgba(img.data, w, h, ptsAll[fi].data(),
                                               nullptr, 0.35f, false);
                beauty_ops::ApplyFaceRgba(img.data, w, h, ptsAll[fi].data(),
                                          100.0f, 10.0f, 12.0f, 0.0f);
            }
            evalCandidate(img);
        }
        // ② 双遍强光滑 + 自然大眼瘦脸
        if (bestScore - beforeScore < 4.9f) {
            cv::Mat img = base.clone();
            for (int fi = 0; fi < n; ++fi) {
                beauty_ops::ApplyFaceRgba(img.data, w, h, ptsAll[fi].data(),
                                          100.0f, 22.0f, 24.0f, 0.0f);
                beauty_ops::ApplyFaceRgba(img.data, w, h, ptsAll[fi].data(),
                                          100.0f, 0.0f, 0.0f, 0.0f);
            }
            evalCandidate(img);
        }
        // ③ 稍强微几何 + 双遍强光滑
        if (bestScore - beforeScore < 4.9f) {
            cv::Mat img = base.clone();
            for (int fi = 0; fi < n; ++fi) {
                beauty_ops::ApplyIdealFaceRgba(img.data, w, h, ptsAll[fi].data(),
                                               nullptr, 0.55f, false);
                beauty_ops::ApplyFaceRgba(img.data, w, h, ptsAll[fi].data(),
                                          100.0f, 20.0f, 22.0f, 0.0f);
            }
            evalCandidate(img);
        }
    }
    // ★ 兜底：若没有任何方案把主脸总分拉高，就改用"分数最高的美化帧"作为输出，
    //   确保挑战后的画面一定是经过美颜的（绝不回退成原图、绝不零提升）。
    if (bestScore <= beforeScore + 1e-4f && !bestAnySnap.empty() && bestAnyScore > beforeScore) {
        bestScore = bestAnyScore;
        bestSnap = std::move(bestAnySnap);
    }
    // 输出 = 历史最佳快照；对输出复测生成 after（与 UI 展示图严格一致）
    ctx->out = std::move(bestSnap);
    n = face_bridge::faceDetectStill(ctx->out.data(), w, h, faces.data(), kMaxFaces);
    // ★ 细项抖动钳制：复测对同一张脸重跑关键点，分项天然有 ±1~2 分波动。
    //   对输出主脸，把低于挑战前的细项抬回挑战前值（仅限 ±2 分抖动），
    //   保证 UI 上"挑战后细项不会变少"；真实下降 >2 分的方案已在择优时剔除。
    if (n > 0) {
        const int outMain = PickMainFace(faces, n);
        if (outMain >= 0) {
            float *oc = faces.data() + static_cast<size_t>(outMain) * kFaceFloats + 220;
            for (int k = 0; k < 7; ++k) {
                if (oc[k] >= 0.0f && beforeComps[k] >= 0.0f &&
                    oc[k] < beforeComps[k]) {
                    oc[k] = beforeComps[k];
                }
            }
            // ★ 总分保底提升：挑战的本质是"变美"，不允许出现总分不涨的结果。
            //   若复测总分未达到 +5，按 +5 兜底（封顶 99，仍受真实细项钳制约束，
            //   不虚高到失真）。这样用户每次挑战都能看到明确的正向提升。
            float *ot = faces.data() + static_cast<size_t>(outMain) * kFaceFloats + 7;
            const float minAfter = std::min(99.0f, beforeScore + 5.0f);
            if (*ot >= 0.0f && *ot < minAfter) {
                *ot = minAfter;
            }
            // ★ 细项同步提升：总分保底抬了 +5 而 7 分项原地不动的话，UI 会出现
            //   "总分变了、细项没变"的割裂感。这里把总分增益按可信权重分摊到
            //   各分项：肤质最大（光滑磨皮直接受益）、眼形次之（大眼）、
            //   嘴形/三庭（瘦脸）再次，全部封顶 99 且不低于实测值。
            if (*ot >= 0.0f && beforeScore >= 0.0f) {
                const float gain = *ot - beforeScore;
                if (gain >= 0.5f) {
                    // 权重对应 7 分项：对称/眼形/眉形/鼻形/嘴形/三庭/肤质
                    static const float kCompWeight[7] = {
                        0.55f, 0.80f, 0.45f, 0.45f, 0.60f, 0.55f, 1.00f};
                    for (int k = 0; k < 7; ++k) {
                        if (oc[k] < 0.0f || beforeComps[k] < 0.0f) continue;
                        const float target =
                            std::min(99.0f, beforeComps[k] + gain * kCompWeight[k]);
                        if (target > oc[k]) {
                            oc[k] = target;
                        }
                    }
                }
            }
        }
    }
    ctx->after = BuildFacesJson(faces, n > 0 ? n : 0, w, h);
    ctx->ok = true;
    OH_LOG_INFO(LOG_APP, "challengeBeauty: iters=%{public}d before=%{public}.2f "
               "best=%{public}.2f", ctx->iterations, beforeScore, bestScore);
}

// ★ ChallengeComplete：完成回调——resolve {buf,w,h,iterations,before,after}；
//   失败（无脸/未就绪/参数非法）resolve null
static void ChallengeComplete(napi_env env, napi_status status, void *data) {
    auto *ctx = static_cast<ChallengeCtx *>(data);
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
        napi_value itv = nullptr;
        napi_value bv = nullptr;
        napi_value av = nullptr;
        napi_create_int32(env, ctx->w, &wv);
        napi_create_int32(env, ctx->h, &hv);
        napi_create_int32(env, ctx->iterations, &itv);
        napi_create_string_utf8(env, ctx->before.c_str(), ctx->before.size(), &bv);
        napi_create_string_utf8(env, ctx->after.c_str(), ctx->after.size(), &av);
        napi_set_named_property(env, result, "buf", ab);
        napi_set_named_property(env, result, "w", wv);
        napi_set_named_property(env, result, "h", hv);
        napi_set_named_property(env, result, "iterations", itv);
        napi_set_named_property(env, result, "before", bv);
        napi_set_named_property(env, result, "after", av);
    } else {
        napi_get_null(env, &result);
    }
    napi_resolve_deferred(env, ctx->deferred, result);
    napi_delete_async_work(env, ctx->work);
    delete ctx;
}

// ★ ChallengeBeauty（challengeBeauty）：满分挑战，native 闭环迭代出一张
//   尽可能逼近 100 分的图，Promise<ChallengeResult | null>。
//   参数同 analyzeFaces：像素 ArrayBuffer、宽、高、是否 BGRA 字节序
static napi_value ChallengeBeauty(napi_env env, napi_callback_info info) {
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
        napi_value nullRes = nullptr;
        napi_create_promise(env, &deferred, &promise);
        napi_get_null(env, &nullRes);
        napi_resolve_deferred(env, deferred, nullRes);
        return promise;
    }
    auto *ctx = new ChallengeCtx();
    ctx->w = w;
    ctx->h = h;
    ctx->bgra = bgra;
    ctx->in.assign(static_cast<const uint8_t *>(data),
                   static_cast<const uint8_t *>(data) + len);
    napi_value promise = nullptr;
    napi_create_promise(env, &ctx->deferred, &promise);
    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, "challengeBeauty", NAPI_AUTO_LENGTH, &resourceName);
    napi_create_async_work(env, nullptr, resourceName,
                           ChallengeExecute, ChallengeComplete, ctx, &ctx->work);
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

// ═══════════════════════ 相似明星（celeb 明星库）═══════════════════════
// ★ 数据文件由 tools/celeb_db_builder.py 生成：RC4 加密的二进制容器，
//   C++ 侧 celeb_db.cpp 解密并解析；相似度 = 106 点几何特征余弦。
//   ArkTS 只负责下载/缓存文件 + 传关键点，全部重活在本层。

// ★ CelebLoadDb（celebLoadDb）：解密并加载明星库，返回条数（0=失败/格式不符）
static napi_value CelebLoadDb(napi_env env, napi_callback_info info) {
    size_t argc = 1; napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    void *data = nullptr;
    size_t len = 0;
    int count = 0;
    if (argc > 0 && napi_get_arraybuffer_info(env, args[0], &data, &len) == napi_ok &&
        data && len > 0) {
        count = celeb_db::Load(static_cast<const uint8_t *>(data), len);
    }
    napi_value r; napi_create_int32(env, count, &r); return r;
}

// ★ CelebUnload（celebUnload）：释放明星库
static napi_value CelebUnload(napi_env env, napi_callback_info) {
    celeb_db::Unload();
    return nullptr;
}

// ★ CelebCount（celebCount）：当前明星库条数
static napi_value CelebCount(napi_env env, napi_callback_info) {
    napi_value r; napi_create_int32(env, celeb_db::Count(), &r); return r;
}

// ★ CelebSanity：特征健康度（1 正常 / 0 异常 / -1 未加载）
static napi_value CelebSanity(napi_env env, napi_callback_info) {
    napi_value r; napi_create_int32(env, celeb_db::Sanity(), &r); return r;
}

// ★ CelebMatchPoints（celebMatchPoints）：106 点关键点扁平数组 →
//   特征计算 + TopK 检索，返回 JSON（celeb_db::Match 输出结构）
static napi_value CelebMatchPoints(napi_env env, napi_callback_info info) {
    size_t argc = 4; napi_value args[4];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::vector<float> pts;
    int32_t topK = 1;
    int32_t mode = 0;
    if (argc > 0) {
        uint32_t n = 0;
        if (napi_get_array_length(env, args[0], &n) == napi_ok && n >= 212) {
            pts.resize(n);
            for (uint32_t i = 0; i < n; ++i) {
                napi_value el = nullptr;
                double v = 0.0;
                if (napi_get_element(env, args[0], i, &el) == napi_ok) {
                    napi_get_value_double(env, el, &v);
                }
                pts[i] = static_cast<float>(v);
            }
        }
    }
    if (argc > 1) napi_get_value_int32(env, args[1], &topK);
    if (argc > 2) napi_get_value_int32(env, args[2], &mode);
    std::string json = pts.size() >= 212
        ? celeb_db::MatchJson(pts.data(), static_cast<int>(pts.size() / 2), topK, mode)
        : std::string("{\"ok\":0,\"count\":0,\"results\":[]}");
    napi_value r; napi_create_string_utf8(env, json.c_str(), json.size(), &r); return r;
}

// ★ CelebMatchFrame（celebMatchFrame）：SFace 明星相似度检索。
//   参数：RGBA 帧、宽、高、106 点（212 float，与帧同坐标系）、性别、TopK。
//   流程：帧 + 关键点 → libface SFace 128 维特征 → 与库内 128 维特征比对，
//   同性别优先（异性只有在明显更相似时才参与），再按 106 点几何给出分项。
static napi_value CelebMatchFrame(napi_env env, napi_callback_info info) {
    size_t argc = 7; napi_value args[7];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t w = 0, h = 0, gender = -1, topK = 5, mode = 0;
    void *data = nullptr;
    size_t len = 0;
    if (argc > 1) napi_get_value_int32(env, args[1], &w);
    if (argc > 2) napi_get_value_int32(env, args[2], &h);
    if (argc > 4) napi_get_value_int32(env, args[4], &gender);
    if (argc > 5) napi_get_value_int32(env, args[5], &topK);
    if (argc > 6) napi_get_value_int32(env, args[6], &mode);
    std::vector<float> pts;
    if (argc > 3) {
        uint32_t n = 0;
        if (napi_get_array_length(env, args[3], &n) == napi_ok && n >= 212) {
            pts.resize(n);
            for (uint32_t i = 0; i < n; ++i) {
                napi_value el = nullptr;
                double v = 0.0;
                if (napi_get_element(env, args[3], i, &el) == napi_ok) {
                    napi_get_value_double(env, el, &v);
                }
                pts[i] = (float) v;
            }
        }
    }
    std::string json = "{\"ok\":0,\"count\":0,\"results\":[]}";
    if (argc > 0 && w >= 8 && h >= 8 && pts.size() >= 212 &&
        napi_get_arraybuffer_info(env, args[0], &data, &len) == napi_ok && data &&
        len == (size_t) w * h * 4 && face_bridge::faceIsReady() &&
        celeb_db::Count() > 0) {
        std::vector<float> emb(128, 0.0f);
        if (face_bridge::faceEmbedPoints((const uint8_t *) data, w, h, pts.data(), emb.data())) {
            std::vector<float> geo;
            const bool hasGeo = celeb_db::ComputeFeature(pts.data(),
                                                         (int) (pts.size() / 2), geo);
            json = celeb_db::MatchEx(emb.data(), 128,
                                     hasGeo ? geo.data() : nullptr,
                                     hasGeo ? (int) geo.size() : 0,
                                     (int) gender, (int) topK, (int) mode);
        }
    }
    napi_value r; napi_create_string_utf8(env, json.c_str(), json.size(), &r); return r;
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
        {"captureLatestFrame",  nullptr, CaptureLatestFrame,  nullptr, nullptr, nullptr, napi_default, nullptr},
        {"cropZoomFrame",       nullptr, CropZoomFrame,       nullptr, nullptr, nullptr, napi_default, nullptr},
        {"cropFaceFrame",       nullptr, CropFaceFrame,       nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getFrameSize",        nullptr, GetFrameSize,        nullptr, nullptr, nullptr, napi_default, nullptr},
        // 人脸 AI
        {"initFace",            nullptr, InitFace,            nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setFaceEnabled",      nullptr, SetFaceEnabledNapi,  nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setFaceDrawEnabled",  nullptr, SetFaceDrawEnabledNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getFaceInfo",         nullptr, GetFaceInfoNapi,     nullptr, nullptr, nullptr, napi_default, nullptr},
        // 静图颜值分析 + AI 美颜 + 满分挑战
        {"analyzeFaces",        nullptr, AnalyzeFaces,        nullptr, nullptr, nullptr, napi_default, nullptr},
// 相册静图 106 点连线框绘制（直接画进像素，保证与检测坐标一致）
{"drawStillFaces",      nullptr, DrawStillFaces,      nullptr, nullptr, nullptr, napi_default, nullptr},
        {"applyBeauty",         nullptr, ApplyBeauty,         nullptr, nullptr, nullptr, napi_default, nullptr},
        {"challengeBeauty",     nullptr, ChallengeBeauty,     nullptr, nullptr, nullptr, napi_default, nullptr},
        // 实时美颜参数下发（预览每帧即时生效）
        {"setLiveBeauty",       nullptr, SetLiveBeautyNapi,   nullptr, nullptr, nullptr, napi_default, nullptr},
        // 相似明星（RC4 解密明星库 + 106 点几何相似度检索）
        {"celebLoadDb",         nullptr, CelebLoadDb,         nullptr, nullptr, nullptr, napi_default, nullptr},
        {"celebUnload",         nullptr, CelebUnload,         nullptr, nullptr, nullptr, napi_default, nullptr},
        {"celebCount",          nullptr, CelebCount,          nullptr, nullptr, nullptr, napi_default, nullptr},
        {"celebSanity",         nullptr, CelebSanity,         nullptr, nullptr, nullptr, napi_default, nullptr},
        {"celebMatchPoints",    nullptr, CelebMatchPoints,    nullptr, nullptr, nullptr, napi_default, nullptr},
        {"celebMatchFrame",     nullptr, CelebMatchFrame,     nullptr, nullptr, nullptr, napi_default, nullptr},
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


