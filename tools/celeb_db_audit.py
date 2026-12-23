"""明星库合规体检 / 清理工具。

用法（在 D:\\BeautyMe 下执行）：
    python tools/celeb_db_audit.py            # 只体检（不修改任何文件）
    python tools/celeb_db_audit.py --apply    # 按 celeb_policy.py 清理并在库上生效

清理动作：
1. 从 celebs.db / manifest.json 中剔除命中的「劣迹艺人 / 被查 / 政治军事 / 敏感 /
   非人物噪音」条目，并删除对应照片；
2. 重新打包 celebs.db（RC4 加密不变）+ 刷新 version.json / build_stats.json；
3. 同步内置 rawfile 库（entry/src/main/resources/rawfile/models）；
4. 从 tools/celeb_names.txt 中删除同名行，避免下次构建重新抓回。

注意：清理不会新增人物，"补差到 TARGET_SIZE" 仍需运行 tools/celeb_db_builder.py。
"""

import argparse
import json
import shutil
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import celeb_policy as policy  # noqa: E402
import celeb_db_builder as db  # noqa: E402

DEFAULT_DATA_DIR = HERE.parent / "celeb-data"
DEFAULT_NAMES = HERE / "celeb_names.txt"
DEFAULT_RAWFILE = HERE.parent / "entry/src/main/resources/rawfile/models"


def load_manifest(data_dir: Path):
    p = data_dir / "manifest.json"
    if not p.exists():
        return []
    return json.loads(p.read_text(encoding="utf-8"))


def scan(names):
    hits = {}
    for n in names:
        cat = policy.blocked_category(n)
        if cat:
            hits.setdefault(cat, []).append(n)
    return hits


def print_report(total, hits, photos, stats):
    removed = sum(len(v) for v in hits.values())
    print("=" * 62)
    print("明星库合规体检报告")
    print("=" * 62)
    print(f"库里现有条目：{total}   照片文件：{photos}")
    print(f"命中需剔除：{removed}")
    for cat in sorted(hits, key=lambda c: -len(hits[c])):
        names = hits[cat]
        show = "、".join(names[:12]) + ("…" if len(names) > 12 else "")
        print(f"  - {cat}（{len(names)}）：{show}")
    print(f"清理后条目：{total - removed}")
    print(f"目标规模 {policy.TARGET_SIZE}，还需补 {max(0, policy.TARGET_SIZE - (total - removed))} 位")
    if stats:
        ent = stats.get("category_counts", {}).get("entertainment", 0)
        tasks = policy.report_tasks(total - removed, ent)
        if ent:
            print(f"娱乐圈/演艺圈占比：{tasks['entertainment_ratio'] * 100:.1f}%"
                  f"（目标 {policy.TARGET_ENTERTAINMENT_RATIO * 100:.0f}%，"
                  f"还需 {tasks['entertainment_gap']} 位）")
        else:
            print("娱乐圈占比：暂无分类统计（运行一次构建后自动写入 build_stats.json）")
    else:
        print("娱乐圈占比：暂无 build_stats.json（下次构建后自动统计）")
    print("=" * 62)


def apply_cleanup(data_dir: Path, names_file: Path, rawfile: Path):
    db_path = data_dir / "celebs.db"
    records = db.unpack_db(db_path)
    if not records:
        print(f"[跳过] 没有可读取的数据库：{db_path}")
        return 0

    kept, removed = [], {}
    for r in records:
        cat = policy.blocked_category(r["name"])
        if cat:
            removed.setdefault(cat, []).append(r["name"])
            photo = data_dir / r["photo"] if r.get("photo") else None
            if photo is not None and photo.exists():
                try:
                    photo.unlink()
                except OSError:
                    pass
        else:
            kept.append(r)

    hits_total = sum(len(v) for v in removed.values())
    if removed:
        db_path.write_bytes(db.pack_db(kept))
        manifest = [{"name": r["name"], "photo": r["photo"], "gender": r["gender"],
                     "country": r["country"], "era": r["era"]} for r in kept]
        (data_dir / "manifest.json").write_text(
            json.dumps(manifest, ensure_ascii=False, indent=1), encoding="utf-8")
        ver = {
            "version": int(time.time() * 1000),
            "count": len(kept),
            "updated": time.strftime("%Y-%m-%d %H:%M:%S"),
            "policy": "celeb_policy",
        }
        (data_dir / "version.json").write_text(
            json.dumps(ver, ensure_ascii=False, indent=1), encoding="utf-8")
        stats = {
            "updated": ver["updated"],
            "category_counts": {},
            "tasks": policy.report_tasks(len(kept), 0),
            "purged": {k: len(v) for k, v in removed.items()},
            "purged_total": hits_total,
        }
        (data_dir / "build_stats.json").write_text(
            json.dumps(stats, ensure_ascii=False, indent=1), encoding="utf-8")
    else:
        print("[完成] 没有命中条目，跳过重写数据库")

    if rawfile.exists():
        try:
            (rawfile / "celebs.db").write_bytes(db_path.read_bytes())
            (rawfile / "celeb_version.json").write_bytes(
                (data_dir / "version.json").read_bytes())
            photo_dst = rawfile / "celeb_photos"
            keep = {Path(r["photo"]).name for r in kept if r.get("photo")}
            if photo_dst.exists():
                for f in photo_dst.iterdir():
                    if f.is_file() and f.name not in keep:
                        try:
                            f.unlink()
                        except OSError:
                            pass
        except OSError as e:
            print(f"[警告] 同步内置库失败：{e}")

    if names_file.exists():
        lines = names_file.read_text(encoding="utf-8-sig").splitlines()
        new_lines = [ln for ln in lines
                     if ln.strip() and not policy.blocked_category(ln.strip())]
        if len(new_lines) != len(lines):
            names_file.write_text("\n".join(new_lines) + "\n", encoding="utf-8")
            print(f"[名单] celeb_names.txt 移除 {len(lines) - len(new_lines)} 行")

    # 清理无主照片（库里已不存在的条目留下的散图）
    photo_dir = data_dir / "photos"
    if photo_dir.exists():
        keep_photos = {Path(r["photo"]).name for r in kept if r.get("photo")}
        orphans = [f for f in photo_dir.iterdir()
                   if f.is_file() and f.name not in keep_photos]
        freed = 0
        for f in orphans:
            try:
                freed += f.stat().st_size
                f.unlink()
            except OSError:
                pass
        if orphans:
            print(f"[照片] 清理无主照片 {len(orphans)} 张（释放 {freed / 1048576:.1f} MB）")

    print(f"[完成] 剔除 {hits_total} 位，库内剩余 {len(kept)} 位")
    return hits_total


def main(argv=None):
    ap = argparse.ArgumentParser(description="明星库合规体检 / 清理")
    ap.add_argument("--data-dir", default=str(DEFAULT_DATA_DIR))
    ap.add_argument("--names", default=str(DEFAULT_NAMES))
    ap.add_argument("--rawfile", default=str(DEFAULT_RAWFILE))
    ap.add_argument("--apply", action="store_true", help="执行清理（默认只体检）")
    args = ap.parse_args(argv)

    data_dir = Path(args.data_dir)
    manifest = load_manifest(data_dir)
    names = [m.get("name", "") for m in manifest if m.get("name")]
    hits = scan(names)
    photos = len(list((data_dir / "photos").glob("*.jpg"))) if (data_dir / "photos").exists() else 0
    stats_path = data_dir / "build_stats.json"
    stats = json.loads(stats_path.read_text(encoding="utf-8")) if stats_path.exists() else None
    print_report(len(names), hits, photos, stats)

    names_file = Path(args.names)
    if names_file.exists():
        listed = [ln.strip() for ln in names_file.read_text(encoding="utf-8-sig").splitlines()
                  if ln.strip()]
        name_hits = scan(list(set(listed) - set(names)))
        if name_hits:
            dead = sum(len(v) for v in name_hits.values())
            print(f"名单文件另有 {dead} 个未入库的负面/敏感姓名（构建时会自动跳过）")

    if args.apply:
        apply_cleanup(data_dir, names_file, Path(args.rawfile))


if __name__ == "__main__":
    main()
