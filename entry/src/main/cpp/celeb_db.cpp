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

// ★ 口令不明文落盘：掩码字节 + 逐字节异或还原，结果与
//   tools/celeb_db_builder.py 的 RC4_KEY 完全一致；修改需双方同步
constexpr uint8_t kKeyMask = 0x5A;
constexpr uint8_t kKeyMasked[] = {
    24, 63, 59, 47, 46, 35, 23, 63, 119, 25, 63, 54, 63, 56, 119, 104, 106, 104, 108
};
constexpr size_t kKeyLen = sizeof(kKeyMasked);

std::string Key() {
    std::string k(kKeyLen, '\0');
    for (size_t i = 0; i < kKeyLen; ++i) {
        k[i] = static_cast<char>(kKeyMasked[i] ^ kKeyMask);
    }
    return k;
}
constexpr char kMagicV1[8] = {'B', 'M', 'C', 'E', 'L', 'E', 'B', '1'};
constexpr char kMagicV2[8] = {'B', 'M', 'C', 'E', 'L', 'E', 'B', '2'};
constexpr char kMagicV3[8] = {'B', 'M', 'C', 'E', 'L', 'E', 'B', '3'};
constexpr int kPointCount = 106;
constexpr int kFeatureDim = kPointCount * 2;
constexpr int kEmbDim = 128;
constexpr int kMaxSamples = 16;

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
// v3 量化：SFace 特征 int8（/127），几何特征 int16（/32767）
float ReadQ8(const uint8_t *p) {
    return static_cast<float>(static_cast<int8_t>(p[0])) / 127.0f;
}
float ReadQ16(const uint8_t *p) {
    const int16_t v = static_cast<int16_t>(static_cast<uint16_t>(p[0] | (p[1] << 8)));
    return static_cast<float>(v) / 32767.0f;
}
// 量化会轻微改变模长：解码后重新 L2 归一化，保证余弦相似度可用
bool NormalizeVec(std::vector<float> &v) {
    float sum = 0.0f;
    for (size_t i = 0; i < v.size(); ++i) sum += v[i] * v[i];
    if (!(sum > 1e-12f)) return false;
    const float inv = 1.0f / std::sqrt(sum);
    for (size_t i = 0; i < v.size(); ++i) v[i] *= inv;
    return true;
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

int Sanity() {
    std::lock_guard<std::mutex> lock(gMutex);
    if (gRecords.size() < 8 || gDim <= 0) return -1;
    const size_t want = std::min<size_t>(200, gRecords.size());
    const size_t step = std::max<size_t>(1, gRecords.size() / want);
    std::vector<const float *> vecs;
    vecs.reserve(want);
    for (size_t i = 0; i < gRecords.size() && vecs.size() < want; i += step) {
        const Record &r = gRecords[i];
        if (!r.samples.empty() && r.samples[0].feat.size() == (size_t) gDim) {
            vecs.push_back(r.samples[0].feat.data());
        }
    }
    if (vecs.size() < 8) return -1;
    double sumMax = 0.0;
    int cnt = 0;
    for (size_t i = 0; i < vecs.size(); ++i) {
        double best = -2.0;
        for (size_t j = 0; j < vecs.size(); ++j) {
            if (i == j) continue;
            double dot = 0.0;
            for (int k = 0; k < gDim; ++k) dot += (double) vecs[i][k] * vecs[j][k];
            if (dot > best) best = dot;
        }
        sumMax += best;
        ++cnt;
    }
    if (cnt == 0) return -1;
    return (sumMax / cnt) < 0.85 ? 1 : 0;
}

int Load(const uint8_t *enc, size_t len) {
    if (!enc || len < 20) return 0;
    std::vector<uint8_t> plain(len);
    const std::string key = Key();
    Rc4(reinterpret_cast<const uint8_t *>(key.data()), key.size(), enc, len, plain.data());

    const bool v3 = std::memcmp(plain.data(), kMagicV3, 8) == 0;
    const bool v2 = std::memcmp(plain.data(), kMagicV2, 8) == 0;
    if (!v2 && !v3 && std::memcmp(plain.data(), kMagicV1, 8) != 0) return 0;
    size_t off = 8;
    if (off + 8 > plain.size()) return 0;
    const uint32_t count = ReadU32(plain.data() + off);
    off += 4;
    const uint32_t dim = ReadU32(plain.data() + off);
    off += 4;
    uint32_t geoDim = 0;
    if (v2 || v3) {
        if (off + 4 > plain.size()) return 0;
        geoDim = ReadU32(plain.data() + off);
        off += 4;
    }
    if (count > 200000) return 0;
    if ((v2 || v3) ? (dim != static_cast<uint32_t>(kEmbDim) ||
                      geoDim != static_cast<uint32_t>(kFeatureDim))
                   : (dim != static_cast<uint32_t>(kFeatureDim))) {
        return 0;
    }
    // v3 量化后的单样本字节数：SFace int8，几何 int16
    const size_t q8Bytes = static_cast<size_t>(dim);
    const size_t q16Bytes = static_cast<size_t>(geoDim) * 2;
    const size_t f32Bytes = static_cast<size_t>(dim) * sizeof(float);
    const size_t geoF32Bytes = static_cast<size_t>(geoDim) * sizeof(float);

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

        uint32_t nSamples = 1;
        if (v3) {
            if (off + 1 > plain.size()) return 0;
            nSamples = plain[off];
            off += 1;
            if (nSamples == 0 || nSamples > static_cast<uint32_t>(kMaxSamples)) return 0;
        }
        rec.samples.resize(nSamples);
        for (uint32_t s = 0; s < nSamples; ++s) {
            Sample &sample = rec.samples[s];
            if (v3) {
                if (off + q8Bytes + q16Bytes > plain.size()) return 0;
                sample.feat.resize(dim);
                for (uint32_t k = 0; k < dim; ++k) {
                    sample.feat[k] = ReadQ8(plain.data() + off + k);
                }
                off += q8Bytes;
                sample.geo.resize(geoDim);
                for (uint32_t k = 0; k < geoDim; ++k) {
                    sample.geo[k] = ReadQ16(plain.data() + off + static_cast<size_t>(k) * 2);
                }
                off += q16Bytes;
                if (!NormalizeVec(sample.feat) || !NormalizeVec(sample.geo)) return 0;
            } else {
                if (off + f32Bytes > plain.size()) return 0;
                sample.feat.resize(dim);
                for (uint32_t k = 0; k < dim; ++k) {
                    sample.feat[k] = ReadF32(plain.data() + off + static_cast<size_t>(k) * 4);
                }
                off += f32Bytes;
                if (v2) {
                    if (off + geoF32Bytes > plain.size()) return 0;
                    sample.geo.resize(geoDim);
                    for (uint32_t k = 0; k < geoDim; ++k) {
                        sample.geo[k] = ReadF32(plain.data() + off + static_cast<size_t>(k) * 4);
                    }
                    off += geoF32Bytes;
                } else {
                    sample.geo = sample.feat;   // 旧库只有几何特征：仍可用于分项展示
                }
            }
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
                    int gender, int topK, int mode) {
    if (!emb || embDim <= 0) return "{\"ok\":0,\"count\":0,\"results\":[]}";
    if (topK <= 0) topK = 1;
    if (topK > 20) topK = 20;
    if (mode != 1) mode = 0;
    if (geo && geoDim != kFeatureDim) geo = nullptr;

    struct Hit {
        float cos;
        int idx;
        int sample;
    };
    std::vector<Hit> hits;
    {
        std::lock_guard<std::mutex> lock(gMutex);
        if (gDim != embDim || gRecords.empty()) {
            return "{\"ok\":0,\"count\":0,\"results\":[]}";
        }
        // ① 全库检索：SFace 余弦为主（身份），106 点几何分区为辅（脸型/鼻子/嘴型权重更高）
        auto regionCosGeo = [&](const std::vector<float> &g,
                                int b1, int e1, int b2, int e2) -> double {
            if (!geo || g.size() != (size_t) kFeatureDim) return -2.0;
            double dot = 0.0, aa = 0.0, bb = 0.0;
            for (int k = 0; k < kPointCount; ++k) {
                const bool in1 = (k >= b1 && k <= e1);
                const bool in2 = (b2 >= 0 && k >= b2 && k <= e2);
                if (!in1 && !in2) continue;
                const int xi = k * 2;
                dot += (double) geo[xi] * g[xi] + (double) geo[xi + 1] * g[xi + 1];
                aa += (double) geo[xi] * geo[xi] + (double) geo[xi + 1] * geo[xi + 1];
                bb += (double) g[xi] * g[xi] + (double) g[xi + 1] * g[xi + 1];
            }
            if (aa <= 1e-12 || bb <= 1e-12) return -2.0;
            return dot / std::sqrt(aa * bb);
        };
        // 科学权重：脸型（轮廓）最重要，其次鼻子、嘴型，再眼睛、眉毛
        auto geoWeighted = [&](const std::vector<float> &g) -> double {
            if (!geo || g.size() != (size_t) kFeatureDim) return -1.0;
            const double sShape = regionCosGeo(g, 0, 32, -1, -1);
            const double sNose = regionCosGeo(g, 72, 86, -1, -1);
            const double sMouth = regionCosGeo(g, 52, 71, -1, -1);
            const double sEyes = regionCosGeo(g, 33, 42, 87, 96);
            const double sBrows = regionCosGeo(g, 43, 51, 97, 105);
            if (sShape < -1.0 || sNose < -1.0 || sMouth < -1.0 ||
                sEyes < -1.0 || sBrows < -1.0) return -1.0;
            return 0.30 * sShape + 0.22 * sNose + 0.18 * sMouth +
                   0.18 * sEyes + 0.12 * sBrows;
        };
        std::vector<Hit> all;
        all.reserve(gRecords.size());
        for (size_t i = 0; i < gRecords.size(); ++i) {
            const Record &rec = gRecords[i];
            if (rec.samples.empty()) continue;
            // ② 多样本匹配：同一明星的不同角度/年龄样本各算一次。
            //   mode=0 造型：取最像的单个样本 + 几何修正（更贴近当前发型/妆造）；
            //   mode=1 身份：只用 SFace，并对多样本做鲁棒融合（top1 + top3 均值），
            //   避免"某张姿势碰巧很像"造成的误判。
            double bestScore = -2.0;
            int bestSample = -1;
            std::vector<double> sampleCos;
            sampleCos.reserve(rec.samples.size());
            for (size_t s = 0; s < rec.samples.size(); ++s) {
                const Sample &sample = rec.samples[s];
                if (sample.feat.size() != static_cast<size_t>(embDim)) continue;
                double dot = 0.0;
                for (int k = 0; k < embDim; ++k) dot += (double) emb[k] * sample.feat[k];
                sampleCos.push_back(dot);
                double score = dot;
                if (mode == 0) {
                    // ★ 造型模式：保留旧版口径 —— 以 106 点几何（脸型/比例）为主，
                    //   SFace 只作极小 tie-break。这样"当前造型"与"人脸相似"是两套
                    //   不同结果，不会因为 SFace 修好而变成同一份榜单。
                    const double gw = geoWeighted(sample.geo);
                    if (gw > -1.0) {
                        double gnorm = (gw - 0.95) / 0.05;
                        gnorm = std::max(0.0, std::min(1.2, gnorm));
                        score = 0.90 + 0.10 * gnorm + 0.002 * dot;
                    }
                }
                if (score > bestScore) {
                    bestScore = score;
                    bestSample = static_cast<int>(s);
                }
            }
            if (bestSample < 0 || sampleCos.empty()) continue;
            if (mode == 1) {
                std::sort(sampleCos.begin(), sampleCos.end(),
                          [](double a, double b) { return a > b; });
                const size_t k = std::min<size_t>(3, sampleCos.size());
                double meanK = 0.0;
                for (size_t t = 0; t < k; ++t) meanK += sampleCos[t];
                meanK /= (double) k;
                // 0.7 多张样本平均（稳定性）+ 0.3 最佳样本（保留个体差异）
                bestScore = 0.70 * meanK + 0.30 * sampleCos[0];
            }
            all.push_back({static_cast<float>(bestScore), (int) i, bestSample});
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
        auto regionScore = [&](const std::vector<float> &g, int b1, int e1,
                               int b2, int e2) -> int {
            if (!geo || g.size() != (size_t) kFeatureDim) return -1;
            double dot = 0.0, aa = 0.0, bb = 0.0;
            for (int k = 0; k < kPointCount; ++k) {
                const bool in1 = (k >= b1 && k <= e1);
                const bool in2 = (b2 >= 0 && k >= b2 && k <= e2);
                if (!in1 && !in2) continue;
                const int xi = k * 2;
                dot += (double) geo[xi] * g[xi] + (double) geo[xi + 1] * g[xi + 1];
                aa += (double) geo[xi] * geo[xi] + (double) geo[xi + 1] * geo[xi + 1];
                bb += (double) g[xi] * g[xi] + (double) g[xi + 1] * g[xi + 1];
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
            const std::vector<float> &rg = r.samples[(size_t) hits[i].sample].geo;
            const float cos = std::max(-1.0f, std::min(1.0f, hits[i].cos));
            // 校准：人脸相似用身份余弦；造型模式分数在 0.90~1.02（几何为主）
            const double center = (mode == 1) ? 0.40 : 0.955;
            const double scale = (mode == 1) ? 0.045 : 0.012;
            double sim = 100.0 / (1.0 + std::exp(-((double) cos - center) / scale));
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
            json += "{\"k\":\"shape\",\"v\":" + std::to_string(regionScore(rg, 0, 32, -1, -1)) + "},";
            json += "{\"k\":\"eyes\",\"v\":" + std::to_string(regionScore(rg, 33, 42, 87, 96)) + "},";
            json += "{\"k\":\"brows\",\"v\":" + std::to_string(regionScore(rg, 43, 51, 97, 105)) + "},";
            json += "{\"k\":\"nose\",\"v\":" + std::to_string(regionScore(rg, 72, 86, -1, -1)) + "},";
            json += "{\"k\":\"mouth\",\"v\":" + std::to_string(regionScore(rg, 52, 71, -1, -1)) + "}";
            json += "]}";
        }
        json += "]}";
        return json;
    }
}

std::string Match(const float *feat, int dim, int topK) {
    return MatchEx(feat, dim, nullptr, 0, -1, topK);
}

std::string MatchJson(const float *landmarks, int pointCount, int topK, int mode) {
    std::vector<float> feat;
    if (!ComputeFeature(landmarks, pointCount, feat)) {
        return "{\"ok\":0,\"count\":0,\"results\":[]}";
    }
    return MatchEx(feat.data(), static_cast<int>(feat.size()), feat.data(),
                   static_cast<int>(feat.size()), -1, topK, mode);
}

} // namespace celeb_db
