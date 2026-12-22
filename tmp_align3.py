import importlib.util, numpy as np, cv2, itertools
from pathlib import Path
p = Path(r"D:\BeautyMe\tools\celeb_db_builder.py")
spec = importlib.util.spec_from_file_location("b", p); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
kit = m.FaceKit(Path(r"D:\BeautyMe\entry\src\main\resources\rawfile\models"))
rec = cv2.FaceRecognizerSF_create(str(Path(r"D:\BeautyMe\entry\src\main\resources\rawfile\models\sface.onnx")), "")
s = kit.sface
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
def f_cv(img):
    v=rec.feature(img).reshape(-1).astype(np.float32); v/=np.linalg.norm(v); return v
def f_ort(img, mode="rgb"):
    x = cv2.cvtColor(img,cv2.COLOR_BGR2RGB).astype(np.float32)/255.0 if mode=="rgb" else img.astype(np.float32)/255.0
    v=np.asarray(s.run(None,{s.get_inputs()[0].name:x.transpose(2,0,1)[None]})[0],np.float32).reshape(-1)[:128]
    v/=np.linalg.norm(v); return v
urls = m.baidu_image_urls("范冰冰 正面 高清", pages=1)[:8] + m.baidu_image_urls("关婷娜 正面 高清", pages=1)[:8]
crops=[]
for u in urls:
    if len(crops)>=4: break
    bgr,raw = m.download_image_bytes(u)
    if bgr is None: continue
    fs=kit.detect(bgr)
    if len(fs)!=1: continue
    pts=kit.landmarks(bgr,fs[0])
    if pts is None: continue
    crops.append(warp(bgr,pts))
for name, fn in (("cv", f_cv), ("ort_rgb", lambda im: f_ort(im,"rgb")), ("ort_bgr", lambda im: f_ort(im,"bgr"))):
    F=[fn(c) for c in crops]
    print(name, [round(float(F[i]@F[j]),3) for i,j in itertools.combinations(range(len(F)),2)])
print("same crop cv vs ort_rgb:", round(float(f_cv(crops[0])@f_ort(crops[0],"rgb")),4))
print("same crop cv vs ort_bgr:", round(float(f_cv(crops[0])@f_ort(crops[0],"bgr")),4))
cv2.imwrite(r"D:\BeautyMe\tmp_crop0.png", cv2.resize(crops[0],(224,224),interpolation=cv2.INTER_NEAREST))
cv2.imwrite(r"D:\BeautyMe\tmp_crop1.png", cv2.resize(crops[1],(224,224),interpolation=cv2.INTER_NEAREST))
