// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ beauty_ops —— 自研 AI 美颜算子（BeautyMe 共享层）                            ║
// ╠═══════════════════════════════════════════════════════════════════════════╣
// ║ 【文件职责】单脸美颜全套算子（美肤/美白/大眼/瘦脸），供两条路径共用：        ║
// ║   ① napi_init.cpp applyBeauty：拍照/满分挑战静图美颜                        ║
// ║   ② yuv_pipeline.cpp：实时预览每帧美颜（滑条参数实时生效）                  ║
// ║ 【输入约定】rgba = 内存序 RGBA 像素；pts = 每脸 212 float（106 点 x,y，     ║
// ║   与 rgba 同坐标系）；四项强度各 0~100（0 = 该项跳过）                       ║
// ╚═══════════════════════════════════════════════════════════════════════════╝
#ifndef BEAUTY_OPS_H
#define BEAUTY_OPS_H

#include <cstdint>

namespace beauty_ops {

// ★ ApplyFaceRgba：对单张脸执行全套美颜（美肤→美白→大眼→瘦脸）。
//   ROI 限定在脸部包围盒内（含余量），实时路径毫秒级开销；全 0 强度直接返回
void ApplyFaceRgba(uint8_t *rgba, int w, int h, const float *pts,
                   float skin, float eye, float slim, float white);

}  // namespace beauty_ops

#endif
