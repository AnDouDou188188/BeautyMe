import importlib.util, numpy as np, cv2
from pathlib import Path
p = Path(r"D:\BeautyMe\tools\celeb_db_builder.py")
spec = importlib.util.spec_from_file_location("b", p); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
kit = m.FaceKit(Path(r"D:\BeautyMe\entry\src\main\resources\rawfile\models"))
rec = cv2.FaceRecognizerSF_create(str(Path(r"D:\BeautyMe\entry\src\main\resources\rawfile\models\sface.onnx")), "")
bgr=None; fs=[]
for u in m.baidu_image_urls("范冰冰 正面 高清", pages=1):
    bgr, raw = m.download_image_bytes(u)
    if bgr is None: continue
    fs = kit.detect(bgr)
    if len(fs)==1: break
box = fs[0]; pts = kit.landmarks(bgr, box)
e1,e2 = pts[34],pts[88]
if e1[0]>e2[0]: e1,e2 = e2,e1
m1,m2 = pts[52],pts[61]
if m1[0]>m2[0]: m1,m2 = m2,m1
src = np.array([e1,e2,pts[86],m1,m2], np.float64)
dst = np.array([[38.2946,51.6963],[73.5318,51.5014],[56.0252,71.7366],[41.5493,92.3655],[70.7299,92.2041]], np.float64)
A = np.zeros((10,6)); b=np.zeros(10)
for i in range(5):
    x,y=src[i]; A[i]=[x,y,1,0,0,0]; b[i]=dst[i,0]; A[5+i]=[0,0,0,x,y,1]; b[5+i]=dst[i,1]
M = np.linalg.lstsq(A,b,rcond=None)[0].reshape(2,3).astype(np.float32)
ours = cv2.warpAffine(bgr, M, (112,112), flags=cv2.INTER_LINEAR, borderMode=cv2.BORDER_CONSTANT, borderValue=(0,0,0))
row = np.array([float(pts[34][0]),float(pts[34][1]),float(pts[88][0]),float(pts[88][1]),float(pts[86][0]),float(pts[86][1]),float(pts[52][0]),float(pts[52][1]),float(pts[61][0]),float(pts[61][1]),float(box[4])], np.float32).reshape(1,11)
cv_al = rec.alignCrop(bgr, row)
cv2.imwrite(r"D:\BeautyMe\tmp_ours.png", cv2.resize(ours,(224,224),interpolation=cv2.INTER_NEAREST))
cv2.imwrite(r"D:\BeautyMe\tmp_cv.png", cv2.resize(cv_al,(224,224),interpolation=cv2.INTER_NEAREST))
f1 = rec.feature(ours).reshape(-1); f2 = rec.feature(cv_al).reshape(-1)
f1/=np.linalg.norm(f1); f2/=np.linalg.norm(f2)
print("opencv feature cos between our warp and alignCrop:", round(float(f1@f2),4))
f1b = rec.feature(cv2.flip(ours,1)).reshape(-1); f1b/=np.linalg.norm(f1b)
print("ours flip cos:", round(float(f1@f1b),4))

