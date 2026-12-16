// ★ 公共类型定义：BeautyMe ArkTS 层与 native（libentry.so）之间的数据契约。
//   数据流向：native analyzeFaces/getFaceInfo 输出 JSON → BeautyEngine 解析
//   → Index.ets 消费（实时评分卡片 / 拍照结果卡 / 满分挑战对比）

// ★ analyzeFaces/getFaceInfo JSON 中单张脸的原始结构（解析中转，禁止直接使用）
export interface FaceRaw {
  i: number;
  tid: number;
  gender: number;   // 0=女 1=男 -1=未知
  age: number;      // -1=未知
  beauty: number;   // 0~100，-1=未知
  pd: number;       // 瞳距（display 像素，-1=未知）
  bright?: number;  // 人脸平均亮度 0~255（仅实时 HUD 有；-1/缺省=未知）
  eyeOpen?: number; // 睁眼度 0~100（-1/缺省=未知；闭眼时显著偏小）
  glasses?: number; // 眼镜/墨镜：0=无 1=疑似眼镜 2=疑似墨镜（未知/缺省=0）
  comps: number[];  // 7 分项（各 0~100，-1=未知）：对称/眼形/眉形/鼻形/嘴形/三庭/肤质
  x: number;
  y: number;
  w: number;
  h: number;
  lmk?: number[][]; // 106 点关键点（[x,y] 数组，与 x/y/w/h 同坐标系；仅静图分析返回）
}

// ★ analyzeFaces 返回 JSON 的原始结构（解析中转）
export interface FaceAnalyzeRaw {
  count: number;
  ready: boolean;
  dw: number;
  dh: number;
  faces: FaceRaw[];
}

// ★ getFaceInfo 实时 HUD JSON 的原始结构（解析中转；无 ready 字段，
//   与 analyzeFaces 的返回结构区分，勿混用）
export interface FaceHudRaw {
  count: number;
  dw: number;
  dh: number;
  faces: FaceRaw[];
}

// ★ LiveFace：单张人脸的屏幕空间信息（getFaceInfo 轮询解析产物，
//   坐标已从 display 像素映射到屏幕 vp 并做好边界钳制，UI 直接消费）
export interface LiveFace {
  tid: number;       // 跨帧跟踪 id（同脸不变）
  gender: number;    // 0=女 1=男 -1=未知
  age: number;       // -1=未知
  beauty: number;    // 0~100，-1=未知
  pd: number;        // 瞳距（屏幕 vp，像素值，仅内部换算用）
  pdMm: number;      // 瞳距（mm，结合距镜头估算的真实物理瞳距，-1=未知）
  pdRatio: number;   // 瞳距 / 人脸宽（-1=未知，常用于五官比例参考）
  distCm: number;    // 人脸到摄像头近似距离（cm，-1=未知）
  bright: number;    // 人脸平均亮度 0~255（-1=未知，拍摄光线建议用）
  eyeOpen: number;   // 睁眼度 0~100（-1=未知；闭眼时显著偏小，挑战前预检用）
  glasses: number;   // 眼镜/墨镜：0=无 1=疑似眼镜 2=疑似墨镜
  comps: number[];   // 7 分项（各 0~100，-1=未知）
  boxX: number;      // 人脸框（屏幕 vp）
  boxY: number;
  boxW: number;
  boxH: number;
  labelX: number;    // 信息标签锚点（屏幕 vp，已钳制）
  labelY: number;
  colorIdx: number;  // 配色下标（FACE_PALETTE，按 trackId 取色与 native 连线框同色）
}

// ★ 人脸配色（6 色循环，与 native kFacePalette 完全一致：
//   连线框/外框同色，多脸一眼区分）
export const FACE_PALETTE: string[] = [
  '#00EBB2', '#FF9F40', '#50AAFF', '#FF64AA', '#BC8CFF', '#FFD750'
];

// ★ BeautyScore：归一化后的颜值评分（BeautyEngine 解析产物，UI 直接消费）
export interface BeautyScore {
  total: number;      // 总分 0~100，-1=未知
  comps: number[];    // 7 分项（各 0~100，-1=未知）
  gender: number;     // 0=女 1=男 -1=未知
  age: number;        // -1=未知
}

// ★ 空评分（未检出人脸/未就绪时的兜底显示）
export function emptyBeautyScore(): BeautyScore {
  return {
    total: -1,
    comps: [-1, -1, -1, -1, -1, -1, -1],
    gender: -1,
    age: -1
  };
}

// ★ PhotoFaceInfo：相册静图分析结果（含人脸框几何，用于在照片上叠加人脸框/点击详情）
//   x/y/w/h 为分析图坐标系（与传入 native 的 w/h 同一坐标系）
export interface PhotoFaceInfo {
  tid: number;
  gender: number;
  age: number;
  beauty: number;
  comps: number[];
  x: number;
  y: number;
  w: number;
  h: number;
  points: number[]; // 106 点关键点扁平数组 [x0,y0,x1,y1,...]（分析坐标系）
  glasses: number;  // 眼镜/墨镜：0=无 1=疑似眼镜 2=疑似墨镜
}

// ★ PhotoAnalyzeResult：相册静图分析返回（faces 的框坐标以 dw/dh 为坐标系；
//   native 长边 >1280 时会降采样送检，dw/dh 为降采样后尺寸，必须以此映射屏幕坐标）
export interface PhotoAnalyzeResult {
  faces: PhotoFaceInfo[];
  dw: number;
  dh: number;
}

// ★ 7 分项中文标签（与 FaceNet.cpp comp[0..6] 一一对应；
//   [6] 为肤质——脸颊亮度+平滑度，磨皮/美白直接提升该分项）
export const COMP_LABELS: string[] = ['对称', '眼形', '眉形', '鼻形', '嘴形', '三庭', '肤质'];
