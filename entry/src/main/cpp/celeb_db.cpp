// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ celeb_db.cpp —— 明星人脸库：RC4 解密 + 106 点几何特征 + 余弦相似度检索        ║
// ╚═══════════════════════════════════════════════════════════════════════════╝
#include "celeb_db.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mutex>

namespace celeb_db {

namespace {

// ★ 与 tools/celeb_db_builder.py 中 RC4_KEY 完全一致；修改需双方同步
const char kKey[] = "BeautyMe-Celeb-2026";
constexpr char kMagicV1[8] = {'B', 'M', 'C', 'E', 'L', 'E', 'B', '1'};
constexpr char kMagicV2[8] = {'B', 'M', 'C', 'E', 'L', 'E', 'B', '2'};
constexpr int kPointCount = 106;
constexpr int kFeatureDim = kPointCount * 2;
constexpr int kEmbDim = 128;

std::mutex gMutex;
std::vector<Record> gRecords;
int gDim = 0;

// 小端读取（数据由 Python 以小端写入）
uint16_t ReadU16(const uint8_t *p) {
    return static_cast<uint16_t>(p[0] | (p[1] << 8));
}
uint32_t ReadU32(const uint8_t *p) {
    return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) | (static_cast<uint32_t>(p[3]) << 24);
}
float ReadF32(const uint8_t *p) {
    uint32_t bits = ReadU32(p);
    float v = 0.0f;
    std::memcpy(&v, &bits, sizeof(float));
    return v;
}

// JSON 字符串转义（明星名/路径可能含引号或反斜杠）
std::string EscapeJson(const std::string &s) {
    std::string out;
    out.reserve(s.size() + 8);
    for (size_t i = 0; i < s.size(); ++i) {
        const char c = s[i];
        if (c == '"' || c == '\\') {
            out.push_back('\\');
            out.push_back(c);
        } else if (static_cast<unsigned char>(c) < 0x20) {
            continue;
        } else {
            out.push_back(c);
        }
    }
    return out;
}

} // namespace

void Rc4(const uint8_t *key, size_t keyLen, const uint8_t *in, size_t len, uint8_t *out) {
    if (!key || keyLen == 0 || !in || !out) return;
    uint8_t s[256];
    for (int i = 0; i < 256; ++i) s[i] = static_cast<uint8_t>(i);
    int j = 0;
    for (int i = 0; i < 256; ++i) {
        j = (j + s[i] + key[i % keyLen]) & 0xff;
        std::swap(s[i], s[j]);
    }
    int i = 0;
    j = 0;
    for (size_t k = 0; k < len; ++k) {
        i = (i + 1) & 0xff;
        j = (j + s[i]) & 0xff;
        std::swap(s[i], s[j]);
        const uint8_t ks = s[(s[i] + s[j]) & 0xff];
        out[k] = static_cast<uint8_t>(in[k] ^ ks);
    }
}

void Unload() {
    std::lock_guard<std::mutex> lock(gMutex);
    gRecords.clear();
    gDim = 0;
}

int Count() {
    std::lock_guard<std::mutex> lock(gMutex);
    return static_cast<int>(gRecords.size());
}

int Dim() {
    std::lock_guard<std::mutex> lock(gMutex);
    return gDim;
}

int Load(const uint8_t *enc, size_t len) {
    if (!enc || len < 20) return 0;
    std::vector<uint8_t> plain(len);
    Rc4(reinterpret_cast<const uint8_t *>(kKey), sizeof(kKey) - 1, enc, len, plain.data());

    const bool v2 = std::memcmp(plain.data(), kMagicV2, 8) == 0;
    if (!v2 && std::memcmp(plain.data(), kMagicV1, 8) != 0) return 0;
    size_t off = 8;
    if (off + 8 > plain.size()) return 0;
    const uint32_t count = ReadU32(plain.data() + off);
    off += 4;
    const uint32_t dim = ReadU32(plain.data() + off);
    off += 4;
    uint32_t geoDim = 0;
    if (v2) {
        if (off + 4 > plain.size()) return 0;
        geoDim = ReadU32(plain.data() + off);
        off += 4;
    }
    if (count > 200000) return 0;
    if (v2 ? (dim != static_cast<uint32_t>(kEmbDim) ||
              geoDim != static_cast<uint32_t>(kFeatureDim))
           : (dim != static_cast<uint32_t>(kFeatureDim))) {
        return 0;
    }

    std::vector<Record> parsed;
    parsed.reserve(count);
    for (uint32_t i = 0; i < count; ++i) {
        if (off + 2 > plain.size()) return 0;
        const uint16_t nameLen = ReadU16(plain.data() + off);
        off += 2;
        if (off + nameLen + 3 > plain.size()) return 0;
        Record rec;
        rec.name.assign(reinterpret_cast<const char *>(plain.data() + off), nameLen);
        off += nameLen;
        rec.gender = static_cast<int>(plain[off]);
        rec.country = static_cast<int>(plain[off + 1]);
        rec.era = static_cast<int>(plain[off + 2]);
        off += 3;
        if (off + 2 > plain.size()) return 0;
        const uint16_t photoLen = ReadU16(plain.data() + off);
        off += 2;
        if (off + photoLen > plain.size()) return 0;
        rec.photo.assign(reinterpret_cast<const char *>(plain.data() + off), photoLen);
        off += photoLen;
        const size_t featBytes = static_cast<size_t>(dim) * sizeof(float);
        if (off + featBytes > plain.size()) return 0;
        rec.feat.resize(dim);
        for (uint32_t k = 0; k < dim; ++k) {
            rec.feat[k] = ReadF32(plain.data() + off + static_cast<size_t>(k) * 4);
        }
        off += featBytes;
        if (v2) {
            const size_t geoBytes = static_cast<size_t>(geoDim) * sizeof(float);
            if (off + geoBytes > plain.size()) return 0;
            rec.geo.resize(geoDim);
            for (uint32_t k = 0; k < geoDim; ++k) {
                rec.geo[k] = ReadF32(plain.data() + off + static_cast<size_t>(k) * 4);
            }
            off += geoBytes;
        } else {
            rec.geo = rec.feat;   // 旧库只有几何特征：仍可用于分项展示
        }
        parsed.push_back(std::move(rec));
    }
    if (parsed.empty()) return 0;
    const int total = static_cast<int>(parsed.size());
    {
        std::lock_guard<std::mutex> lock(gMutex);
        gRecords = std::move(parsed);
        gDim = static_cast<int>(dim);
    }
    return total;
}

bool ComputeFeature(const float *landmarks, int pointCount, std::vector<float> &out) {
    if (!landmarks || pointCount < kPointCount) return false;
    // 右/左瞳孔（与 napi_init.cpp 的瞳距计算同一组点位）
    const int kEyeR = 34;
    const int kEyeL = 88;
    for (int i = 0; i < kPointCount; ++i) {
        if (!std::isfinite(landmarks[i * 2]) || !std::isfinite(landmarks[i * 2 + 1])) {
            return false;
        }
    }
    const float rx = landmarks[kEyeR * 2];
    const float ry = landmarks[kEyeR * 2 + 1];
    const float lx = landmarks[kEyeL * 2];
    const float ly = landmarks[kEyeL * 2 + 1];
    const float dx = lx - rx;
    const float dy = ly - ry;
    const float eyeDist = std::sqrt(dx * dx + dy * dy);
    if (!(eyeDist > 1.0f)) return false;

    // 旋转：双瞳连线转到水平（消除头部倾斜）
    const float ang = std::atan2(dy, dx);
    const float ca = std::cos(-ang);
    const float sa = std::sin(-ang);
    const float cx = (rx + lx) * 0.5f;
    const float cy = (ry + ly) * 0.5f;

    std::vector<float> tmp(kFeatureDim);
    for (int i = 0; i < kPointCount; ++i) {
        const float x = landmarks[i * 2] - cx;
        const float y = landmarks[i * 2 + 1] - cy;
        tmp[i * 2] = (x * ca - y * sa) / eyeDist;
        tmp[i * 2 + 1] = (x * sa + y * ca) / eyeDist;
    }
    // 镜像规范化：把画面左右朝向统一（点 1 / 点 17 为两侧脸廓端点），
    // 保证自拍镜像与普通照片得到同一特征
    if (tmp[1 * 2] < tmp[17 * 2]) {
        for (int i = 0; i < kPointCount; ++i) {
            tmp[i * 2] = -tmp[i * 2];
        }
    }
    // 中心化 + L2 归一化（等价于 Procrustes 相似变换后的单位形状向量）
    float mx = 0.0f, my = 0.0f;
    for (int i = 0; i < kPointCount; ++i) {
        mx += tmp[i * 2];
        my += tmp[i * 2 + 1];
    }
    mx /= kPointCount;
    my /= kPointCount;
    double norm = 0.0;
    for (int i = 0; i < kPointCount; ++i) {
        tmp[i * 2] -= mx;
        tmp[i * 2 + 1] -= my;
        norm += static_cast<double>(tmp[i * 2]) * tmp[i * 2];
        norm += static_cast<double>(tmp[i * 2 + 1]) * tmp[i * 2 + 1];
    }
    if (!(norm > 1e-12)) return false;
    const float inv = static_cast<float>(1.0 / std::sqrt(norm));
    for (int i = 0; i < kFeatureDim; ++i) tmp[i] *= inv;
    out = std::move(tmp);
    return true;
}

std::string MatchEx(const float *emb, int embDim, const float *geo, int geoDim,
                    int gender, int topK) {
    if (!emb || embDim <= 0) return "{\"ok\":0,\"count\":0,\"results\":[]}";
    if (topK <= 0) topK = 1;
    if (topK > 20) topK = 20;
    if (geo && geoDim != kFeatureDim) geo = nullptr;

    struct Hit {
        float cos;
        int idx;
    };
    std::vector<Hit> hits;
    {
        std::lock_guard<std::mutex> lock(gMutex);
        if (gDim != embDim || gRecords.empty()) {
            return "{\"ok\":0,\"count\":0,\"results\":[]}";
        }
        // ① 全库检索：SFace 余弦为主（身份），106 点几何分区为辅（脸型/鼻子/嘴型权重更高）
        auto regionCosGeo = [&](const Record &r, int b1, int e1, int b2, int e2) -> double {
            if (!geo || r.geo.size() != (size_t) kFeatureDim) return -2.0;
            double dot = 0.0, aa = 0.0, bb = 0.0;
            for (int k = 0; k < kPointCount; ++k) {
                const bool in1 = (k >= b1 && k <= e1);
                const bool in2 = (b2 >= 0 && k >= b2 && k <= e2);
                if (!in1 && !in2) continue;
                const int xi = k * 2;
                dot += (double) geo[xi] * r.geo[xi] + (double) geo[xi + 1] * r.geo[xi + 1];
                aa += (double) geo[xi] * geo[xi] + (double) geo[xi + 1] * geo[xi + 1];
                bb += (double) r.geo[xi] * r.geo[xi] + (double) r.geo[xi + 1] * r.geo[xi + 1];
            }
            if (aa <= 1e-12 || bb <= 1e-12) return -2.0;
            return dot / std::sqrt(aa * bb);
        };
        // 科学权重：脸型（轮廓）最重要，其次鼻子、嘴型，再眼睛、眉毛
        auto geoWeighted = [&](const Record &r) -> double {
            if (!geo || r.geo.size() != (size_t) kFeatureDim) return -1.0;
            const double sShape = regionCosGeo(r, 0, 32, -1, -1);
            const double sNose = regionCosGeo(r, 72, 86, -1, -1);
            const double sMouth = regionCosGeo(r, 52, 71, -1, -1);
            const double sEyes = regionCosGeo(r, 33, 42, 87, 96);
            const double sBrows = regionCosGeo(r, 43, 51, 97, 105);
            if (sShape < -1.0 || sNose < -1.0 || sMouth < -1.0 ||
                sEyes < -1.0 || sBrows < -1.0) return -1.0;
            return 0.30 * sShape + 0.22 * sNose + 0.18 * sMouth +
                   0.18 * sEyes + 0.12 * sBrows;
        };
        std::vector<Hit> all;
        all.reserve(gRecords.size());
        for (size_t i = 0; i < gRecords.size(); ++i) {
            const Record &rec = gRecords[i];
            const std::vector<float> &f = rec.feat;
            if (f.size() != static_cast<size_t>(embDim)) continue;
            double dot = 0.0;
            for (int k = 0; k < embDim; ++k) dot += (double) emb[k] * f[k];
            float finalCos = (float) dot;
            const double gw = geoWeighted(rec);
            if (gw > -1.0) {
                // 几何相似度高度集中（~0.99），归一化后作为 10% 的稳定修正项：
                // 同一个人不会因单张照片差异被压分，同时让脸型/鼻子/嘴型更接近者优先
                double gnorm = (gw - 0.95) / 0.05;
                gnorm = std::max(0.0, std::min(1.2, gnorm));
                finalCos = (float) (0.90 * dot + 0.10 * gnorm);
            }
            all.push_back({finalCos, (int) i});
        }
        if (all.empty()) return "{\"ok\":0,\"count\":0,\"results\":[]}";

        // ② 性别优先：同性别/性别未知始终参与；异性只有在明显更像时才放开
        float bestSame = -2.0f, bestOpp = -2.0f;
        for (const auto &h : all) {
            const int rg = gRecords[(size_t) h.idx].gender;
            if (gender >= 0 && rg >= 0 && rg != gender) {
                if (h.cos > bestOpp) bestOpp = h.cos;
            } else {
                if (h.cos > bestSame) bestSame = h.cos;
            }
        }
        const bool allowOpp = (gender < 0) || (bestSame < -1.5f) ||
                              (bestOpp > bestSame + 0.035f);
        hits.reserve(all.size());
        for (const auto &h : all) {
            const int rg = gRecords[(size_t) h.idx].gender;
            const bool opposite = (gender >= 0 && rg >= 0 && rg != gender);
            if (opposite && !allowOpp) continue;
            hits.push_back(h);
        }
        if (hits.empty()) hits = all;
        std::sort(hits.begin(), hits.end(),
                  [](const Hit &a, const Hit &b) { return a.cos > b.cos; });

        // ③ 相似度校准：SFace 余弦做 logistic（中心 0.90，尺度 0.022），
        //   同类人通常 0.93~0.98 → 80~99%，不同人 0.85~0.91 → 10~55%，
        //   比"全库 z-score"更稳定，也不受库里人数影响
        auto regionScore = [&](const Record &r, int b1, int e1,
                               int b2, int e2) -> int {
            if (!geo || r.geo.size() != (size_t) kFeatureDim) return -1;
            double dot = 0.0, aa = 0.0, bb = 0.0;
            for (int k = 0; k < kPointCount; ++k) {
                const bool in1 = (k >= b1 && k <= e1);
                const bool in2 = (b2 >= 0 && k >= b2 && k <= e2);
                if (!in1 && !in2) continue;
                const int xi = k * 2;
                dot += (double) geo[xi] * r.geo[xi] + (double) geo[xi + 1] * r.geo[xi + 1];
                aa += (double) geo[xi] * geo[xi] + (double) geo[xi + 1] * geo[xi + 1];
                bb += (double) r.geo[xi] * r.geo[xi] + (double) r.geo[xi + 1] * r.geo[xi + 1];
            }
            if (aa <= 1e-12 || bb <= 1e-12) return -1;
            double s = (dot / std::sqrt(aa * bb) - 0.985) / 0.0145 * 100.0;
            s = std::max(5.0, std::min(99.0, s));
            return (int) (s + 0.5);
        };

        const int n = std::min<int>(topK, (int) hits.size());
        std::string json = "{\"ok\":1,\"count\":" + std::to_string(gRecords.size()) +
                           ",\"results\":[";
        for (int i = 0; i < n; ++i) {
            const Record &r = gRecords[(size_t) hits[i].idx];
            const float cos = std::max(-1.0f, std::min(1.0f, hits[i].cos));
            double sim = 100.0 / (1.0 + std::exp(-((double) cos - 0.90) / 0.016));
            sim = std::max(5.0, std::min(99.5, sim));
            if (i > 0) json += ",";
            json += "{\"name\":\"" + EscapeJson(r.name) + "\"";
            json += ",\"gender\":" + std::to_string(r.gender);
            json += ",\"country\":" + std::to_string(r.country);
            json += ",\"era\":" + std::to_string(r.era);
            json += ",\"photo\":\"" + EscapeJson(r.photo) + "\"";
            char simBuf[32];
            snprintf(simBuf, sizeof(simBuf), "%.2f", sim);
            json += ",\"sim\":" + std::string(simBuf);
            json += ",\"cos\":" + std::to_string((double) cos);
            json += ",\"parts\":[";
            json += "{\"k\":\"shape\",\"v\":" + std::to_string(regionScore(r, 0, 32, -1, -1)) + "},";
            json += "{\"k\":\"eyes\",\"v\":" + std::to_string(regionScore(r, 33, 42, 87, 96)) + "},";
            json += "{\"k\":\"brows\",\"v\":" + std::to_string(regionScore(r, 43, 51, 97, 105)) + "},";
            json += "{\"k\":\"nose\",\"v\":" + std::to_string(regionScore(r, 72, 86, -1, -1)) + "},";
            json += "{\"k\":\"mouth\",\"v\":" + std::to_string(regionScore(r, 52, 71, -1, -1)) + "}";
            json += "]}";
        }
        json += "]}";
        return json;
    }
}

std::string Match(const float *feat, int dim, int topK) {
    return MatchEx(feat, dim, nullptr, 0, -1, topK);
}

std::string MatchJson(const float *landmarks, int pointCount, int topK) {
    std::vector<float> feat;
    if (!ComputeFeature(landmarks, pointCount, feat)) {
        return "{\"ok\":0,\"count\":0,\"results\":[]}";
    }
    return MatchEx(feat.data(), static_cast<int>(feat.size()), feat.data(),
                   static_cast<int>(feat.size()), -1, topK);
}

} // namespace celeb_db
