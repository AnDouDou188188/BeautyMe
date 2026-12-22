// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ libentry.so 类型声明 —— BeautyMe 颜值测试机 native 能力契约                    ║
// ║   实现见 entry/src/main/cpp/napi_init.cpp（模块注册表与此文件一一对应）        ║
// ╚═══════════════════════════════════════════════════════════════════════════╝

// ───────── 取景渲染管线（手机前后摄） ─────────
// 创建相机帧接收管线（占位宽高，相机档位确定后 updateFrameSize 校正），
// 返回接收 surfaceId（ArkTS 配置相机第二输出用），失败返回空串
export const createYuvReceiver: (w: number, h: number) => string;
export const startPipeline: () => void;
export const updateFrameSize: (w: number, h: number) => boolean;
export const stopPipeline: () => void;
// XComponent 预览 surface 绑定到管线（native 推流上屏）
export const attachPreviewSurface: (surfaceId: string) => void;
// 相机传感器旋转补偿角（0/90/180/270）
export const setRotation: (degrees: number) => void;
// 前置摄像头自拍镜像预览开关
export const setMirror: (mirror: boolean) => void;
// 拍照：取"干净帧快照"（实时美颜之后、人脸框叠加之前的拷贝，内存序 RGBA），
// 管线停转等异常回退当前显示帧
export const captureLatestFrame: () => ArrayBuffer;
// 应用级数字变焦（前置摄像头无硬件变焦时）：中心裁切 w/z×h/z 再放大回原尺寸，
// 返回同尺寸 RGBA ArrayBuffer；z<=1.01 原样返回
export const cropZoomFrame: (buf: ArrayBuffer, w: number, h: number, z: number) => ArrayBuffer;
export const cropFaceFrame: (buf: ArrayBuffer, w: number, h: number, x: number, y: number, fw: number, fh: number) => { buf: ArrayBuffer; w: number; h: number };
// 最终显示帧尺寸 [宽, 高]
export const getFrameSize: () => number[];

// ───────── 人脸 AI（SCRFD 检测 + 106 关键点 + 性别年龄 + 几何颜值评分） ─────────
export const initFace: (detPath: string, lmPath: string, gaPath: string, sfacePath: string, threads: number) => Promise<boolean>;
// 实时人脸检测开关（预览评分数据源）
export const setFaceEnabled: (b: boolean) => void;
// 人脸 106 点连线框画面绘制开关（默认 false：全屏干净取景，评分走 ArkTS 卡片）
export const setFaceDrawEnabled: (b: boolean) => void;
// 实时美颜四项强度下发（美颜模式滑条 onChange 即调；全 0 = 关闭实时美颜）
export const setLiveBeauty: (skin: number, eye: number, slim: number, white: number) => void;
// 实时人脸信息 JSON（ArkTS 轮询）：
//   {"count":N,"faces":[{"tid","gender","age","beauty","comps"[7],"x","y","w","h"}]}
export const getFaceInfo: () => string;

// ───────── 静图颜值分析（拍照结果评分 / 满分挑战对比） ─────────
// 返回 JSON：{"count":N,"ready":bool,"dw","dh",
//   "faces":[{"i","tid","gender","age","beauty","comps"[7],"x","y","w","h"}]}
export const analyzeFaces: (buf: ArrayBuffer, w: number, h: number, bgra: boolean) => Promise<string>;

// ───────── 相册静图 106 点连线框（画进像素，返回同尺寸 RGBA；无人脸返回 null）─────────
export const drawStillFaces: (buf: ArrayBuffer, w: number, h: number) => Promise<ArrayBuffer | null>;

// ───────── AI 美颜（自研：美肤双边滤波 / 大眼局部放大 / 瘦脸局部平移 / 美白） ─────────
export interface BeautyApplyResult {
  buf: ArrayBuffer;
  w: number;
  h: number;
}
// buf=输入像素（w*h*4）；bgra=输入字节序是否 BGRA（本应用管线产物恒 false）；
// skin/eye/slim/white=美肤/大眼/瘦脸/美白强度（各 0~100）；
// 输出恒 RGBA_8888；参数非法/未检测到人脸/模型未就绪返回 null
export const applyBeauty: (buf: ArrayBuffer, w: number, h: number, bgra: boolean,
  skin: number, eye: number, slim: number, white: number) => Promise<BeautyApplyResult | null>;

// ───────── 满分挑战（native 闭环迭代：理想重塑 + 肤质完美化 → 复测择优） ─────────
export interface ChallengeResult {
  // 重塑输出像素（恒 RGBA_8888，历史最佳快照，永不劣于输入）
  buf: ArrayBuffer;
  w: number;
  h: number;
  // 实际执行的重塑轮数（0~5）
  iterations: number;
  // 挑战前评分 JSON（analyzeFaces 同构）
  before: string;
  // 挑战后评分 JSON（对输出 buf 复测，与展示图严格一致）
  after: string;
}
// 无脸 / 主脸关键点缺失 / 模型未就绪 / 参数非法均 resolve null
export const challengeBeauty: (buf: ArrayBuffer, w: number, h: number, bgra: boolean) => Promise<ChallengeResult | null>;

// ───────── 相似明星（明星库解密 + 106 点几何相似度）─────────
// 加载 RC4 加密的明星库文件字节（tools/celeb_db_builder.py 产物），返回条数（0=失败）
export const celebLoadDb: (buf: ArrayBuffer) => number;
export const celebUnload: () => void;
export const celebCount: () => number;
// 特征健康度：1 正常 / 0 异常（旧版错误特征）/ -1 未加载
export const celebSanity: () => number;
// 106 点关键点扁平数组 [x0,y0,...] + TopK → JSON：
// {"ok":1,"count":N,"results":[{"name","gender","country","era","photo","sim","cos"}]}
export const celebMatchPoints: (points: number[], topK: number, mode?: number) => string;
// SFace 明星相似度：帧 + 106 点 + 性别 → 同性别优先的 TopK JSON
export const celebMatchFrame: (buf: ArrayBuffer, w: number, h: number, points: number[], gender: number, topK: number, mode?: number) => string;



