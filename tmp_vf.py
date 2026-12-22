import cv2
p=r"D:\BeautyMe\docs\screenshots\SVID_20261222_212407_1.mp4"
cap=cv2.VideoCapture(p)
cap.set(cv2.CAP_PROP_POS_FRAMES, 200)
ok, fr = cap.read()
print(ok, fr.shape if ok else None)
if ok: cv2.imwrite(r"D:\BeautyMe\tmp_vframe.jpg", fr)
cap.release()
