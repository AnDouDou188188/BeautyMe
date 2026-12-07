// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ beauty_ops —— 自研 AI 美颜算子实现（接口见 beauty_ops.h）                    ║
// ╚═══════════════════════════════════════════════════════════════════════════╝
#include "beauty_ops.h"

#include <opencv2/core.hpp>
#include <opencv2/imgproc.hpp>

#include <algorithm>
#include <cmath>
#include <vector>

namespace beauty_ops {

// 106 关键点连线索引表（与 yuv_pipeline.cpp 离线实证表一致）
static const int kEyeRingR[] = {35, 41, 40, 42, 39, 37, 33, 36};   // 右眼环
static const int kEyeRingL[] = {93, 96, 94, 95, 89, 90, 87, 91};   // 左眼环
static const int kJawChinIdx = 16;                                  // 下巴中心
static const int kJawCount = 33;                                    // 下颌点 0~32

// ★ 眼环姿态：中心 + 环半径（大眼算子与其作用域计算共用）
static void EyeRingPose(const float *pts, const int *ringIdx, int ringN,
                        float *cx, float *cy, float *radius) {
    float sx = 0.0f, sy = 0.0f;
    for (int i = 0; i < ringN; ++i) {
        sx += pts[ringIdx[i] * 2];
        sy += pts[ringIdx[i] * 2 + 1];
    }
    *cx = sx / ringN;
    *cy = sy / ringN;
    float r = 0.0f;
    for (int i = 0; i < ringN; ++i) {
        const float dx = pts[ringIdx[i] * 2] - *cx;
        const float dy = pts[ringIdx[i] * 2 + 1] - *cy;
        r = std::max(r, std::sqrt(dx * dx + dy * dy));
    }
    *radius = r;
}

// ★ 在累计变形映射上叠加"局部放大"（大眼）：
//   以眼中心 c、半径 R 内，采样点向中心收缩 q = c + (p-c)*(1 - k*(1-d/R)^2)，
//   k 为放大系数（0~0.5）——中心收缩最多、边缘平滑衰减到 0，无接缝
// ★ ox/oy 为映射矩阵对应的 ROI 原点：矩阵行列是【局部下标】，而关键点坐标
//   是【绝对坐标】——遍历范围必须换算到局部，否则脸不在画面左上角时
//   下标越界（写坏邻行内存 → 满脸随机色块），这是变形伪影的第二处根源
static void AccumulateEyeEnlarge(cv::Mat &mapX, cv::Mat &mapY,
                                   const float *pts, const int *ringIdx, int ringN,
                                   float strengthK, int ox, int oy) {
    if (strengthK <= 0.0f) return;
    float cx = 0.0f, cy = 0.0f, radius = 0.0f;
    EyeRingPose(pts, ringIdx, ringN, &cx, &cy, &radius);
    const float R = radius * 1.45f;
    if (R < 2.0f) return;
    const int x0 = std::max(0, (int) std::floor(cx - R) - ox);
    const int x1 = std::min(mapX.cols - 1, (int) std::ceil(cx + R) - ox);
    const int y0 = std::max(0, (int) std::floor(cy - R) - oy);
    const int y1 = std::min(mapX.rows - 1, (int) std::ceil(cy + R) - oy);
    const float invR = 1.0f / R;
    for (int y = y0; y <= y1; ++y) {
        float *mx = mapX.ptr<float>(y);
        float *my = mapY.ptr<float>(y);
        for (int x = x0; x <= x1; ++x) {
            const float dx = (x + ox) - cx;
            const float dy = (y + oy) - cy;
            const float d = std::sqrt(dx * dx + dy * dy);
            if (d >= R) continue;
            const float t = 1.0f - d * invR;
            const float k = strengthK * t * t;
            mx[x] = cx + dx * (1.0f - k);
            my[x] = cy + dy * (1.0f - k);
        }
    }
}

// ★ 在累计变形映射上叠加"局部平移"（瘦脸）：
//   控制点 c 附近 R 内采样点按 smoothstep 衰减平移 -d（把脸颊肉向中轴收）
//   ox/oy 为映射矩阵 ROI 原点（行列局部下标 ↔ 关键点绝对坐标，见上）
static void AccumulateLocalShift(cv::Mat &mapX, cv::Mat &mapY,
                                  float cx, float cy, float dx, float dy,
                                  float radius, int ox, int oy) {
    if (radius < 2.0f || (std::fabs(dx) < 0.01f && std::fabs(dy) < 0.01f)) return;
    const int x0 = std::max(0, (int) std::floor(cx - radius) - ox);
    const int x1 = std::min(mapX.cols - 1, (int) std::ceil(cx + radius) - ox);
    const int y0 = std::max(0, (int) std::floor(cy - radius) - oy);
    const int y1 = std::min(mapX.rows - 1, (int) std::ceil(cy + radius) - oy);
    const float invR = 1.0f / radius;
    for (int y = y0; y <= y1; ++y) {
        float *mx = mapX.ptr<float>(y);
        float *my = mapY.ptr<float>(y);
        for (int x = x0; x <= x1; ++x) {
            const float ddx = (x + ox) - cx;
            const float ddy = (y + oy) - cy;
            const float d = std::sqrt(ddx * ddx + ddy * ddy);
            if (d >= radius) continue;
            const float t = 1.0f - d * invR;
            const float fall = t * t * (3.0f - 2.0f * t);   // smoothstep 无接缝
            mx[x] -= dx * fall;
            my[x] -= dy * fall;
        }
    }
}

// ★ 手动多边形填充（偶奇规则逐像素判定）：
//   不用 cv::fillPoly——它所在的 drawing.cpp.o 同时含 drawFrameAxes，
//   会引入 cv::projectPoints（calib3d，本工程未裁剪该库导致链接失败）；
//   人脸 ROI 区域小（脸包围盒），逐像素 × 33 边实测毫秒级
static void FillPolygonMask(cv::Mat &mask, const std::vector<cv::Point> &poly,
                            int ox, int oy) {
    if (poly.size() < 3) return;
    for (int y = 0; y < mask.rows; ++y) {
        uint8_t *row = mask.ptr<uint8_t>(y);
        const float py = (float) (y + oy);
        for (int x = 0; x < mask.cols; ++x) {
            const float px = (float) (x + ox);
            bool inside = false;
            for (size_t i = 0, j = poly.size() - 1; i < poly.size(); j = i++) {
                const cv::Point &a = poly[i];
                const cv::Point &b = poly[j];
                if ((a.y > py) != (b.y > py) &&
                    px < (float) (b.x - a.x) * (py - a.y) / (float) (b.y - a.y) + (float) a.x) {
                    inside = !inside;
                }
            }
            row[x] = inside ? 255 : 0;
        }
    }
}

// ★ 蒙版上挖"眼洞"：眼部区域置 0——磨皮/美白不能覆盖眼睛，
//   全脸一刀切双边会把眼睛糊掉（"画面模糊、美颜没效果"的观感根源），
//   眼睛保持清晰后磨皮才"像美颜而不是像涂抹"
static void CarveEyeHole(cv::Mat &mask, const float *pts, const int *ringIdx, int ringN,
                         int ox, int oy, int scale) {
    float cx = 0.0f, cy = 0.0f;
    for (int i = 0; i < ringN; ++i) {
        cx += pts[ringIdx[i] * 2];
        cy += pts[ringIdx[i] * 2 + 1];
    }
    cx /= ringN;
    cy /= ringN;
    float radius = 0.0f;
    for (int i = 0; i < ringN; ++i) {
        const float dx = pts[ringIdx[i] * 2] - cx;
        const float dy = pts[ringIdx[i] * 2 + 1] - cy;
        radius = std::max(radius, std::sqrt(dx * dx + dy * dy));
    }
    radius *= 1.3f;
    const float scx = (cx - (float) ox) / (float) scale;
    const float scy = (cy - (float) oy) / (float) scale;
    const float sr = radius / (float) scale;
    if (sr < 0.5f) return;
    const int x0 = std::max(0, (int) std::floor(scx - sr));
    const int x1 = std::min(mask.cols - 1, (int) std::ceil(scx + sr));
    const int y0 = std::max(0, (int) std::floor(scy - sr));
    const int y1 = std::min(mask.rows - 1, (int) std::ceil(scy + sr));
    const float sr2 = sr * sr;
    for (int y = y0; y <= y1; ++y) {
        uint8_t *row = mask.ptr<uint8_t>(y);
        const float dy = (float) y - scy;
        for (int x = x0; x <= x1; ++x) {
            const float dx = (float) x - scx;
            if (dx * dx + dy * dy <= sr2) row[x] = 0;
        }
    }
}

// ★ 单脸美肤+美白（性能与画质重写）：
//   蒙版（脸轮廓多边形、挖掉双眼）在 1/S 降采样上构建再放大（成本 1/S²）；
//   磨皮走"降采样 → d=9 小核双边 → 放大"快路径——全尺寸大核双边（d=31）
//   在大脸上单帧数百毫秒是实时卡顿根源，本路径快 1~2 个数量级且
//   9px@1/4 尺度 ≈ 36px@全尺寸，覆盖毛孔级纹理足够；
//   最后单遍原地合成磨皮+美白（无中间 ROI 克贝）
static void SkinSmoothWhitenOneFace(cv::Mat &rgba, const float *pts,
                                    float skinK, float whiteK) {
    if (skinK <= 0.0f && whiteK <= 0.0f) return;
    // 脸部多边形：脸轮廓闭环 0~32 号点 + 额头拱形补全
    std::vector<cv::Point> oval;
    oval.reserve(kJawCount + 3);
    int minX = rgba.cols, minY = rgba.rows, maxX = 0, maxY = 0;
    for (int i = 0; i < kJawCount; ++i) {
        const int px = (int) (pts[i * 2] + 0.5f);
        const int py = (int) (pts[i * 2 + 1] + 0.5f);
        oval.emplace_back(px, py);
        minX = std::min(minX, px); maxX = std::max(maxX, px);
        minY = std::min(minY, py); maxY = std::max(maxY, py);
    }
    // ★ 额头补全：0/32 是太阳穴点（约眉骨高度），多边形直接闭环会把额头
    //   整个排除在磨皮/美白外——"美颜只覆盖半张脸、额头上留一条生硬
    //   分界"的观感根源。沿脸高向上外扩拱形（顶点 0.58H）盖住额头，
    //   发际线附近交给高斯羽化自然过渡（H = 眉骨 → 下巴的脸高）
    {
        const float tAx = pts[0];
        const float tAy = pts[1];
        const float tBx = pts[kJawCount * 2 - 2];
        const float tBy = pts[kJawCount * 2 - 1];
        const float chinY = pts[kJawChinIdx * 2 + 1];
        const float faceH = chinY - (tAy + tBy) * 0.5f;
        if (faceH > 8.0f) {
            const int e1x = (int) (tBx + 0.5f);
            const int e1y = (int) (tBy - faceH * 0.45f + 0.5f);
            const int e2x = (int) ((tAx + tBx) * 0.5f + 0.5f);
            const int e2y = (int) (std::min(tAy, tBy) - faceH * 0.58f + 0.5f);
            const int e3x = (int) (tAx + 0.5f);
            const int e3y = (int) (tAy - faceH * 0.45f + 0.5f);
            oval.emplace_back(e1x, e1y);
            oval.emplace_back(e2x, e2y);
            oval.emplace_back(e3x, e3y);
            minX = std::min(minX, std::min(e1x, std::min(e2x, e3x)));
            maxX = std::max(maxX, std::max(e1x, std::max(e2x, e3x)));
            minY = std::min(minY, std::min(e1y, std::min(e2y, e3y)));
            maxY = std::max(maxY, std::max(e1y, std::max(e2y, e3y)));
        }
    }
    const int pad = 16;
    const int rx0 = std::max(0, minX - pad);
    const int ry0 = std::max(0, minY - pad);
    const int rx1 = std::min(rgba.cols, maxX + pad);
    const int ry1 = std::min(rgba.rows, maxY + pad);
    const int rw = rx1 - rx0;
    const int rh = ry1 - ry0;
    if (rw < 16 || rh < 16) return;

    // 降采样倍率（小脸自动降档，蒙版最小 8px）
    int S = 4;
    while (S > 1 && rw / S < 8) S /= 2;
    const int sw = rw / S;
    const int sh = rh / S;

    // 蒙版：小尺寸上填充多边形（含额头补全）+ 挖双眼 + 高斯羽化 → 放大回原尺寸
    cv::Mat smallMask(sh, sw, CV_8UC1, cv::Scalar(0));
    std::vector<cv::Point> ovalS;
    ovalS.reserve(oval.size());
    for (size_t i = 0; i < oval.size(); ++i) {
        ovalS.emplace_back((int) ((oval[i].x - rx0) / S),
                           (int) ((oval[i].y - ry0) / S));
    }
    FillPolygonMask(smallMask, ovalS, 0, 0);
    CarveEyeHole(smallMask, pts, kEyeRingR, 8, rx0, ry0, S);
    CarveEyeHole(smallMask, pts, kEyeRingL, 8, rx0, ry0, S);
    cv::GaussianBlur(smallMask, smallMask, cv::Size(0, 0), std::max(1.0, sw / 12.0));
    cv::Mat mask;
    cv::resize(smallMask, mask, cv::Size(rw, rh), 0, 0, cv::INTER_LINEAR);

    // 磨皮快路径：ROI 的 RGB 降采样 → 小核双边 → 放大回原尺寸
    // ★ bilateralFilter 仅支持 CV_8UC1/CV_8UC3（CV_8UC4 会 CV_Assert 抛
    //   cv::Exception，相机回调线程未捕获直接 SIGABRT）——必须转 BGR 送滤
    cv::Mat smoothFull;
    if (skinK > 0.0f) {
        cv::Mat rgb;
        cv::cvtColor(rgba(cv::Rect(rx0, ry0, rw, rh)), rgb, cv::COLOR_BGRA2BGR);
        cv::Mat small;
        cv::resize(rgb, small, cv::Size(sw, sh), 0, 0, cv::INTER_AREA);
        cv::Mat bil;
        cv::bilateralFilter(small, bil, 9, 40.0, 40.0);
        cv::resize(bil, smoothFull, cv::Size(rw, rh), 0, 0, cv::INTER_LINEAR);
    }

    // 单遍原地合成：磨皮混合 + 美白（蒙版内，A 通道保留）
    for (int y = 0; y < rh; ++y) {
        const uint8_t *mrow = mask.ptr<uint8_t>(y);
        const uint8_t *srow = skinK > 0.0f ? smoothFull.ptr<uint8_t>(y) : nullptr;
        uint8_t *drow = rgba.ptr<uint8_t>(y + ry0) + rx0 * 4;
        for (int x = 0; x < rw; ++x) {
            const float a = mrow[x] / 255.0f;
            if (a < 0.004f) continue;
            const float ks = skinK * a;
            const float kw = whiteK * a;
            uint8_t *px = drow + x * 4;
            const uint8_t *sx = srow ? srow + x * 3 : nullptr;
            for (int c = 0; c < 3; ++c) {
                float v = px[c];
                if (sx != nullptr) v = v * (1.0f - ks) + sx[c] * ks;
                if (kw > 0.0f) v = v + (255.0f - v) * kw;
                px[c] = (uint8_t) (v + 0.5f);
            }
        }
    }
}

// ★ BeautyPtsValid：美颜所需关键点（下颌 0~32 + 左右眼环）全部有限才可用。
//   runLandmarks 对越界/失效点以 NaN 标记，NaN 参与 int 转换是未定义行为，
//   必须整脸跳过（连线框绘制只跳段，美颜是区域算子，整体跳过更安全）
static bool BeautyPtsValid(const float *pts) {
    for (int i = 0; i < kJawCount; ++i) {
        if (!std::isfinite(pts[i * 2]) || !std::isfinite(pts[i * 2 + 1])) return false;
    }
    for (int i = 0; i < 8; ++i) {
        if (!std::isfinite(pts[kEyeRingR[i] * 2]) || !std::isfinite(pts[kEyeRingR[i] * 2 + 1])) return false;
        if (!std::isfinite(pts[kEyeRingL[i] * 2]) || !std::isfinite(pts[kEyeRingL[i] * 2 + 1])) return false;
    }
    return true;
}

// ★ ApplyFaceRgba：单脸全套美颜（美肤→美白→瘦脸+大眼 ROI remap）。
//   变形映射 ROI = 所有位移场支撑域并集（边缘恒等，拷回无缝），
//   映射值用绝对源坐标，remap 源为整幅图，结果拷回原图——
//   实时路径（管线每帧）毫秒级开销
void ApplyFaceRgba(uint8_t *rgba, int w, int h, const float *pts,
                   float skin, float eye, float slim, float white) {
    if (!rgba || w < 8 || h < 8 || !pts) return;
    const float skinK = skin * 0.01f;
    // ★ 强度标定（对标华为相机档位感）：
    //   大眼 0.35——中心采样最多收缩 35%（视觉约 ×1.5），再大则卡通化且
    //   拉低"眼宽比"评分；瘦脸 0.22——下颌采样点最多向中轴收 22%，旧版
    //   满档平移 100% 会把脸颊内容从脸外整块拉进来（扭曲/拖影根源）；
    //   美白 0.40——再亮则过曝发灰。磨皮蒙版挖眼保清晰（SkinSmooth 内）
    const float eyeK = eye * 0.01f * 0.35f;
    const float slimK = slim * 0.01f * 0.22f;
    const float whiteK = white * 0.01f * 0.40f;
    if (skinK <= 0.0f && eyeK <= 0.0f && slimK <= 0.0f && whiteK <= 0.0f) return;
    if (!BeautyPtsValid(pts)) return;

    cv::Mat img(h, w, CV_8UC4, rgba);

    // ③④ 美肤 + 美白（蒙版内）
    if (skinK > 0.0f || whiteK > 0.0f) {
        SkinSmoothWhitenOneFace(img, pts, skinK, whiteK);
    }

    // ⑤⑥ 大眼 + 瘦脸：累计 remap 映射，映射值用绝对源坐标
    if (eyeK > 0.0f || slimK > 0.0f) {
        // ── 瘦脸中轴与控制半径（眼中点 → 下巴；下颌点向中轴收）──
        float emx = 0.0f, emy = 0.0f, ux = 0.0f, uy = 0.0f, ctrlRadius = 0.0f;
        if (slimK > 0.0f) {
            emx = (pts[35 * 2] + pts[93 * 2]) * 0.5f;
            emy = (pts[35 * 2 + 1] + pts[93 * 2 + 1]) * 0.5f;
            const float chx = pts[kJawChinIdx * 2];
            const float chy = pts[kJawChinIdx * 2 + 1];
            const float ax = chx - emx;
            const float ay = chy - emy;
            const float aLen = std::sqrt(ax * ax + ay * ay);
            if (aLen > 4.0f) {
                ux = ax / aLen;
                uy = ay / aLen;
                float maxDist = 0.0f;
                for (int i = 0; i < kJawCount; ++i) {
                    const float px = pts[i * 2] - emx;
                    const float py = pts[i * 2 + 1] - emy;
                    maxDist = std::max(maxDist, std::fabs(px * uy - py * ux));
                }
                // 0.65：控制带收窄到下颌两侧（旧 0.9 连背景/头发大片拉向脸）
                ctrlRadius = maxDist * 0.65f;
            }
        }
        // ★ 映射 ROI = 所有位移场支撑域的并集（+2px 余量）：
        //   映射在 ROI 边缘恒为恒等，remap 结果拷回原图才无缝。
        //   旧版用"脸包围盒+28px"，瘦脸支撑域（0.65×半脸宽）远超 28px，
        //   ROI 边界处位移未衰减到 0 → 边界两侧内容错位撕裂（沿矩形边
        //   的竖条状扭曲），观感即"美颜只作用于局部矩形块、画面扭曲"
        float sx0 = static_cast<float>(w), sy0 = static_cast<float>(h);
        float sx1 = 0.0f, sy1 = 0.0f;
        if (eyeK > 0.0f) {
            float ecx = 0.0f, ecy = 0.0f, er = 0.0f;
            EyeRingPose(pts, kEyeRingR, 8, &ecx, &ecy, &er);
            const float rr = er * 1.45f;
            sx0 = std::min(sx0, ecx - rr); sy0 = std::min(sy0, ecy - rr);
            sx1 = std::max(sx1, ecx + rr); sy1 = std::max(sy1, ecy + rr);
            EyeRingPose(pts, kEyeRingL, 8, &ecx, &ecy, &er);
            const float rl = er * 1.45f;
            sx0 = std::min(sx0, ecx - rl); sy0 = std::min(sy0, ecy - rl);
            sx1 = std::max(sx1, ecx + rl); sy1 = std::max(sy1, ecy + rl);
        }
        if (slimK > 0.0f && ctrlRadius > 0.0f) {
            for (int i = 0; i < kJawCount; ++i) {
                const float side = std::min(i, kJawCount - 1 - i);
                const float weight = std::sin(static_cast<float>(M_PI) * side / 16.0f);
                if (weight < 0.15f) continue;
                const float px = pts[i * 2];
                const float py = pts[i * 2 + 1];
                sx0 = std::min(sx0, px - ctrlRadius); sy0 = std::min(sy0, py - ctrlRadius);
                sx1 = std::max(sx1, px + ctrlRadius); sy1 = std::max(sy1, py + ctrlRadius);
            }
        }
        const int rx0 = std::max(0, (int) std::floor(sx0) - 2);
        const int ry0 = std::max(0, (int) std::floor(sy0) - 2);
        const int rx1 = std::min(w, (int) std::ceil(sx1) + 2);
        const int ry1 = std::min(h, (int) std::ceil(sy1) + 2);
        const int rw = rx1 - rx0;
        const int rh = ry1 - ry0;
        if (rw < 8 || rh < 8) return;
        cv::Mat mapX(rh, rw, CV_32FC1);
        cv::Mat mapY(rh, rw, CV_32FC1);
        for (int y = 0; y < rh; ++y) {
            float *mx = mapX.ptr<float>(y);
            float *my = mapY.ptr<float>(y);
            for (int x = 0; x < rw; ++x) {
                mx[x] = (float) (x + rx0);
                my[x] = (float) (y + ry0);
            }
        }
        // ⑥ 瘦脸先累计（位移叠加式）：下颌点向中轴平移
        if (slimK > 0.0f && ctrlRadius > 0.0f) {
            for (int i = 0; i < kJawCount; ++i) {
                const float side = std::min(i, kJawCount - 1 - i);
                const float weight = std::sin(static_cast<float>(M_PI) * side / 16.0f);
                if (weight < 0.15f) continue;
                const float px = pts[i * 2];
                const float py = pts[i * 2 + 1];
                const float t = (px - emx) * ux + (py - emy) * uy;
                const float fx = emx + ux * t;
                const float fy = emy + uy * t;
                const float ddx = (fx - px) * slimK * weight;
                const float ddy = (fy - py) * slimK * weight;
                AccumulateLocalShift(mapX, mapY, px, py, ddx, ddy, ctrlRadius, rx0, ry0);
            }
        }
        // ⑤ 大眼后写（支持域内绝对覆盖）——眼部区域不被瘦脸位移涂抹
        AccumulateEyeEnlarge(mapX, mapY, pts, kEyeRingR, 8, eyeK, rx0, ry0);
        AccumulateEyeEnlarge(mapX, mapY, pts, kEyeRingL, 8, eyeK, rx0, ry0);
        // ROI remap → 拷回原图
        // ★ 关键：映射值是【绝对源坐标】（x+rx0 / y+ry0），remap 的源必须是
        //   【整幅图】（输出尺寸跟随映射 rw×rh）。映射在 ROI 边缘恒为恒等
        //   （支撑域并集构造），拷回后与 ROI 外原像素逐像素连续——无接缝
        cv::Mat roi = img(cv::Rect(rx0, ry0, rw, rh));
        cv::Mat warped;
        cv::remap(img, warped, mapX, mapY, cv::INTER_LINEAR, cv::BORDER_REPLICATE);
        warped.copyTo(roi);
    }
}

}  // namespace beauty_ops
