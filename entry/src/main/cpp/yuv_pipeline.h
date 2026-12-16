// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ YuvPipeline —— BeautyMe 渲染管线核心类声明（yuv_pipeline.h）                  ║
// ╠═══════════════════════════════════════════════════════════════════════════╣
// ║ 【文件职责】渲染管线核心头文件：YuvPipeline 类——帧处理/实时美颜/人脸叠加/    ║
// ║   推流/快照的全部成员与接口声明；实现在 yuv_pipeline.cpp。                   ║
// ║   napi_init.cpp 持其为全局单例并桥接 ArkTS 调用。                             ║
// ║                                                                              ║
// ║ 【核心数据流】相机帧入口 → 汇合点 → 输出：                                    ║
// ║   CameraService → ImageReceiver（CreateReceiver 创建的接收 surface）        ║
// ║   → OnImageArrival → ProcessFrame（NV21→RGBA→旋转→镜像）                    ║
// ║   → ProcessCommonTail（实时美颜→干净快照→人脸入队→人脸连线框绘制→预览推流）  ║
// ║   最终显示帧固定存放在 rgbaBuf_（displayWidth_ x displayHeight_，内存序     ║
// ║   RGBA），叠加绘制/懒快照/拍照都在它上面进行。                                ║
// ║                                                                              ║
// ║ 【线程模型】渲染回调线程 + 一个后台工作线程，全部忙时跳过（丢帧不积压）：     ║
// ║   ① 相机/渲染线程：OnImageArrival（事件驱动）                                ║
// ║   ② FaceWorkerLoop：SCRFD 人脸检测 + 106 点 + 性别年龄颜值推理               ║
// ║   跨线程交接一律"互斥锁 + 快照拷贝"，不长时间锁定共享缓冲；模型推理在         ║
// ║   libface.so 中进行（经 FaceBridge.h 桥接）。                                ║
// ╚═══════════════════════════════════════════════════════════════════════════╝
#ifndef YUV_PIPELINE_H
#define YUV_PIPELINE_H

// ───────── C++ 标准库：原子/互斥/条件变量/线程构成多线程基础设施 ─────────
#include <atomic>
#include <chrono>
#include <cstdint>
#include <map>
#include <mutex>
#include <string>
#include <vector>
#include <thread>
#include <condition_variable>

// ───────── 鸿蒙原生接口：ImageReceiver 接收相机 NV21 帧，OHNativeWindow 推预览 surface ─────────
#include <multimedia/image_framework/image/image_receiver_native.h>
#include <multimedia/image_framework/image/image_native.h>
#include <native_window/external_window.h>

// ★ 人脸识别结果快照（face 工作线程写入，绘制线程/napi 读取）
struct FaceDrawInfo {
    int trackId;         // 跨帧跟踪 id（libface g_tracks 分配，同一张脸持续存在时不变；配色/详情按它认脸）
    float box[4];       // x1,y1,x2,y2（图像坐标）
    float score;        // 检测分
    int gender;         // 0=女 1=男 -1=未知
    float age;          // -1=未知
    float beauty;       // 0~100，-1=未知
    float comp[7];      // 颜值分项（各 0~100，-1=未知）：对称/眼形/眉形/鼻形/嘴形/三庭/肤质
    float bright;       // 人脸区域平均亮度 0~255（-1=未知，拍摄光线建议用）
    float pts[212];     // 106 关键点 x,y（图像坐标）
    std::chrono::steady_clock::time_point ts;   // 结果时间戳（超时视为过期丢弃）
};

// ★ YuvPipeline：渲染管线核心类——相机帧进入后的全部"看"（转换/美颜/叠加/推流）
//   与"算"（人脸检测触发）都在此类完成。每次相机会话一个实例，
//   切换前后摄像头/退后台时由 napi 层销毁重建
class YuvPipeline {
public:
    // ───────── 生命周期 ─────────

    // ★ YuvPipeline：默认构造；重资源（模型/线程）在各启动接口内懒创建
    YuvPipeline() = default;
    // ★ ~YuvPipeline：析构须保证 Stop（join 工作线程、释放窗口引用），
    //   依赖 Stop 的幂等设计防止资源二次释放
    ~YuvPipeline();

    // ★ CreateReceiver：创建 ImageReceiver（手机相机帧入口），并把接收 surfaceId
    //   写入 outSurfaceId 交给 ArkTS 配置相机输出，相机帧随后经 OnImageArrival 持续到达。
    //   width/height 为占位尺寸（相机档位在 init 后才确定，后续 UpdateFrameSize 校正）
    bool CreateReceiver(int width, int height, std::string &outSurfaceId);
    // ★ Start：启动渲染主链（订阅 ImageReceiver 新帧回调）及人脸工作线程
    void Start();
    // ★ Stop：停帧回调、唤醒并 join 工作线程、断开窗口引用；幂等，析构前必须调用
    void Stop();

    // ★ 手机相机路径：createYuvReceiver 先用占位尺寸（相机档位在 init 后才确定），
    //   init 完成后按实际选中的预览档位更新管线处理尺寸——保留旋转/镜像，
    //   重分配转换缓冲并同步预览 surface geometry，否则按 640x480 处理 1440x1440
    //   帧导致 UV 平面偏移错位（颜色错乱）
    bool UpdateFrameSize(int width, int height);

    // ───────── 帧快照 ─────────

    // ★ 懒快照：拍照用，直接拷贝当前帧（含人脸连线框叠加层）
    std::vector<uint8_t> GetLatestRgba();
    // ★ GetFrameSize：返回最终显示帧尺寸（rgbaBuf_ 的 displayWidth_×displayHeight_），
    //   ArkTS 拍照编码/画布绘制依赖此值
    void GetFrameSize(int &w, int &h);

    // ★ 干净帧快照（拍照专用）：GetLatestRgba 含自绘叠加层（人脸连线框）。
    //   本机制请求管线在"叠加绘制前"（实时美颜之后）的干净帧点抓一帧，
    //   条件变量同步等待（最长 timeoutMs）——美颜效果所见即所得、
    //   人脸框不会烙进照片
    void RequestCleanSnapshot();
    // ★ WaitCleanSnapshot：阻塞等待干净帧——业务线程先标记请求，管线线程在
    //   下一帧 ProcessCommonTail 机会点抓帧并条件变量通知；超时返回 false
    bool WaitCleanSnapshot(int timeoutMs, std::vector<uint8_t> &out, int &w, int &h);

    // ───────── 显示窗口与方向设置 ─────────

    // ★ SetPreviewWindow：绑定 XComponent 预览 surface（napi 层用 surfaceId 创建的
    //   native window），绑定后渲染帧直接上屏，不再经 JS 层中转
    void SetPreviewWindow(OHNativeWindow *win);

    // ★ SetRotation：设置相机传感器旋转补偿角（0/90/180/270），在 NV21→RGBA 转换时
    //   应用；90/270 时宽高互换（横置传感器竖屏显示）
    void SetRotation(int degrees);
    // ★ SetMirror：水平镜像开关（前置摄像头自拍镜像预览），旋转之后应用
    void SetMirror(bool mirror);
    // ★ UpdateDisplaySize：按当前旋转状态重算显示帧尺寸并同步预览 surface geometry
    void UpdateDisplaySize();
    // ★ ClearSurface：清空预览 surface 内容（填黑），防止切换摄像头/停管线后残留上一帧
    void ClearSurface();

    // ★ 人脸识别 HUD 信息（JSON：count/faces[gender,age,beauty,x,y,w,h]），过期结果自动剔除
    std::string GetFaceInfoJson();

private:
    // ───────── 帧处理主链（相机/渲染线程执行） ─────────

    // ★ OnImageArrival：ImageReceiver 新帧回调入口——只取最新一帧（丢弃积压旧帧），
    //   交 ProcessFrame 处理；由相机驱动事件驱动，必须快速返回
    void OnImageArrival();
    // ★ ProcessFrame：单帧手机相机处理全链：NV21→RGBA→旋转→镜像，
    //   结果写入 rgbaBuf_，随后进入公共尾部
    void ProcessFrame(OH_ImageNative *image);
    // ★ ProcessCommonTail：实时美颜→干净快照→人脸入队→人脸连线框绘制→上屏 的公共尾部
    void ProcessCommonTail();
    // ★ PushToSurface：把当前 rgbaBuf_ 帧推送到预览窗口（内部处理缩放与格式转换）
    bool PushToSurface();
    // ★ PushPixelsToSurface：把任意 RGBA 缓冲推送到预览窗口（清屏黑帧路径共用）
    bool PushPixelsToSurface(const uint8_t *src, int srcW, int srcH);

    // ───────── 人脸识别（face 工作线程） ─────────

    // ★ 人脸识别异步工作线程（相机线程只拷贝入队，SCRFD + 106 点 + 性别年龄
    //   推理在工作线程执行，结果快照供绘制与 napi HUD）
    void FaceWorkerLoop();
    // ★ DrawFaceOverlay：在 rgbaBuf_ 上绘制人脸 106 点连线框（用快照结果，过期自动跳过）
    void DrawFaceOverlay();
    // ★ face 工作线程的启停/交接/缓冲集
    std::thread faceThread_;
    std::mutex faceMutex_;
    std::condition_variable faceCv_;
    std::atomic<bool> faceRunning_{false};
    std::atomic<bool> faceBusy_{false};    // 入队后置 true，工作线程处理完置 false
    bool facePending_ = false;             // faceMutex_ 保护
    std::vector<uint8_t> faceInPending_;   // 相机线程 → 工作线程
    int faceInW_ = 0, faceInH_ = 0;
    std::vector<uint8_t> faceWork_;        // 工作线程私有
    std::vector<float> faceOutBuf_;        // 工作线程私有（face_detect_rgba 输出，每脸 228 float）
    // 结果快照（faceInfoMutex_ 保护）
    std::mutex faceInfoMutex_;
    std::vector<FaceDrawInfo> faceResults_;
    // ★ 眼镜/墨镜判定结果（trackId → 0=无 1=疑似眼镜 2=疑似墨镜）：
    //    在 DrawFaceOverlay（持有像素）中计算，GetFaceInfoJson 读取下发 ETS
    std::mutex glassesMutex_;
    std::map<int, int> glassesByTrack_;
    int faceResW_ = 0, faceResH_ = 0;

    // ★ 关键点/框跨检测 EMA 平滑状态（按 trackId，faceInfoMutex_ 保护）：
    //   检测 ~10fps 而渲染 25fps，原始点位逐次跳变；FaceWorkerLoop 发布前
    //   做 EMA，连线框/人脸框/美颜蒙版获得时间平滑（识别框圆滑）；
    //   上次状态 >400ms（丢检/遮挡/后台唤醒）复位，1s 未更新整体清理
    struct PtsEma {
        float pts[212] = {0};
        float box[4] = {0};
        std::chrono::steady_clock::time_point ts;
    };
    std::map<int, PtsEma> ptsEma_;

    // ───────── 相机接收与渲染状态 ─────────

    // ★ 手机相机帧接收器
    OH_ImageReceiverNative *receiver_ = nullptr;
    // ★ 相机原始输出尺寸（旋转前；rotation 90/270 时 width_/height_ 互换）
    int width_ = 640;
    int height_ = 480;
    // ★ 最终显示帧缓冲（displayWidth_×displayHeight_，内存序 RGBA）：
    //   叠加绘制/懒快照都在它上面进行
    std::vector<uint8_t> rgbaBuf_;
    // ★ 管线运行标志：Start 置位、Stop 复位，控制全部线程循环退出
    bool running_ = false;

    // ★ ImageReceiver 回调订阅/退订互斥（防止 Stop 与相机回调线程竞争）
    std::mutex callbackMutex_;
    // ★ 帧率节流：按渲染间隔丢帧
    std::chrono::steady_clock::time_point lastRenderTime_;

    // ───────── 预览窗口 ─────────

    // ★ XComponent 预览 surface（napi 层 attachPreviewSurface 创建）
    OHNativeWindow *previewWindow_ = nullptr;
    // ★ 保护 previewWindow_：绑定/解绑与渲染线程并发访问
    std::mutex previewWindowMutex_;

    // ───────── 旋转/镜像与显示尺寸 ─────────

    // ★ 最终显示帧尺寸与旋转镜像状态：
    //   displayWidth_/Height_ 即 rgbaBuf_ 尺寸，rotationDegrees_ 90/270 时与原始宽高互换
    int displayWidth_ = 0;
    int displayHeight_ = 0;
    int rotationDegrees_ = 0;
    std::atomic<bool> mirror_{false};
    // ★ 旋转/镜像转换的中转缓冲（复用，避免每帧 malloc）
    std::vector<uint8_t> tempBuf_;

    // ★ 复用 buffer，避免每帧 malloc
    std::vector<uint8_t> scaledRgbaBuf_;
    std::vector<uint8_t> blackBuf_;

    // ───────── 干净帧快照 ─────────

    // ★ 干净帧快照（拍照）：管线线程在 ProcessCommonTail 叠加绘制前抓帧
    std::atomic<bool> cleanSnapRequested_{false};
    // ★ 快照交接：cleanSnapMutex_/cleanSnapCv_ 同步"请求→抓帧→通知"，超时由调用方处理
    std::mutex cleanSnapMutex_;
    std::condition_variable cleanSnapCv_;
    std::vector<uint8_t> cleanSnapBuf_;
    bool cleanSnapReady_ = false;   // cleanSnapMutex_ 保护
};

#endif
