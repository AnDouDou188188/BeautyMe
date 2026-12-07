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

// ★ 在累计变形映射上叠加"局部放大"（大眼）：
//   以眼中心 c、半径 R 内，采样点向中心收缩 q = c + (p-c)*(1 - k*(1-d/R)^2)，
//   k 为放大系数（0~0.45）——中心收缩最多、边缘平滑衰减到 0，无接缝
static void AccumulateEyeEnlarge(cv::Mat &mapX, cv::Mat &mapY,
                                 const float *pts, const int *ringIdx, int ringN,
                                 float strengthK) {
    if (strengthK <= 0.0f) return;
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
    const float R = radius * 1.45f;
    if (R < 2.0f) return;
    const int x0 = std::max(0, (int) std::floor(cx - R));
    const int x1 = std::min(mapX.cols - 1, (int) std::ceil(cx + R));
    const int y0 = std::max(0, (int) std::floor(cy - R));
    const int y1 = std::min(mapX.rows - 1, (int) std::ceil(cy + R));
    const float invR = 1.0f / R;
    for (int y = y0; y <= y1; ++y) {
        float *mx = mapX.ptr<float>(y);
        float *my = mapY.ptr<float>(y);
        for (int x = x0; x <= x1; ++x) {
            const float dx = x - cx;
            const float dy = y - cy;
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
static void AccumulateLocalShift(cv::Mat &mapX, cv::Mat &mapY,
                                 float cx, float cy, float dx, float dy,
                                 float radius) {
    if (radius < 2.0f || (std::fabs(dx) < 0.01f && std::fabs(dy) < 0.01f)) return;
    const int x0 = std::max(0, (int) std::floor(cx - radius));
    const int x1 = std::min(mapX.cols - 1, (int) std::ceil(cx + radius));
    const int y0 = std::max(0, (int) std::floor(cy - radius));
    const int y1 = std::min(mapX.rows - 1, (int) std::ceil(cy + radius));
    const float invR = 1.0f / radius;
    for (int y = y0; y <= y1; ++y) {
        float *mx = mapX.ptr<float>(y);
        float *my = mapY.ptr<float>(y);
        for (int x = x0; x <= x1; ++x) {
            const float ddx = x - cx;
            const float ddy = y - cy;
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

// ★ 单脸美肤+美白：脸部椭圆蒙版（羽化）内双边滤波混合 / 亮度向白收敛
static void SkinSmoothWhitenOneFace(cv::Mat &rgba, const float *pts,
                                    float skinK, float whiteK) {
    if (skinK <= 0.0f && whiteK <= 0.0f) return;
    // 脸部椭圆多边形（脸轮廓闭环 0~32 号点）
    std::vector<cv::Point> oval;
    oval.reserve(kJawCount);
    int minX = rgba.cols, minY = rgba.rows, maxX = 0, maxY = 0;
    for (int i = 0; i < kJawCount; ++i) {
        const int px = (int) (pts[i * 2] + 0.5f);
        const int py = (int) (pts[i * 2 + 1] + 0.5f);
        oval.emplace_back(px, py);
        minX = std::min(minX, px); maxX = std::max(maxX, px);
        minY = std::min(minY, py); maxY = std::max(maxY, py);
    }
    const int pad = 16;
    const int rx0 = std::max(0, minX - pad);
    const int ry0 = std::max(0, minY - pad);
    const int rx1 = std::min(rgba.cols, maxX + pad);
    const int ry1 = std::min(rgba.rows, maxY + pad);
    const int rw = rx1 - rx0;
    const int rh = ry1 - ry0;
    if (rw < 8 || rh < 8) return;

    // 蒙版：脸轮廓多边形填充（手动光栅化）+ 高斯羽化（边缘无硬接缝）
    cv::Mat mask(rh, rw, CV_8UC1, cv::Scalar(0));
    FillPolygonMask(mask, oval, rx0, ry0);
    cv::GaussianBlur(mask, mask, cv::Size(0, 0), rw / 18.0);

    // ROI 双边滤波（美肤：边缘保持去噪）
    // ★ bilateralFilter 仅支持 CV_8UC1/CV_8UC3（传 CV_8UC4 会 CV_Assert 失败抛
    //   cv::Exception，相机回调线程上未捕获直接 SIGABRT）——先去 A 通道滤波，
    //   结果按强度混回，原 A 通道保留
    cv::Mat roi = rgba(cv::Rect(rx0, ry0, rw, rh)).clone();
    if (skinK > 0.0f) {
        cv::Mat rgb;
        cv::cvtColor(roi, rgb, cv::COLOR_BGRA2BGR);
        cv::Mat smooth;
        cv::bilateralFilter(rgb, smooth, 9, 60.0, 60.0);
        const float keep = 1.0f - skinK;
        for (int y = 0; y < rh; ++y) {
            const uint8_t *srow = smooth.ptr<uint8_t>(y);
            uint8_t *prow = roi.ptr<uint8_t>(y);
            for (int x = 0; x < rw; ++x) {
                uint8_t *px = prow + x * 4;
                const uint8_t *sx = srow + x * 3;
                for (int c = 0; c < 3; ++c) {
                    px[c] = (uint8_t) (px[c] * keep + sx[c] * skinK + 0.5f);
                }
            }
        }
    }
    // 美白：亮度向 255 收敛（蒙版内、保 A 通道）
    if (whiteK > 0.0f) {
        for (int y = 0; y < rh; ++y) {
            const uint8_t *mrow = mask.ptr<uint8_t>(y);
            uint8_t *prow = roi.ptr<uint8_t>(y);
            for (int x = 0; x < rw; ++x) {
                const float ma = (mrow[x] / 255.0f) * whiteK;
                if (ma <= 0.001f) continue;
                uint8_t *px = prow + x * 4;
                for (int c = 0; c < 3; ++c) {
                    const float v = px[c];
                    px[c] = (uint8_t) (v + (255.0f - v) * ma + 0.5f);
                }
            }
        }
    }
    // 蒙版混合回原图：逐像素 dst = roi*mask + orig*(1-mask)（A 通道保留）
    cv::Mat orig = rgba(cv::Rect(rx0, ry0, rw, rh)).clone();
    for (int y = 0; y < rh; ++y) {
        const uint8_t *mrow = mask.ptr<uint8_t>(y);
        const uint8_t *srow = roi.ptr<uint8_t>(y);
        const uint8_t *orow = orig.ptr<uint8_t>(y);
        uint8_t *drow = rgba.ptr<uint8_t>(y + ry0) + rx0 * 4;
        for (int x = 0; x < rw; ++x) {
            const float a = mrow[x] / 255.0f;
            const uint8_t *sp = srow + x * 4;
            const uint8_t *op = orow + x * 4;
            uint8_t *dp = drow + x * 4;
            for (int c = 0; c < 3; ++c) {
                dp[c] = (uint8_t) (sp[c] * a + op[c] * (1.0f - a) + 0.5f);
            }
            dp[3] = op[3];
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

// ★ ApplyFaceRgba：单脸全套美颜（美肤→美白→大眼+瘦脸 ROI remap）。
//   变形映射限定在脸部包围盒 ROI（含余量），映射值用绝对源坐标，
//   remap 结果拷回原图——避免全帧 float 映射（1080p 约 20MB/帧），
//   实时路径（管线每帧）毫秒级开销
void ApplyFaceRgba(uint8_t *rgba, int w, int h, const float *pts,
                   float skin, float eye, float slim, float white) {
    if (!rgba || w < 8 || h < 8 || !pts) return;
    const float skinK = skin * 0.01f;
    const float eyeK = eye * 0.01f * 0.45f;
    const float slimK = slim * 0.01f;
    const float whiteK = white * 0.01f * 0.35f;
    if (skinK <= 0.0f && eyeK <= 0.0f && slimK <= 0.0f && whiteK <= 0.0f) return;
    if (!BeautyPtsValid(pts)) return;

    cv::Mat img(h, w, CV_8UC4, rgba);

    // ③④ 美肤 + 美白（蒙版内）
    if (skinK > 0.0f || whiteK > 0.0f) {
        SkinSmoothWhitenOneFace(img, pts, skinK, whiteK);
    }

    // ⑤⑥ 大眼 + 瘦脸：脸部包围盒 ROI 上的累计 remap 映射
    if (eyeK > 0.0f || slimK > 0.0f) {
        int minX = w, minY = h, maxX = 0, maxY = 0;
        for (int i = 0; i < kJawCount; ++i) {
            const int px = (int) (pts[i * 2] + 0.5f);
            const int py = (int) (pts[i * 2 + 1] + 0.5f);
            minX = std::min(minX, px); maxX = std::max(maxX, px);
            minY = std::min(minY, py); maxY = std::max(maxY, py);
        }
        const int pad = 28;
        const int rx0 = std::max(0, minX - pad);
        const int ry0 = std::max(0, minY - pad);
        const int rx1 = std::min(w, maxX + pad);
        const int ry1 = std::min(h, maxY + pad);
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
        // ⑤ 大眼（左右眼环形关键点）
        AccumulateEyeEnlarge(mapX, mapY, pts, kEyeRingR, 8, eyeK);
        AccumulateEyeEnlarge(mapX, mapY, pts, kEyeRingL, 8, eyeK);
        // ⑥ 瘦脸：脸部中轴 = 眼中点 → 下巴；下颌点向中轴平移
        if (slimK > 0.0f) {
            const float emx = (pts[35 * 2] + pts[93 * 2]) * 0.5f;
            const float emy = (pts[35 * 2 + 1] + pts[93 * 2 + 1]) * 0.5f;
            const float chx = pts[kJawChinIdx * 2];
            const float chy = pts[kJawChinIdx * 2 + 1];
            const float ax = chx - emx;
            const float ay = chy - emy;
            const float aLen = std::sqrt(ax * ax + ay * ay);
            if (aLen > 4.0f) {
                const float ux = ax / aLen;
                const float uy = ay / aLen;
                float maxDist = 0.0f;
                for (int i = 0; i < kJawCount; ++i) {
                    const float px = pts[i * 2] - emx;
                    const float py = pts[i * 2 + 1] - emy;
                    const float dist = std::fabs(px * uy - py * ux);
                    maxDist = std::max(maxDist, dist);
                }
                const float ctrlRadius = maxDist * 0.9f;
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
                    AccumulateLocalShift(mapX, mapY, px, py, ddx, ddy, ctrlRadius);
                }
            }
        }
        // ROI remap（映射值为绝对源坐标）→ 拷回原图
        cv::Mat roi = img(cv::Rect(rx0, ry0, rw, rh));
        cv::Mat warped;
        cv::remap(roi, warped, mapX, mapY, cv::INTER_LINEAR, cv::BORDER_REPLICATE);
        warped.copyTo(roi);
    }
}

}  // namespace beauty_ops
