import importlib.util, numpy as np, json
from pathlib import Path
p = Path(r"D:\BeautyMe\tools\celeb_db_builder.py")
spec = importlib.util.spec_from_file_location("b", p); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
for name in ("celebs.db",):
    db = Path(r"D:\BeautyMe\celeb-data")/name
    recs = m.unpack_db(db)
    hist = {}
    for r in recs: hist[len(r["samples"])] = hist.get(len(r["samples"]),0)+1
    print("repo", len(recs), "samples hist", dict(sorted(hist.items())))
    # pairwise sanity on 150 random records' first sample
    rng = np.random.default_rng(0)
    idx = rng.choice(len(recs), min(150,len(recs)), replace=False)
    F=[np.asarray(recs[i]["samples"][0]["feat"],np.float32) for i in idx]
    F=np.stack([v/np.linalg.norm(v) for v in F]); S=F@F.T; np.fill_diagonal(S,-1)
    top=S.max(axis=1)
    print("max-cos mean %.3f p90 %.3f max %.3f" % (top.mean(), np.percentile(top,90), top.max()))
    fb=[r for r in recs if r["name"]=="范冰冰"]
    print("fan samples", len(fb[0]["samples"]) if fb else 0)
    print("version", json.loads((Path(r"D:\BeautyMe\celeb-data")/"version.json").read_text(encoding="utf-8")))
