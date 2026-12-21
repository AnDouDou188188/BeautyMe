// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ FaceBridge —— libentry.so ↔ libface.so 桥接层声明（FaceBridge.h）            ║
// ╠═══════════════════════════════════════════════════════════════════════════╣
// ║ 【文件职责】人脸 AI 桥接头文件：libface.so 动态加载封装（faceInit 加载三     ║
// ║   模型、faceDetect 一帧同步检测）                                             ║
// ║                                                                              ║
// ║ 【定位】YuvPipeline / napi_init 与 libface.so 之间的薄封装：上层全部经       ║
// ║   本命名空间调用人脸能力，统一处理"库未加载/模型未初始化时静默降级返回"       ║
// ║   的边界（false/0），使业务代码不必到处做空指针检查。                          ║
// ║                                                                              ║
// ║ 【线程模型】load/unload 由全局互斥串行（保证 dlopen 只发生一次）；            ║
// ║   faceDetect 额外全局互斥串行化（libface 检测会话非并发安全，三方并发        ║
// ║   调用——实时检测/拍照评分/美颜检测——需串行，防死锁）。                        ║
// ╚═══════════════════════════════════════════════════════════════════════════╝
#ifndef FACE_BRIDGE_H
#define FACE_BRIDGE_H

#include "face_c_api.h"

#include <string>

/* libentry.so 侧的人脸 AI 桥接层：
 * 运行时 dlopen("libface.so") + dlsym 拿到 C ABI 函数指针，
 * 使 libentry.so 不再 DT_NEEDED libonnxruntime.so / libface.so，
 * 加载失败可通过 dlerror() 精确定位，且不阻塞 entry 模块注册。 */
namespace face_bridge {

    // ───────── 动态库加载（dlopen/dlsym） ─────────

    /* dlopen + dlsym 全部符号；已加载则直接返回 true */
    // ★ load：首次调用时加载 libface.so 并解析全部 C ABI 符号，需在任何业务接口前
    //   调用（未加载时各业务接口静默返回失败值）；加载失败不重试（g_load_attempted）
    bool load();
    // ★ unload：卸载 libface.so（dlclose）并清空函数指针表
    void unload();
    // ★ isLoaded：libface.so 是否已成功加载（不含模型初始化状态）
    bool isLoaded();

    // ───────── 人脸识别（SCRFD det_500m + 2d106det 106 关键点 + genderage 性别年龄 + 几何颜值） ─────────

    // ★ faceInit：加载检测/关键点/性别年龄三个模型（napi 层 initFace 入口）
    bool faceInit(const std::string &detPath, const std::string &lmPath,
                  const std::string &gaPath, const std::string &sfacePath, int numThreads);
    // ★ faceIsReady：人脸模型组是否就绪
    bool faceIsReady();
    // ★ faceRelease：释放人脸模型组
    void faceRelease();
    // 同步检测一帧：facesOut 每脸 228 float（布局见 face_c_api.h），返回脸数
    // ★ faceDetect：一帧同步检测（face 工作线程调用），228 float 布局见 face_c_api.h
    int faceDetect(const uint8_t *rgba, int w, int h, float *facesOut, int maxFaces);
    // ★ faceDetectStill：静图单帧检测（拍照评分/美颜前检测/满分挑战）。
    //   不触碰实时轨迹的 track 中值缓冲——静图必须逐帧独立出分，
    //   否则满分挑战"美颜前"样本混进"美颜后"评分，前后分数一样
    int faceDetectStill(const uint8_t *rgba, int w, int h, float *facesOut, int maxFaces);
    // ★ faceEmbedPoints：106 关键点 → SFace 128 维特征（明星相似度），成功 true
    bool faceEmbedPoints(const uint8_t *rgba, int w, int h, const float *pts, float *out128);

}  // namespace face_bridge

#endif
