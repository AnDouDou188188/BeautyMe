import cv2, glob, os
for f in sorted(glob.glob(r"D:\BeautyMe\docs\screenshots\*.jpg")):
    img=cv2.imdecode(__import__('numpy').fromfile(f, dtype='uint8'), cv2.IMREAD_COLOR)
    print(os.path.basename(f), img.shape[1], img.shape[0])
