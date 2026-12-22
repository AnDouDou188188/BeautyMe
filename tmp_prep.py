import importlib.util, numpy as np, cv2, itertools, json
from pathlib import Path
p = Path(r"D:\BeautyMe\tools\celeb_db_builder.py")
spec = importlib.util.spec_from_file_location("b", p); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
kit = m.FaceKit(Path(r"D:\BeautyMe\entry\src\main\resources\rawfile\models"))
s = kit.sface
inp = s.get_inputs()[0].name
urls = m.baidu_image_urls("范冰冰 正面 高清", pages=1)[:8] + m.baidu_image_urls("关婷娜 正面 高清", pages=1)[:8]
aligned_list = []
for u in urls:
    if len(aligned_list) >= 4: break
    bgr, raw = m.download_image_bytes(u)
    if bgr is None: continue
    fs = kit.detect(bgr)
    if len(fs) != 1: continue
    box = fs[0]; pts = kit.landmarks(bgr, box)
    if pts is None: continue
    e1,e2 = pts[34],pts[88]
    if e1[0]>e2[0]: e1,e2 = e2,e1
    m1,m2 = pts[52],pts[61]
    if m1[0]>m2[0]: m1,m2 = m2,m1
    src = np.array([e1,e2,pts[86],m1,m2], np.float64)
    dst = np.array([[38.2946,51.6963],[73.5318,51.5014],[56.0252,71.7366],[41.5493,92.3655],[70.7299,92.2041]], np.float64)
    A = np.zeros((10,6)); b = np.zeros(10)
    for i in range(5):
        x,y = src[i]
        A[i] = [x,y,1,0,0,0]; b[i] = dst[i,0]
        A[5+i] = [0,0,0,x,y,1]; b[5+i] = dst[i,1]
    sol,_,_,_ = np.linalg.lstsq(A,b,rcond=None)
    M = sol.reshape(2,3).astype(np.float32)
    al = cv2.warpAffine(bgr, M, (112,112), flags=cv2.INTER_LINEAR, borderMode=cv2.BORDER_CONSTANT, borderValue=(0,0,0))
    aligned_list.append(al)

def emb(img, mode):
    if mode == "rgb": x = cv2.cvtColor(img, cv2.COLOR_BGR2RGB).astype(np.float32)/255.0
    elif mode == "bgr": x = img.astype(np.float32)/255.0
    elif mode == "bgr_mean": x = (img.astype(np.float32)-127.5)/128.0
    else: x = (cv2.cvtColor(img, cv2.COLOR_BGR2RGB).astype(np.float32)-127.5)/128.0
    v = np.asarray(s.run(None, {inp: x.transpose(2,0,1)[None]})[0], np.float32).reshape(-1)[:128]
    n = np.linalg.norm(v); return v/n if n>0 else v

out = {}
for mode in ("rgb","bgr","bgr_mean","rgb_mean"):
    F = [emb(a, mode) for a in aligned_list]
    cs = [round(float(F[i]@F[j]),3) for i,j in itertools.combinations(range(len(F)),2)]
    out[mode] = cs
Path(r"D:\BeautyMe\tmp_prep.json").write_text(json.dumps(out, indent=1), encoding="utf-8")
print("done", len(aligned_list))
