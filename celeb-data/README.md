# 明星数据目录（App「相似明星」数据源）

本目录由 `tools/celeb_db_builder.py` 生成，App 通过以下镜像地址读取（自动切换）：

- `https://gcore.jsdelivr.net/gh/AnDouDou188188/BeautyMe@main/celeb-data/`
- `https://gh-proxy.com/https://raw.githubusercontent.com/AnDouDou188188/BeautyMe/main/celeb-data/`
- `https://ghproxy.net/https://raw.githubusercontent.com/AnDouDou188188/BeautyMe/main/celeb-data/`
- `https://raw.githubusercontent.com/AnDouDou188188/BeautyMe/main/celeb-data/`

目录结构：

```
celeb-data/
├── celebs.db        # RC4 加密的明星库（姓名 / 性别 / 国家 / 时代 / 106 点特征 / 照片路径）
├── manifest.json    # 可读索引（调试用，App 不读取）
├── version.json     # 版本号（App 判断是否有新版）
├── build_stats.json # 结构统计：人物分类计数 + 补差任务（构建/清理时写入）
└── photos/          # 每位明星一张经典正面照
    └── 000000_刘亦菲.jpg
```

## 内容规则（`tools/celeb_policy.py`）

| 规则 | 说明 |
|---|---|
| 只收录知名娱乐圈 / 演艺圈明星 | 以 `tools/celeb_famous.txt` 白名单为准（演员、歌手、导演、模特、主持人、偶像、相声喜剧等大众普遍认识的明星）；不在名册中的路人/小透明及其他领域人物一律不入库 |
| 永久排除 | 劣迹艺人（违法 / 涉毒 / 偷税 / 失德被官方点名）、被调查或落马人物、敏感人物 |
| 排除非人物词条 | 网站、赛事、定理、地名、影视作品等噪声 |
| 三重校验 | 姓名黑名单 + 知名明星白名单 + 百科简介分类（只接受娱乐圈）；姓名校验在构建开始、写入前各执行一次 |
| 目标规模 | 知名明星白名单 872 位（含中国内地/港台及欧美、日韩、印度、泰国等知名正面明星）；当前库内 740 位（已全部为知名娱乐圈明星），缺口 132 位由构建脚本仅按白名单补足 |

名单维护：知名明星名单在 `tools/celeb_famous.txt` 中按行增删；负面/敏感名单在
`tools/celeb_policy.py` 的 `BLOCKED` / `NOISE` 中维护；构建与清理都会立即生效。

## 使用

1. 体检当前库（不修改文件）：

```
python tools/celeb_db_audit.py
```

2. 按规则清理（剔除负面/敏感/噪声条目 + 删除照片 + 同步 rawfile 内置库 + 同步名单）：

```
python tools/celeb_db_audit.py --apply
```

3. 增量补建到目标规模：

```
python tools/celeb_db_builder.py --cli --repo-dir celeb-data --target 872
```

4. 构建完成后在项目根目录提交并推送：

```
git add celeb-data tools
git commit -m "update celeb db"
git push
```

5. 手机 App →「相似明星」→「更新明星数据库」即可拉取最新数据。

说明：`celebs.db` 使用经典 RC4 流密码加密，App 端由 C++ `celeb_db.cpp` 解密，
ArkTS 只负责下载缓存；相似度为 106 点几何特征的余弦相似度映射（娱乐参考）。
密钥在 Python / C++ 两侧均以掩码形式存放（仓库不含明文口令），修改必须两端同步。
