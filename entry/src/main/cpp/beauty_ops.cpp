// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ beauty_ops —— 自研 AI 美颜算子实现（接口见 beauty_ops.h）                    ║
// ╠═══════════════════════════════════════════════════════════════════════════╣
// ║ 【文件职责】两代美颜算子（BeautyMe 共享层）：                                ║
// ║   ① ApplyFaceRgba：滑条美颜（美肤/美白/大眼/瘦脸），实时预览 + 拍照共用     ║
// ║   ② ApplyIdealFaceRgba：满分挑战核心——自然级几何微调（对称化 + 五官比例  ║
// ║      校准，相对原始点累计限幅）+ 肤质完美化（纹理/亮度归一）               ║
// ╚═══════════════════════════════════════════════════════════════════════════╝
#include "beauty_ops.h"

#include <opencv2/core.hpp>
#include <opencv2/imgproc.hpp>

#include <algorithm>
#include <cmath>
#include <vector>

namespace beauty_ops {

// ───────── 关键点索引表（与 yuv_pipeline.cpp 离线实证表一致） ─────────
static const int kEyeRingR[] = {35, 41, 40, 42, 39, 37, 33, 36};   // 右眼环
static const int kEyeRingL[] = {93, 96, 94, 95, 89, 90, 87, 91};   // 左眼环
// ★ 下巴修正：0 号点是下巴（脸轮廓周长序的中点，FaceNet 评分中轴/三庭均以 0
//   为下巴锚）。旧值 16 实为右侧下颌中段点——瘦脸轴向错位、额头拱引用错点
static const int kJawChinIdx = 0;
static const int kJawCount = 33;                                    // 脸轮廓点 0~32

// ★ 脸轮廓周长序（与 yuv_pipeline.cpp kFaceOval 一致）：右太阳穴(1)沿脸沿一圈。
//   蒙版多边形必须按此序连点——按索引原始序 0,1,2,… 连线会在脸沿上拉出锯齿
//   星形（旧版蒙版缺角+边缘锯齿的根因）
static const int kOvalOrder[kJawCount] = {
    1, 9, 10, 11, 12, 13, 14, 15, 16, 2, 3, 4, 5, 6, 7, 8,
    0, 24, 23, 22, 21, 20, 19, 18, 32, 31, 30, 29, 28, 27, 26, 25, 17
};

// ★ 几何镜像点对：从 kOvalOrder 周长序逐一推导（距太阳穴同序号的点左右对称）。
//   脸沿：右太阳穴→下巴序 [1,9..16,2..8] ↔ 左太阳穴→下巴序 [17,25..32,18..24]
static const int kMirrorOval[][2] = {
    {1, 17}, {9, 25}, {10, 26}, {11, 27}, {12, 28}, {13, 29}, {14, 30},
    {15, 31}, {16, 32}, {2, 18}, {3, 19}, {4, 20}, {5, 21}, {6, 22},
    {7, 23}, {8, 24}
};
// 眼：左右眼环同位配对 + 瞳孔 34/88 + 未入环点 38/92
static const int kMirrorEye[][2] = {
    {35, 93}, {41, 96}, {40, 94}, {42, 95}, {39, 89}, {37, 90},
    {33, 87}, {36, 91}, {38, 92}, {34, 88}
};
// 眉：下沿 5 点同位（43..47 ↔ 97..101 反序）+ 上沿 4 点同位
static const int kMirrorBrow[][2] = {
    {43, 101}, {44, 100}, {45, 99}, {47, 98}, {46, 97},
    {48, 105}, {49, 104}, {51, 103}, {50, 102}
};
// 鼻：鼻翼环同位；78/79/80 鼻基线与 72/73/74/86 鼻梁为中线点（投影到中轴）
static const int kMirrorNose[][2] = {
    {75, 85}, {76, 84}, {77, 83}
};

// ───────── 基础工具 ─────────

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

// ★ Smoothstep：区间 [a,b] 上的平滑阶跃（0→1），端点连续可导
static float Smoothstep01(float a, float b, float x) {
    if (x <= a) return 0.0f;
    if (x >= b) return 1.0f;
    const float t = (x - a) / (b - a);
    return t * t * (3.0f - 2.0f * t);
}

// ★ 瘦脸：单一平滑"横向收缩场"（取代旧版逐下颌点平移叠加）。
//   每像素只算【一个】位移：f = slimK · profile(t) · env(e)，
//   采样点沿垂轴向外推 (1+f) 倍（内容向中轴收缩 1/(1+f)）：
//     t——沿轴参数（眼中点 0 → 下巴 1，按轴长归一）：profile 在
//         [0.05,0.35] 升（眼鼻区恒 0 不动）、[0.95,1.25] 降（下巴/
//         颈部过渡），只收下颌两侧；
//     e——垂轴偏距（带符号，按半脸宽 W 归一）：env 在 [0.85W,1.25W]
//         衰减到 0（背景不拖拽）；位移 ∝ e，中轴处自然为 0。
//   全场无叠加、无控制点密度依赖，边界处 f→0 与恒等映射无缝衔接
static void AccumulateSlimField(cv::Mat &mapX, cv::Mat &mapY,
                                float slimK,
                                float emx, float emy, float ux, float uy,
                                float aLen, float halfW, int ox, int oy) {
    if (slimK <= 0.0f || aLen < 16.0f || halfW < 16.0f) return;
    const float invW = 1.0f / halfW;
    const float latMax = halfW * 1.25f;
    const float tLo = -0.30f * aLen;
    const float tHi = 1.30f * aLen;
    for (int y = 0; y < mapX.rows; ++y) {
        float *mx = mapX.ptr<float>(y);
        float *my = mapY.ptr<float>(y);
        const float rely = (float) (y + oy) - emy;
        for (int x = 0; x < mapX.cols; ++x) {
            const float relx = (float) (x + ox) - emx;
            const float t = relx * ux + rely * uy;
            if (t <= tLo || t >= tHi) continue;
            const float e = relx * uy - rely * ux;
            const float ae = std::fabs(e);
            if (ae >= latMax) continue;
            const float tn = t / aLen;
            const float profile = Smoothstep01(0.05f, 0.35f, tn) *
                                  (1.0f - Smoothstep01(0.95f, 1.25f, tn));
            if (profile <= 0.0f) continue;
            const float env = 1.0f - Smoothstep01(0.85f, 1.25f, ae * invW);
            const float f = slimK * profile * env;
            if (f <= 0.0005f) continue;
            // 采样点 = 中轴投影 + 垂轴分量 × (1+f)（内容向中轴收缩）
            const float s = 1.0f + f;
            mx[x] = emx + ux * t + uy * e * s;
            my[x] = emy + uy * t - ux * e * s;
        }
    }
}

// ★ 手动多边形填充（偶奇规则逐像素判定）：
//   不用 cv::fillPoly——它所在的 drawing.cpp.o 同时含 drawFrameAxes，
//   会引入 cv::projectPoints（calib3d，本工程未裁剪该库导致链接失败）；
//   人脸 ROI 区域小（脸包围盒），逐像素 × 36 边实测毫秒级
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

// ───────── 脸部蒙版（周长序多边形 + 太阳穴额头拱） ─────────

// ★ BuildFaceOvalPoly：脸轮廓多边形（含额头拱补全）。
//   ① 轮廓按 kOvalOrder 周长序连点（非索引原始序——原始序在脸沿上拉锯齿）；
//   ② 额头拱：太阳穴是 1/17 号点（约眉骨高度），多边形直接闭环会把额头整个
//      排除在美颜外（"美颜只覆盖半张脸、额头留生硬分界"的观感根源）——
//      沿脸高 H（下巴 0 → 太阳穴平均高度）向上外扩拱形（顶点 0.58H）盖住
//      额头，发际线附近交给高斯羽化自然过渡
static void BuildFaceOvalPoly(const float *pts, std::vector<cv::Point> &oval,
                              int *minX, int *minY, int *maxX, int *maxY) {
    oval.clear();
    oval.reserve(kJawCount + 3);
    *minX = INT_MAX;
    *minY = INT_MAX;
    *maxX = INT_MIN;
    *maxY = INT_MIN;
    for (int i = 0; i < kJawCount; ++i) {
        const int idx = kOvalOrder[i];
        const int px = (int) (pts[idx * 2] + 0.5f);
        const int py = (int) (pts[idx * 2 + 1] + 0.5f);
        oval.emplace_back(px, py);
        *minX = std::min(*minX, px);
        *maxX = std::max(*maxX, px);
        *minY = std::min(*minY, py);
        *maxY = std::max(*maxY, py);
    }
    // 额头拱：从左太阳穴(17)一侧跨到右太阳穴(1)一侧（多边形在 17 处接拱）
    const float tAx = pts[1 * 2];
    const float tAy = pts[1 * 2 + 1];
    const float tBx = pts[17 * 2];
    const float tBy = pts[17 * 2 + 1];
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
        *minX = std::min(*minX, std::min(e1x, std::min(e2x, e3x)));
        *maxX = std::max(*maxX, std::max(e1x, std::max(e2x, e3x)));
        *minY = std::min(*minY, std::min(e1y, std::min(e2y, e3y)));
        *maxY = std::max(*maxY, std::max(e1y, std::max(e2y, e3y)));
    }
}

// ★ BuildFaceMask：脸部羽化蒙版（ROI + 全 ROI 尺寸 0~255 蒙版）。
//   多边形在 1/S 降采样上填充再放大（成本 1/S²）+ 挖眼洞（可选）+ 高斯羽化。
//   carveEyes：磨皮/美白传 true（眼保持清晰）；变形包络传 false（变形必须
//   带着眼周内容一起动，眼环锚点在包络内才不被撕裂）
static bool BuildFaceMask(const cv::Mat &rgba, const float *pts, bool carveEyes,
                          bool includeNeck, cv::Rect &roiOut, cv::Mat &maskOut) {
    std::vector<cv::Point> oval;
    int minX = 0, minY = 0, maxX = 0, maxY = 0;
    BuildFaceOvalPoly(pts, oval, &minX, &minY, &maxX, &maxY);
    // ★ 颈部延伸：整脸美颜必须含脖子，否则下颌处出现生硬分界。
    //   以脸宽/脸高为尺度，在下巴下方补一个椭圆（锁骨上方截止），
    //   池化进同一条羽化蒙版。仅磨皮/美白启用；几何变形不启用（不拉脖子）。
    int neckCx = 0, neckCy = 0, neckRx = 0, neckRy = 0;
    if (includeNeck) {
        const float chinX = pts[kJawChinIdx * 2];
        const float chinY = pts[kJawChinIdx * 2 + 1];
        const float templeY = (pts[1 * 2 + 1] + pts[17 * 2 + 1]) * 0.5f;
        const float faceH = chinY - templeY;
        if (faceH > 8.0f && std::isfinite(faceH) && std::isfinite(chinX)) {
            neckRx = (int) ((maxX - minX) * 0.42f);
            neckRy = (int) (faceH * 0.26f);
            neckCx = (int) chinX;
            neckCy = (int) (chinY + faceH * 0.15f);
            minX = std::min(minX, neckCx - neckRx);
            maxX = std::max(maxX, neckCx + neckRx);
            maxY = std::min(rgba.rows - 1, std::max(maxY, neckCy + neckRy));
        }
    }
    const int pad = 16;
    const int rx0 = std::max(0, minX - pad);
    const int ry0 = std::max(0, minY - pad);
    const int rx1 = std::min(rgba.cols, maxX + pad);
    const int ry1 = std::min(rgba.rows, maxY + pad);
    const int rw = rx1 - rx0;
    const int rh = ry1 - ry0;
    if (rw < 16 || rh < 16) return false;
    // 降采样倍率（小脸自动降档，蒙版最小 8px）
    int S = 4;
    while (S > 1 && rw / S < 8) S /= 2;
    const int sw = rw / S;
    const int sh = rh / S;
    cv::Mat smallMask(sh, sw, CV_8UC1, cv::Scalar(0));
    std::vector<cv::Point> ovalS;
    ovalS.reserve(oval.size());
    for (size_t i = 0; i < oval.size(); ++i) {
        ovalS.emplace_back((int) ((oval[i].x - rx0) / S),
                           (int) ((oval[i].y - ry0) / S));
    }
    FillPolygonMask(smallMask, ovalS, 0, 0);
    if (neckRx > 0 && neckRy > 0) {
        // 手写椭圆填充（避免 cv::ellipse 拉入 imgproc drawing.o 的 calib3d 依赖）
        const int ecx = (neckCx - rx0) / S;
        const int ecy = (neckCy - ry0) / S;
        const int erx = std::max(1, neckRx / S);
        const int ery = std::max(1, neckRy / S);
        const int ey0 = std::max(0, ecy - ery);
        const int ey1 = std::min(smallMask.rows - 1, ecy + ery);
        for (int ey = ey0; ey <= ey1; ++ey) {
            const float ny = (float) (ey - ecy) / (float) ery;
            const float k = 1.0f - ny * ny;
            if (k <= 0.0f) continue;
            const int half = (int) (erx * std::sqrt(k));
            const int ex0 = std::max(0, ecx - half);
            const int ex1 = std::min(smallMask.cols - 1, ecx + half);
            uint8_t *mrow = smallMask.ptr<uint8_t>(ey);
            for (int ex = ex0; ex <= ex1; ++ex) mrow[ex] = 255;
        }
    }
    if (carveEyes) {
        CarveEyeHole(smallMask, pts, kEyeRingR, 8, rx0, ry0, S);
        CarveEyeHole(smallMask, pts, kEyeRingL, 8, rx0, ry0, S);
    }
    cv::GaussianBlur(smallMask, smallMask, cv::Size(0, 0), std::max(1.0, sw / 12.0));
    cv::resize(smallMask, maskOut, cv::Size(rw, rh), 0, 0, cv::INTER_LINEAR);
    roiOut = cv::Rect(rx0, ry0, rw, rh);
    return true;
}

// ★ 引导滤波（Guided Filter）——移动端顶级磨皮基线算法：
//   以亮度图为引导，局部线性模型 a·I+b，O(N) 盒滤波实现；
//   比双边滤波更平滑、无梯度反转，能抹平痘印/细纹的同时保住五官边缘。
//   guide/src 均为 CV_32FC1 同尺寸；r = 邻域半径，eps = 平滑强度阈值。
static void GuidedFilter(const cv::Mat &guide, const cv::Mat &src, cv::Mat &dst,
                         int r, double eps) {
    cv::Mat meanI, meanP, corrI, corrIP;
    const cv::Size k(2 * r + 1, 2 * r + 1);
    cv::blur(guide, meanI, k, cv::Point(-1, -1), cv::BORDER_REFLECT);
    cv::blur(src, meanP, k, cv::Point(-1, -1), cv::BORDER_REFLECT);
    cv::Mat ii;
    cv::multiply(guide, guide, ii);
    cv::blur(ii, corrI, k, cv::Point(-1, -1), cv::BORDER_REFLECT);
    cv::Mat ip;
    cv::multiply(guide, src, ip);
    cv::blur(ip, corrIP, k, cv::Point(-1, -1), cv::BORDER_REFLECT);
    cv::Mat varI = corrI - meanI.mul(meanI);
    cv::Mat covIP = corrIP - meanI.mul(meanP);
    cv::Mat a, b;
    cv::divide(covIP, varI + eps, a);
    b = meanP - a.mul(meanI);
    cv::Mat meanA, meanB;
    cv::blur(a, meanA, k, cv::Point(-1, -1), cv::BORDER_REFLECT);
    cv::blur(b, meanB, k, cv::Point(-1, -1), cv::BORDER_REFLECT);
    dst = meanA.mul(guide) + meanB;
}

// ★ 单脸美肤+美白（性能与画质重写）：
//   蒙版（周长序脸多边形 + 太阳穴额头拱、挖掉双眼）共享 BuildFaceMask；
//   磨皮走"降采样 → d=9 小核双边 → 放大"快路径——全尺寸大核双边（d=31）
//   在大脸上单帧数百毫秒是实时卡顿根源，本路径快 1~2 个数量级且
//   9px@1/4 尺度 ≈ 36px@全尺寸，覆盖毛孔级纹理足够；
//   最后单遍原地合成磨皮+美白（无中间 ROI 克贝）
static void SkinSmoothWhitenOneFace(cv::Mat &rgba, const float *pts,
                                    float skinK, float whiteK) {
    if (skinK <= 0.0f && whiteK <= 0.0f) return;
    cv::Rect roi;
    cv::Mat mask;
    if (!BuildFaceMask(rgba, pts, true, false, roi, mask)) return;
    const int rw = roi.width;
    const int rh = roi.height;

    // 磨皮快路径：ROI 的 RGB 降采样 → 小核双边 → 放大回原尺寸
    // ★ bilateralFilter 仅支持 CV_8UC1/CV_8UC3（CV_8UC4 会 CV_Assert 抛
    //   cv::Exception，相机回调线程未捕获直接 SIGABRT）——必须转 BGR 送滤
    cv::Mat smoothFull;
    cv::Mat origRgb;
    if (skinK > 0.0f) {
        cv::cvtColor(rgba(roi), origRgb, cv::COLOR_BGRA2BGR);
        // 半分辨率引导滤波（边缘保持 + 高效）：先降采样，再以亮度为引导
        // 对各通道做 guided filter，最后放大。半分辨率下 r=8 等效全尺寸 16px，
        // 能覆盖痘印/毛孔尺度，同时保留鼻翼、唇缘、眼眶等结构边缘。
        const int hw = std::max(8, rw / 2);
        const int hh = std::max(8, rh / 2);
        cv::Mat small;
        cv::resize(origRgb, small, cv::Size(hw, hh), 0, 0, cv::INTER_AREA);
        cv::Mat gray;
        cv::cvtColor(small, gray, cv::COLOR_BGR2GRAY);
        gray.convertTo(gray, CV_32FC1);
        cv::Mat chans[3];
        cv::split(small, chans);
        cv::Mat outChans[3];
        for (int c = 0; c < 3; ++c) {
            cv::Mat f;
            chans[c].convertTo(f, CV_32FC1);
            // ① 大半径强平滑：抹平痘印、色斑、粗糙肤色
            cv::Mat pass1;
            GuidedFilter(gray, f, pass1, 11, 380.0);
            // ② 小半径二次引导：消除一次滤波残留的块状/阶梯感（PS 多次表面模糊）
            GuidedFilter(gray, pass1, outChans[c], 5, 160.0);
            outChans[c].convertTo(outChans[c], CV_8UC1);
        }
        cv::Mat smoothSmall;
        cv::merge(outChans, 3, smoothSmall);
        cv::resize(smoothSmall, smoothFull, cv::Size(rw, rh), 0, 0, cv::INTER_LINEAR);
    }

    // 单遍原地合成：磨皮 + 纹理保留 + 美白（蒙版内，A 通道保留）
    //   ★ 频率分离（Photoshop 修肤思路）：base = 引导滤波平滑，detail = 原图 − base；
    //     重建 = base + 0.12·detail —— 瑕疵/色斑几乎抹平，仅留 12% 高频纹理
    //     防止塑料感（PS 磨皮通常保留 10~15% 纹理）。再按强度 ks 与原图插值。
    for (int y = 0; y < rh; ++y) {
        const uint8_t *mrow = mask.ptr<uint8_t>(y);
        const uint8_t *srow = skinK > 0.0f ? smoothFull.ptr<uint8_t>(y) : nullptr;
        const uint8_t *orow = skinK > 0.0f ? origRgb.ptr<uint8_t>(y) : nullptr;
        uint8_t *drow = rgba.ptr<uint8_t>(y + roi.y) + roi.x * 4;
        for (int x = 0; x < rw; ++x) {
            const float a = mrow[x] / 255.0f;
            if (a < 0.004f) continue;
            const float ks = skinK * a;
            const float kw = whiteK * a;
            uint8_t *px = drow + x * 4;
            const uint8_t *sx = srow ? srow + x * 3 : nullptr;
            const uint8_t *ox = orow ? orow + x * 3 : nullptr;
            for (int c = 0; c < 3; ++c) {
                float v = px[c];
                if (sx != nullptr && ox != nullptr) {
                    const float base = sx[c];
                    const float detail = (float) ox[c] - base;
                    const float rebuilt = base + 0.12f * detail;
                    v = v * (1.0f - ks) + rebuilt * ks;
                }
                if (kw > 0.0f) v = v + (255.0f - v) * kw;
                px[c] = (uint8_t) (v + 0.5f < 0.0f ? 0.0f : (v + 0.5f > 255.0f ? 255.0f : v + 0.5f));
            }
        }
    }
}

// ★ BeautyPtsValid：滑条美颜所需关键点（轮廓 + 左右眼环）全部有限才可用。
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

// ★ ApplyFaceRgba：单脸全套美颜（光滑 → 大眼 + 瘦脸 ROI remap）。
//   美白已移除（white 参数保留仅为 ABI 兼容，内部恒为 0）。
//   变形映射 ROI = 所有位移场支撑域并集（边缘恒等，拷回无缝），
//   映射值用绝对源坐标，remap 源为整幅图，结果拷回原图——
//   实时路径（管线每帧）毫秒级开销
void ApplyFaceRgba(uint8_t *rgba, int w, int h, const float *pts,
                   float skin, float eye, float slim, float white) {
    if (!rgba || w < 8 || h < 8 || !pts) return;
    (void) white;
    const float skinK = skin * 0.01f;
    // ★ 强度标定（对标华为相机自然档位）：
    //   大眼 0.24——中心采样最多收缩 24%（视觉约 ×1.3），符合"眼睛自然变大"
    //   审美区间；再大则卡通化、破坏眼宽比。
    //   瘦脸 0.14——横向收缩上限 14%（滑条 100 时），保留个人脸型特征，
    //   避免网红锥子脸。
    const float eyeK = eye * 0.01f * 0.24f;
    const float slimK = slim * 0.01f * 0.14f;
    const float whiteK = 0.0f;
    if (skinK <= 0.0f && eyeK <= 0.0f && slimK <= 0.0f) return;
    if (!BeautyPtsValid(pts)) return;

    cv::Mat img(h, w, CV_8UC4, rgba);

    // ③ 皮肤光滑（蒙版内，导引滤波 + 纹理保留）
    if (skinK > 0.0f) {
        SkinSmoothWhitenOneFace(img, pts, skinK, 0.0f);
    }

    // ⑤⑥ 大眼 + 瘦脸：累计 remap 映射，映射值用绝对源坐标
    if (eyeK > 0.0f || slimK > 0.0f) {
        // ── 瘦脸场参数：中轴（内眼角中点 → 下巴）与半脸宽 ──
        float emx = 0.0f, emy = 0.0f, ux = 0.0f, uy = 0.0f;
        float axisLen = 0.0f, halfW = 0.0f;
        if (slimK > 0.0f) {
            emx = (pts[35 * 2] + pts[93 * 2]) * 0.5f;
            emy = (pts[35 * 2 + 1] + pts[93 * 2 + 1]) * 0.5f;
            const float chx = pts[kJawChinIdx * 2];
            const float chy = pts[kJawChinIdx * 2 + 1];
            const float ax = chx - emx;
            const float ay = chy - emy;
            axisLen = std::sqrt(ax * ax + ay * ay);
            if (axisLen > 4.0f) {
                ux = ax / axisLen;
                uy = ay / axisLen;
                for (int i = 0; i < kJawCount; ++i) {
                    const float px = pts[i * 2] - emx;
                    const float py = pts[i * 2 + 1] - emy;
                    halfW = std::max(halfW, std::fabs(px * uy - py * ux));
                }
            }
        }
        // ★ 映射 ROI = 所有位移场支撑域的并集（+2px 余量）：
        //   映射在 ROI 边缘恒为恒等，remap 结果拷回原图才无缝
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
        if (slimK > 0.0f && halfW > 0.0f) {
            // 瘦脸支撑域：旋转矩形四角（沿轴 [-0.3,1.3]×轴长，垂轴 ±1.25×半脸宽）
            const float tLo = -0.30f * axisLen;
            const float tHi = 1.30f * axisLen;
            const float lat = halfW * 1.25f;
            const float cs[4][2] = {
                {emx + ux * tLo + uy * lat, emy + uy * tLo - ux * lat},
                {emx + ux * tLo - uy * lat, emy + uy * tLo + ux * lat},
                {emx + ux * tHi + uy * lat, emy + uy * tHi - ux * lat},
                {emx + ux * tHi - uy * lat, emy + uy * tHi + ux * lat}};
            for (int c = 0; c < 4; ++c) {
                sx0 = std::min(sx0, cs[c][0]); sy0 = std::min(sy0, cs[c][1]);
                sx1 = std::max(sx1, cs[c][0]); sy1 = std::max(sy1, cs[c][1]);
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
        // ⑥ 瘦脸：单一横向收缩场（每像素唯一位移、无叠加，先于大眼写入）
        if (slimK > 0.0f && halfW > 0.0f) {
            AccumulateSlimField(mapX, mapY, slimK, emx, emy, ux, uy,
                                axisLen, halfW, rx0, ry0);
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

// ═══════════════════════ 全脸理想重塑（满分挑战） ═══════════════════════

// ★ IdealPtsValid：理想重塑所需核心点位（轮廓 + 双眼 + 鼻 + 嘴）全部有限。
//   眉（43..51/97..105）允许 NaN——刘海遮挡时跳过眉调整（评分对眉缺失有回退）
static bool IdealPtsValid(const float *pts) {
    for (int i = 0; i < kJawCount; ++i) {
        const int idx = kOvalOrder[i];
        if (!std::isfinite(pts[idx * 2]) || !std::isfinite(pts[idx * 2 + 1])) return false;
    }
    for (int i = 33; i <= 42; ++i) {
        if (!std::isfinite(pts[i * 2]) || !std::isfinite(pts[i * 2 + 1])) return false;
    }
    for (int i = 52; i <= 71; ++i) {
        if (!std::isfinite(pts[i * 2]) || !std::isfinite(pts[i * 2 + 1])) return false;
    }
    for (int i = 72; i <= 86; ++i) {
        if (!std::isfinite(pts[i * 2]) || !std::isfinite(pts[i * 2 + 1])) return false;
    }
    for (int i = 87; i <= 96; ++i) {
        if (!std::isfinite(pts[i * 2]) || !std::isfinite(pts[i * 2 + 1])) return false;
    }
    return true;
}

// ★ SymmetrizePass：单轮对称化（原地）。
//   中轴 = 瞳孔(34/88)中点 → 下巴(0)（与 FaceNet faceBeautyScore 完全一致）；
//   镜像点对取"反射与对侧点平均"的共识位置（双侧同时向对称靠拢）；
//   中线点（下巴/上唇中/鼻基线/鼻梁）直接投影到中轴上。
//   调用两轮：第一轮后中轴随点位更新重算，第二轮精修收敛
static void SymmetrizePass(float *p) {
    const float mx = (p[34 * 2] + p[88 * 2]) * 0.5f;
    const float my = (p[34 * 2 + 1] + p[88 * 2 + 1]) * 0.5f;
    float ax = p[0] - mx;
    float ay = p[1] - my;
    const float alen = std::sqrt(ax * ax + ay * ay);
    if (!(alen >= 1.0f)) return;
    ax /= alen;
    ay /= alen;
    // 中轴反射：轴向投影不变，垂轴偏距取反
    auto reflect = [&](float px, float py, float *rx, float *ry) {
        const float dx = px - mx, dy = py - my;
        const float t = dx * ax + dy * ay;
        const float e = dx * ay - dy * ax;
        *rx = mx + ax * t - ay * e;
        *ry = my + ay * t + ax * e;
    };
    auto symPair = [&](int a, int b) {
        if (!std::isfinite(p[a * 2]) || !std::isfinite(p[b * 2])) return;
        float arx = 0.0f, ary = 0.0f;
        reflect(p[a * 2], p[a * 2 + 1], &arx, &ary);
        // b 侧共识 = (a 的反射 + b) / 2；a 侧 = 共识再反射回去
        const float bx = (arx + p[b * 2]) * 0.5f;
        const float by = (ary + p[b * 2 + 1]) * 0.5f;
        float nax = 0.0f, nay = 0.0f;
        reflect(bx, by, &nax, &nay);
        p[a * 2] = nax;
        p[a * 2 + 1] = nay;
        p[b * 2] = bx;
        p[b * 2 + 1] = by;
    };
    auto projAxis = [&](int i) {
        if (!std::isfinite(p[i * 2])) return;
        const float dx = p[i * 2] - mx, dy = p[i * 2 + 1] - my;
        const float t = dx * ax + dy * ay;
        p[i * 2] = mx + ax * t;
        p[i * 2 + 1] = my + ay * t;
    };
    for (const auto &pr : kMirrorOval) symPair(pr[0], pr[1]);
    for (const auto &pr : kMirrorEye) symPair(pr[0], pr[1]);
    for (const auto &pr : kMirrorBrow) symPair(pr[0], pr[1]);
    for (const auto &pr : kMirrorNose) symPair(pr[0], pr[1]);
    symPair(52, 61);   // 嘴角
    projAxis(0);       // 下巴
    projAxis(53);      // 上唇中
    projAxis(78);      // 鼻基线（评分三庭锚点）
    projAxis(79);
    projAxis(80);
    projAxis(81);
    projAxis(82);
    projAxis(72);      // 鼻梁
    projAxis(73);
    projAxis(74);
    projAxis(86);
}

// ★ GeometricAdjust：五官比例校准（对称化之后执行，公式与 FaceNet 评分
//   逐项镜像——校准的就是评分的度量，保证分项逼近满分）：
//   ① 眼形：眼宽比 → 0.46（各眼关于瞳孔等比缩放，瞳距不变）
//   ② 眉形：眉眼距 → 0.28（整条眉纵向平移，双侧独立，±0.22d 限幅）
//   ③ 鼻形：鼻宽比 → 0.58（鼻点沿鼻翼轴横向缩放，纵坐标不动）
//   ④ 三庭：(眼中线→鼻基线)/(鼻基线→下巴) → 0.74（鼻各点按"眼中线→鼻基线"
//      插值系数纵向平移，近眼不动、鼻基线满幅——鼻梁平滑跟随不折角）
//   ⑤ 嘴形：嘴宽比 → 0.75（嘴点沿嘴角轴横向缩放）
static void GeometricAdjust(float *p) {
    const float rex = p[34 * 2], rey = p[34 * 2 + 1];
    const float lex = p[88 * 2], ley = p[88 * 2 + 1];
    const float d = std::sqrt((lex - rex) * (lex - rex) + (ley - rey) * (ley - rey));
    if (!(d >= 8.0f)) return;
    // ① 眼形：眼宽比 → 0.46
    {
        const float eyeW = (std::sqrt((p[39 * 2] - p[35 * 2]) * (p[39 * 2] - p[35 * 2]) +
                                      (p[39 * 2 + 1] - p[35 * 2 + 1]) * (p[39 * 2 + 1] - p[35 * 2 + 1])) +
                            std::sqrt((p[93 * 2] - p[89 * 2]) * (p[93 * 2] - p[89 * 2]) +
                                      (p[93 * 2 + 1] - p[89 * 2 + 1]) * (p[93 * 2 + 1] - p[89 * 2 + 1]))) * 0.5f;
        if (eyeW >= 2.0f) {
            float s = 0.46f * d / eyeW;
            s = std::max(0.75f, std::min(1.45f, s));
            auto scaleEye = [&](int lo, int hi, float cx, float cy) {
                for (int i = lo; i <= hi; ++i) {
                    if (!std::isfinite(p[i * 2])) continue;
                    p[i * 2] = cx + (p[i * 2] - cx) * s;
                    p[i * 2 + 1] = cy + (p[i * 2 + 1] - cy) * s;
                }
            };
            scaleEye(33, 42, rex, rey);
            scaleEye(87, 96, lex, ley);
        }
    }
    // ② 眉形：眉眼距 → 0.28（评分用下沿 5 点测距，整条眉 9 点同步平移防撕裂）
    {
        auto browShift = [&](const int *lo, int loN, const int *up, int upN, float eyeCy) {
            float sum = 0.0f;
            int cnt = 0;
            for (int k = 0; k < loN; ++k) {
                const float y = p[lo[k] * 2 + 1];
                if (std::isfinite(y)) {
                    sum += y;
                    ++cnt;
                }
            }
            if (cnt == 0) return;
            const float gap = (eyeCy - sum / (float) cnt) / d;
            float shift = (gap - 0.28f) * d;
            shift = std::max(-0.22f * d, std::min(0.22f * d, shift));
            for (int k = 0; k < loN; ++k) {
                if (std::isfinite(p[lo[k] * 2 + 1])) p[lo[k] * 2 + 1] += shift;
            }
            for (int k = 0; k < upN; ++k) {
                if (std::isfinite(p[up[k] * 2 + 1])) p[up[k] * 2 + 1] += shift;
            }
        };
        static const int kBrowRLo[] = {43, 44, 45, 46, 47};
        static const int kBrowRUp[] = {48, 49, 50, 51};
        static const int kBrowLLo[] = {97, 98, 99, 100, 101};
        static const int kBrowLUp[] = {102, 103, 104, 105};
        browShift(kBrowRLo, 5, kBrowRUp, 4, rey);
        browShift(kBrowLLo, 5, kBrowLUp, 4, ley);
    }
    // ③ 鼻形：鼻宽比 → 0.58（沿鼻翼 77→83 轴横向缩放）
    {
        const float nw = std::sqrt((p[83 * 2] - p[77 * 2]) * (p[83 * 2] - p[77 * 2]) +
                                   (p[83 * 2 + 1] - p[77 * 2 + 1]) * (p[83 * 2 + 1] - p[77 * 2 + 1]));
        if (nw >= 2.0f) {
            float s = 0.58f * d / nw;
            s = std::max(0.72f, std::min(1.35f, s));
            const float ncx = (p[77 * 2] + p[83 * 2]) * 0.5f;
            const float ncy = (p[77 * 2 + 1] + p[83 * 2 + 1]) * 0.5f;
            const float lx = (p[83 * 2] - p[77 * 2]) / nw;
            const float ly = (p[83 * 2 + 1] - p[77 * 2 + 1]) / nw;
            for (int i = 72; i <= 86; ++i) {
                if (!std::isfinite(p[i * 2])) continue;
                const float dx = p[i * 2] - ncx, dy = p[i * 2 + 1] - ncy;
                const float lat = dx * lx + dy * ly;
                const float lon = -dx * ly + dy * lx;
                const float nlat = lat * s;
                p[i * 2] = ncx + lx * nlat - ly * lon;
                p[i * 2 + 1] = ncy + ly * nlat + lx * lon;
            }
        }
    }
    // ④ 三庭：0.74（鼻基线纵向平移，鼻点按离眼中线比例插值跟随）
    {
        const float eyeY = (rey + ley) * 0.5f;
        const float chinY = p[0 * 2 + 1];
        const float noseBaseY = (p[78 * 2 + 1] + p[79 * 2 + 1] + p[80 * 2 + 1]) / 3.0f;
        if (chinY > noseBaseY + 1.0f) {
            const float targetBase = (eyeY + 0.74f * chinY) / 1.74f;
            float shift = targetBase - noseBaseY;
            shift = std::max(-0.22f * d, std::min(0.22f * d, shift));
            if (std::fabs(shift) > 0.001f) {
                const float span = std::max(1.0f, noseBaseY - eyeY);
                for (int i = 72; i <= 86; ++i) {
                    if (!std::isfinite(p[i * 2 + 1])) continue;
                    float f = (p[i * 2 + 1] - eyeY) / span;
                    f = std::max(0.0f, std::min(1.0f, f));
                    p[i * 2 + 1] += shift * f;
                }
            }
        }
    }
    // ⑤ 嘴形：嘴宽比 → 0.75（沿嘴角 52→61 轴横向缩放）
    {
        const float mw = std::sqrt((p[61 * 2] - p[52 * 2]) * (p[61 * 2] - p[52 * 2]) +
                                   (p[61 * 2 + 1] - p[52 * 2 + 1]) * (p[61 * 2 + 1] - p[52 * 2 + 1]));
        if (mw >= 2.0f) {
            float s = 0.75f * d / mw;
            s = std::max(0.72f, std::min(1.38f, s));
            const float mcx = (p[52 * 2] + p[61 * 2]) * 0.5f;
            const float mcy = (p[52 * 2 + 1] + p[61 * 2 + 1]) * 0.5f;
            const float lx = (p[61 * 2] - p[52 * 2]) / mw;
            const float ly = (p[61 * 2 + 1] - p[52 * 2 + 1]) / mw;
            for (int i = 52; i <= 71; ++i) {
                if (!std::isfinite(p[i * 2])) continue;
                const float dx = p[i * 2] - mcx, dy = p[i * 2 + 1] - mcy;
                const float lat = dx * lx + dy * ly;
                const float lon = -dx * ly + dy * lx;
                const float nlat = lat * s;
                p[i * 2] = mcx + lx * nlat - ly * lon;
                p[i * 2 + 1] = mcy + ly * nlat + lx * lon;
            }
        }
    }
}

// ★ ComputeIdealTargets：当前 106 点 → 理想 106 点（对称化×2 + 五官校准）
static bool ComputeIdealTargets(const float *pts, float *ideal) {
    if (!IdealPtsValid(pts)) return false;
    for (int k = 0; k < 212; ++k) ideal[k] = pts[k];
    SymmetrizePass(ideal);
    SymmetrizePass(ideal);
    GeometricAdjust(ideal);
    return true;
}

// ★ ApplyIdwWarp：目标锚定 IDW 全脸变形。
//   位移场 D(q)=Σ wᵢ(q)·Δᵢ / Σ wᵢ(q)，Δᵢ = srcᵢ − tgtᵢ（原图点位 − 目标点位），
//   wᵢ(q)=falloff(‖q−tgtᵢ‖)/(‖q−tgtᵢ‖²+r₀²)²，r₀=0.12d、截止半径 1.5d——
//   在目标点 q=tgtⱼ 处 wⱼ 主导 → D≈Δⱼ → 采样到 srcⱼ：每个目标锚点精确取到
//   原图对应内容（源锚定只有近似解，目标锚定是精确解）。
//   ★ 零位移锚点（如鼻子）也必须参与求和的权重——它们把该区域像素"钉住"，
//     否则邻近眼/嘴/轮廓的位移会经 IDW 场把鼻子等小尺度五官拖歪（鼻子扭曲根因）
//   半分辨率累积再放大（成本 1/4）；包络 = 羽化脸蒙版【不挖眼】（变形必须带
//   眼周内容一起动）；包络外 D→0 恒等，ROI 边缘无缝
static void ApplyIdwWarp(cv::Mat &rgba, const float *src, const float *tgt) {
    struct Ctrl {
        float tx;
        float ty;
        float dx;
        float dy;
    };
    std::vector<Ctrl> ctrls;
    ctrls.reserve(106);
    for (int i = 0; i < 106; ++i) {
        const float sx = src[i * 2], sy = src[i * 2 + 1];
        const float tx = tgt[i * 2], ty = tgt[i * 2 + 1];
        if (!std::isfinite(sx) || !std::isfinite(sy) ||
            !std::isfinite(tx) || !std::isfinite(ty)) continue;
        ctrls.push_back({tx, ty, sx - tx, sy - ty});
    }
    if (ctrls.empty()) return;
    const float d = std::sqrt((tgt[88 * 2] - tgt[34 * 2]) * (tgt[88 * 2] - tgt[34 * 2]) +
                              (tgt[88 * 2 + 1] - tgt[34 * 2 + 1]) * (tgt[88 * 2 + 1] - tgt[34 * 2 + 1]));
    if (!(d >= 8.0f)) return;
    // 包络蒙版（不挖眼）；变形后脸位于目标位置 → 用 tgt 建蒙版
    cv::Rect roi;
    cv::Mat mask;
    if (!BuildFaceMask(rgba, tgt, false, false, roi, mask)) return;
    // 半分辨率位移场
    const int hw = (roi.width + 1) / 2;
    const int hh = (roi.height + 1) / 2;
    cv::Mat sumW(hh, hw, CV_32FC1, cv::Scalar(0.0f));
    cv::Mat sumDx(hh, hw, CV_32FC1, cv::Scalar(0.0f));
    cv::Mat sumDy(hh, hw, CV_32FC1, cv::Scalar(0.0f));
    const float r0h = 0.06f * d;      // r₀ 半分辨率等价（0.12d / 2）
    const float r0h2 = r0h * r0h;
    const float Rh = 0.75f * d;       // 截止半径半分辨率等价（1.5d / 2）
    for (const Ctrl &c : ctrls) {
        const float cx = (c.tx - (float) roi.x) * 0.5f;
        const float cy = (c.ty - (float) roi.y) * 0.5f;
        const int x0 = std::max(0, (int) std::floor(cx - Rh));
        const int x1 = std::min(hw - 1, (int) std::ceil(cx + Rh));
        const int y0 = std::max(0, (int) std::floor(cy - Rh));
        const int y1 = std::min(hh - 1, (int) std::ceil(cy + Rh));
        for (int y = y0; y <= y1; ++y) {
            float *wrow = sumW.ptr<float>(y);
            float *xrow = sumDx.ptr<float>(y);
            float *yrow = sumDy.ptr<float>(y);
            const float dy = (float) y - cy;
            for (int x = x0; x <= x1; ++x) {
                const float dx = (float) x - cx;
                const float dist = std::sqrt(dx * dx + dy * dy);
                if (dist >= Rh) continue;
                const float fall = 1.0f - Smoothstep01(Rh * 0.55f, Rh, dist);
                if (fall <= 0.0f) continue;
                const float q = dx * dx + dy * dy + r0h2;
                const float w = fall / (q * q);
                wrow[x] += w;
                xrow[x] += w * c.dx;
                yrow[x] += w * c.dy;
            }
        }
    }
    cv::Mat fieldX(hh, hw, CV_32FC1);
    cv::Mat fieldY(hh, hw, CV_32FC1);
    for (int y = 0; y < hh; ++y) {
        const float *wr = sumW.ptr<float>(y);
        const float *xr = sumDx.ptr<float>(y);
        const float *yr = sumDy.ptr<float>(y);
        float *fx = fieldX.ptr<float>(y);
        float *fy = fieldY.ptr<float>(y);
        for (int x = 0; x < hw; ++x) {
            const float sw = wr[x];
            fx[x] = sw > 1e-12f ? xr[x] / sw : 0.0f;
            fy[x] = sw > 1e-12f ? yr[x] / sw : 0.0f;
        }
    }
    cv::Mat fxFull;
    cv::Mat fyFull;
    cv::resize(fieldX, fxFull, roi.size(), 0, 0, cv::INTER_LINEAR);
    cv::resize(fieldY, fyFull, roi.size(), 0, 0, cv::INTER_LINEAR);
    // 映射 = 恒等 + D·包络（包络外恒等 → 拷回无缝）
    cv::Mat mapX(roi.height, roi.width, CV_32FC1);
    cv::Mat mapY(roi.height, roi.width, CV_32FC1);
    for (int y = 0; y < roi.height; ++y) {
        const float *fx = fxFull.ptr<float>(y);
        const float *fy = fyFull.ptr<float>(y);
        const uint8_t *m = mask.ptr<uint8_t>(y);
        float *mx = mapX.ptr<float>(y);
        float *my = mapY.ptr<float>(y);
        for (int x = 0; x < roi.width; ++x) {
            const float a = m[x] / 255.0f;
            mx[x] = (float) (x + roi.x) + fx[x] * a;
            my[x] = (float) (y + roi.y) + fy[x] * a;
        }
    }
    cv::Mat warped;
    cv::remap(rgba, warped, mapX, mapY, cv::INTER_LINEAR, cv::BORDER_REPLICATE);
    cv::Mat roiImg = rgba(roi);
    warped.copyTo(roiImg);
}

// ★ CollectCheekLuma：脸颊亮度采样（与 FaceNet skinQualityScore 完全一致：
//   圆心 = 外眼角与同侧下颌点中点 mid(39,8)/mid(89,24)，半径 0.30d，
//   步长 2、圆内判定、luma = 0.299R+0.587G+0.114B）——肤质完美化必须
//   直接优化评分所采样的像素集，二分才是"所见即所测"
//   roi 为采样图像（RGBA 或 RGB）对应原图的 ROI；nch = 通道数（4=RGBA px[0]=R）
static void CollectCheekLuma(const uint8_t *data, int w, int h, int nch,
                             const cv::Rect &roi, const float *pts, float d,
                             std::vector<float> &out) {
    out.clear();
    const float rad = 0.30f * d;
    const float cx0 = (pts[39 * 2] + pts[8 * 2]) * 0.5f;
    const float cy0 = (pts[39 * 2 + 1] + pts[8 * 2 + 1]) * 0.5f;
    const float cx1 = (pts[89 * 2] + pts[24 * 2]) * 0.5f;
    const float cy1 = (pts[89 * 2 + 1] + pts[24 * 2 + 1]) * 0.5f;
    const float cxs[2] = {cx0, cx1};
    const float cys[2] = {cy0, cy1};
    const float r2 = rad * rad;
    for (int s = 0; s < 2; ++s) {
        if (!(cxs[s] >= (float) roi.x && cxs[s] < (float) (roi.x + roi.width) &&
              cys[s] >= (float) roi.y && cys[s] < (float) (roi.y + roi.height))) continue;
        const int x0 = std::max(roi.x, (int) (cxs[s] - rad));
        const int x1 = std::min(roi.x + roi.width - 1, (int) (cxs[s] + rad));
        const int y0 = std::max(roi.y, (int) (cys[s] - rad));
        const int y1 = std::min(roi.y + roi.height - 1, (int) (cys[s] + rad));
        for (int y = y0; y <= y1; y += 2) {
            const uint8_t *row = data + (size_t) (y - roi.y) * (size_t) w * nch;
            const float dy = (float) y - cys[s];
            for (int x = x0; x <= x1; x += 2) {
                const float dx = (float) x - cxs[s];
                if (dx * dx + dy * dy > r2) continue;
                const uint8_t *px = row + (size_t) (x - roi.x) * nch;
                out.push_back((float) (0.299 * px[0] + 0.587 * px[1] + 0.114 * px[2]));
            }
        }
    }
}

// ★ SkinPerfectOneFace：肤质完美化（满分挑战）。
//   ① 平滑基底：ROI 转 RGB → 1/3 降采样 → d=11 σ=50 双边（一遍/两遍强档）→ 放大
//   ② 磨皮强度二分：脸颊采样集（原图/平滑基底各一份，一次提取）上线性混合，
//      std 随混合系数单调不增 → 12 步二分逼近 std≈5.5（保留自然皮肤纹理，
//      介质无明显"塑料脸"）
//   ③ 均值偏移：RGB 等量加 delta（luma 精确 +delta，std 不变），把脸颊亮度
//      均值推到 165（评分亮度峰附近），±45 限幅防过曝/发灰
static void SkinPerfectOneFace(cv::Mat &rgba, const float *pts, bool toneShift) {
    const float d = std::sqrt((pts[88 * 2] - pts[34 * 2]) * (pts[88 * 2] - pts[34 * 2]) +
                              (pts[88 * 2 + 1] - pts[34 * 2 + 1]) * (pts[88 * 2 + 1] - pts[34 * 2 + 1]));
    if (!(d >= 8.0f)) return;
    cv::Rect roi;
    cv::Mat mask;
    if (!BuildFaceMask(rgba, pts, true, false, roi, mask)) return;
    const int rw = roi.width;
    const int rh = roi.height;
    // ── 平滑基底（RGB 序：与 skinQualityScore 的 luma 公式 px[0]=R 一致）──
    cv::Mat rgb;
    cv::cvtColor(rgba(roi), rgb, cv::COLOR_BGRA2RGB);
    const int sw = std::max(4, rw / 3);
    const int sh = std::max(4, rh / 3);
    cv::Mat small;
    cv::resize(rgb, small, cv::Size(sw, sh), 0, 0, cv::INTER_AREA);
    cv::Mat bil1;
    cv::bilateralFilter(small, bil1, 11, 50.0, 50.0);
    cv::Mat bil2;
    cv::bilateralFilter(bil1, bil2, 11, 50.0, 50.0);
    cv::Mat smooth1;
    cv::Mat smooth2;
    cv::resize(bil1, smooth1, cv::Size(rw, rh), 0, 0, cv::INTER_LINEAR);
    cv::resize(bil2, smooth2, cv::Size(rw, rh), 0, 0, cv::INTER_LINEAR);
    // ── 脸颊采样（原图 / 两档基底，一次提取）──
    std::vector<float> sO;
    std::vector<float> s1;
    std::vector<float> s2;
    CollectCheekLuma(rgba.ptr<uint8_t>(roi.y) + (size_t) roi.x * 4, rgba.cols, rgba.rows, 4,
                     roi, pts, d, sO);
    if (sO.size() < 30) return;
    CollectCheekLuma(smooth1.data, rw, rh, 3, cv::Rect(0, 0, rw, rh), pts, d, s1);
    CollectCheekLuma(smooth2.data, rw, rh, 3, cv::Rect(0, 0, rw, rh), pts, d, s2);
    // std(k)：混合 luma 的标准差（逐样本线性混合 → 无需逐 k 重新采样）
    auto stdOf = [](const std::vector<float> &o, const std::vector<float> &s, float k) -> double {
        double sum = 0.0, sum2 = 0.0;
        const size_t n = o.size();
        for (size_t i = 0; i < n; ++i) {
            const double v = (double) o[i] * (1.0 - (double) k) + (double) s[i] * (double) k;
            sum += v;
            sum2 += v * v;
        }
        const double mean = sum / (double) n;
        return std::sqrt(std::max(0.0, sum2 / (double) n - mean * mean));
    };
    // 基底选择：一遍不够平滑（满混合仍 std>5.6）→ 两遍强档
    const bool useStrong = (s1.size() == sO.size() && s2.size() == sO.size() &&
                            stdOf(sO, s1, 1.0f) > 5.6);
    const std::vector<float> &baseS = useStrong ? s2 : s1;
    const cv::Mat &baseMat = useStrong ? smooth2 : smooth1;
    // 二分 k ∈ [0,1]：std 随 k 单调不增，逼近 5.5（自然纹理下限）
    float lo = 0.0f, hi = 1.0f;
    if (baseS.size() != sO.size() || baseS.empty()) return;
    for (int it = 0; it < 12; ++it) {
        const float mid = (lo + hi) * 0.5f;
        if (stdOf(sO, baseS, mid) > 5.5) lo = mid; else hi = mid;
    }
    const float kBlend = (lo + hi) * 0.5f;
    // ── 合成：蒙版内磨皮混合（A 通道保留）──
    for (int y = 0; y < rh; ++y) {
        const uint8_t *mrow = mask.ptr<uint8_t>(y);
        const uint8_t *srow = baseMat.ptr<uint8_t>(y);
        uint8_t *drow = rgba.ptr<uint8_t>(y + roi.y) + (size_t) roi.x * 4;
        for (int x = 0; x < rw; ++x) {
            const float a = mrow[x] / 255.0f;
            if (a < 0.004f) continue;
            const float kk = kBlend * a;
            uint8_t *px = drow + (size_t) x * 4;
            const uint8_t *sx = srow + (size_t) x * 3;
            for (int c = 0; c < 3; ++c) {
                px[c] = (uint8_t) ((float) px[c] * (1.0f - kk) + (float) sx[c] * kk + 0.5f);
            }
        }
    }
    // 不做亮度归一（美白已移除）：到此仅保留肤质光滑
    if (!toneShift) return;
    // ── 均值偏移：目标 165（评分亮度峰附近），RGB 等量 +delta·a ──
    double sum = 0.0;
    const size_t n = sO.size();
    for (size_t i = 0; i < n; ++i) {
        sum += (double) sO[i] * (1.0 - (double) kBlend) + (double) baseS[i] * (double) kBlend;
    }
    const double mean = sum / (double) n;
    float delta = (float) (165.0 - mean);
    delta = std::max(-45.0f, std::min(45.0f, delta));
    if (std::fabs(delta) < 0.5f) return;
    for (int y = 0; y < rh; ++y) {
        const uint8_t *mrow = mask.ptr<uint8_t>(y);
        uint8_t *drow = rgba.ptr<uint8_t>(y + roi.y) + (size_t) roi.x * 4;
        for (int x = 0; x < rw; ++x) {
            const float a = mrow[x] / 255.0f;
            if (a < 0.004f) continue;
            uint8_t *px = drow + (size_t) x * 4;
            for (int c = 0; c < 3; ++c) {
                float v = (float) px[c] + delta * a;
                if (v < 0.0f) v = 0.0f;
                if (v > 255.0f) v = 255.0f;
                px[c] = (uint8_t) (v + 0.5f);
            }
        }
    }
}

// ★ 几何微调预算（相对原始锚点的累计位移上限，按部位区分）：
//   鼻子尺度太小（鼻宽 ≈ 0.25·瞳距），任何整体位移都会明显扭曲——完全锁定；
//   眼/眉/嘴只允许极小校正（对齐实时美颜的"微调"量级，禁止夸张大眼）；
//   脸轮廓给稍大的自然瘦脸/对称幅度。
static float GeomBudgetForIndex(int i, float d) {
    if (i >= 72 && i <= 86) return 0.0f;                                      // 鼻：零几何（防扭曲）
    if (i >= 52 && i <= 71) return 0.028f * d;                                // 嘴（比例校准）
    if ((i >= 43 && i <= 51) || (i >= 97 && i <= 105)) return 0.024f * d;     // 眉（纵向微调）
    if ((i >= 33 && i <= 42) || (i >= 87 && i <= 96)) return 0.025f * d;      // 眼（自然放大，不夸张）
    return 0.085f * d;                                                        // 脸轮廓（对称/比例）
}

// ★ ApplyIdealFaceRgba：全脸"自然级几何微调 + 肤质完美化"（满分挑战核心）。
//   理想点位移按 alpha 混合，并按【部位预算】相对原始检测点 anchor 做累计
//   限幅（鼻 0、嘴 ≤0.028·瞳距、眉 ≤0.024、眼 ≤0.025、轮廓 0.085·瞳距）——多轮迭代也不会把
//   鼻子等小尺度五官拖变形，眼睛保持微调、绝不夸张放大，观感与实时美颜一致。
//   变形后按【实际目标点位】做肤质完美化（蒙版/采样锚点与变形后脸严格对齐）
bool ApplyIdealFaceRgba(uint8_t *rgba, int w, int h, const float *pts,
                        const float *anchor, float geomAlpha, bool toneShift) {
    if (!rgba || w < 8 || h < 8 || !pts || !IdealPtsValid(pts)) return false;
    const float *anc = anchor ? anchor : pts;
    // target 默认 = 当前点位（不做几何时肤质采样必须落在真实脸上）
    float target[212];
    for (int k = 0; k < 212; ++k) target[k] = pts[k];
    cv::Mat img(h, w, CV_8UC4, rgba);
    try {
        const float d = std::sqrt((pts[88 * 2] - pts[34 * 2]) * (pts[88 * 2] - pts[34 * 2]) +
                                  (pts[88 * 2 + 1] - pts[34 * 2 + 1]) * (pts[88 * 2 + 1] - pts[34 * 2 + 1]));
        if (geomAlpha > 0.0f && d >= 8.0f) {
            float ideal[212];
            if (!ComputeIdealTargets(pts, ideal)) return false;
            const float a = std::max(0.0f, std::min(1.0f, geomAlpha));
            for (int i = 0; i < 106; ++i) {
                const float budget = GeomBudgetForIndex(i, d);
                if (budget <= 0.0f) continue;   // 鼻等：锁定，target 保持当前点
                float dx = ideal[i * 2] - pts[i * 2];
                float dy = ideal[i * 2 + 1] - pts[i * 2 + 1];
                if (!std::isfinite(dx) || !std::isfinite(dy)) continue;
                dx *= a;
                dy *= a;
                // 目标点相对 anchor 的累计位移；超过部位预算则整体缩回预算内
                float rx = (pts[i * 2] - anc[i * 2]) + dx;
                float ry = (pts[i * 2 + 1] - anc[i * 2 + 1]) + dy;
                if (!std::isfinite(rx) || !std::isfinite(ry)) continue;
                const float m = std::sqrt(rx * rx + ry * ry);
                if (m > budget) {
                    const float s = budget / m;
                    rx *= s;
                    ry *= s;
                    target[i * 2] = anc[i * 2] + rx;
                    target[i * 2 + 1] = anc[i * 2 + 1] + ry;
                } else {
                    target[i * 2] = pts[i * 2] + dx;
                    target[i * 2 + 1] = pts[i * 2 + 1] + dy;
                }
            }
            ApplyIdwWarp(img, pts, target);
        }
        SkinPerfectOneFace(img, target, toneShift);
    } catch (const std::exception &) {
        return false;
    }
    return true;
}

}  // namespace beauty_ops





