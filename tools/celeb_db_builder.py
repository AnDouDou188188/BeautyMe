# -*- coding: utf-8 -*-
r"""
BeautyMe 明星人脸库构建工具（图形化）
================================================
功能：
  1) 名单：本地名单 + 百度下拉词自动扩充 + 百度百科人物校验（均已实测可访问）
  2) 照片：百度图片搜索接口逐张下载（有进度），严格只收「单人、正脸、清晰」照片
  3) 特征：用 App 内置同款 det_500m.onnx + 2d106det.onnx 提 106 关键点，
          计算与 C++ celeb_db.cpp 完全一致的归一化特征
  4) 加密：打包 celebs.db（RC4 经典流密码，App 端 C++ 解密）
  5) 增量：已入库明星自动跳过，可多次运行续建
  6) 上传：可选 git add/commit/push 到你自己的 GitHub 仓库

运行：
  python celeb_db_builder.py                 # 图形界面
  python celeb_db_builder.py --cli --repo-dir D:\celeb-data

依赖：
  pip install numpy opencv-python onnxruntime requests
"""

import argparse
import base64
import hashlib
import json
import math
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import traceback
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

import cv2
import numpy as np
import requests

try:
    import onnxruntime as ort
except Exception:  # pragma: no cover
    ort = None

# ============================================================
# ★ 与 C++ / ArkTS 完全一致的常量
# ============================================================
# ★ 口令不明文入库：Base64(掩码后的密钥) + 逐字节异或还原。
#   与 entry/src/main/cpp/celeb_db.cpp 的 kKeyMasked 完全等价，改动必须两端同步。
_KEY_MASK = 0x5A
_KEY_B64 = "GD87Ly4jFz93GT82Pzh3aGpobA=="
RC4_KEY = bytes(b ^ _KEY_MASK for b in base64.b64decode(_KEY_B64))
DB_MAGIC = b"BMCELEB2"
DB_MAGIC_V3 = b"BMCELEB3"
DB_MAGIC_V1 = b"BMCELEB1"
EMB_DIM = 128
FEATURE_DIM = 212
MAX_SAMPLES = 16          # 每人最多样本数（1 个中心样本 + 不同角度/年龄样本）
DEFAULT_SAMPLES = 6       # 默认每人采集的样本数
SAMPLE_DIVERSITY = 0.986  # 两个样本余弦 ≥ 该值视为重复，不再收录
DET_INPUT = 640
DET_STRIDES = (8, 16, 32)
DET_THRESH = 0.45
NMS_THRESH = 0.40
LM_SIZE = 192

DEFAULT_GH_BASE = "https://gcore.jsdelivr.net/gh/AnDouDou188188/BeautyMe@main/celeb-data"
PRESET_DIR = Path(__file__).resolve().parent
DEFAULT_NAMES = PRESET_DIR / "celeb_names.txt"
DEFAULT_PROJECT = Path(r"D:\BeautyMe")
DEFAULT_DATA_DIR = DEFAULT_PROJECT / "celeb-data"

UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/124.0 Safari/537.36")
HTTP_HEADERS = {"User-Agent": UA, "Accept-Language": "zh-CN,zh;q=0.9"}

COUNTRIES = {"中国": 0, "亚洲": 1, "欧美": 2, "其他": 3}

# ★ 内容合规策略：劣迹 / 被查 / 政治军事 / 敏感人物 + 非人物噪音，统一在 celeb_policy.py 维护
try:
    from celeb_policy import (ALLOWED_CATEGORIES, CATEGORY_LABEL, FAMOUS_NAMES,
                              NOISE, TARGET_ENTERTAINMENT_RATIO, TARGET_SIZE,
                              blocked_category, check as policy_check, classify_desc,
                              is_famous, report_tasks)
except Exception:  # pragma: no cover - 以包方式导入时
    from tools.celeb_policy import (ALLOWED_CATEGORIES, CATEGORY_LABEL, FAMOUS_NAMES,
                                    NOISE, TARGET_ENTERTAINMENT_RATIO, TARGET_SIZE,
                                    blocked_category, policy_check, classify_desc,
                                    is_famous, report_tasks)

# 本轮构建的人物分类计数（写入 build_stats.json，用于计算娱乐圈占比）
CATEGORY_COUNTS = {}


def record_category(cat: str):
    CATEGORY_COUNTS[cat] = CATEGORY_COUNTS.get(cat, 0) + 1

# 常见姓氏（百家姓 + 高频姓），用于百度下拉词扩充
SURNAMES = (
    "赵钱孙李周吴郑王冯陈褚卫蒋沈韩杨朱秦尤许何吕施张孔曹严华金魏陶姜戚谢邹喻柏水窦章"
    "云苏潘葛奚范彭郎鲁韦昌马苗凤花方俞任袁柳鲍史唐费廉岑薛雷贺倪汤滕殷罗毕郝邬安常"
    "乐于时傅皮卞齐康伍余元卜顾孟平黄和穆萧尹姚邵湛汪祁毛禹狄米贝明臧计伏成戴谈宋茅"
    "庞熊纪舒屈项祝董梁杜阮蓝闵席季麻强贾路娄危江童颜郭梅盛林刁钟徐邱骆高夏蔡田樊胡"
    "凌霍虞万支柯管卢莫经房裘解应宗丁宣邓郁单杭洪包诸左石崔吉龚程邢裴陆荣翁荀羊惠甄"
    "曲家封芮储靳松井段富巫乌焦巴弓牧山谷车侯全班仰秋仲伊宫宁仇栾暴甘厉戎祖武符刘景"
    "詹束龙叶幸司韶黎薄印宿白怀蒲邰从鄂索咸赖卓蔺屠蒙池乔阴胥能苍双闻莘党翟谭贡劳姬"
    "申扶堵冉宰郦雍桑桂濮牛寿通边扈燕冀浦尚农温别庄晏柴瞿阎慕连茹习宦艾鱼容向古易慎"
    "戈廖庾终暨居衡步都耿满弘匡国文寇广禄阙东欧沃利蔚越师巩聂晁勾敖融冷辛简饶空曾沙"
    "养鞠须丰巢关蒯相查后荆红游竺权盖益桓公"
)
COMPOUND_SURNAMES = ["欧阳", "司马", "上官", "诸葛", "东方", "皇甫", "尉迟", "公孙",
                     "慕容", "长孙", "宇文", "司徒", "夏侯", "令狐", "端木", "独孤",
                     "南宫", "西门", "百里", "呼延", "申屠", "闻人", "赫连", "澹台"]

GIVEN_CHARS = "一小大天心雨语佳嘉欣梦雅晓美丽文志建国明华永春秋冬雪海云飞龙杰宇浩俊秀玉金宝家世德仁安平康强军民光中兴正清白青红紫兰梅竹"

# ★ 分类种子：只放娱乐圈 / 演艺圈明星（演员 / 歌手 / 导演 / 模特 / 主持人），
#   政治、历史、军事、宗教、体育、科学、商业等其他领域人物一律不入库
CATEGORY_SEEDS = [
    "刘亦菲", "杨幂", "赵丽颖", "迪丽热巴", "杨紫", "刘诗诗", "唐嫣", "古力娜扎",
    "周迅", "李冰冰", "范冰冰", "章子怡", "巩俐", "周冬雨", "马思纯", "倪妮",
    "孙俪", "张柏芝", "高圆圆", "佟丽娅", "宋佳", "秦岚", "江疏影", "白鹿",
    "赵露思", "虞书欣", "鞠婧祎", "杨超越", "关晓彤", "欧阳娜娜", "张子枫", "周也",
    "肖战", "王一博", "杨洋", "李现", "龚俊", "陈晓", "胡歌", "霍建华",
    "易烊千玺", "王俊凯", "王源", "吴磊", "刘昊然", "张若昀", "罗云熙", "任嘉伦",
    "周杰伦", "林俊杰", "陈奕迅", "张学友", "刘德华", "王菲", "那英", "邓紫棋",
    "张惠妹", "蔡依林", "孙燕姿", "梁静茹", "李荣浩", "毛不易", "华晨宇", "周深",
    "章子怡", "张艺谋", "陈凯歌", "冯小刚", "徐克", "周星驰", "成龙", "周润发",
    "梁朝伟", "张曼玉", "林青霞", "王祖贤", "邱淑贞", "朱茵", "舒淇", "汤唯",
    "宋慧乔", "全智贤", "孙艺珍", "李知恩", "金高银", "朴信惠", "玄彬", "李敏镐",
    "新垣结衣", "石原里美", "桥本环奈", "长泽雅美", "绫濑遥", "木村拓哉", "堀北真希",
    "莱昂纳多·迪卡普里奥", "汤姆·克鲁斯", "布拉德·皮特", "斯嘉丽·约翰逊",
    "安吉丽娜·朱莉", "艾玛·沃特森", "安妮·海瑟薇", "娜塔莉·波特曼",
    "泰勒·斯威夫特", "碧昂丝", "阿黛尔", "贾斯汀·比伯", "迈克尔·杰克逊",
]


PERSON_KW = ["演员", "歌手", "导演", "模特", "主持人", "艺人", "明星", "运动员",
             "球员", "作家", "诗人", "画家", "音乐人", "作曲家", "舞蹈", "相声",
             "喜剧", "配音", "主播", "网红", "科学家", "企业家", "政治家", "总统",
             "皇帝", "将军", "名媛", "影星", "世界小姐", "篮球", "足球", "赛车",
             "拳击", "游泳", "体操", "数学家", "物理学家", "化学家", "生物学家",
             "医学家", "工程师", "发明家", "思想家", "哲学家", "教育家", "文学家",
             "书法家", "音乐家", "戏曲", "教练", "冠军", "宇航员", "建筑师",
             "设计师", "经济学家", "企业家", "主持人", "将军", "元帅", "革命家"]
NON_PERSON_KW = ["大学", "学院", "中学", "小学", "公司", "集团", "景区", "图书",
                 "小说", "电影", "电视剧", "歌曲", "专辑", "游戏", "城市", "省",
                 "市", "县", "区", "铁路", "公路", "品牌", "网站", "软件", "节目",
                 "综艺", "动漫", "漫画", "组合", "乐队", "球队", "俱乐部", "医院",
                 "银行", "机场", "车站", "博物馆", "公园", "酒店"]


# ============================================================
# RC4（与 celeb_db.cpp 一致）
# ============================================================
def rc4_crypt(key: bytes, data: bytes) -> bytes:
    s = list(range(256))
    j = 0
    for i in range(256):
        j = (j + s[i] + key[i % len(key)]) & 0xFF
        s[i], s[j] = s[j], s[i]
    out = bytearray(len(data))
    i = j = 0
    for k, b in enumerate(data):
        i = (i + 1) & 0xFF
        j = (j + s[i]) & 0xFF
        s[i], s[j] = s[j], s[i]
        out[k] = b ^ s[(s[i] + s[j]) & 0xFF]
    return bytes(out)


# ============================================================
# 特征（与 celeb_db.cpp ComputeFeature 逐行一致）
# ============================================================
EYE_R, EYE_L, P1, P17 = 34, 88, 1, 17


def compute_feature(pts: np.ndarray):
    pts = np.asarray(pts, dtype=np.float32)
    if pts.shape != (106, 2) or not np.isfinite(pts).all():
        return None
    rx, ry = float(pts[EYE_R][0]), float(pts[EYE_R][1])
    lx, ly = float(pts[EYE_L][0]), float(pts[EYE_L][1])
    dx, dy = lx - rx, ly - ry
    ed = math.hypot(dx, dy)
    if ed <= 1.0:
        return None
    ang = math.atan2(dy, dx)
    ca, sa = math.cos(-ang), math.sin(-ang)
    cx, cy = (rx + lx) * 0.5, (ry + ly) * 0.5
    x = (pts[:, 0] - cx) / ed
    y = (pts[:, 1] - cy) / ed
    tx = x * ca - y * sa
    ty = x * sa + y * ca
    tmp = np.stack([tx, ty], axis=1).astype(np.float64)
    if tmp[P1][0] < tmp[P17][0]:
        tmp[:, 0] = -tmp[:, 0]
    tmp[:, 0] -= tmp[:, 0].mean()
    tmp[:, 1] -= tmp[:, 1].mean()
    n = float(np.sqrt((tmp * tmp).sum()))
    if n <= 1e-6:
        return None
    return (tmp / n).astype(np.float32).reshape(-1)


# ============================================================
# 人脸模型（与 FaceNet.cpp 相同解码 / 对齐）
# ============================================================
class FaceKit:
    def __init__(self, model_dir: Path):
        if ort is None:
            raise RuntimeError("缺少 onnxruntime：pip install onnxruntime")
        det = Path(model_dir) / "det_500m.onnx"
        lm = Path(model_dir) / "2d106det.onnx"
        sface = Path(model_dir) / "sface.onnx"
        if not det.exists() or not lm.exists():
            raise RuntimeError(f"未找到模型：{det} / {lm}")
        so = ort.SessionOptions()
        so.intra_op_num_threads = 2
        so.inter_op_num_threads = 1
        so.log_severity_level = 3
        self.det = ort.InferenceSession(str(det), sess_options=so,
                                        providers=["CPUExecutionProvider"])
        self.lm = ort.InferenceSession(str(lm), sess_options=so,
                                       providers=["CPUExecutionProvider"])
        self.det_in = self.det.get_inputs()[0].name
        self.det_outs = [o.name for o in self.det.get_outputs()]
        self.lm_in = self.lm.get_inputs()[0].name
        self.lm_out = self.lm.get_outputs()[0].name
        self.sface = None
        if sface.exists():
            self.sface = ort.InferenceSession(str(sface), sess_options=so,
                                              providers=["CPUExecutionProvider"])
            self.sface_in = self.sface.get_inputs()[0].name
            self.sface_out = self.sface.get_outputs()[0].name
        if len(self.det_outs) != 9:
            raise RuntimeError(f"det 输出应为 9 个，实际 {len(self.det_outs)}")

    # ★ embed：SFace 128 维特征（与 FaceNet.cpp face_embed_points 完全一致）：
    #   双眼（按 x 排序）+ 鼻尖 3 点仿射到 112×112，RGB/255，L2 归一化
    def embed(self, bgr, pts):
        if self.sface is None:
            return None
        e1, e2 = pts[34], pts[88]
        if e1[0] > e2[0]:
            e1, e2 = e2, e1
        m1, m2 = pts[52], pts[61]
        if m1[0] > m2[0]:
            m1, m2 = m2, m1
        src = np.array([e1, e2, pts[86], m1, m2], dtype=np.float64)
        dst = np.array([[38.2946, 51.6963], [73.5318, 51.5014],
                        [56.0252, 71.7366], [41.5493, 92.3655],
                        [70.7299, 92.2041]], dtype=np.float64)
        # 5 点最小二乘仿射（与 C++ 完全一致）
        A = np.zeros((10, 6)); b = np.zeros(10)
        for i in range(5):
            x, y = src[i]
            A[i] = [x, y, 1, 0, 0, 0]
            b[i] = dst[i, 0]
            A[5 + i] = [0, 0, 0, x, y, 1]
            b[5 + i] = dst[i, 1]
        sol, _, _, _ = np.linalg.lstsq(A, b, rcond=None)
        M = sol.reshape(2, 3).astype(np.float32)
        aligned = cv2.warpAffine(bgr, M, (112, 112), flags=cv2.INTER_LINEAR,
                                 borderMode=cv2.BORDER_CONSTANT,
                                 borderValue=(0, 0, 0))
        rgb = cv2.cvtColor(aligned, cv2.COLOR_BGR2RGB).astype(np.float32)
        blob = rgb.transpose(2, 0, 1)[None]
        v1 = np.asarray(self.sface.run([self.sface_out], {self.sface_in: blob})[0],
                        dtype=np.float64).reshape(-1)[:128]
        flip = cv2.flip(aligned, 1)
        rgb2 = cv2.cvtColor(flip, cv2.COLOR_BGR2RGB).astype(np.float32)
        v2 = np.asarray(self.sface.run([self.sface_out],
                                       {self.sface_in: rgb2.transpose(2, 0, 1)[None]})[0],
                        dtype=np.float64).reshape(-1)[:128]
        v = v1 + v2
        n = float(np.linalg.norm(v))
        if n <= 1e-9:
            return None
        return (v / n).astype(np.float32)

    def detect(self, bgr):
        h, w = bgr.shape[:2]
        scale = min(DET_INPUT / w, DET_INPUT / h)
        nw, nh = max(1, round(w * scale)), max(1, round(h * scale))
        small = cv2.resize(bgr, (nw, nh), interpolation=cv2.INTER_LINEAR)
        canvas = np.full((DET_INPUT, DET_INPUT, 3), 114, dtype=np.uint8)
        px, py = (DET_INPUT - nw) // 2, (DET_INPUT - nh) // 2
        canvas[py:py + nh, px:px + nw] = small
        rgb = cv2.cvtColor(canvas, cv2.COLOR_BGR2RGB)
        blob = ((rgb.astype(np.float32) - 127.5) / 128.0).transpose(2, 0, 1)[None]
        outs = self.det.run(self.det_outs, {self.det_in: blob})
        cands = []
        for si, stride in enumerate(DET_STRIDES):
            cols = DET_INPUT // stride
            k = cols * cols
            scores = np.asarray(outs[si]).reshape(-1)
            bbox = np.asarray(outs[si + 3]).reshape(-1)
            kps = np.asarray(outs[si + 6]).reshape(-1)
            if scores.size < k * 2 or bbox.size < k * 8 or kps.size < k * 20:
                continue
            for i in range(k * 2):
                sc = float(scores[i])
                if sc < DET_THRESH:
                    continue
                cell = i // 2
                ax = float((cell % cols) * stride)
                ay = float((cell // cols) * stride)
                b = [ax - bbox[i * 4] * stride, ay - bbox[i * 4 + 1] * stride,
                     ax + bbox[i * 4 + 2] * stride, ay + bbox[i * 4 + 3] * stride]
                kp = [ax + kps[i * 10 + n] * stride for n in range(10)]
                cands.append((b, sc, kp))
        if not cands:
            return []
        cands.sort(key=lambda c: c[1], reverse=True)
        keep = []
        for c in cands:
            if all(iou(c[0], k[0]) <= NMS_THRESH for k in keep):
                keep.append(c)
            if len(keep) >= 8:
                break
        res = []
        for b, sc, _ in keep:
            res.append(((b[0] - px) / scale, (b[1] - py) / scale,
                        (b[2] - px) / scale, (b[3] - py) / scale, sc))
        return res

    def landmarks(self, bgr, box):
        x1, y1, x2, y2 = box[:4]
        w, h = x2 - x1, y2 - y1
        if w < 4 or h < 4:
            return None
        s = LM_SIZE / (max(w, h) * 1.5)
        cx, cy = (x1 + x2) * 0.5, (y1 + y2) * 0.5
        m = np.array([[1.0 / s, 0.0, cx - (LM_SIZE * 0.5) / s],
                      [0.0, 1.0 / s, cy - (LM_SIZE * 0.5) / s]], dtype=np.float32)
        warp = cv2.warpAffine(bgr, m, (LM_SIZE, LM_SIZE),
                              flags=cv2.INTER_LINEAR | cv2.WARP_INVERSE_MAP,
                              borderMode=cv2.BORDER_CONSTANT, borderValue=(0, 0, 0))
        rgb = cv2.cvtColor(warp, cv2.COLOR_BGR2RGB)
        blob = rgb.astype(np.float32).transpose(2, 0, 1)[None]
        out = np.asarray(self.lm.run([self.lm_out], {self.lm_in: blob})[0]).reshape(-1)
        if out.size < 212:
            return None
        pred = out[-212:].reshape(106, 2)
        half = LM_SIZE * 0.5
        q = (pred + 1.0) * half
        if not ((q > -24).all() and (q < LM_SIZE + 24).all()):
            return None
        pts = (q - half) / s
        pts[:, 0] += cx
        pts[:, 1] += cy
        return pts


def iou(a, b) -> float:
    ix1, iy1 = max(a[0], b[0]), max(a[1], b[1])
    ix2, iy2 = min(a[2], b[2]), min(a[3], b[3])
    iw, ih = max(0.0, ix2 - ix1), max(0.0, iy2 - iy1)
    inter = iw * ih
    if inter <= 0:
        return 0.0
    aa = max(1e-6, (a[2] - a[0]) * (a[3] - a[1]))
    bb = max(1e-6, (b[2] - b[0]) * (b[3] - b[1]))
    return inter / (aa + bb - inter)


# ---------------- 严格「单人正脸」校验 ----------------
def check_face(pts, box, img_w, img_h, score):
    """返回 (ok, reason)。只接受可做人脸识别的单人正脸照。"""
    x1, y1, x2, y2 = box[:4]
    fw, fh = x2 - x1, y2 - y1
    if score < 0.55:
        return False, "检测分低"
    if fw < 110 or fh < 110:
        return False, "人脸太小"
    if min(img_w, img_h) < 360:
        return False, "原图分辨率低"
    if fw > img_w * 0.92 or fh > img_h * 0.98:
        return False, "人脸过大/裁切"
    if fw < img_w * 0.08:
        return False, "人脸占比过小"
    if x1 <= 1 or x2 >= img_w - 2:
        return False, "脸贴边"
    if not np.isfinite(pts).all():
        return False, "关键点缺失"
    rx, ry = pts[EYE_R]
    lx, ly = pts[EYE_L]
    ed = math.hypot(lx - rx, ly - ry)
    if ed < 30:
        return False, "双眼距离过小"
    ratio = ed / max(1.0, fw)
    if ratio < 0.24 or ratio > 0.58:
        return False, f"瞳距比异常{ratio:.2f}"
    ang = abs(math.degrees(math.atan2(ly - ry, lx - rx)))
    if ang > 15:
        return False, f"头部倾斜{ang:.0f}°"
    nx, ny = pts[86]
    if abs(nx - (rx + lx) * 0.5) > ed * 0.45:
        return False, "侧脸/鼻梁偏移"
    if not (ny > (ry + ly) * 0.5 + ed * 0.06):
        return False, "仰头/低头"
    mx, my = pts[57]
    if not (ny < my < y2):
        return False, "嘴部关键点异常"
    if abs(mx - nx) > ed * 0.55:
        return False, "侧脸"
    c1x, c17x = pts[1][0], pts[17][0]
    if abs((c1x + c17x) * 0.5 - nx) > ed * 0.50:
        return False, "轮廓不对称"
    if (pts[:, 0].max() - pts[:, 0].min()) < fw * 0.72:
        return False, "轮廓点覆盖不足"
    if pts[33][1] < 0 or pts[87][1] < 0 or pts[52][1] > img_h - 1:
        return False, "五官越界"
    return True, "ok"


# ============================================================
# 名单：百度下拉词扩充 + 百度百科校验（均已实测可访问）
# ============================================================
BAD_SUB = ["的拼音", "组词", "部首", "笔顺", "天气", "大学", "航空", "学院", "公司",
           "股票", "官网", "是什么", "怎么样", "图片", "简历", "作品", "电影",
           "电视剧", "演员表", "明星", "小说", "游戏", "动漫", "漫画", "下载",
           "直播", "视频", "歌曲", "歌词", "生日", "身高", "体重", "年龄", "老婆",
           "老公", "男友", "女友", "结婚", "离婚", "去世", "资料", "简介", "个人",
           "微博", "抖音", "淘宝", "京东", "手机", "电脑", "价格", "什么意思",
           "怎么读", "读音", "英文", "排名", "名单", "大全", "近况", "最新"]


def baidu_suggest(prefix: str):
    try:
        r = requests.get("https://suggestion.baidu.com/su",
                         params={"wd": prefix, "json": 1},
                         headers={"User-Agent": UA}, timeout=8)
        text = r.content.decode("gbk", "ignore")
        m = re.search(r"\{.*\}", text, re.S)
        if not m:
            return []
        data = json.loads(m.group(0))
        return [str(x.get("q", "")).strip() for x in data.get("g", [])]
    except Exception:
        return []


def clean_name(q: str):
    q = re.sub(r"[\s\"'<>|]+", "", q)
    if not (2 <= len(q) <= 12):
        return None
    if not re.fullmatch(r"[\u4e00-\u9fa5·]+", q):
        return None
    if "·" in q and not (5 <= len(q) <= 12):
        return None
    if any(b in q for b in BAD_SUB):
        return None
    return q


_SESSION = requests.Session()
_SESSION.headers.update({
    "User-Agent": UA,
    "Referer": "https://baike.baidu.com/",
})
_BAIKE_CACHE = {}


def baike_info(name: str):
    """百度百科人物简介：优先轻量 openapi（约 10~20KB），失败再用手机版页面。
    返回简介文本或 None。"""
    if name in _BAIKE_CACHE:
        return _BAIKE_CACHE[name]
    # ① 轻量接口（快、流量小）
    try:
        r = _SESSION.get("https://baike.baidu.com/api/openapi/BaikeLemmaCardApi",
                         params={"scope": "103", "format": "json", "appid": "379020",
                                 "bk_key": name, "bk_length": "600"}, timeout=8)
        if r.status_code == 200:
            data = r.json()
            text = data.get("abstract") or data.get("desc") or ""
            text = re.sub(r"\s+", " ", str(text)).strip()
            if text:
                _BAIKE_CACHE[name] = text
                return text
    except Exception:
        pass
    # ② 手机版 meta description（偶发限流，重试 2 次）
    for attempt in range(2):
        try:
            u = "https://wapbaike.baidu.com/item/" + requests.utils.quote(name)
            r = _SESSION.get(u, timeout=15)
            if r.status_code == 200:
                r.encoding = "utf-8"
                m = re.search(r'<meta[^>]+name="description"[^>]+content="(.*?)"',
                              r.text, re.S)
                if m:
                    desc = re.sub(r"\s+", " ", m.group(1)).strip()
                    if desc:
                        _BAIKE_CACHE[name] = desc
                        return desc
        except Exception:
            pass
        time.sleep(0.4 + attempt * 0.8)
    _BAIKE_CACHE[name] = None
    return None


def judge_person(name: str, desc: str):
    if not desc:
        return None
    lead = desc.strip()
    # ★ 合规策略优先：名单黑名单 / 非人物噪音 / 政治军事宗教涉案一律排除
    cat_hit = blocked_category(name)
    if cat_hit:
        return None
    # ★ 只收知名明星白名单中的人物，名不见经传的小人物一律排除
    if not is_famous(name):
        return None
    keep, category, _reason = policy_check(name, lead[:400])
    if not keep:
        return None
    # 词条必须就是这个人本身（排除《作品》、姓氏、物品等词条）
    if not lead.startswith(name):
        return None
    if lead.startswith("《") or "姓氏" in lead[:40]:
        return None
    body = lead[:240]
    # 排除"是某大学/公司/城市/作品"这类非人物词条
    if re.search(r"是.{0,12}(大学|学院|公司|集团|城市|景区|品牌|网站|软件|"
                 r"游戏|电影|电视剧|歌曲|专辑|图书|小说|球队|俱乐部)", lead[:80]):
        return None
    if not any(k in body for k in PERSON_KW):
        return None
    gender = -1
    if any(k in body for k in ["女演员", "女歌手", "女模", "女主持", "女作家",
                               "女诗人", "女画家", "女性", "女明星"]):
        gender = 0
    elif any(k in body for k in ["男演员", "男歌手", "男模", "男主持", "男作家",
                                 "男诗人", "男画家", "男性", "男明星"]):
        gender = 1
    elif "女" in body:
        gender = 0
    elif "男" in body:
        gender = 1
    country = 3
    if any(k in body for k in ["中国", "香港", "台湾", "澳门", "内地"]):
        country = 0
    elif any(k in body for k in ["韩国", "日本", "印度", "泰国", "新加坡", "越南",
                                 "菲律宾", "马来西亚", "印度尼西亚", "亚洲"]):
        country = 1
    elif any(k in body for k in ["美国", "英国", "法国", "德国", "意大利", "西班牙",
                                 "加拿大", "澳大利亚", "俄罗斯", "欧洲", "瑞典",
                                 "丹麦", "荷兰", "爱尔兰", "巴西", "阿根廷"]):
        country = 2
    era = 0
    born = re.search(r"[（(]\s*(\d{3,4})\s*年", body)
    if re.search(r"\d{4}\s*年\s*[—\-－]\s*\d{4}\s*年", body) or "逝世" in body or "去世" in body:
        era = 2 if not born or int(born.group(1)) < 1912 else 1
    elif born and int(born.group(1)) < 1949:
        era = 1
    record_category(category)
    return (gender, country, era)


def load_names(path: Path):
    """读取名单，并按合规策略 + 知名明星白名单双重过滤。"""
    names, seen = [], set()
    skipped = 0
    if path.exists():
        for line in path.read_text(encoding="utf-8-sig").splitlines():
            n = line.strip()
            if not n or n.startswith("#") or n in seen:
                continue
            if blocked_category(n) or not is_famous(n):
                skipped += 1
                continue
            seen.add(n)
            names.append(n)
    if skipped:
        print(f"[名单] 已跳过 {skipped} 个负面/敏感/非知名姓名（celeb_policy.py）")
    # ★ 知名明星白名单是唯一准入名册：名单文件里没有的白名单明星也纳入计划
    for n in FAMOUS_NAMES:
        if n in seen or blocked_category(n):
            continue
        seen.add(n)
        names.append(n)
    return names



class NameExpander:
    def __init__(self, log, cb):
        self.log = log
        self.cb = cb

    def _suggest_all(self, prefixes, stop):
        out = []
        done = 0

        def work(p):
            return baidu_suggest(p)

        with ThreadPoolExecutor(max_workers=24) as ex:
            futs = [ex.submit(work, p) for p in prefixes]
            for f in as_completed(futs):
                if stop():
                    break
                qs = f.result()
                done += 1
                if done % 20 == 0:
                    self.cb(done, len(prefixes), f"抓取下拉词 {done}/{len(prefixes)}")
                for q in qs:
                    c = clean_name(q)
                    if c:
                        out.append(c)
        return out

    def expand(self, seeds, target, stop):
        """知名明星白名单直出：不再用姓氏下拉词抓取路人姓名。
        只对白名单内、尚未入库的明星做百科校验并缓存。"""
        t_start = time.time()
        all_seeds = []
        seed_seen = set()
        for n in list(FAMOUS_NAMES) + CATEGORY_SEEDS + list(seeds):
            if n and n not in seed_seen and not blocked_category(n):
                seed_seen.add(n)
                all_seeds.append(n)
        cand = all_seeds[:max(0, int(target))]
        self.log(f"[名单] 知名明星白名单候选 {len(cand)} 位（不抓取下拉词路人）")
        self.log(f"[名单] 百科校验 {len(cand)} 个候选…")
        valid, vseen = [], set()
        total = len(cand)
        done = 0

        def verify(n):
            return n, baike_info(n)

        with ThreadPoolExecutor(max_workers=24) as ex:
            futs = [ex.submit(verify, n) for n in cand]
            for f in as_completed(futs):
                if stop():
                    for x in futs:
                        x.cancel()
                    break
                n, desc = f.result()
                done += 1
                if done % 25 == 0:
                    self.cb(done, total, f"百科校验 {done}/{total} · 已确认人物 {len(valid)}")
                info = judge_person(n, desc)
                if info and n not in vseen:
                    vseen.add(n)
                    valid.append((n, info))
        self.cb(done, total, f"百科校验完成 · 有效人物 {len(valid)}")
        elapsed = time.time() - t_start
        self.log(f"[名单] 校验完成：{len(valid)} 位知名明星，耗时 {elapsed:.0f}s")
        seed_order = {n: i for i, n in enumerate(cand)}
        valid.sort(key=lambda x: seed_order.get(x[0], 1 << 30))
        return valid


# ============================================================
# 百度图片下载（JSON 接口，逐张下载 → 精确进度）
# ============================================================
def baidu_image_urls(word: str, pages=4, rn=30):
    out = []
    for pn in range(0, pages * rn, rn):
        params = {
            "tn": "resultjson_com", "ipn": "rj", "ct": "201326592", "is": "",
            "fp": "result", "queryWord": word, "cl": "2", "lm": "-1",
            "ie": "utf-8", "oe": "utf-8", "word": word, "pn": pn, "rn": rn,
        }
        try:
            r = requests.get("https://image.baidu.com/search/acjson", params=params,
                             headers={**HTTP_HEADERS, "Referer": "https://image.baidu.com/"},
                             timeout=15)
            r.encoding = "utf-8"
            urls = re.findall(r'"(?:middleURL|thumbURL|hoverURL)":"(https?:[^"]+)"', r.text)
            for u in urls:
                u = u.replace("\\/", "/")
                if u.startswith("http"):
                    out.append(u)
        except Exception:
            pass
    seen, res = set(), []
    for u in out:
        key = u.split("?")[0]
        if key in seen:
            continue
        seen.add(key)
        res.append(u)
    return res


def download_image_bytes(url: str):
    try:
        r = requests.get(url, headers={**HTTP_HEADERS, "Referer": "https://image.baidu.com/"},
                         timeout=12)
        if r.status_code != 200 or len(r.content) < 4096:
            return None, None
        arr = np.frombuffer(r.content, dtype=np.uint8)
        img = cv2.imdecode(arr, cv2.IMREAD_COLOR)
        return img, r.content
    except Exception:
        return None, None


# ============================================================
# 打包 / 解包
# ============================================================
def pack_db(records) -> bytes:
    """v3：多样本（中心样本 + 不同角度/年龄），int8/int16 量化后更小；v2：单样本浮点。"""
    use_v3 = True   # 新库统一写 v3：支持多样本，且量化后体积更小（App 兼容 v1/v2）
    if use_v3:
        return _pack_db_v3(records)
    """v2：每条 = 名称/属性/照片路径 + SFace 128 维特征 + 106 点几何 212 维"""
    buf = bytearray()
    buf += DB_MAGIC
    buf += int(len(records)).to_bytes(4, "little")
    buf += int(EMB_DIM).to_bytes(4, "little")
    buf += int(FEATURE_DIM).to_bytes(4, "little")
    for r in records:
        name = r["name"].encode("utf-8")[:65535]
        photo = r["photo"].encode("utf-8")[:65535]
        buf += len(name).to_bytes(2, "little") + name
        g = int(r.get("gender", -1)) & 0xFF
        c = int(r.get("country", 3)) & 0xFF
        e = int(r.get("era", 0)) & 0xFF
        buf += bytes([g, c, e])
        buf += len(photo).to_bytes(2, "little") + photo
        emb = np.asarray(r["feat"], dtype="<f4").reshape(-1)
        if emb.size != EMB_DIM:
            raise ValueError("SFace 特征维度不符")
        buf += emb.tobytes()
        geo = np.asarray(r["geo"], dtype="<f4").reshape(-1)
        if geo.size != FEATURE_DIM:
            raise ValueError("几何特征维度不符")
        buf += geo.tobytes()
    return rc4_crypt(RC4_KEY, bytes(buf))


def _l2norm(v):
    v = np.asarray(v, dtype=np.float32).reshape(-1)
    n = float(np.sqrt((v * v).sum()))
    return v / n if n > 1e-6 else v


def _q8(v) -> bytes:
    q = np.clip(np.rint(_l2norm(v) * 127.0), -127, 127).astype(np.int8)
    return q.tobytes()


def _q16(v) -> bytes:
    q = np.clip(np.rint(_l2norm(v) * 32767.0), -32767, 32767).astype("<i2")
    return q.tobytes()


def _pack_db_v3(records) -> bytes:
    """v3：magic + count/embDim/geoDim，每条附样本数 + 量化样本（int8 + int16）。
    体积约为 v2 的 1/2.5，仍足以维持余弦精度。"""
    buf = bytearray()
    buf += DB_MAGIC_V3
    buf += int(len(records)).to_bytes(4, "little")
    buf += int(EMB_DIM).to_bytes(4, "little")
    buf += int(FEATURE_DIM).to_bytes(4, "little")
    for r in records:
        samples = r.get("samples") or []
        if not samples:
            samples = [{"feat": r["feat"], "geo": r["geo"]}]
        samples = samples[:MAX_SAMPLES]
        name = r["name"].encode("utf-8")[:65535]
        photo = r["photo"].encode("utf-8")[:65535]
        buf += len(name).to_bytes(2, "little") + name
        buf += bytes([int(r.get("gender", -1)) & 0xFF,
                      int(r.get("country", 3)) & 0xFF,
                      int(r.get("era", 0)) & 0xFF])
        buf += len(photo).to_bytes(2, "little") + photo
        buf += bytes([len(samples)])
        for s in samples:
            buf += _q8(s["feat"])
            buf += _q16(s["geo"])
    return rc4_crypt(RC4_KEY, bytes(buf))


def unpack_db(path: Path):
    if not path.exists():
        return []
    plain = rc4_crypt(RC4_KEY, path.read_bytes())
    magic = plain[:8]
    if magic == DB_MAGIC_V1:
        cnt = int.from_bytes(plain[8:12], "little")
        dim = int.from_bytes(plain[12:16], "little")
        off = 16
        out = []
        for _ in range(cnt):
            nl = int.from_bytes(plain[off:off + 2], "little"); off += 2
            name = plain[off:off + nl].decode("utf-8"); off += nl
            g, c, e = plain[off], plain[off + 1], plain[off + 2]; off += 3
            pl = int.from_bytes(plain[off:off + 2], "little"); off += 2
            photo = plain[off:off + pl].decode("utf-8"); off += pl
            feat = np.frombuffer(plain[off:off + dim * 4], dtype="<f4").copy()
            off += dim * 4
            out.append({"name": name, "photo": photo, "gender": g, "country": c,
                        "era": e, "feat": feat, "geo": feat,
                        "samples": [{"feat": feat, "geo": feat}]})
        return out
    if magic == DB_MAGIC_V3:
        return _unpack_db_v3(plain)
    if magic != DB_MAGIC:
        return []
    cnt = int.from_bytes(plain[8:12], "little")
    emb_dim = int.from_bytes(plain[12:16], "little")
    geo_dim = int.from_bytes(plain[16:20], "little")
    off = 20
    out = []
    for _ in range(cnt):
        nl = int.from_bytes(plain[off:off + 2], "little"); off += 2
        name = plain[off:off + nl].decode("utf-8"); off += nl
        g, c, e = plain[off], plain[off + 1], plain[off + 2]; off += 3
        pl = int.from_bytes(plain[off:off + 2], "little"); off += 2
        photo = plain[off:off + pl].decode("utf-8"); off += pl
        feat = np.frombuffer(plain[off:off + emb_dim * 4], dtype="<f4").copy()
        off += emb_dim * 4
        geo = np.frombuffer(plain[off:off + geo_dim * 4], dtype="<f4").copy()
        off += geo_dim * 4
        out.append({"name": name, "photo": photo, "gender": g, "country": c,
                    "era": e, "feat": feat, "geo": geo,
                    "samples": [{"feat": feat, "geo": geo}]})
    return out


def _unpack_db_v3(plain: bytes):
    cnt = int.from_bytes(plain[8:12], "little")
    emb_dim = int.from_bytes(plain[12:16], "little")
    geo_dim = int.from_bytes(plain[16:20], "little")
    off = 20
    out = []
    for _ in range(cnt):
        nl = int.from_bytes(plain[off:off + 2], "little"); off += 2
        name = plain[off:off + nl].decode("utf-8"); off += nl
        g, c, e = plain[off], plain[off + 1], plain[off + 2]; off += 3
        pl = int.from_bytes(plain[off:off + 2], "little"); off += 2
        photo = plain[off:off + pl].decode("utf-8"); off += pl
        ns = plain[off]; off += 1
        samples = []
        for _s in range(ns):
            emb = np.frombuffer(plain[off:off + emb_dim], dtype=np.int8).astype(np.float32)
            off += emb_dim
            geo = np.frombuffer(plain[off:off + geo_dim * 2], dtype="<i2").astype(np.float32)
            off += geo_dim * 2
            samples.append({"feat": _l2norm(emb / 127.0), "geo": _l2norm(geo / 32767.0)})
        if not samples:
            continue
        out.append({"name": name, "photo": photo, "gender": g, "country": c,
                    "era": e, "feat": samples[0]["feat"], "geo": samples[0]["geo"],
                    "samples": samples})
    return out


def feature_sanity(records, limit=120):
    """抽样不同明星之间的“最大余弦”均值：正常约 0.3~0.45；>0.85 说明特征损坏
    （例如旧进程仍在用错误预处理）。返回 float 或 None。"""
    vecs = []
    step = max(1, len(records) // limit)
    for r in records[::step][:limit]:
        s = (r.get("samples") or [])
        if not s:
            continue
        v = np.asarray(s[0]["feat"], dtype=np.float32).reshape(-1)
        n = float(np.linalg.norm(v))
        if v.size != EMB_DIM or n <= 1e-6:
            continue
        vecs.append(v / n)
    if len(vecs) < 8:
        return None
    F = np.stack(vecs)
    S = F @ F.T
    np.fill_diagonal(S, -2.0)
    return float(S.max(axis=1).mean())


def prune_invalid_photo(records, repo_dir, log=print):
    """剔除"没有最终照片"的明星：
    1. photo 字段为空 / 文件不存在 / 文件过小 / 无法解码；
    2. 多个人物共用同一张照片（重复图，说明其中一条并非本人最终照）。
       同图时保留"文件名包含本人姓名且样本最多"的那条。
    返回保留后的 records。"""
    repo_dir = Path(repo_dir)
    good, bad = [], []
    for r in records:
        rel = r.get("photo") or ""
        p = repo_dir / rel if rel else None
        ok = bool(rel) and p is not None and p.exists() and p.stat().st_size > 1024
        if ok:
            img = cv2.imdecode(np.fromfile(str(p), dtype=np.uint8), cv2.IMREAD_COLOR)
            ok = img is not None
        (good if ok else bad).append(r)

    total_bad = len(bad)
    if bad:
        log(f"[清理] 删除 {len(bad)} 位无照片/损坏照片的明星："
            + "、".join((r.get('name') or '?') for r in bad[:10])
            + ("…" if len(bad) > 10 else ""))

    # 同图去重
    by_hash = {}
    import hashlib
    for r in good:
        p = repo_dir / r["photo"]
        try:
            digest = hashlib.md5(p.read_bytes()).hexdigest()
        except OSError:
            bad.append(r)
            total_bad += 1
            continue
        by_hash.setdefault(digest, []).append(r)

    kept, dup_dropped = [], 0
    for group in by_hash.values():
        if len(group) == 1:
            kept.append(group[0])
            continue

        def rank(rec):
            name = rec.get("name") or ""
            own = 1 if name and name in Path(rec["photo"]).name else 0
            return (own, len(rec.get("samples") or []), rec.get("used") or 0)

        group_sorted = sorted(group, key=rank, reverse=True)
        kept.append(group_sorted[0])
        for r in group_sorted[1:]:
            bad.append(r)
            dup_dropped += 1
    if dup_dropped:
        log(f"[清理] 删除 {dup_dropped} 位与他人共用同一张照片的明星（重复图）")
        log("       示例：" + "、".join((r.get('name') or '?') for r in bad[-dup_dropped:][:10]))
    return kept


def safe_file(s: str) -> str:
    return re.sub(r"[^\w\u4e00-\u9fa5-]+", "_", s)[:40]


# ---------------- 重建：清空照片/数据库，保留明星名单 ----------------
# ---------------- 重建：清空照片/数据库，保留明星名单 ----------------
def clear_build_outputs(repo_dir, rawfile_models=None, log=print):
    repo_dir = Path(repo_dir)
    for name in ("celebs.db", "manifest.json", "failures.txt"):
        p = repo_dir / name
        if p.exists():
            try:
                p.unlink()
            except Exception as e:
                log(f"[重建] 删除 {p} 失败：{e}")
    photos = repo_dir / "photos"
    if photos.exists():
        shutil.rmtree(photos, ignore_errors=True)
    photos.mkdir(parents=True, exist_ok=True)
    if rawfile_models:
        raw = Path(rawfile_models)
        p = raw / "celebs.db"
        if p.exists():
            try:
                p.unlink()
            except Exception as e:
                log(f"[重建] 删除内置库失败：{e}")
        bundled = raw / "celeb_photos"
        if bundled.exists():
            shutil.rmtree(bundled, ignore_errors=True)
    log("[重建] 已清空数据库与全部明星照片（名单与名单缓存保留）")


# ---------------- 明星经典照：以人脸为中心统一裁成 640×640，高质量但不臃肿 ----------------
STAR_PHOTO_SIZE = 640
STAR_PHOTO_QUALITY = 86


def eval_photo_quality(bgr, box):
    """经典照优选打分：清晰度最高 + 背景相对干净 + 肤质最好。
    返回 (score, metrics)；score 越大越好。"""
    h, w = bgr.shape[:2]
    x1 = max(0, min(w - 2, int(box[0])))
    y1 = max(0, min(h - 2, int(box[1])))
    x2 = max(x1 + 2, min(w, int(box[2])))
    y2 = max(y1 + 2, min(h, int(box[3])))
    gray = cv2.cvtColor(bgr, cv2.COLOR_BGR2GRAY)

    # ① 清晰度：人脸区域拉普拉斯方差（缩放到统一宽度，避免分辨率偏置）
    face_gray = gray[y1:y2, x1:x2]
    fh, fw = face_gray.shape
    if fw < 8 or fh < 8:
        return -1e9, {}
    tw = 160
    th = max(2, int(round(fh * tw / fw)))
    fg = cv2.resize(face_gray, (tw, th), interpolation=cv2.INTER_AREA)
    sharp = float(cv2.Laplacian(fg, cv2.CV_64F).var())

    # ② 背景：人脸框之外的边缘密度 + 颜色离散度（越低越干净）
    mask = np.ones((h, w), np.uint8)
    mask[y1:y2, x1:x2] = 0
    edge = cv2.Canny(gray, 70, 170)
    edge_ratio = float(edge[mask > 0].mean()) / 255.0 if mask.any() else 1.0
    small = cv2.resize(bgr, (160, max(2, int(h * 160 / w))), interpolation=cv2.INTER_AREA)
    sm = cv2.resize(mask, (small.shape[1], small.shape[0]), interpolation=cv2.INTER_NEAREST)
    pix = small[sm > 0]
    if pix.size > 0:
        bg_std = float(np.mean(np.std(pix.astype(np.float32), axis=0)))
    else:
        bg_std = 60.0

    # ③ 肤质：脸颊区域（亮度过暗/过曝、纹理粗糙、饱和度过高都扣分）
    cx1 = int(x1 + (x2 - x1) * 0.24)
    cx2 = int(x1 + (x2 - x1) * 0.76)
    cy1 = int(y1 + (y2 - y1) * 0.58)
    cy2 = int(y1 + (y2 - y1) * 0.86)
    cheek = bgr[max(0, cy1):min(h, cy2), max(0, cx1):min(w, cx2)]
    skin_s = 0.0
    skin_bright = 0.0
    skin_var = 0.0
    skin_sat = 0.0
    if cheek.size > 0:
        cg = cv2.cvtColor(cheek, cv2.COLOR_BGR2GRAY)
        ch = max(2, int(round(cg.shape[0] * 120 / max(1, cg.shape[1]))))
        cg2 = cv2.resize(cg, (120, ch), interpolation=cv2.INTER_AREA)
        skin_var = float(cv2.Laplacian(cg2, cv2.CV_64F).var())
        skin_bright = float(cg2.mean())
        hsv = cv2.cvtColor(cheek, cv2.COLOR_BGR2HSV)
        skin_sat = float(hsv[:, :, 1].mean())
        bright_score = math.exp(-((skin_bright - 168.0) / 58.0) ** 2)
        smooth_score = 1.0 - min(1.0, max(0.0, (skin_var - 45.0) / 130.0))
        sat_score = 1.0 - min(1.0, max(0.0, (skin_sat - 115.0) / 110.0))
        skin_s = bright_score * smooth_score * sat_score

    sharp_s = min(1.0, max(0.0, (math.log(sharp + 1.0) - math.log(8.0)) /
                           (math.log(420.0) - math.log(8.0))))
    bg_s = (1.0 - min(1.0, edge_ratio / 0.16)) * 0.6 + \
           (1.0 - min(1.0, bg_std / 62.0)) * 0.4
    res_s = min(1.0, min(w, h) / 1100.0)
    score = 0.36 * sharp_s + 0.30 * bg_s + 0.24 * skin_s + 0.10 * res_s
    return score, {"sharp": round(sharp, 1), "bg_edge": round(edge_ratio, 3),
                   "bg_std": round(bg_std, 1), "skin": round(skin_s, 2),
                   "bright": round(skin_bright, 0), "score": round(score, 3)}


def make_star_photo(bgr, box):
    """人脸居中的正方形头像照（含头部与肩部），640×640 JPEG，约 40~90KB。"""
    h, w = bgr.shape[:2]
    if box is not None and len(box) >= 4:
        x1, y1, x2, y2 = box[0], box[1], box[2], box[3]
        cx, cy = (x1 + x2) * 0.5, (y1 + y2) * 0.5
        side = max(x2 - x1, y2 - y1) * 2.0
        cy -= side * 0.04
        side = max(160.0, min(side, float(min(w, h))))
    else:
        side = float(min(w, h))
        cx, cy = w * 0.5, h * 0.5
    x0 = int(round(cx - side / 2))
    y0 = int(round(cy - side / 2))
    x0 = max(0, min(x0, max(0, w - int(side))))
    y0 = max(0, min(y0, max(0, h - int(side))))
    s = min(int(side), w - x0, h - y0)
    if s < 32:
        s = min(w, h)
        x0, y0 = (w - s) // 2, (h - s) // 2
    crop = bgr[y0:y0 + s, x0:x0 + s]
    dst = cv2.resize(crop, (STAR_PHOTO_SIZE, STAR_PHOTO_SIZE),
                     interpolation=cv2.INTER_AREA)
    ok, buf = cv2.imencode(".jpg", dst,
                           [cv2.IMWRITE_JPEG_QUALITY, STAR_PHOTO_QUALITY])
    return buf if ok else None


# ============================================================
# 构建器
# ============================================================
class Builder:
    def __init__(self, cfg, log, progress, should_stop):
        self.cfg = cfg
        self.log = log
        self.progress = progress
        self.should_stop = should_stop
        self.kit = None
        # ★ 跨明星照片去重：同一张图被百度返回给多个明星时，只归给第一个，
        #   避免"不同明星共用一张照片"导致相似度虚高、排名错乱
        self.used_hashes = set()
        # ★ Git 推送异步化：网络不通时在后台重试，绝不阻塞下载/特征计算
        self._git_lock = threading.Lock()
        self._git_running = False
        self._git_pending = False

    def run(self):
        cfg = self.cfg
        models = Path(cfg["models_dir"])
        repo_dir = Path(cfg["repo_dir"])
        photos_dir = repo_dir / "photos"
        repo_dir.mkdir(parents=True, exist_ok=True)
        photos_dir.mkdir(parents=True, exist_ok=True)

        self.log(f"[初始化] 模型目录：{models}")
        CATEGORY_COUNTS.clear()
        self.kit = FaceKit(models)
        self.log("[初始化] 模型加载完成（det_500m + 2d106det" +
                 (" + sface" if self.kit.sface is not None else "，缺少 sface！") + "）")
        if cfg.get("recompute", False):
            return self.recompute(repo_dir, cfg)
        if cfg.get("dedup", False):
            return self.dedup(repo_dir, cfg)
        if cfg.get("quality", False):
            return self.quality_check(repo_dir, cfg)
        if cfg.get("enhance", False):
            return self.enhance(repo_dir, cfg)

        db_path = repo_dir / "celebs.db"
        records = unpack_db(db_path) if cfg.get("resume", True) else []
        if records:
            self.log(f"[增量] 已有 {len(records)} 位明星，自动跳过")
            # ★ 构建开始即清理非知名明星：库里只保留 celeb_famous.txt 白名单里的明星，
            #   名不见经传的小人物（含下拉词扩出来的路人）一律删除，并同步照片/清单/版本。
            records = self._prune_non_famous(records, repo_dir,
                                             Path(cfg["names_file"]))
            # ★ 构建开始即剔除"没有最终照片"的明星：库里每条都必须有可用经典照，
            #   否则 App 相似明星页会出现空图/占位图。缺图/缺字段/损坏的一律删除。
            records = self._prune_missing_photo(records, repo_dir)
        existing = {r["name"] for r in records}

        seeds = load_names(Path(cfg["names_file"]))
        self.log(f"[名单] 知名明星白名单 {len(seeds)} 位")
        target = max(1, min(int(cfg.get("target", TARGET_SIZE)),
                            len(FAMOUS_NAMES) or TARGET_SIZE))
        cache_path = Path(cfg["names_file"]).parent / "celeb_people_cache.json"
        people = []
        if cfg.get("reuse_names", True) and len(seeds) >= max(50, int(target * 0.8)):
            cache = {}
            try:
                if cache_path.exists():
                    cache = json.loads(cache_path.read_text(encoding="utf-8"))
            except Exception:
                cache = {}
            for n in seeds:
                v = cache.get(n)
                if isinstance(v, list) and len(v) == 3:
                    people.append((n, (int(v[0]), int(v[1]), int(v[2]))))
                else:
                    people.append((n, (-1, 3, 0)))
            self.log(f"[名单] 复用已有名单 {len(people)} 位，跳过抓取/校验（秒开）")
            self.progress("name", 1, 1, f"复用名单 {len(people)} 位")
        elif cfg.get("expand", True):
            exp = NameExpander(self.log, lambda d, t, s: self.progress("name", d, t, s))
            people = exp.expand(seeds, target, self.should_stop)
            try:
                Path(cfg["names_file"]).write_text(
                    "\n".join([p[0] for p in people]) + "\n", encoding="utf-8")
                cache_path.write_text(json.dumps(
                    {p[0]: [p[1][0], p[1][1], p[1][2]] for p in people},
                    ensure_ascii=False), encoding="utf-8")
                self.log(f"[名单] 已缓存到 {cache_path.name}，下次直接复用")
            except Exception:
                pass
        else:
            people = [(n, (-1, 3, 0)) for n in seeds]
        people = people[:target]
        self.log(f"[名单] 本次计划 {len(people)} 位")
        if cfg.get("names_only", False):
            self.log(f"[仅名单] 完成：{len(people)} 位，未下载照片")
            self.progress("total", len(people), len(people), "名单完成")
            return len(people)

        per_star = max(3, int(cfg.get("per_star", 20)))
        total = len(people)
        # ★ 自动补样本：默认开启。构建时遇到"已入库但样本不足"的明星，
        #   不再直接跳过，而是继续下载高质量正脸并把新样本并入（保留原照片与已有样本）。
        samples_target = max(1, min(MAX_SAMPLES,
                                    int(cfg.get("samples_target", DEFAULT_SAMPLES))))
        auto_enhance = bool(cfg.get("auto_enhance", True)) and samples_target > 1
        per_star_enh = max(6, min(per_star, int(cfg.get("enhance_per_star", 10))))
        rec_by_name = {r["name"]: r for r in records}
        ok_count = 0
        ok_enh = 0
        failures = []
        t0 = time.time()
        for idx, (name, info) in enumerate(people):
            if self.should_stop():
                self.log("[停止] 用户中止")
                break
            if name in existing:
                rec = rec_by_name.get(name)
                if (auto_enhance and rec is not None and
                        len(rec.get("samples") or []) < samples_target):
                    if self._enhance_recently_tried(repo_dir, name):
                        self.progress("star", idx + 1, total,
                                      f"跳过（样本已尝试补采）{name}")
                        continue
                    self.progress("star", idx + 1, total, f"补样本 {name}")
                    try:
                        cand = self._process_one(name, info, per_star_enh, photos_dir,
                                                 idx, save_photo=False)
                    except Exception as e:
                        self.log(f"[补样本失败] {name}: {e}")
                        cand = None
                    if cand:
                        merged = self._merge_samples(rec.get("samples") or [],
                                                     cand.get("samples") or [],
                                                     samples_target)
                        if len(merged) > len(rec.get("samples") or []):
                            rec["samples"] = merged
                            rec["feat"] = merged[0]["feat"]
                            rec["geo"] = merged[0]["geo"]
                            ok_enh += 1
                            self.log(f"[补样本] {name} → {len(merged)} 个样本")
                        else:
                            self._mark_enhance_tried(repo_dir, name)
                    else:
                        self._mark_enhance_tried(repo_dir, name)
                    if ok_enh and ok_enh % 25 == 0:
                        self._save(records, repo_dir, cfg)
                else:
                    self.progress("star", idx + 1, total, f"跳过（已入库）{name}")
                continue
            self.progress("star", idx + 1, total, name)
            try:
                rec = self._process_one(name, info, per_star, photos_dir, len(records))
                if rec is None:
                    failures.append(name)
                    self.log(f"[跳过] {name}：有效正脸不足")
                    continue
                records.append(rec)
                rec_by_name[name] = rec
                existing.add(name)
                ok_count += 1
                self.progress("total", len(records), target, f"已入库 {len(records)} 位")
                self.log(f"[入库] {name} → 有效图 {rec['used']} 张")
            except Exception as e:
                failures.append(name)
                self.log(f"[失败] {name}: {e}")
            # ★ 每新增 50 条：写库 + 同步 rawfile 内置库 + 推送 GitHub
            if ok_count % 50 == 0:
                self._save(records, repo_dir, cfg)
        self._save(records, repo_dir, cfg)
        dt = time.time() - t0
        self.log(f"[完成] 明星 {len(records)} 位（本次新增 {ok_count}，补样本 {ok_enh}），"
                 f"失败 {len(failures)}，耗时 {dt / 60:.1f} 分钟")
        if failures:
            (repo_dir / "failures.txt").write_text("\n".join(failures), encoding="utf-8")
        self.progress("total", len(records), target, "完成")
        self._git_flush(10)
        return len(records)

    # ★ quality：照片质量体检——逐条检查经典照，剔除模糊/背景杂乱/低清记录，
    #   保证库里每位明星的照片都是"高清 + 背景干净"的可识别正脸。
    def quality_check(self, repo_dir, cfg):
        recs = unpack_db(repo_dir / "celebs.db")
        if not recs:
            self.log("[体检] 没有可用的 celebs.db")
            return 0
        kept, dropped = [], 0
        reasons = {}
        for i, r in enumerate(recs):
            if self.should_stop():
                break
            self.progress("recompute", i, len(recs), r["name"])
            p = repo_dir / r["photo"] if r["photo"] else None
            if p is None or not p.exists():
                dropped += 1
                reasons["缺照片"] = reasons.get("缺照片", 0) + 1
                continue
            img = cv2.imdecode(np.fromfile(str(p), dtype=np.uint8), cv2.IMREAD_COLOR)
            if img is None:
                dropped += 1
                reasons["解码失败"] = reasons.get("解码失败", 0) + 1
                continue
            h, w = img.shape[:2]
            if min(h, w) < 320:
                dropped += 1
                reasons["分辨率低"] = reasons.get("分辨率低", 0) + 1
                continue
            faces = self.kit.detect(img)
            if not faces:
                dropped += 1
                reasons["无脸"] = reasons.get("无脸", 0) + 1
                continue
            box = max(faces, key=lambda b: (b[2] - b[0]) * (b[3] - b[1]))
            pts = self.kit.landmarks(img, box)
            if pts is None:
                dropped += 1
                reasons["关键点失败"] = reasons.get("关键点失败", 0) + 1
                continue
            ok, why = check_face(pts, box, w, h, box[4])
            if not ok:
                dropped += 1
                reasons[why] = reasons.get(why, 0) + 1
                continue
            _, q = eval_photo_quality(img, box)
            if (q.get("sharp", 0) < 20 or q.get("bg_edge", 1) > 0.18 or
                    q.get("bg_std", 999) > 92):
                dropped += 1
                reasons["清晰度/背景不合格"] = reasons.get("清晰度/背景不合格", 0) + 1
                continue
            kept.append(r)
        if not kept:
            self.log("[体检] 没有照片达标，保留原库不变")
            return 0
        self._save(kept, repo_dir, cfg)
        self.log(f"[体检] 保留 {len(kept)} / {len(recs)}，剔除 {dropped}，原因 {reasons}")
        return len(kept)

    # ★ dedup：清理"同图多明星"与"特征几乎相同"的记录，避免相似度虚高
    def dedup(self, repo_dir, cfg):
        recs = unpack_db(repo_dir / "celebs.db")
        if not recs:
            self.log("[去重] 没有可用的 celebs.db")
            return 0
        seen_hash = set()
        kept, vecs = [], []
        dropped_hash = dropped_emb = 0
        for r in recs:
            p = repo_dir / r["photo"] if r["photo"] else None
            if p is None or not p.exists():
                continue
            h = hashlib.md5(p.read_bytes()).hexdigest()
            if h in seen_hash:
                dropped_hash += 1
                continue
            v = np.asarray(r["feat"], dtype=np.float64)
            if len(v) != EMB_DIM:
                continue
            if vecs:
                sims = np.stack(vecs) @ v
                if float(sims.max()) > 0.995:
                    dropped_emb += 1
                    continue
            seen_hash.add(h)
            vecs.append(v)
            kept.append(r)
        if not kept:
            self.log("[去重] 没有可保留的记录")
            return 0
        self._save(kept, repo_dir, cfg)
        self.log(f"[去重] 保留 {len(kept)} / {len(recs)}，"
                 f"同图剔除 {dropped_hash}，近重复特征剔除 {dropped_emb}")
        return len(kept)

    # ★ enhance：多样本补采。已有记录（含旧库单样本）保留照片与特征，
    #   只重新下载若干高质量正脸，把"不同角度/年龄段/发型"的样本人脸并入样本集，
    #   已存在且高度相似（余弦≥0.986）的样本自动跳过，绝不重复、不覆盖经典照。
    def _merge_samples(self, old_samples, new_samples, target):
        merged = []
        for s in list(old_samples) + list(new_samples):
            if len(merged) >= target:
                break
            v = _l2norm(s["feat"])
            dup = False
            for m in merged:
                if float(np.dot(v, m["feat"])) >= SAMPLE_DIVERSITY:
                    dup = True
                    break
            if dup:
                continue
            merged.append({"feat": v.astype("<f4"),
                           "geo": np.asarray(s["geo"], dtype="<f4")})
        return merged

    # ★ 补采尝试记录：同一个明星反复补不到目标样本时，14 天内不再重复下载，
    #   避免"每次点开始构建都把已尝试失败的明星重下一遍"。
    @staticmethod
    def _enhance_attempt_path(repo_dir):
        return Path(repo_dir) / ".enhance_attempts.json"

    def _enhance_recently_tried(self, repo_dir, name):
        days = float(self.cfg.get("enhance_retry_days", 14))
        if days <= 0:
            return False
        p = self._enhance_attempt_path(repo_dir)
        try:
            data = json.loads(p.read_text(encoding="utf-8")) if p.exists() else {}
        except Exception:
            data = {}
        ts = data.get(name)
        return isinstance(ts, (int, float)) and (time.time() - ts) < days * 86400

    def _mark_enhance_tried(self, repo_dir, name):
        p = self._enhance_attempt_path(repo_dir)
        try:
            data = json.loads(p.read_text(encoding="utf-8")) if p.exists() else {}
        except Exception:
            data = {}
        data[name] = time.time()
        try:
            p.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
        except Exception:
            pass

    def enhance(self, repo_dir, cfg):
        if self.kit.sface is None:
            self.log("[补样本] 缺少 sface.onnx，无法提取人脸特征")
            return 0
        records = unpack_db(repo_dir / "celebs.db")
        if not records:
            self.log("[补样本] 没有可用的 celebs.db")
            return 0
        target = max(2, min(MAX_SAMPLES, int(cfg.get("samples_target", DEFAULT_SAMPLES))))
        per_star = max(3, int(cfg.get("per_star", 20)))
        per_star_enh = max(6, min(per_star, int(cfg.get("enhance_per_star", 10))))
        photos_dir = repo_dir / "photos"
        photos_dir.mkdir(parents=True, exist_ok=True)
        todo = [r for r in records if len(r.get("samples") or []) < target]
        self.log(f"[补样本] {len(records)} 位中 {len(todo)} 位样本不足 {target} 个，开始补采")
        ok, skipped = 0, 0
        t0 = time.time()
        for i, r in enumerate(todo):
            if self.should_stop():
                self.log("[停止] 用户中止")
                break
            self.progress("recompute", i, len(todo), f"补样本 {r['name']}")
            info = (r.get("gender", -1), r.get("country", 3), r.get("era", 0))
            try:
                cand = self._process_one(r["name"], info, per_star_enh, photos_dir,
                                         i, save_photo=False)
            except Exception as e:
                self.log(f"[补样本失败] {r['name']}: {e}")
                cand = None
            if not cand:
                skipped += 1
                self._mark_enhance_tried(repo_dir, r["name"])
                continue
            merged = self._merge_samples(r.get("samples") or [],
                                         cand.get("samples") or [], target)
            if len(merged) > len(r.get("samples") or []):
                r["samples"] = merged
                r["feat"] = merged[0]["feat"]
                r["geo"] = merged[0]["geo"]
                ok += 1
                self.progress("total", ok, len(todo), f"已补样本 {ok} 位")
                self.log(f"[补样本] {r['name']} → {len(merged)} 个样本")
            else:
                skipped += 1
                self._mark_enhance_tried(repo_dir, r["name"])
            if ok and ok % 25 == 0:
                self._save(records, repo_dir, cfg)
        self._save(records, repo_dir, cfg)
        self.progress("recompute", len(todo), len(todo), "完成")
        self.log(f"[补样本] 完成：补足 {ok} 位，跳过 {skipped}，"
                 f"耗时 {(time.time() - t0) / 60:.1f} 分钟")
        return ok

    # ★ recompute：用现有照片重算 SFace 128 维特征 + 106 点几何（不重新下载照片）。
    #   适用于旧版几何库升级、或换特征模型后快速迁移。
    def recompute(self, repo_dir, cfg):
        if self.kit.sface is None:
            self.log("[重建特征] 缺少 sface.onnx，无法重算；请把模型放到模型目录")
            return 0
        records = unpack_db(repo_dir / "celebs.db")
        if not records:
            self.log("[重建特征] 没有可用的 celebs.db")
            return 0
        total = len(records)
        ok = skipped = 0
        t0 = time.time()
        upgraded = []
        for i, r in enumerate(records):
            if self.should_stop():
                break
            self.progress("recompute", i, total, r["name"])
            src = repo_dir / r["photo"] if r["photo"] else None
            if not src or not src.exists():
                skipped += 1
                continue
            img = cv2.imdecode(np.fromfile(str(src), dtype=np.uint8), cv2.IMREAD_COLOR)
            if img is None:
                skipped += 1
                continue
            faces = self.kit.detect(img)
            if len(faces) == 0:
                skipped += 1
                continue
            box = max(faces, key=lambda b: (b[2] - b[0]) * (b[3] - b[1]))
            pts = self.kit.landmarks(img, box)
            if pts is None:
                skipped += 1
                continue
            emb = self.kit.embed(img, pts)
            geo = compute_feature(pts)
            if emb is None or geo is None:
                skipped += 1
                continue
            r["feat"] = emb
            r["geo"] = geo
            r["samples"] = [{"feat": emb, "geo": geo}]
            upgraded.append(r)
            ok += 1
        if not upgraded:
            self.log("[重建特征] 没有任何照片成功提特征，原库保持不变")
            return 0
        self._save(upgraded, repo_dir, cfg)
        self.progress("recompute", total, total, "完成")
        self.log(f"[重建特征] 成功 {ok} / {total}，跳过 {skipped}，"
                 f"耗时 {(time.time() - t0) / 60:.1f} 分钟")
        return ok

    # ★ 样本挑选：第 0 个为加权中心（稳定），其余优先高质量且"彼此不太像"的样本，
    #   覆盖不同角度/年龄段/发型，匹配时取最像的那个，显示照片仍是质量最高的经典照。
    def _pick_samples(self, feats, geos, scores, centroid, centroid_geo):
        target = max(1, min(MAX_SAMPLES, int(self.cfg.get("samples_target", DEFAULT_SAMPLES))))
        samples = [{"feat": centroid, "geo": centroid_geo}]
        if target <= 1 or not feats:
            return samples
        chosen = []
        for i in np.argsort(np.asarray(scores, dtype=np.float64))[::-1]:
            if len(samples) >= target:
                break
            v = _l2norm(feats[int(i)])
            dup = False
            for c in chosen:
                if float(np.dot(v, c)) >= SAMPLE_DIVERSITY:
                    dup = True
                    break
            if dup:
                continue
            chosen.append(v)
            samples.append({"feat": v.astype("<f4"), "geo": np.asarray(geos[int(i)], dtype="<f4")})
        return samples

    def _process_one(self, name, info, per_star, photos_dir, idx, save_photo=True):
        queries = [f"{name} 正面 高清", f"{name} 正脸 写真", f"{name} 红毯 正面"]
        urls, seen = [], set()
        for q in queries:
            for u in baidu_image_urls(q, pages=int(self.cfg.get("pages", 4))):
                key = re.sub(r"[?&](w|h|fm|app|f)=\S+", "", u)
                if key in seen:
                    continue
                seen.add(key)
                urls.append(u)
        if not urls:
            return None
        max_try = min(len(urls), per_star * 15)
        feats, geos, scores, best_photo = [], [], [], None
        best_box = None
        best_score = -1e9
        best_meta = {}
        reasons = {}
        hashes = set()
        for i, u in enumerate(urls[:max_try]):
            if self.should_stop() or len(feats) >= per_star:
                break
            self.progress("image", len(feats), per_star,
                          f"{name} · 已下载 {i + 1}/{max_try} · 有效 {len(feats)}/{per_star}")
            bgr, raw = download_image_bytes(u)
            if bgr is None or raw is None:
                reasons["下载失败"] = reasons.get("下载失败", 0) + 1
                continue
            md5 = hashlib.md5(raw).hexdigest()
            if md5 in hashes or md5 in self.used_hashes:
                reasons["重复图"] = reasons.get("重复图", 0) + 1
                continue
            hashes.add(md5)
            h, w = bgr.shape[:2]
            if min(h, w) < 360:
                reasons["分辨率低"] = reasons.get("分辨率低", 0) + 1
                continue
            if max(h, w) > 1800:
                r = 1800 / max(h, w)
                bgr = cv2.resize(bgr, (int(w * r), int(h * r)), interpolation=cv2.INTER_AREA)
                h, w = bgr.shape[:2]
            faces = self.kit.detect(bgr)
            if len(faces) == 0:
                reasons["无脸"] = reasons.get("无脸", 0) + 1
                continue
            if len(faces) > 1:
                reasons["多人"] = reasons.get("多人", 0) + 1
                continue
            box = faces[0]
            pts = self.kit.landmarks(bgr, box)
            if pts is None:
                reasons["关键点失败"] = reasons.get("关键点失败", 0) + 1
                continue
            ok, why = check_face(pts, box, w, h, box[4])
            if not ok:
                reasons[why] = reasons.get(why, 0) + 1
                continue
            f = compute_feature(pts)
            if f is None:
                reasons["几何特征失败"] = reasons.get("几何特征失败", 0) + 1
                continue
            emb = self.kit.embed(bgr, pts)
            if emb is None:
                reasons["SFace特征失败"] = reasons.get("SFace特征失败", 0) + 1
                continue
            # ★ 高清 + 背景干净：模糊 / 背景杂乱的照片直接弃用
            qscore, qmeta = eval_photo_quality(bgr, box)
            if (qmeta.get("sharp", 0) < 20 or qmeta.get("bg_edge", 1) > 0.18 or
                    qmeta.get("bg_std", 999) > 92):
                reasons["清晰度/背景不合格"] = reasons.get("清晰度/背景不合格", 0) + 1
                continue
            feats.append(emb)
            self.used_hashes.add(md5)
            geos.append(f)
            scores.append(qscore)
            # ★ 经典照优选：清晰度 + 背景干净度 + 肤质 综合打分，取全程最佳
            if qscore > best_score:
                best_score = qscore
                best_meta = qmeta
                best_photo = bgr.copy()
                best_box = box
            self.progress("image", len(feats), per_star,
                          f"{name} · 有效 {len(feats)}/{per_star}")
        if reasons:
            self.log(f"[校验] {name} 拒绝统计：{reasons}")
        if best_meta:
            self.log(f"[选图] {name} 最佳照片 {best_meta}")
        if len(feats) < min(per_star, max(5, per_star // 2)) or best_photo is None:
            return None
        # ★ 多照片特征加权平均：经典照（质量最高那张）权重 40%，
        #   其余 60% 按画质分配，兼顾"最佳照片"与多角度稳定性
        cnt = len(feats)
        w = np.zeros(cnt, dtype=np.float64)
        if cnt == 1:
            w[0] = 1.0
        else:
            best_i = int(np.argmax(scores))
            w[best_i] = 0.40
            rest = [i for i in range(cnt) if i != best_i]
            base = np.array([max(0.05, scores[i]) for i in rest], dtype=np.float64)
            w[rest] = 0.60 * base / base.sum()
        w /= w.sum()
        mean = np.sum(np.stack(feats) * w[:, None], axis=0).astype(np.float64)
        n = float(np.sqrt((mean * mean).sum()))
        if n <= 1e-6:
            return None
        mean = (mean / n).astype("<f4")
        mean_geo = np.sum(np.stack(geos) * w[:, None], axis=0).astype(np.float64)
        gn = float(np.sqrt((mean_geo * mean_geo).sum()))
        if gn <= 1e-6:
            return None
        mean_geo = (mean_geo / gn).astype("<f4")
        samples = self._pick_samples(feats, geos, scores, mean, mean_geo)
        rel = ""
        if save_photo:
            jpg = make_star_photo(best_photo, best_box)
            if jpg is None:
                return None
            rel = f"photos/{idx:06d}_{safe_file(name)}.jpg"
            jpg.tofile(str(photos_dir / Path(rel).name))
        g, c, e = info
        return {"name": name, "photo": rel, "feat": mean, "geo": mean_geo,
                "samples": samples,
                "gender": g, "country": c, "era": e, "used": len(feats)}

    def _prune_non_famous(self, records, repo_dir, names_file=None):
        """构建开始先清理「非知名明星」：仅保留 celeb_famous.txt 白名单中的人物，
        删除对应照片并刷新 celebs.db / manifest.json / version.json / build_stats.json
        与 rawfile 内置库，保证各处数量一致。"""
        repo_dir = Path(repo_dir)
        kept, dropped = [], []
        for r in records:
            name = r.get("name") or ""
            if is_famous(name) and not blocked_category(name):
                kept.append(r)
            else:
                dropped.append(r)
        if not dropped:
            return records
        self.log(f"[清理] 构建开始：删除 {len(dropped)} 位非知名/不合规明星，"
                 f"保留 {len(kept)} 位知名明星")
        self.log("       示例：" + "、".join(
            (r.get("name") or "?") for r in dropped[:12]) +
            ("…" if len(dropped) > 12 else ""))
        # 删除被清理明星的照片
        keep_names = {Path(r["photo"]).name for r in kept if r.get("photo")}
        for r in dropped:
            rel = r.get("photo") or ""
            if rel:
                p = repo_dir / rel
                try:
                    if p.exists():
                        p.unlink()
                except OSError:
                    pass
        # 清理无主照片，确保 photos 数量与库内条目一致
        photos_dir = repo_dir / "photos"
        if photos_dir.exists():
            for f in photos_dir.iterdir():
                if f.is_file() and f.name not in keep_names:
                    try:
                        f.unlink()
                    except OSError:
                        pass
        # 重写数据库与元数据（数量以 kept 为准）
        db = pack_db(kept)
        (repo_dir / "celebs.db").write_bytes(db)
        manifest = [{"name": r["name"], "photo": r["photo"],
                     "gender": r.get("gender", -1), "country": r.get("country", 3),
                     "era": r.get("era", 0)} for r in kept]
        (repo_dir / "manifest.json").write_text(
            json.dumps(manifest, ensure_ascii=False, indent=1), encoding="utf-8")
        ver = {
            "version": int(time.time() * 1000),
            "count": len(kept),
            "updated": time.strftime("%Y-%m-%d %H:%M:%S"),
            "pruned_non_famous": len(dropped),
        }
        (repo_dir / "version.json").write_text(
            json.dumps(ver, ensure_ascii=False, indent=1), encoding="utf-8")
        stats = {
            "updated": ver["updated"],
            "category_counts": {"entertainment": len(kept)},
            "tasks": report_tasks(len(kept), len(kept)),
            "purged": {"非知名": len(dropped)},
            "purged_total": len(dropped),
        }
        (repo_dir / "build_stats.json").write_text(
            json.dumps(stats, ensure_ascii=False, indent=1), encoding="utf-8")
        # 同步内置库（若已存在）
        try:
            raw_dir = Path(self.cfg["rawfile_models"])
            raw_db = raw_dir / "celebs.db"
            if raw_db.exists():
                shutil.copyfile(repo_dir / "celebs.db", raw_db)
                shutil.copyfile(repo_dir / "version.json",
                                raw_dir / "celeb_version.json")
                raw_photos = raw_dir / "celeb_photos"
                if raw_photos.exists():
                    for f in raw_photos.iterdir():
                        if f.is_file() and f.name not in keep_names:
                            try:
                                f.unlink()
                            except OSError:
                                pass
                self.log(f"[清理] 已同步内置库：{len(kept)} 位 / 照片 {len(keep_names)} 张")
        except Exception as e:
            self.log(f"[清理] 同步内置库失败：{e}")
        # 同步精简名单文件（只留知名明星），避免下次构建把路人抓回来
        if names_file is not None and Path(names_file).exists():
            try:
                lines = Path(names_file).read_text(encoding="utf-8-sig").splitlines()
                out, seen = [], set()
                for ln in lines:
                    n = ln.strip()
                    if n and is_famous(n) and not blocked_category(n) and n not in seen:
                        seen.add(n)
                        out.append(n)
                Path(names_file).write_text("\n".join(out) + "\n", encoding="utf-8")
            except Exception as e:
                self.log(f"[清理] 名单文件精简失败：{e}")
        return kept

    def _prune_missing_photo(self, records, repo_dir):
        """构建开始时先清理"没有最终照片"的明星（缺文件/损坏/与他人重复图），
        并直接写回 celebs.db + manifest.json + version.json，避免被反复复用。"""
        kept = prune_invalid_photo(records, repo_dir, self.log)
        if len(kept) == len(records):
            return records
        dropped = len(records) - len(kept)
        (repo_dir / "celebs.db").write_bytes(pack_db(kept))
        manifest = [{"name": r["name"], "photo": r["photo"], "gender": r["gender"],
                     "country": r["country"], "era": r["era"]} for r in kept]
        (repo_dir / "manifest.json").write_text(
            json.dumps(manifest, ensure_ascii=False, indent=1), encoding="utf-8")
        ver = {
            "version": int(time.time() * 1000),
            "count": len(kept),
            "updated": time.strftime("%Y-%m-%d %H:%M:%S"),
            "pruned_no_photo": dropped,
        }
        (repo_dir / "version.json").write_text(
            json.dumps(ver, ensure_ascii=False, indent=1), encoding="utf-8")
        # 同步内置库（若已存在）
        try:
            raw = Path(self.cfg["rawfile_models"]) / "celebs.db"
            if raw.exists():
                shutil.copyfile(repo_dir / "celebs.db", raw)
                shutil.copyfile(repo_dir / "version.json",
                                Path(self.cfg["rawfile_models"]) / "celeb_version.json")
        except Exception as e:
            self.log(f"[清理] 同步内置库失败：{e}")
        return kept

    def _save(self, records, repo_dir, cfg):
        # ★ 合规兜底：历史库里若残留负面/敏感/非人物/非知名条目，写入前一律剔除
        kept, purged = [], {}
        for r in records:
            cat = blocked_category(r["name"])
            if cat:
                purged[cat] = purged.get(cat, 0) + 1
                continue
            if not is_famous(r["name"]):
                purged["非知名"] = purged.get("非知名", 0) + 1
                continue
            kept.append(r)
        if purged:
            self.log("[合规] 剔除负面/敏感/噪音/非知名条目：" +
                     "、".join(f"{k} {v}" for k, v in purged.items()))
        records = kept
        # ★ 入库前剔除"没有照片文件"的记录：库里的每一条都必须有经典照
        valid, dropped = [], 0
        for r in records:
            p = repo_dir / r["photo"] if r["photo"] else None
            if p is not None and p.exists() and p.stat().st_size > 1024:
                valid.append(r)
            else:
                dropped += 1
        if dropped:
            self.log(f"[写入] 剔除 {dropped} 条没有照片的记录")
        records = valid
        if not records:
            self.log("[写入] 没有可写入的记录（全部缺照片），保留原库")
            return
        db = pack_db(records)
        (repo_dir / "celebs.db").write_bytes(db)
        avg = feature_sanity(records)
        if avg is not None:
            self.log(f"[特征自检] 不同明星平均最大余弦 {avg:.3f}（正常 0.3~0.5）")
            if avg > 0.85:
                self.log("[特征自检] ⚠ 特征异常：疑似旧进程仍在用错误预处理，"
                         "请关闭所有旧脚本实例后重新启动脚本并重算特征！")
        manifest = [{"name": r["name"], "photo": r["photo"], "gender": r["gender"],
                     "country": r["country"], "era": r["era"]} for r in records]
        (repo_dir / "manifest.json").write_text(
            json.dumps(manifest, ensure_ascii=False, indent=1), encoding="utf-8")
        # ★ 结构统计：娱乐圈占比 + 补差任务（供 docs / 审核材料引用）
        try:
            ent = len(records)
            counts = dict(CATEGORY_COUNTS) if CATEGORY_COUNTS else {}
            counts["entertainment"] = ent
            stats = {
                "updated": time.strftime("%Y-%m-%d %H:%M:%S"),
                "category_counts": counts,
                "tasks": report_tasks(len(records), ent),
                "purged": purged,
            }
            (repo_dir / "build_stats.json").write_text(
                json.dumps(stats, ensure_ascii=False, indent=1), encoding="utf-8")
            self.log(f"[结构] 娱乐圈 {ent} 位 / 共 {len(records)} 位，"
                     f"距目标 {stats['tasks']['gap']} 位")
        except Exception as e:
            self.log(f"[结构] 统计写入失败：{e}")
        self.log(f"[写入] celebs.db {len(db) / 1024:.1f} KB / {len(records)} 位明星（均有照片）")
        # ★ 版本号：App 用它判断"是否有新版数据库"（毫秒时间戳，单调递增）
        ver = {
            "version": int(time.time() * 1000),
            "count": len(records),
            "updated": time.strftime("%Y-%m-%d %H:%M:%S"),
        }
        (repo_dir / "version.json").write_text(
            json.dumps(ver, ensure_ascii=False, indent=1), encoding="utf-8")
        if cfg.get("copy_rawfile", True):
            dest = Path(cfg["rawfile_models"]) / "celebs.db"
            try:
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(repo_dir / "celebs.db", dest)
                shutil.copyfile(repo_dir / "version.json",
                                Path(cfg["rawfile_models"]) / "celeb_version.json")
                self.log(f"[内置] 已写入 {dest}（版本 {ver['version']}）")
                # ★ 经典照缩略图打包进 rawfile：App 离线也能显示"我 vs 明星"照片。
                #   320×320 JPEG q82，约 10~20KB/张，1500 位约 25MB。
                if cfg.get("bundle_photos", True) and len(records) <= 5000:
                    photo_dst = Path(cfg["rawfile_models"]) / "celeb_photos"
                    photo_dst.mkdir(parents=True, exist_ok=True)
                    made = 0
                    for r in records:
                        src = repo_dir / r["photo"]
                        target = photo_dst / Path(r["photo"]).name
                        if target.exists():
                            continue
                        img = cv2.imdecode(np.fromfile(str(src), dtype=np.uint8),
                                           cv2.IMREAD_COLOR)
                        if img is None:
                            continue
                        h, w = img.shape[:2]
                        s = min(h, w)
                        crop = img[(h - s) // 2:(h - s) // 2 + s,
                                   (w - s) // 2:(w - s) // 2 + s]
                        thumb = cv2.resize(crop, (320, 320), interpolation=cv2.INTER_AREA)
                        ok, buf = cv2.imencode(".jpg", thumb,
                                               [cv2.IMWRITE_JPEG_QUALITY, 82])
                        if ok:
                            buf.tofile(str(target))
                            made += 1
                    keep = {Path(r["photo"]).name for r in records if r["photo"]}
                    for f in photo_dst.iterdir():
                        if f.is_file() and f.name not in keep:
                            try:
                                f.unlink()
                            except Exception:
                                pass
                    self.log(f"[内置] 已打包 {made} 张缩略图 → {photo_dst}")
                elif cfg.get("bundle_photos", True):
                    self.log("[内置] 明星数超过 5000，跳过照片打包")
            except Exception as e:
                self.log(f"[内置] 写入失败：{e}")
        if cfg.get("git_push", False):
            self._git(repo_dir)

    def _git(self, repo_dir):
        """触发后台推送：立即返回，不阻塞构建；多次保存会合并成一次推送。"""
        with self._git_lock:
            self._git_pending = True
            if self._git_running:
                return
            self._git_running = True
        t = threading.Thread(target=self._git_worker, args=(str(repo_dir),), daemon=True)
        t.start()

    def _git_worker(self, repo_dir):
        while True:
            with self._git_lock:
                if not self._git_pending:
                    self._git_running = False
                    return
                self._git_pending = False
            try:
                env = dict(os.environ)
                env["GIT_TERMINAL_PROMPT"] = "0"   # 认证失败立即返回，不挂起等输入
                env["GIT_ASKPASS"] = "echo"
                # 大仓库/弱网：HTTP/1.1 + 大 postBuffer，减少 push 被重置
                git_base = ["git", "-c", "http.version=HTTP/1.1",
                            "-c", "http.postBuffer=524288000"]
                run_hidden(git_base + ["add", "-A"], cwd=repo_dir, env=env, timeout=120)
                rc, _, err = run_hidden(
                    git_base + ["commit", "-m",
                                f"update celeb db {time.strftime('%Y-%m-%d %H:%M')}"],
                    cwd=repo_dir, env=env, timeout=120)
                if rc not in (0, 1):
                    self.log(f"[git] commit → {rc} {err[-200:]}")
                ok = False
                for attempt in range(1, 4):
                    try:
                        rc, out, err = run_hidden(
                            git_base + ["push", "origin", "HEAD"],
                            cwd=repo_dir, env=env, timeout=180)
                        if rc == 0:
                            self.log(f"[git] 后台推送成功（第 {attempt} 次）")
                            ok = True
                            break
                        self.log(f"[git] 后台推送失败（第 {attempt}/3 次）："
                                 f"{(err or out)[-180:]}")
                    except subprocess.TimeoutExpired:
                        self.log(f"[git] 后台推送超时（第 {attempt}/3 次）")
                    time.sleep(4 * attempt)
                if not ok:
                    self.log("[git] 本次推送失败，已保留本地提交；下次保存继续推送")
            except subprocess.TimeoutExpired:
                self.log("[git] git 命令超时（网络不通），已跳过本次推送")
            except Exception as e:
                self.log(f"[git] 后台推送异常：{e}")

    def _git_flush(self, timeout=10):
        """程序结束前给后台推送最多 timeout 秒收尾（不无限等待）。"""
        end = time.time() + timeout
        while time.time() < end:
            with self._git_lock:
                if not self._git_running and not self._git_pending:
                    return
            time.sleep(0.5)


# ============================================================
# ★ 隐藏窗口运行子进程：避免 GUI 下 git 不断弹出黑框/终端，
#   超时后连子进程树一起结束，避免残留 git-remote-https 卡住不退出。
# ============================================================
def run_hidden(args, cwd=None, env=None, timeout=120):
    flags = 0
    if os.name == "nt":
        flags = subprocess.CREATE_NO_WINDOW | subprocess.CREATE_NEW_PROCESS_GROUP
    p = subprocess.Popen(args, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                         text=True, creationflags=flags)
    try:
        out, err = p.communicate(timeout=timeout)
        return p.returncode, out or "", err or ""
    except subprocess.TimeoutExpired:
        if os.name == "nt":
            try:
                subprocess.run(["taskkill", "/F", "/T", "/PID", str(p.pid)],
                               capture_output=True,
                               creationflags=subprocess.CREATE_NO_WINDOW)
            except Exception:
                pass
        else:
            try:
                p.kill()
            except Exception:
                pass
        try:
            p.communicate(timeout=5)
        except Exception:
            pass
        raise


# ★ 单实例保护：同一时间只允许一个构建/补样本进程，避免多个实例
#   互相覆盖 celebs.db、反复推送；重复启动直接提示并退出。
_single_instance_handle = None


def acquire_single_instance():
    global _single_instance_handle
    if os.name != "nt":
        return True
    try:
        import ctypes
        kernel32 = ctypes.windll.kernel32
        _single_instance_handle = kernel32.CreateMutexW(None, False,
                                                        "Local\\BeautyMeCelebBuilder")
        return kernel32.GetLastError() != 183  # ERROR_ALREADY_EXISTS
    except Exception:
        return True


# ============================================================
# GUI
# ============================================================
def run_gui():
    import tkinter as tk
    from tkinter import ttk, filedialog, messagebox

    try:
        sys.stdout.reconfigure(errors="replace")
    except Exception:
        pass

    if not acquire_single_instance():
        root0 = tk.Tk()
        root0.withdraw()
        messagebox.showwarning(
            "已有一个实例在运行",
            "明星库构建工具已经打开并在运行。\n"
            "同一时间只允许一个实例，避免多个进程同时写 celebs.db。\n"
            "请切换到已打开的窗口，本次启动将退出。")
        root0.destroy()
        return

    root = tk.Tk()
    root.title("BeautyMe 明星人脸库构建工具（百度下载 + 严格正脸校验 + RC4 加密）")
    root.geometry("1020x800")

    v_models = tk.StringVar(value=str(DEFAULT_PROJECT / "entry/src/main/resources/rawfile/models"))
    v_raw = tk.StringVar(value=str(DEFAULT_PROJECT / "entry/src/main/resources/rawfile/models"))
    v_names = tk.StringVar(value=str(DEFAULT_NAMES))
    v_repo = tk.StringVar(value=str(DEFAULT_DATA_DIR))
    v_target = tk.IntVar(value=TARGET_SIZE)
    v_per = tk.IntVar(value=20)
    v_limit = tk.IntVar(value=0)
    v_pages = tk.IntVar(value=4)
    v_samples = tk.IntVar(value=DEFAULT_SAMPLES)
    v_expand = tk.BooleanVar(value=True)
    v_reuse = tk.BooleanVar(value=True)
    v_rawcopy = tk.BooleanVar(value=True)
    v_resume = tk.BooleanVar(value=True)
    v_git = tk.BooleanVar(value=True)
    v_autoenhance = tk.BooleanVar(value=True)
    stop = {"flag": False}

    def pick_dir(var):
        d = filedialog.askdirectory(initialdir=var.get() or ".")
        if d:
            var.set(d)

    row = 0

    def add_row(label, var, cmd=None):
        nonlocal row
        ttk.Label(root, text=label).grid(row=row, column=0, sticky="e", padx=8, pady=4)
        ttk.Entry(root, textvariable=var, width=84).grid(
            row=row, column=1, columnspan=3, sticky="we", padx=4)
        if cmd:
            ttk.Button(root, text="选择…", command=cmd).grid(row=row, column=4, padx=6)
        row += 1

    add_row("模型目录（det/2d106）", v_models, lambda: pick_dir(v_models))
    add_row("内置库目录（rawfile/models）", v_raw, lambda: pick_dir(v_raw))
    add_row("明星名单 txt", v_names,
            lambda: v_names.set(filedialog.askopenfilename(filetypes=[("文本", "*.txt")])
                                or v_names.get()))
    add_row("输出目录（仓库 celeb-data 文件夹）", v_repo, lambda: pick_dir(v_repo))

    opt = ttk.Frame(root)
    opt.grid(row=row, column=0, columnspan=5, sticky="we", padx=8, pady=6)
    row += 1
    ttk.Label(opt, text="目标人数").pack(side="left")
    ttk.Spinbox(opt, from_=1, to=20000, textvariable=v_target, width=7).pack(side="left", padx=3)
    ttk.Label(opt, text="每人有效图").pack(side="left", padx=(12, 2))
    ttk.Spinbox(opt, from_=3, to=100, textvariable=v_per, width=5).pack(side="left", padx=3)
    ttk.Label(opt, text="本次上限(0=全部)").pack(side="left", padx=(12, 2))
    ttk.Spinbox(opt, from_=0, to=20000, textvariable=v_limit, width=6).pack(side="left", padx=3)
    ttk.Label(opt, text="每人翻页").pack(side="left", padx=(12, 2))
    ttk.Spinbox(opt, from_=1, to=10, textvariable=v_pages, width=4).pack(side="left", padx=3)
    ttk.Label(opt, text="每人样本").pack(side="left", padx=(12, 2))
    ttk.Spinbox(opt, from_=1, to=MAX_SAMPLES, textvariable=v_samples, width=4).pack(side="left", padx=3)

    opt2 = ttk.Frame(root)
    opt2.grid(row=row, column=0, columnspan=5, sticky="we", padx=8)
    row += 1
    ttk.Checkbutton(opt2, text="百度下拉词扩名单+百科人物校验", variable=v_expand).pack(side="left")
    ttk.Checkbutton(opt2, text="复用已有名单", variable=v_reuse).pack(side="left", padx=10)
    ttk.Checkbutton(opt2, text="写入 rawfile 内置库", variable=v_rawcopy).pack(side="left", padx=10)
    ttk.Checkbutton(opt2, text="增量续建（跳过已入库）", variable=v_resume).pack(side="left", padx=10)
    ttk.Checkbutton(opt2, text="已入库自动补样本", variable=v_autoenhance).pack(side="left", padx=10)
    ttk.Checkbutton(opt2, text="完成后 git push", variable=v_git).pack(side="left", padx=10)

    btns = ttk.Frame(root)
    btns.grid(row=row, column=0, columnspan=5, sticky="we", padx=8, pady=6)
    row += 1

    pgb = ttk.Frame(root)
    pgb.grid(row=row, column=0, columnspan=5, sticky="we", padx=8)
    row += 1
    ttk.Label(pgb, text="总进度", width=9).grid(row=0, column=0, sticky="w")
    bar_total = ttk.Progressbar(pgb, mode="determinate", maximum=100, length=760)
    bar_total.grid(row=0, column=1, sticky="we", padx=4, pady=2)
    lbl_total = ttk.Label(pgb, text="0 / 0")
    lbl_total.grid(row=0, column=2, sticky="w")
    ttk.Label(pgb, text="当前明星", width=9).grid(row=1, column=0, sticky="w")
    bar_img = ttk.Progressbar(pgb, mode="determinate", maximum=100, length=760)
    bar_img.grid(row=1, column=1, sticky="we", padx=4, pady=2)
    lbl_img = ttk.Label(pgb, text="0 / 0")
    lbl_img.grid(row=1, column=2, sticky="w")
    ttk.Label(pgb, text="名单进度", width=9).grid(row=2, column=0, sticky="w")
    bar_name = ttk.Progressbar(pgb, mode="determinate", maximum=100, length=760)
    bar_name.grid(row=2, column=1, sticky="we", padx=4, pady=2)
    lbl_name = ttk.Label(pgb, text="0 / 0")
    lbl_name.grid(row=2, column=2, sticky="w")
    pgb.grid_columnconfigure(1, weight=1)

    logbox = tk.Text(root, height=20, bg="#111318", fg="#D7DEE8", insertbackground="#fff")
    logbox.grid(row=row, column=0, columnspan=5, sticky="nsew", padx=8, pady=6)
    root.grid_rowconfigure(row, weight=1)
    root.grid_columnconfigure(1, weight=1)
    row += 1

    def log(msg):
        def _do():
            logbox.insert("end", f"{time.strftime('%H:%M:%S')} {msg}\n")
            logbox.see("end")
        root.after(0, _do)

    def progress(kind, cur, total, text):
        def _do():
            pct = 0 if total <= 0 else min(100, cur * 100.0 / total)
            if kind == "star":
                bar_total["value"] = pct
                lbl_total.config(text=f"{cur} / {total}")
                bar_img["value"] = 0
                lbl_img.config(text="0 / 0")
            elif kind == "image":
                bar_img["value"] = pct
                lbl_img.config(text=f"{cur} / {total}")
            elif kind == "name":
                bar_name["value"] = pct
                lbl_name.config(text=f"{cur} / {total}")
            elif kind == "recompute":
                bar_name["value"] = pct
                lbl_name.config(text=f"重算特征 {cur} / {total}")
            elif kind == "total":
                bar_total["value"] = pct
                lbl_total.config(text=f"{cur} / {total}")
        root.after(0, _do)

    worker = {"t": None, "builder": None}

    def start(quick=False, names_only=False, force_fresh=False, recompute=False,
              fill_missing=False, dedup=False, quality=False, enhance=False):
        if worker["t"] and worker["t"].is_alive():
            return
        stop["flag"] = False
        cfg = {
            "models_dir": v_models.get(), "rawfile_models": v_raw.get(),
            "names_file": v_names.get(), "repo_dir": v_repo.get(),
            "target": v_target.get(), "per_star": v_per.get(), "pages": v_pages.get(),
            "limit": v_limit.get(), "expand": (not quick) and v_expand.get(),
            "reuse_names": (not quick) and v_reuse.get(),
            "names_only": names_only, "recompute": recompute, "dedup": dedup,
            "quality": quality, "enhance": enhance, "samples_target": v_samples.get(),
            "auto_enhance": v_autoenhance.get(),
            "copy_rawfile": v_rawcopy.get(), "resume": v_resume.get() and not force_fresh,
            "git_push": (not quick) and v_git.get(),
        }
        if quick:
            cfg["target"] = min(10, TARGET_SIZE)
            cfg["per_star"] = 3
            cfg["resume"] = False
            cfg["reuse_names"] = False
            cfg["copy_rawfile"] = False
            cfg["git_push"] = False
            # ★ 快速测试写到子目录，不破坏正式库
            cfg["repo_dir"] = str(Path(v_repo.get()) / "_quicktest")
        if fill_missing:
            # 名单里未入库/缺照片的明星全部重跑补齐（已有的自动跳过）
            cfg["target"] = TARGET_SIZE
            cfg["resume"] = True
            cfg["reuse_names"] = True
            cfg["expand"] = False
        b = Builder(cfg, log, progress, lambda: stop["flag"])
        worker["builder"] = b

        def run():
            try:
                b.run()
                if not quick:
                    messagebox.showinfo("完成", "明星库构建完成，celebs.db 已写入选定目录。")
            except Exception as e:
                log(f"[异常] {e}\n{traceback.format_exc()}")
                messagebox.showerror("失败", str(e))

        worker["t"] = threading.Thread(target=run, daemon=True)
        worker["t"].start()

    def halt():
        stop["flag"] = True
        log("[停止] 已请求停止，当前图片处理完后退出…")

    def rebuild():
        if worker["t"] and worker["t"].is_alive():
            messagebox.showwarning("正在运行", "请先停止当前构建，再执行重建。")
            return
        if not messagebox.askyesno(
                "重建数据库",
                "将删除 celebs.db、manifest.json、photos/ 全部照片以及 rawfile 内置库/内置照片。\n"
                "明星名单（txt/缓存）会保留。\n\n确定重新构建吗？"):
            return
        clear_build_outputs(v_repo.get(), v_raw.get(), log)
        start(False, False, True)

    ttk.Button(btns, text="开始构建", command=lambda: start(False)).pack(side="left")
    ttk.Button(btns, text="仅生成名单", command=lambda: start(False, True)).pack(side="left", padx=6)
    ttk.Button(btns, text="补齐缺失",
               command=lambda: start(False, False, False, False, True)).pack(side="left", padx=6)
    ttk.Button(btns, text="重建数据库",
               command=rebuild).pack(side="left", padx=6)
    ttk.Button(btns, text="去重清理",
               command=lambda: start(False, False, False, False, False, True)).pack(side="left", padx=6)
    ttk.Button(btns, text="质量体检",
               command=lambda: start(False, False, False, False, False, False, True)).pack(side="left", padx=6)
    ttk.Button(btns, text="重算特征",
               command=lambda: start(False, False, False, True)).pack(side="left", padx=6)
    ttk.Button(btns, text="补样本",
               command=lambda: start(False, False, False, False, False, False, False, True)
               ).pack(side="left", padx=6)
    ttk.Button(btns, text="快速测试",
               command=lambda: start(True)).pack(side="left", padx=6)
    ttk.Button(btns, text="停止", command=halt).pack(side="left")
    ttk.Label(btns, text="提示：严格校验单人正脸；失败原因会打印在日志").pack(side="right")

    logbox.insert("end", f"""使用说明：
1. 模型目录必须包含 det_500m.onnx 与 2d106det.onnx（即 BeautyMe 的 rawfile/models）。
2. 名单：本地 txt；首次可点「仅生成名单」——百度下拉词（24 线程）+ 百科轻量接口校验
   （每人约 10KB，不再拉 1.5MB 网页），3000 人通常 1~2 分钟；生成后自动缓存，
   之后勾选「复用已有名单」直接秒过，不再联网抓名单。
3. 照片：百度图片接口逐张下载；只接受「单人 + 正脸 + 双眼/鼻/嘴完整 + 不贴边 + 清晰」。
   多人合影、侧脸、模糊、脸太小、重复图都会被拒绝，日志里有统计。
4. 每人有效图默认 20；经典照自动优选「清晰度最高 + 背景相对干净 + 肤质最好」，
   统一以人脸为中心裁成 640×640、JPEG q86（约 40~90KB），日志会打印选图评分。
   每人样本默认 6：1 个加权中心样本 + 5 个不同角度/年龄段样本（余弦≥0.986 自动去重），
   数据库按 int8/int16 量化加密，6 样本约 4KB/人；App 匹配时取最像的样本，仍显示最佳经典照。
5. 输出目录默认 D:\\BeautyMe\\celeb-data：celebs.db（RC4 加密）+ photos/ + manifest.json；
   可勾选写入 rawfile 内置库。构建完成后在 D:\\BeautyMe 执行 git add/commit/push 即可。
6. 增量续建：已入库的明星自动跳过，可多次运行逐步补到 3000 位。
   默认勾选「已入库自动补样本」：开始构建时会顺带把样本不足的老明星补齐（保留原照片与已有样本，自动去重）；
   若某位明星实在补不到目标样本，14 天内不再重复下载；点「补样本」按钮可立即强制重试。
7. 单实例保护：同一时间只允许打开一个构建工具，重复启动会提示并自动退出，避免多个进程互相覆盖 celebs.db。
   关闭窗口即通知任务停止；git 推送在隐藏窗口后台执行，不再弹出终端黑框，超时会连同子进程一起结束。
8. 数据源（App 已内置多镜像自动切换）：
   {DEFAULT_GH_BASE}
9. 手机端启动时：优先用"更新明星数据库"下载的沙箱库，没有则用内置 rawfile 库。
""")

    def on_close():
        stop["flag"] = True          # 通知工作线程尽快退出
        try:
            root.destroy()
        except Exception:
            pass

    root.protocol("WM_DELETE_WINDOW", on_close)
    root.mainloop()


# ============================================================
# CLI
# ============================================================
def run_cli(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("--models", default=str(DEFAULT_PROJECT / "entry/src/main/resources/rawfile/models"))
    ap.add_argument("--rawfile", default=str(DEFAULT_PROJECT / "entry/src/main/resources/rawfile/models"))
    ap.add_argument("--names", default=str(DEFAULT_NAMES))
    ap.add_argument("--repo-dir", required=True)
    ap.add_argument("--target", type=int, default=TARGET_SIZE)
    ap.add_argument("--per-star", type=int, default=20)
    ap.add_argument("--pages", type=int, default=4)
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--no-expand", action="store_true")
    ap.add_argument("--no-reuse-names", action="store_true")
    ap.add_argument("--names-only", action="store_true")
    ap.add_argument("--recompute", action="store_true",
                    help="用已有照片重算 SFace 特征（不重新下载）")
    ap.add_argument("--dedup", action="store_true",
                    help="清理同图多明星/近重复特征，保留名单")
    ap.add_argument("--quality", action="store_true",
                    help="照片质量体检：剔除模糊/背景杂乱/低清记录")
    ap.add_argument("--enhance", action="store_true",
                    help="多样本补采：为已入库明星补充不同角度/年龄样本人脸")
    ap.add_argument("--samples", type=int, default=DEFAULT_SAMPLES,
                    help="每人样本数（含中心样本，默认 6）")
    ap.add_argument("--no-auto-enhance", action="store_true",
                    help="构建时不自动为已入库明星补样本")
    ap.add_argument("--enhance-retry-days", type=float, default=14,
                    help="同一明星补样本失败后多少天内不再重试（0=每次都试）")
    ap.add_argument("--enhance-per-star", type=int, default=10,
                    help="补样本时每人最多采集的有效图数量（默认 10，降低重复下载）")
    ap.add_argument("--no-resume", action="store_true")
    ap.add_argument("--rebuild-db", action="store_true",
                    help="先清空 celebs.db/照片（保留名单），再重新构建")
    ap.add_argument("--no-rawfile", action="store_true")
    ap.add_argument("--git-push", action="store_true")
    cfg, _ = ap.parse_known_args(argv)
    try:
        sys.stdout.reconfigure(errors="replace")
    except Exception:
        pass
    if not acquire_single_instance():
        print("[退出] 已有一个构建实例在运行，请先关闭它再启动。")
        return
    if cfg.rebuild_db:
        clear_build_outputs(cfg.repo_dir,
                            None if cfg.no_rawfile else cfg.rawfile, print)
    b = Builder({
        "models_dir": cfg.models, "rawfile_models": cfg.rawfile, "names_file": cfg.names,
        "repo_dir": cfg.repo_dir, "target": cfg.target, "per_star": cfg.per_star,
        "pages": cfg.pages, "limit": cfg.limit, "expand": not cfg.no_expand,
        "reuse_names": not cfg.no_reuse_names, "names_only": cfg.names_only,
        "recompute": cfg.recompute, "dedup": cfg.dedup, "quality": cfg.quality,
        "enhance": cfg.enhance, "samples_target": cfg.samples,
        "auto_enhance": not cfg.no_auto_enhance,
        "enhance_retry_days": cfg.enhance_retry_days,
        "enhance_per_star": cfg.enhance_per_star,
        "copy_rawfile": not cfg.no_rawfile,
        "resume": not cfg.no_resume and not cfg.rebuild_db,
        "git_push": cfg.git_push,
    }, print,
        lambda kind, cur, total, text: print(f"[{kind}] {cur}/{total} {text}"),
        lambda: False)
    b.run()


if __name__ == "__main__":
    if "--cli" in sys.argv:
        idx = sys.argv.index("--cli")
        run_cli(sys.argv[idx + 1:])
    else:
        run_gui()
