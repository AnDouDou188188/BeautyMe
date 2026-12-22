import importlib.util, numpy as np, json, random
from pathlib import Path
p = Path(r"D:\BeautyMe\tools\celeb_db_builder.py")
spec = importlib.util.spec_from_file_location("b", p); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
kit = m.FaceKit(Path(r"D:\BeautyMe\entry\src\main\resources\rawfile\models"))
recs = m.unpack_db(Path(r"D:\BeautyMe\celeb-data\celebs.db"))
random.seed(1)
sample = random.sample(recs, 60)
fb = [r for r in recs if r["name"]=="范冰冰"]
sample = fb + sample
db=[]
for r in sample:
    fp = Path(r"D:\BeautyMe\celeb-data") / r["photo"]
    import cv2
    img = cv2.imdecode(np.fromfile(str(fp), np.uint8), cv2.IMREAD_COLOR)
    if img is None: continue
    fs = kit.detect(img)
    if not fs: continue
    box=max(fs,key=lambda b:(b[2]-b[0])*(b[3]-b[1])); pts=kit.landmarks(img,box)
    if pts is None: continue
    e=kit.embed(img,pts)
    if e is None: continue
    db.append((r["name"], e))
print("db", len(db))
urls = m.baidu_image_urls("范冰冰 正面 高清", pages=2)
res=[]
for u in urls:
    if len(res)>=3: break
    bgr,raw=m.download_image_bytes(u)
    if bgr is None: continue
    fs=kit.detect(bgr)
    if len(fs)!=1: continue
    pts=kit.landmarks(bgr,fs[0])
    if pts is None: continue
    q=kit.embed(bgr,pts)
    if q is None: continue
    sc=sorted(((float(q@v),n) for n,v in db), reverse=True)
    rank=next((i+1 for i,x in enumerate(sc) if x[1]=="范冰冰"), None)
    res.append({"rank":rank,"fb":next((round(x[0],3) for x in sc if x[1]=="范冰冰"),None),
                "top":[[n,round(s,3)] for s,n in sc[:5]]})
Path(r"D:\BeautyMe\tmp_fb2.json").write_text(json.dumps(res,ensure_ascii=False,indent=1),encoding="utf-8")
print("done", len(res))
