import cv2, glob, os, numpy as np
files=sorted(glob.glob(r"D:\BeautyMe\docs\screenshots\*.jpg"))
thumbs=[]
for f in files:
    img=cv2.imread(f); h,w=img.shape[:2]
    th=cv2.resize(img,(270,610))
    cv2.putText(th,os.path.basename(f).split('_')[1],(6,22),cv2.FONT_HERSHEY_SIMPLEX,0.6,(0,255,0),2)
    thumbs.append(th)
rows=[]
for i in range(0,len(thumbs),6):
    row=thumbs[i:i+6]
    while len(row)<6: row.append(np.zeros_like(thumbs[0]))
    rows.append(cv2.hconcat(row))
cv2.imwrite(r"D:\BeautyMe\tmp_sheet2.jpg",cv2.vconcat(rows),[cv2.IMWRITE_JPEG_QUALITY,80])
cap=cv2.VideoCapture(r"D:\BeautyMe\docs\screenshots\SVID_20261222_213828_1.mp4")
print("video", int(cap.get(3)), int(cap.get(4)), cap.get(5), int(cap.get(7)))
cap.release()
print("count", len(files))
