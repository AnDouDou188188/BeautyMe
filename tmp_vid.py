import cv2
p=r"D:\BeautyMe\docs\screenshots\SVID_20261222_212407_1.mp4"
cap=cv2.VideoCapture(p)
print("size", int(cap.get(cv2.CAP_PROP_FRAME_WIDTH)), int(cap.get(cv2.CAP_PROP_FRAME_HEIGHT)))
print("fps", cap.get(cv2.CAP_PROP_FPS), "frames", int(cap.get(cv2.CAP_PROP_FRAME_COUNT)))
print("sec", cap.get(cv2.CAP_PROP_FRAME_COUNT)/max(1,cap.get(cv2.CAP_PROP_FPS)))
cap.release()
