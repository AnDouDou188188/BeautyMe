// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ celeb_db.h —— 明星人脸库：解密 + 特征计算 + 相似度检索                        ║
// ╠═══════════════════════════════════════════════════════════════════════════╣
// ║ 数据由 tools/celeb_db_builder.py 生成，格式（明文容器，落盘前整体 RC4 加密）：║
// ║   magic[8] = "BMCELEB1"                                                     ║
// ║   u32 count       明星条数                                                  ║
// ║   u32 dim         特征维度（=212，106 关键点 x/y）                          ║
// ║   每条记录：                                                                ║
// ║     u16 nameLen + name(UTF-8)                                               ║
// ║     u8  gender(0女 1男)                                                     ║
// ║     u8  country(0=中国 1=亚洲 2=欧美 3=其他)                                ║
// ║     u8  era(0=当代 1=近现代 2=历史)                                          ║
// ║     u16 photoLen + photo(仓库内相对路径)                                     ║
// ║     f32 feat[dim]                                                           ║
// ║ 加密：RC4（经典流密码），密钥两侧（Python/C++）保持完全一致。                 ║
// ╚═══════════════════════════════════════════════════════════════════════════╝
#ifndef CELEB_DB_H
#define CELEB_DB_H

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace celeb_db {

// 库内单条明星的一个人脸样本（同一人不同角度/年龄/发型）
struct Sample {
    std::vector<float> feat;  // SFace 128 维人脸特征
    std::vector<float> geo;   // 106 点几何特征（分项相似度展示用）
};

// 库内单条明星记录
struct Record {
    std::string name;
    int gender = -1;   // 0=女 1=男 -1=未知
    int country = 3;   // 0=中国 1=亚洲 2=欧美 3=其他
    int era = 0;       // 0=当代 1=近现代 2=历史
    std::string photo; // 仓库内照片相对路径（可为空）
    // ★ 多样本：第 0 个为加权中心样本，其余为不同角度/年龄的高质量样本。
    //   匹配时取"与用户最相似的那个样本"，显示仍用 photo（质量最高的经典照）。
    std::vector<Sample> samples;
};

// ★ Load：解密并解析明星库（enc 为整份加密文件字节）。成功返回条数，失败 0。
int Load(const uint8_t *enc, size_t len);

// ★ Unload：释放当前明星库
void Unload();

// ★ Count：当前已加载条数
int Count();

// ★ Dim：特征维度（未加载返回 0）
int Dim();

// ★ Sanity：特征健康度自检（抽样计算"不同明星之间的最大余弦"）。
//   1=正常（平均最大余弦 < 0.85），0=异常（疑似旧版错误特征），-1=未加载
int Sanity();

// ★ ComputeFeature：106 关键点（212 个 float，x0,y0,...）→ 尺度/旋转/镜像
//   归一化后的单位特征向量。点缺失/非法返回 false。
bool ComputeFeature(const float *landmarks, int pointCount, std::vector<float> &out);

// ★ Match：用特征在库中检索。返回 JSON：
//   {"ok":1,"count":N,"results":[{"name":"","gender":0,"country":0,"era":0,
//    "photo":"","sim":88,"cos":0.93}]}
//   sim 为几何相似度 0~100（由余弦相似度做单调映射，便于展示）。
std::string Match(const float *feat, int dim, int topK);

// ★ MatchEx：SFace 特征检索 + 性别优先 + 106 点几何分项。
//   emb = 128 维 SFace 特征；geo = 212 维几何特征（可为空，为空则分项返回 -1）；
//   gender = 0 女 1 男 -1 未知：同性别优先，异性只有在"明显更像"时才参与排序。
//   mode = 0 当前造型（最佳样本 + 几何修正）；1 人脸身份（多样本鲁棒融合，仅 SFace）。
std::string MatchEx(const float *emb, int embDim, const float *geo, int geoDim,
                    int gender, int topK, int mode = 0);

// ★ MatchJson：ComputeFeature + Match 组合（ArkTS 只传关键点）
std::string MatchJson(const float *landmarks, int pointCount, int topK, int mode = 0);

// RC4（供 Python 侧对齐的同一实现）
void Rc4(const uint8_t *key, size_t keyLen, const uint8_t *in, size_t len, uint8_t *out);

} // namespace celeb_db

#endif // CELEB_DB_H
