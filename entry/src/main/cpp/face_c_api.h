// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ libface.so C ABI 声明（face_c_api.h）                                        ║
// ╠═══════════════════════════════════════════════════════════════════════════╣
// ║ 【文件职责】libface.so 导出的统一 C 接口：人脸识别（SCRFD 检测 + 2d106det    ║
// ║   106 关键点 + genderage 性别年龄 + 几何颜值评分）能力组的纯 C 函数签名。    ║
// ║                                                                              ║
// ║ 【为什么是纯 C ABI】libentry.so 编译期不链接 libface.so（无 DT_NEEDED），    ║
// ║   改为运行时 dlopen + dlsym 动态加载（见 FaceBridge.cpp）：                  ║
// ║   ① 避免 onnxruntime 等重依赖被拖进主 .so 的加载链路，加快启动；             ║
// ║   ② 加载失败可用 dlerror() 精确定位，entry 模块照常注册不崩溃；              ║
// ║   ③ C 符号不做 C++ 名字修饰，两侧可独立编译、独立演进。                      ║
// ║   本文件声明的每个函数都与 FaceBridge.cpp 里 FaceApi 函数指针表一一对应。    ║
// ║                                                                              ║
// ║ 【调用链】libentry.so（YuvPipeline / napi_init）                             ║
// ║   → face_bridge 命名空间封装（FaceBridge.h/.cpp，含加载失败静默降级）        ║
// ║   → dlsym 函数指针 → libface.so 内部实现（FaceNet.cpp，onnxruntime 推理）    ║
// ║   接口约定：int 返回值为"成功/就绪标志"（1 成功、0 失败）。                  ║
// ╚═══════════════════════════════════════════════════════════════════════════╝
#ifndef FACE_C_API_H
#define FACE_C_API_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ★ 人脸识别（SCRFD det_500m + 2d106det 106 关键点 + genderage 性别年龄 + 几何颜值分） */

/* 加载三个人脸模型（det/lm 必需，ga 可为 NULL）；numThreads<=0 用 3；成功返回 1 */
// ★ face_init：加载检测/关键点/性别年龄/SFace 四个模型（ga/sface 允许为空）
int face_init(const char *detPath, const char *lmPath, const char *gaPath,
              const char *sfacePath, int numThreads);

// ★ face_embed_points：106 关键点（212 float）→ SFace 128 维人脸特征
//   与 tools/celeb_db_builder.py 的嵌入一致；成功返回 1
int face_embed_points(const uint8_t *rgba, int w, int h, const float *pts, float *out128);

// ★ face_is_ready：人脸模型组是否已加载就绪
int face_is_ready(void);

// ★ face_release：释放人脸模型组
void face_release(void);

/* 同步检测一帧 RGBA。facesOut 每脸 228 个 float：
 *   [0..3] box x1,y1,x2,y2（图像坐标）
 *   [4]    检测分
 *   [5]    性别（0=女 1=男，-1=未知）
 *   [6]    年龄（-1=未知）
 *   [7]    颜值 0~100（-1=未知）
 *   [8..219] 106 关键点 x,y（图像坐标）
 *   [220..226] 颜值分项 0~100（-1=未知）：对称/眼形/眉形/鼻形/嘴形/三庭/眼型
 *   [227]  跨帧跟踪 id（libface g_tracks 分配：同一张脸持续存在时不变，
 *          离场 3s 回收，再入场为新 id；上层配色/详情按它认脸）
 * 返回脸数（<=min(maxFaces,4)），未就绪返回 0 */
// ★ face_detect_rgba：一帧同步完成"检测 + 106 点 + 性别年龄 + 几何颜值 + 跟踪 id"；
//   固定布局的单块 float 输出避免跨 .so 传复杂结构，上层 FaceDrawInfo 再解包。
//   实时路径：track 关联 + 7 样本中值平滑（预览连线框/HUD 用，数值稳不闪跳）
int face_detect_rgba(const uint8_t *rgba, int w, int h, float *facesOut, int maxFaces);

// ★ face_detect_rgba_still：静图单帧路径（拍照评分/美颜前检测/满分挑战）。
//   不读不写实时轨迹（g_tracks）——track 中值缓冲会把"美颜前"样本混进
//   "美颜后"评分（满分挑战前后分数一样的根因），静图必须逐帧独立出分
int face_detect_rgba_still(const uint8_t *rgba, int w, int h, float *facesOut, int maxFaces);

#ifdef __cplusplus
}
#endif

#endif
