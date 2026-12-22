import cv2, numpy as np
img=cv2.imread(r"D:\BeautyMe\docs\screenshots\screenshot_20261222_213627_com.beauty.ayf.jpg").astype(np.float32)
out=np.clip((img-62.0)*255.0/(255.0-62.0),0,255).astype(np.uint8)
cv2.imwrite(r"D:\BeautyMe\tmp_ghostfix.jpg",out,[cv2.IMWRITE_JPEG_QUALITY,85])
print("ok")
