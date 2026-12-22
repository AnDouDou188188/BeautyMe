import cv2, glob, os, numpy as np
files=sorted(glob.glob(r"D:\BeautyMe\docs\screenshots\*.jpg"))
thumbs=[]
for f in files:
    img=cv2.imread(f)
    h,w=img.shape[:2]
    th=cv2.resize(img,(270,610))
    name=os.path.basename(f).split('_')[1]
    cv2.putText(th,name,(6,22),cv2.FONT_HERSHEY_SIMPLEX,0.6,(0,255,0),2)
    thumbs.append(th)
rows=[]
for i in range(0,len(thumbs),7):
    row=thumbs[i:i+7]
    while len(row)<7: row.append(np.zeros_like(thumbs[0]))
    rows.append(cv2.hconcat(row))
sheet=cv2.vconcat(rows)
cv2.imwrite(r"D:\BeautyMe\tmp_sheet.jpg",sheet,[cv2.IMWRITE_JPEG_QUALITY,80])
print(sheet.shape)
