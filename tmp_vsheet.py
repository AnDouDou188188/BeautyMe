import cv2, numpy as np
p=r"D:\BeautyMe\docs\screenshots\SVID_20261222_213828_1.mp4"
cap=cv2.VideoCapture(p)
frames=int(cap.get(cv2.CAP_PROP_FRAME_COUNT)); fps=cap.get(cv2.CAP_PROP_FPS)
thumbs=[]
for i in range(12):
    cap.set(cv2.CAP_PROP_POS_FRAMES, int(frames*i/12))
    ok,fr=cap.read()
    if not ok: continue
    th=cv2.resize(fr,(216,488))
    cv2.putText(th,f"{i*5}s",(6,20),cv2.FONT_HERSHEY_SIMPLEX,0.6,(0,255,0),2)
    thumbs.append(th)
row1=cv2.hconcat(thumbs[:6]); row2=cv2.hconcat(thumbs[6:12])
cv2.imwrite(r"D:\BeautyMe\tmp_vsheet.jpg",cv2.vconcat([row1,row2]),[cv2.IMWRITE_JPEG_QUALITY,80])
cap.release()
