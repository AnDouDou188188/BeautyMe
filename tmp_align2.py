import importlib.util, numpy as np, cv2, itertools
from pathlib import Path
p = Path(r"D:\BeautyMe\tools\celeb_db_builder.py")
spec = importlib.util.spec_from_file_location("b", p); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
kit = m.FaceKit(Path(r"D:\BeautyMe\entry\src\main\resources\rawfile\models"))
rec = cv2.FaceRecognizerSF_create(str(Path(r"D:\BeautyMe\entry\src\main\resources\rawfile\models\sface.onnx")), "")

def warp(bgr, pts):
    e1,e2 = pts[34],pts[88]
    if e1[0]>e2[0]: e1,e2 = e2,e1
    m1,m2 = pts[52],pts[61]
    if m1[0]>m2[0]: m1,m2 = m2,m1
    src = np.array([e1,e2,pts[86],m1,m2], np.float64)
    dst = np.array([[38.2946,51.6963],[73.5318,51.5014],[56.0252,71.7366],[41.5493,92.3655],[70.7299,92.2041]], np.float64)
    A=np.zeros((10,6)); b=np.zeros(10)
    for i in range(5):
        x,y=src[i]; A[i]=[x,y,1,0,0,0]; b[i]=dst[i,0]; A[5+i]=[0,0,0,x,y,1]; b[5+i]=dst[i,1]
    M=np.linalg.lstsq(A,b,rcond=None)[0].reshape(2,3).astype(np.float32)
    return cv2.warpAffine(bgr,M,(112,112),flags=cv2.INTER_LINEAR,borderMode=cv2.BORDER_CONSTANT,borderValue=(0,0,0))

def row_of(pts, score):
    xs=[float(pts[34][0]),float(pts[88][0]),float(pts[86][0]),float(pts[52][0]),float(pts[61][0])]
    ys=[float(pts[34][1]),float(pts[88][1]),float(pts[86][1]),float(pts[52][1]),float(pts[61][1])]
    return np.array(xs+ys+[float(score)], np.float32).reshape(1,15)

urls = m.baidu_image_urls("范冰冰 正面 高清", pages=1)[:8] + m.baidu_image_urls("关婷娜 正面 高清", pages=1)[:8]
items=[]
for u in urls:
    if len(items)>=4: break
    bgr,raw = m.download_image_bytes(u)
    if bgr is None: continue
    fs = kit.detect(bgr)
    if len(fs)!=1: continue
    box=fs[0]; pts=kit.landmarks(bgr,box)
    if pts is None: continue
    items.append((warp(bgr,pts), rec.alignCrop(bgr, row_of(pts, box[4]))))
print("our warp vs cv align feature cos:", round(float(rec.feature(items[0][0]).reshape(-1) @ rec.feature(items[0][1]).reshape(-1)),4) if False else "")
def f_cv(img):
    v=rec.feature(img).reshape(-1).astype(np.float32); v/=np.linalg.norm(v); return v
cvA=[f_cv(a) for a,b in items]; cvB=[f_cv(b) for a,b in items]
print("cv-feature pairwise (our warp):", [round(float(cvA[i]@cvA[j]),3) for i,j in itertools.combinations(range(4),2)])
print("cv-feature pairwise (cv align):", [round(float(cvB[i]@cvB[j]),3) for i,j in itertools.combinations(range(4),2)])
f0=rec.feature(items[0][0]).reshape(-1); f0/=np.linalg.norm(f0)
# our onnxruntime on our warp
s=kit.sface
x=cv2.cvtColor(items[0][0],cv2.COLOR_BGR2RGB).astype(np.float32)/255.0
v=np.asarray(s.run(None,{s.get_inputs()[0].name:x.transpose(2,0,1)[None]})[0],np.float32).reshape(-1); v/=np.linalg.norm(v)
print("ort vs cv feature same crop:", round(float(v@f0),4))
