import importlib.util, numpy as np, json
from pathlib import Path
p = Path(r"D:\BeautyMe\tools\celeb_db_builder.py")
spec = importlib.util.spec_from_file_location("b", p); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
r = m.unpack_db(Path(r"D:\BeautyMe\celeb-data\celebs.db"))
hist = {}
for x in r: hist[len(x["samples"])] = hist.get(len(x["samples"]),0)+1
print("repo records", len(r), "samples", dict(sorted(hist.items())))
print("version", json.loads(Path(r"D:\BeautyMe\celeb-data\version.json").read_text(encoding="utf-8")))
r2 = m.unpack_db(Path(r"D:\BeautyMe\entry\src\main\resources\rawfile\models\celebs.db"))
print("rawfile", len(r2), "samples", sum(len(x["samples"]) for x in r2))
