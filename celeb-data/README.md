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
└── photos/          # 每位明星一张经典正面照
    └── 000000_刘亦菲.jpg
```

使用：

1. 运行 `python tools/celeb_db_builder.py`，输出目录选择本目录；
2. 勾选「写入 rawfile 内置库」可在离线安装包里内置一份；
3. 构建完成后在项目根目录提交并推送：

```
git add celeb-data
git commit -m "update celeb db"
git push
```

4. 手机 App →「相似明星」→「更新明星数据库」即可拉取最新数据。

说明：`celebs.db` 使用经典 RC4 流密码加密，App 端由 C++ `celeb_db.cpp` 解密，
ArkTS 只负责下载缓存；相似度为 106 点几何特征的余弦相似度映射（娱乐参考）。
