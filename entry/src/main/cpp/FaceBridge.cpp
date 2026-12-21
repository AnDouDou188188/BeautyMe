// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ FaceBridge —— libentry.so ↔ libface.so 桥接层实现（FaceBridge.cpp）          ║
// ╠═══════════════════════════════════════════════════════════════════════════╣
// ║ 【文件职责】人脸 AI 桥接实现：dlopen libface.so + dlsym C ABI（face_*），     ║
// ║   线程安全串行调用与模型生命周期管理                                          ║
// ║                                                                              ║
// ║ 【设计意图】libentry.so 编译期不依赖 libface.so：                             ║
// ║   ① 重依赖（onnxruntime 等）不进主 .so 加载链，entry 模块注册永不被阻塞；     ║
// ║   ② 加载失败 dlerror() 精确定位，且各业务接口静默降级返回（0/false），        ║
// ║     不影响相机/渲染主功能；                                                   ║
// ║   ③ 符号缺失时整体 dlclose 回滚，防止"半初始化"状态。                        ║
// ║                                                                              ║
// ║ 【调用链】YuvPipeline/napi_init → 本命名空间 → g_api 函数指针（dlsym 获得）  ║
// ║   → libface.so 实现（FaceNet.cpp，onnxruntime 推理）。                        ║
// ║   FaceApi 成员与 face_c_api.h 声明、libface.so 导出符号严格一一对应，         ║
// ║   新增接口需三处同步：face_c_api.h / 本文件 FaceApi 与 load() / FaceBridge.h。║
// ╚═══════════════════════════════════════════════════════════════════════════╝
#include "FaceBridge.h"
#include "face_c_api.h"

#include <hilog/log.h>
#include <dlfcn.h>
#include <mutex>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x3200
#define LOG_TAG "FaceBridge"
#define LOGI(...) OH_LOG_INFO(LOG_APP, __VA_ARGS__)
#define LOGE(...) OH_LOG_ERROR(LOG_APP, __VA_ARGS__)

namespace face_bridge {

    // 与 face_c_api.h 一一对应的函数指针表
    // ★ FaceApi：dlsym 解析出的 C ABI 函数指针集合——声明顺序与 face_c_api.h
    //   保持一致，新增符号必须同步三处（face_c_api.h、此结构体、load() 的
    //   dlsym 与完整性校验），否则 load() 整体失败
    struct FaceApi {
        int (*face_init)(const char *, const char *, const char *, const char *, int);
        int (*face_is_ready)(void);
        void (*face_release)(void);
        int (*face_detect_rgba)(const uint8_t *, int, int, float *, int);
        int (*face_detect_rgba_still)(const uint8_t *, int, int, float *, int);
        int (*face_embed_points)(const uint8_t *, int, int, const float *, float *);
    };

    // ★ 全局状态：g_mutex 只保护加载/卸载流程（保证 dlopen 全进程仅一次）；
    //   g_load_attempted 防止加载失败后每次业务调用都重试 dlopen（快速失败）；
    //   g_api 在 load 成功后只读，业务调用无需加锁（faceDetect 自带串行互斥）
    static std::mutex g_mutex;
    static void *g_handle = nullptr;
    static FaceApi g_api = {};
    static bool g_load_attempted = false;

    // ★ log_dlerror：统一输出 dlopen/dlsym 的动态链接器错误（when 标注出错阶段），
    //   便于精确定位"符号缺失/库损坏/依赖缺失"类问题
    static void log_dlerror(const char *when) {
        const char *err = dlerror();
        if (err) LOGE("dlopen/dlsym %{public}s: %{public}s", when, err);
    }

    // ★ load：加载 libface.so 并解析全部 C ABI 符号（已加载直接返回 true）。
    //   候选路径两处：链接器默认搜索名（libs 目录已在搜索路径）与 el1/bundle 绝对路径兜底；
    //   RTLD_NOW 立即解析全部未定义符号（宁可加载时失败，也不留到调用时崩溃），
    //   RTLD_LOCAL 不污染全局符号表；
    //   任何一个符号 dlsym 失败即整体 dlclose 回滚（防"半初始化"），换下一候选路径；
    //   全部失败置 g_load_attempted=true，后续调用快速失败不再重试
    bool load() {
        std::lock_guard<std::mutex> lk(g_mutex);
        if (g_handle) return true;
        if (g_load_attempted) return false;  // 不反复重试失败加载
        g_load_attempted = true;

        const char *candidates[] = {
                "libface.so",
                "/data/storage/el1/bundle/libs/arm64/libface.so",
        };

        for (const char *name : candidates) {
            dlerror();  // 清空旧错误
            void *h = dlopen(name, RTLD_NOW | RTLD_LOCAL);
            if (!h) {
                log_dlerror(name);
                continue;
            }
            // ★ 逐个 dlsym 解析符号：与 face_c_api.h/FaceApi 一一对应，
            //   缺一即视为 ABI 不匹配，整体回滚换下一候选路径
            FaceApi api = {};
            api.face_init = (int (*)(const char *, const char *, const char *, const char *, int))
                    dlsym(h, "face_init");
            api.face_is_ready = (int (*)(void)) dlsym(h, "face_is_ready");
            api.face_release = (void (*)(void)) dlsym(h, "face_release");
            api.face_detect_rgba = (int (*)(const uint8_t *, int, int, float *, int))
                    dlsym(h, "face_detect_rgba");
            api.face_detect_rgba_still = (int (*)(const uint8_t *, int, int, float *, int))
                    dlsym(h, "face_detect_rgba_still");
            api.face_embed_points = (int (*)(const uint8_t *, int, int, const float *, float *))
                    dlsym(h, "face_embed_points");

            // ★ 符号完整性校验：任一为空即 dlclose 回滚（防"半初始化"状态）
            if (!api.face_init || !api.face_is_ready || !api.face_release ||
                !api.face_detect_rgba || !api.face_detect_rgba_still ||
                !api.face_embed_points) {
                LOGE("dlsym incomplete for %{public}s", name);
                log_dlerror(name);
                dlclose(h);
                continue;
            }

            g_handle = h;
            g_api = api;
            LOGI("libface.so loaded via %{public}s", name);
            return true;
        }

        LOGE("libface.so load failed: all candidates exhausted");
        return false;
    }

    // ★ unload：dlclose 卸载并清空函数指针表、重置加载标记（下次 load 可重新尝试）；
    //   仅热替换 libface.so 的调试场景使用
    void unload() {
        std::lock_guard<std::mutex> lk(g_mutex);
        if (g_handle) {
            dlclose(g_handle);
            g_handle = nullptr;
        }
        g_api = {};
        g_load_attempted = false;
    }

    // ★ isLoaded：libface.so 是否已成功加载（不含模型初始化状态）
    bool isLoaded() {
        std::lock_guard<std::mutex> lk(g_mutex);
        return g_handle != nullptr;
    }

    // ★ faceInit：加载检测/关键点/性别年龄三个模型（同步建会话，napi 层已异步化）
    bool faceInit(const std::string &detPath, const std::string &lmPath,
                  const std::string &gaPath, const std::string &sfacePath, int numThreads) {
        if (!load()) return false;
        return g_api.face_init(detPath.c_str(), lmPath.c_str(), gaPath.c_str(),
                               sfacePath.c_str(), numThreads) != 0;
    }

    // ★ faceIsReady：人脸模型组是否就绪
    bool faceIsReady() {
        if (!isLoaded()) return false;
        return g_api.face_is_ready() != 0;
    }

    // ★ faceRelease：释放人脸模型组
    void faceRelease() {
        if (!isLoaded()) return;
        g_api.face_release();
    }

    // ★ faceDetect：一帧同步检测——facesOut 每脸 228 float，
    //   布局见 face_c_api.h（box/分数/性别年龄颜值/106 点/颜值分项/trackId），返回脸数。
    //   ★ 并发安全：检测会同时被三方调用——管线 face 工作线程（实时检测）、
    //   napi analyzeFaces 工作线程（拍照评分）、napi applyBeauty 工作线程
    //   （美颜前检测）。libface 检测会话非并发安全，并发推理会死锁/挂死（满分挑战
    //   卡死的根因）。此处全局互斥串行化，调用方各自已在独立线程，串行仅排队不卡 UI
    int faceDetect(const uint8_t *rgba, int w, int h, float *facesOut, int maxFaces) {
        if (!isLoaded()) return 0;
        static std::mutex s_face_detect_mutex;
        std::lock_guard<std::mutex> lock(s_face_detect_mutex);
        return g_api.face_detect_rgba(rgba, w, h, facesOut, maxFaces);
    }

    // ★ faceDetectStill：静图单帧检测（拍照评分/美颜前检测/满分挑战）。
    //   走 libface face_detect_rgba_still——不触碰实时轨迹的 track 中值缓冲，
    //   逐帧独立出分；与 faceDetect 共用同一互斥（检测会话非并发安全）
    int faceDetectStill(const uint8_t *rgba, int w, int h, float *facesOut, int maxFaces) {
        if (!isLoaded()) return 0;
        static std::mutex s_face_detect_mutex;
        std::lock_guard<std::mutex> lock(s_face_detect_mutex);
        return g_api.face_detect_rgba_still(rgba, w, h, facesOut, maxFaces);
    }

    // ★ faceEmbedPoints：106 关键点 → SFace 128 维特征（明星相似度）。
    //   与检测共用串行互斥，避免与实时检测并发使用会话
    bool faceEmbedPoints(const uint8_t *rgba, int w, int h, const float *pts, float *out128) {
        if (!isLoaded()) return false;
        static std::mutex s_face_detect_mutex;
        std::lock_guard<std::mutex> lock(s_face_detect_mutex);
        return g_api.face_embed_points(rgba, w, h, pts, out128) != 0;
    }

}  // namespace face_bridge
