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

// ★ ApplyIdealFaceRgba：全脸"自然级几何微调 + 肤质完美化"（满分挑战核心算子）。
//   106 点对称化 + 五官比例校准 → 目标锚定 IDW 变形 → 肤质完美化。
//   geomAlpha = 几何变形强度（0~1，0 = 仅肤质完美化）；anchor 为【原始检测
//   点位】（可传 nullptr = 用 pts 自身）。几何位移按部位限幅（相对 anchor）：
//   鼻子锁定不动、嘴/眉/眼 ≤0.012·瞳距（微调，不夸张大眼）、脸轮廓 0.048·瞳距
//   ——多轮迭代也不会把小尺度五官拖变形，形变量与实时美颜同量级。pts 为当前帧 106 点（与 rgba
//   同坐标系）；核心点位缺失/无效返回 false
// toneShift=false 时不做亮度归一（美白已移除，挑战用 false）
bool ApplyIdealFaceRgba(uint8_t *rgba, int w, int h, const float *pts,
                        const float *anchor, float geomAlpha, bool toneShift);

}  // namespace beauty_ops

#endif
