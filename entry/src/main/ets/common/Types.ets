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
  comps: number[];  // 7 分项（各 0~100，-1=未知）：对称/眼形/眉形/鼻形/嘴形/三庭/眼型
  x: number;
  y: number;
  w: number;
  h: number;
}

// ★ analyzeFaces 返回 JSON 的原始结构（解析中转）
export interface FaceAnalyzeRaw {
  count: number;
  ready: boolean;
  dw: number;
  dh: number;
  faces: FaceRaw[];
}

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

// ★ 7 分项中文标签（与 FaceNet.cpp comp[0..6] 一一对应）
export const COMP_LABELS: string[] = ['对称', '眼形', '眉形', '鼻形', '嘴形', '三庭', '眼型'];
