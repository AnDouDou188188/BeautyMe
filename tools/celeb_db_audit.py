"""明星库合规体检 / 清理工具。

用法（在 D:\\BeautyMe 下执行）：
    python tools/celeb_db_audit.py                    # 只体检（不修改任何文件）
    python tools/celeb_db_audit.py --apply            # 按 celeb_policy.py 黑名单清理
    python tools/celeb_db_audit.py --apply --classify # 再按百科简介只保留娱乐圈明星

清理动作：
1. 从 celebs.db / manifest.json 中剔除命中的「劣迹艺人 / 被查 / 政治军事 / 敏感 /
   非人物噪音」条目，并删除对应照片；
2. --classify：抓取百科简介（本地缓存 baike_cache.json）分类，只保留
   娱乐圈 / 演艺圈（演员、歌手、导演、模特、主持人等）明星，
   政治、历史、军事、宗教、体育、科学、商业等人物一并删除；
3. 重新打包 celebs.db（RC4 加密不变）+ 刷新 version.json / build_stats.json；
4. 同步内置 rawfile 库（entry/src/main/resources/rawfile/models）；
5. 从 tools/celeb_names.txt 中删除同名行，避免下次构建重新抓回。

注意：清理不会新增人物，"补差到 TARGET_SIZE" 仍需运行 tools/celeb_db_builder.py。
"""

import argparse
import json
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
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
        if not cat and not policy.is_famous(n):
            cat = "非知名"
        if cat:
            hits.setdefault(cat, []).append(n)
    return hits


def classify_names(names, data_dir: Path, workers: int = 24):
    """用百科简介给存量名单分类（结果缓存到 baike_cache.json）。
    返回 {name: category}；抓取失败的为 'unknown'。"""
    cache_path = data_dir / "baike_cache.json"
    cache = {}
    if cache_path.exists():
        try:
            cache = json.loads(cache_path.read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            cache = {}
    todo = [n for n in names if n not in cache]
    print(f"[分类] 缓存命中 {len(names) - len(todo)} 位，需联网校验 {len(todo)} 位…")
    if todo:
        done = 0
        with ThreadPoolExecutor(max_workers=workers) as ex:
            futs = {ex.submit(db.baike_info, n): n for n in todo}
            for f in as_completed(futs):
                n = futs[f]
                try:
                    desc = f.result() or ""
                except Exception:
                    desc = ""
                cache[n] = desc
                done += 1
                if done % 100 == 0:
                    print(f"  已校验 {done}/{len(todo)}")
        try:
            cache_path.write_text(json.dumps(cache, ensure_ascii=False),
                                  encoding="utf-8")
        except OSError as e:
            print(f"[警告] 缓存写入失败：{e}")
    out = {}
    for n in names:
        desc = cache.get(n) or ""
        out[n] = policy.classify_desc(desc) if desc else "unknown"
    return out


def print_category_report(cats):
    buckets = {}
    for n, c in cats.items():
        buckets.setdefault(c, []).append(n)
    print("按百科简介分类：")
    for c in sorted(buckets, key=lambda k: -len(buckets[k])):
        label = policy.CATEGORY_LABEL.get(c, c)
        names = buckets[c]
        show = "、".join(names[:10]) + ("…" if len(names) > 10 else "")
        print(f"  - {label}（{len(names)}）：{show}")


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
    print(f"知名明星名册 {policy.TARGET_SIZE} 位，库内已收录 "
          f"{max(0, total - removed)} 位，还需补 "
          f"{max(0, policy.TARGET_SIZE - (total - removed))} 位")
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


def prune_missing_photos(records, data_dir: Path):
    """剔除没有最终照片的条目（缺字段 / 文件不存在 / 过小 / 解码失败 / 与他人重复图）。"""
    before = len(records)
    kept = db.prune_invalid_photo(records, data_dir, print)
    dropped = before - len(kept)
    return kept, dropped


def apply_cleanup(data_dir: Path, names_file: Path, rawfile: Path,
                  category_map=None):
    db_path = data_dir / "celebs.db"
    records = db.unpack_db(db_path)
    if not records:
        print(f"[跳过] 没有可读取的数据库：{db_path}")
        return 0

    records, no_photo_count = prune_missing_photos(records, data_dir)
    kept, removed = [], {}
    if no_photo_count:
        removed.setdefault("无照片/重复图", []).append(f"{no_photo_count} 位")
    for r in records:
        cat = policy.blocked_category(r["name"])
        if not cat and not policy.is_famous(r["name"]):
            cat = "非知名"
        if not cat and category_map is not None:
            kind = category_map.get(r["name"], "unknown")
            if kind != "entertainment":
                cat = policy.CATEGORY_LABEL.get(kind, kind)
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
            "category_counts": ({"entertainment": len(kept)}
                                if category_map is not None else {}),
            "tasks": policy.report_tasks(len(kept), len(kept)
                                         if category_map is not None else 0),
            "purged": {k: len(v) for k, v in removed.items()},
            "purged_total": hits_total,
        }
        (data_dir / "build_stats.json").write_text(
            json.dumps(stats, ensure_ascii=False, indent=1), encoding="utf-8")
    elif category_map is not None:
        stats_path = data_dir / "build_stats.json"
        stats = {"updated": time.strftime("%Y-%m-%d %H:%M:%S"),
                 "category_counts": {"entertainment": len(kept)},
                 "tasks": policy.report_tasks(len(kept), len(kept)),
                 "purged": {}, "purged_total": 0}
        stats_path.write_text(json.dumps(stats, ensure_ascii=False, indent=1),
                              encoding="utf-8")
        print("[完成] 库内已全部为娱乐圈明星，刷新 build_stats.json")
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
        new_lines = []
        for ln in lines:
            n = ln.strip()
            if not n or policy.blocked_category(n) or not policy.is_famous(n):
                continue
            if category_map is not None:
                kind = category_map.get(n)
                if kind and kind != "entertainment":
                    continue
            new_lines.append(ln)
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


def cache_categories(data_dir: Path):
    """用已缓存的百科简介给候选名单分类（不联网）。"""
    cache_path = data_dir / "baike_cache.json"
    if not cache_path.exists():
        return {}
    try:
        cache = json.loads(cache_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError:
        return {}
    return {n: policy.classify_desc(d) for n, d in cache.items() if d}


def main(argv=None):
    ap = argparse.ArgumentParser(description="明星库合规体检 / 清理")
    ap.add_argument("--data-dir", default=str(DEFAULT_DATA_DIR))
    ap.add_argument("--names", default=str(DEFAULT_NAMES))
    ap.add_argument("--rawfile", default=str(DEFAULT_RAWFILE))
    ap.add_argument("--apply", action="store_true", help="执行清理（默认只体检）")
    ap.add_argument("--classify", action="store_true",
                    help="按百科简介分类，只保留娱乐圈/演艺圈明星（联网，结果本地缓存）")
    ap.add_argument("--workers", type=int, default=24, help="分类时并发线程数")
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

    cats = None
    if args.classify:
        cats = classify_names(names, data_dir, args.workers)
        print_category_report(cats)
        dropped = sum(1 for c in cats.values() if c not in ("entertainment", "unknown"))
        print(f"非娱乐圈人物 {dropped} 位将被删除；无法识别 {sum(1 for c in cats.values() if c == 'unknown')} 位保留待人工复核")
        # 候选名单里的历史缓存一并参与过滤，避免下次构建重新抓回非娱乐圈人物
        merged = cache_categories(data_dir)
        merged.update(cats)
        cats = merged

    if args.apply:
        apply_cleanup(data_dir, names_file, Path(args.rawfile), cats)


if __name__ == "__main__":
    main()
