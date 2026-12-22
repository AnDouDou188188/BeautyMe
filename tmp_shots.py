import cv2, os, numpy as np
SRC=r"D:\BeautyMe\docs\screenshots"
OUT=r"D:\BeautyMe\docs\store\screenshots"
os.makedirs(OUT, exist_ok=True)
picks=[
 ("screenshot_20261222_211215_com.beauty.ayf.jpg","01_star_face.jpg"),
 ("screenshot_20261222_211220_com.beauty.ayf.jpg","02_star_style.jpg"),
 ("screenshot_20261222_211236_com.beauty.ayf.jpg","03_star_updating.jpg"),
 ("screenshot_20261222_211709_com.beauty.ayf.jpg","04_photo_detail_temperament.jpg"),
 ("screenshot_20261222_211719_com.beauty.ayf.jpg","05_star_face_top10.jpg"),
 ("screenshot_20261222_211746_com.beauty.ayf.jpg","06_star_style_top10.jpg"),
 ("screenshot_20261222_212058_com.beauty.ayf.jpg","07_detail_7dim.jpg"),
 ("screenshot_20261222_212103_com.beauty.ayf.jpg","08_result_score.jpg"),
 ("screenshot_20261222_212211_com.beauty.ayf.jpg","09_live_temperament.jpg"),
 ("screenshot_20261222_212249_com.beauty.ayf.jpg","10_challenge_result.jpg"),
]
TOP, BOTTOM = 210, 190
for src, dst in picks:
    img=cv2.imread(os.path.join(SRC,src))
    h,w=img.shape[:2]
    crop=img[TOP:h-BOTTOM, :]
    ch,cw=crop.shape[:2]
    scale=1920.0/ch
    nw=int(round(cw*scale))
    fg=cv2.resize(crop,(nw,1920),interpolation=cv2.INTER_AREA)
    # 背景：cover 填充 + 高斯模糊
    bg_scale=max(1080.0/cw,1920.0/ch)
    bg=cv2.resize(crop,(int(cw*bg_scale),int(ch*bg_scale)),interpolation=cv2.INTER_AREA)
    y0=max(0,(bg.shape[0]-1920)//2); x0=max(0,(bg.shape[1]-1080)//2)
    bg=bg[y0:y0+1920, x0:x0+1080]
    bg=cv2.GaussianBlur(bg,(0,0),18)
    canvas=bg.copy()
    x=(1080-nw)//2
    canvas[0:1920, x:x+nw]=fg
    out=os.path.join(OUT,dst)
    cv2.imwrite(out,canvas,[cv2.IMWRITE_JPEG_QUALITY,88])
    print(dst, canvas.shape, os.path.getsize(out))

