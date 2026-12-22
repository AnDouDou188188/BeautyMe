import onnxruntime as ort, numpy as np, cv2, itertools
from pathlib import Path
mp = str(Path(r"D:\BeautyMe\entry\src\main\resources\rawfile\models\sface.onnx"))
img = cv2.imread(r"D:\BeautyMe\tmp_crop0.png")
img = cv2.resize(img, (112,112), interpolation=cv2.INTER_AREA)
rec = cv2.FaceRecognizerSF_create(mp, "")
base = rec.feature(img).reshape(-1); base/=np.linalg.norm(base)
s = ort.InferenceSession(mp, providers=["CPUExecutionProvider"])
inp = s.get_inputs()[0].name
best=[]
for order in ("bgr","rgb"):
    src = img if order=="bgr" else cv2.cvtColor(img, cv2.COLOR_BGR2RGB)
    for scale in (1.0, 1/255.0, 1/128.0):
        for mean in (0.0, 127.5, 128.0):
            x = (src.astype(np.float32)-mean)*scale
            v=np.asarray(s.run(None,{inp:x.transpose(2,0,1)[None]})[0],np.float32).reshape(-1)
            v/=np.linalg.norm(v)
            best.append((round(float(v@base),4), order, scale, mean))
best.sort(reverse=True)
for b in best[:5]: print(b)
