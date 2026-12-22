import onnxruntime as ort, numpy as np, cv2
from pathlib import Path
mp = str(Path(r"D:\BeautyMe\entry\src\main\resources\rawfile\models\sface.onnx"))
img = cv2.imread(r"D:\BeautyMe\tmp_crop0.png")
img = cv2.resize(img, (112,112), interpolation=cv2.INTER_AREA)
rec = cv2.FaceRecognizerSF_create(mp, "")
def f_cv(im):
    v = rec.feature(im).reshape(-1); v/=np.linalg.norm(v); return v
def f_ort(im, opt, threads):
    so = ort.SessionOptions()
    so.graph_optimization_level = opt
    so.intra_op_num_threads = threads
    s = ort.InferenceSession(mp, sess_options=so, providers=["CPUExecutionProvider"])
    x = cv2.cvtColor(im, cv2.COLOR_BGR2RGB).astype(np.float32)/255.0
    v = np.asarray(s.run(None, {s.get_inputs()[0].name: x.transpose(2,0,1)[None]})[0], np.float32).reshape(-1)[:128]
    v/=np.linalg.norm(v); return v
base = f_cv(img)
for opt,name in [(ort.GraphOptimizationLevel.ORT_DISABLE_ALL,"disable"),(ort.GraphOptimizationLevel.ORT_ENABLE_BASIC,"basic"),(ort.GraphOptimizationLevel.ORT_ENABLE_ALL,"all")]:
    for th in (1,2):
        v=f_ort(img,opt,th)
        print(name, th, "cos", round(float(v@base),4), "max", round(float(np.abs(v).max()),3))
