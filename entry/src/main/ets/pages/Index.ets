// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ Index.ets —— BeautyMe 颜值测试机主页面                                        ║
// ╠═══════════════════════════════════════════════════════════════════════════╣
// ║ 【页面职责】全屏相机取景（华为相机风格）+ 三大模式：                          ║
// ║   ① 颜值：实时人脸检测评分（顶部玻璃卡片 500ms 轮询），快门 → 评分结果卡      ║
// ║   ② 美颜：四项自研 AI 美颜滑条（美肤/大眼/瘦脸/美白），快门 → 美颜结果卡      ║
// ║   ③ 满分挑战：逐步加强美颜直至颜值 100 分，展示前后对比                        ║
// ║ 【帧链路】CameraService 双 PreviewOutput（cam_raw 显示 surface +             ║
// ║   createYuvReceiver 接收 surface）→ native 管线（NV21→RGBA→旋转镜像）        ║
// ║   → preview XComponent 推流上屏；captureLatestFrame 取显示帧供评分/美颜      ║
// ╚═══════════════════════════════════════════════════════════════════════════╝
import { common } from '@kit.AbilityKit';
import { window, display } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import entry from 'libentry.so';
import { CameraService } from '../camera/CameraService';
import { BeautyEngine } from '../beauty/BeautyEngine';
import { MediaController } from '../core/MediaController';
import { LoadingOverlay } from '../components/LoadingOverlay';
import { BeautyScore, COMP_LABELS, FACE_PALETTE, FaceHudRaw, LiveFace, emptyBeautyScore } from '../common/Types';

// ★ 相机传感器默认旋转角（相机档位 init 后按 CameraDevice.cameraOrientation 校正）
const SENSOR_ROTATION = 90;

// ★ 拍照帧封装（captureFrame 产物）
interface CapturedFrame {
  buf: ArrayBuffer;
  w: number;
  h: number;
}

// ★ 滑条面板行参数（@Builder 按引用传递）
interface SliderParam {
  label: string;
  val: number;
  onchg: (v: number) => void;
}

// ★ 满分挑战美颜强度阶梯（[美肤,大眼,瘦脸,美白]，逐步加强，命中 100 分即停）：
//   第 1 级纯 磨皮+美白（不动几何，肤质分项稳赚不赔——美颜后分数必升），
//   后两级温和加大眼/瘦脸（native 已标定强度上限：大眼≤×1.5、瘦脸≤22%，
//   过强会把眼宽比/对称拉离理想值反降分）
const CHALLENGE_LADDER: number[][] = [
  [45, 0, 0, 25],
  [80, 20, 15, 50],
  [100, 40, 35, 80]
];

@Entry
@Component
struct Index {
  // ───────── 服务与控制器 ─────────
  private cameraService: CameraService = new CameraService();
  private beauty: BeautyEngine = new BeautyEngine();
  private media: MediaController = new MediaController();
  private rawCtrl: XComponentController = new XComponentController();
  private xcController: XComponentController = new XComponentController();
  private lastAttachedPreviewId: string = '';

  // ───────── 相机状态 ─────────
  @State started: boolean = false;
  @State switching: boolean = false;
  @State loading: boolean = false;
  @State previewReady: boolean = false;
  @State cameraPosition: number = 0;   // 0=后置 1=前置
  @State previewW: number = 0;         // 预览层尺寸（内容比例铺满屏幕，裁切溢出）
  @State previewH: number = 0;
  @State zoomRatio: number = 1.0;
  private pinchStartZoom: number = 1.0;
  private zoomMin: number = 1.0;   // 硬变焦下限（按会话能力刷新）
  private zoomMax: number = 1.0;   // 硬变焦上限（按会话能力刷新，不做人为裁剪）

  // ───────── 模式与实时人脸 ─────────
  @State mode: number = 0;             // 0=颜值 1=美颜 2=满分挑战
  @State liveFaces: LiveFace[] = [];   // 实时人脸（屏幕空间，含年龄/颜值/分项）
  @State selectedTid: number = -1;     // 点击展开分项评分卡的人脸 trackId
  @State beautyPanelOpen: boolean = true;  // 美颜滑条面板展开开关（点画面收起）
  private faceTimer: number = -1;
  private screenW: number = 0;         // 屏幕尺寸（vp，坐标映射用）
  private screenH: number = 0;
  // ★ 后台返回标记：退后台时相机被系统收回，回前台需重建链路
  private needResume: boolean = false;
  // ★ 每张脸的上一帧平滑状态（按 trackId）：位置快速跟随（实时追踪），
  //   年龄/颜值/分项慢速收敛（数据稳定不跳变）——EMA 权衡"跟得上"与"不闪跳"
  private faceSmooth: Map<number, LiveFace> = new Map();

  // ───────── 美颜滑条（0~100） ─────────
  @State skinSld: number = 50;   // 美肤
  @State eyeSld: number = 50;    // 大眼
  @State slimSld: number = 50;   // 瘦脸
  @State whiteSld: number = 40;  // 美白

  // ───────── 处理中 / 结果浮层 ─────────
  @State processing: boolean = false;
  @State processText: string = '';
  @State processDetail: string = '';        // 处理进度明细（满分挑战逐级实时刷新）
  @State resultVisible: boolean = false;
  @State compareMode: boolean = false;       // 满分挑战：前后对比布局
  @State resultScore: BeautyScore = emptyBeautyScore();
  @State beforeScore: number = -1;
  @State facePairs: string[] = [];           // 满分挑战：逐脸前后分数对比文案
  @State resultSaved: boolean = false;
  @State resultPm: image.PixelMap | null = null;
  @State beforePm: image.PixelMap | null = null;
  @State thumbPm: image.PixelMap | null = null;
  private resultBuf: ArrayBuffer | null = null;
  private resultW: number = 0;
  private resultH: number = 0;

  // ───────── 安全区与提示 ─────────
  @State topInset: number = 0;
  @State bottomInset: number = 0;
  @State toastMsg: string = '';
  private toastTimer: number = -1;

  // ═══════════════ 生命周期 ═══════════════

  aboutToAppear(): void {
    // 安全区（沉浸布局下顶部状态栏/底部手势条高度，控件避让用）
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((win: window.Window) => {
        const sysArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
        this.topInset = this.getUIContext().px2vp(sysArea.topRect.height);
        const navArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
        this.bottomInset = this.getUIContext().px2vp(navArea.bottomRect.height);
      }).catch((): void => {});
    } catch (_) {}

    // 屏幕尺寸（vp）：人脸框 display 像素坐标 → 屏幕坐标映射用
    try {
      const d = display.getDefaultDisplaySync();
      this.screenW = d.width / d.densityPixels;
      this.screenH = d.height / d.densityPixels;
    } catch (_) {}

    // 人脸三模型加载（异步；就绪前实时评分/拍照评分返回未就绪，不阻塞相机）
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.beauty.init(ctx).then((ok: boolean) => {
      if (!ok) this.showToast('人脸模型加载失败，请重启应用重试');
    });
  }

  aboutToDisappear(): void {
    this.stopFacePolling();
    try { entry.stopPipeline(); } catch (_) {}
    this.cameraService.release();
    this.clearToastTimer();
  }

  // ★ 后台唤醒/回前台：清空人脸平滑残留——faceSmooth 里存着退后台前的
  //   旧 tid 点位，唤醒后 tid 重新编号，同号不同脸的 EMA 会让识别框
  //   先跳到旧位置再收敛（"唤醒后框不圆滑"的根因）；清空后自然重建。
  //   相机链路退后台时已被系统收回（会话中断、surface 可能换新），
  //   仅清状态预览不会恢复——画面停在退后台前最后一帧（"返回键后
  //   画面静止"的根因），必须整条链路重建
  onPageShow(): void {
    this.faceSmooth.clear();
    this.selectedTid = -1;
    this.liveFaces = [];
    if (this.needResume && this.started) {
      this.needResume = false;
      this.resumeCamera();
    }
  }

  // ★ 退后台标记：返回键/主页键把应用切后台时系统收回相机，
  //   回前台需重建相机链路（见 onPageShow）
  onPageHide(): void {
    if (this.started) this.needResume = true;
  }

  // ★ 系统返回键：优先关闭界面内的浮层，而不是直接切后台——
  //   满分挑战处理中/结果卡时误触返回会把应用切后台，相机被系统
  //   收回，回来后画面静止。处理中拦截返回（防止后台打断 AI 流程）
  onBackPress(): boolean {
    if (this.resultVisible) {
      this.closeResult();
      return true;
    }
    if (this.processing) {
      return true;
    }
    if (this.mode === 1 && this.beautyPanelOpen) {
      this.beautyPanelOpen = false;
      return true;
    }
    return false;
  }

  // ═══════════════ 相机生命周期 ═══════════════

  // ★ startCamera：首次启动相机链路（preview XComponent onLoad 后调用）
  private async startCamera(rawDisplayId: string, previewDisplayId: string): Promise<void> {
    if (this.switching) return;
    this.switching = true;
    this.loading = true;
    this.previewReady = false;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const aiId = entry.createYuvReceiver(640, 480);
      if (!aiId) { this.showToast('渲染管线创建失败'); return; }
      try { entry.setRotation(SENSOR_ROTATION); } catch (_) {}
      entry.attachPreviewSurface(previewDisplayId);
      this.lastAttachedPreviewId = previewDisplayId;
      await Promise.race([
        this.cameraService.init(ctx, rawDisplayId, aiId, this.cameraPosition),
        new Promise<void>((resolve: () => void, reject: (e: Error) => void) => {
          setTimeout(() => { reject(new Error('timeout')); }, 8000);
        })
      ]);
      // ★ 管线尺寸对齐实际选中档位（不对齐则 UV 平面偏移错位颜色错乱）
      this.syncPipelineFrameSize();
      // ★ 按实际选中设备校正旋转与镜像（前摄 270° + 镜像）
      this.applyCameraRenderMode();
      this.refreshZoomRange();
      entry.startPipeline();
      this.started = true;
      this.pollPreviewReady();
      this.startFacePolling();
    } catch (e) {
      this.showToast('相机启动失败，请检查相机权限');
    } finally {
      this.loading = false;
      this.switching = false;
    }
  }

  // ★ selectCamera：前后摄切换（先释放旧会话再重建）
  private async selectCamera(pos: number): Promise<void> {
    if (this.switching || this.loading || pos === this.cameraPosition) return;
    if (this.processing || this.resultVisible) return;
    const rawId = this.rawCtrl.getXComponentSurfaceId();
    const previewId = this.xcController.getXComponentSurfaceId();
    if (!rawId || !previewId) return;
    this.cameraPosition = pos;
    this.switching = true;
    this.loading = true;
    this.previewReady = false;
    // 翻转后 trackId 重新编号，清空平滑状态与选中卡，防止跨相机串数据
    this.faceSmooth.clear();
    this.selectedTid = -1;
    try {
      // ★ 先停相机会话再停管线（防生产者往已释放 surface 送帧）
      await this.releaseCameraSafe();
      try { entry.stopPipeline(); } catch (_) {}
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const aiId = entry.createYuvReceiver(640, 480);
      if (!aiId) { this.showToast('渲染管线创建失败'); return; }
      try { entry.setRotation(SENSOR_ROTATION); } catch (_) {}
      entry.attachPreviewSurface(previewId);
      this.lastAttachedPreviewId = previewId;
      await Promise.race([
        this.cameraService.switchTo(ctx, rawId, aiId, pos),
        new Promise<void>((resolve: () => void, reject: (e: Error) => void) => {
          setTimeout(() => { reject(new Error('timeout')); }, 8000);
        })
      ]);
      this.syncPipelineFrameSize();
      this.applyCameraRenderMode();
      this.refreshZoomRange();
      this.zoomRatio = 1.0;
      this.cameraService.setZoomRatio(1.0);
      entry.startPipeline();
      this.started = true;
      this.pollPreviewReady();
    } catch (e) {
      this.showToast('摄像头切换失败');
    } finally {
      this.loading = false;
      this.switching = false;
    }
  }

  // ★ 释放相机带 3s 超时兜底：相机服务偶发卡死时 release 永不返回，
  //   超时后放弃等待继续走重建流程
  private async releaseCameraSafe(): Promise<void> {
    try {
      await Promise.race([
        this.cameraService.release(),
        new Promise<void>((resolve: () => void, reject: (e: Error) => void) => {
          setTimeout(() => { reject(new Error('release timeout')); }, 3000);
        })
      ]);
    } catch (_) {}
  }

  // ★ resumeCamera：后台返回重建相机链路。退后台时系统收回相机会话、
  //   窗口重新可见后 XComponent surface 可能换新——必须取最新 surfaceId
  //   重建整条链路（重试等待 surface 就绪），变焦倍率保持退后台前的值
  private async resumeCamera(): Promise<void> {
    if (this.switching || this.loading || !this.started) return;
    let rawId = '';
    let previewId = '';
    for (let attempt = 0; attempt < 6; attempt++) {
      try {
        rawId = this.rawCtrl.getXComponentSurfaceId();
        previewId = this.xcController.getXComponentSurfaceId();
      } catch (_) {}
      if (rawId && previewId) break;
      await new Promise<void>((resolve: () => void) => { setTimeout(resolve, 250); });
    }
    if (!rawId || !previewId) return;
    this.switching = true;
    this.loading = true;
    this.previewReady = false;
    this.faceSmooth.clear();
    this.selectedTid = -1;
    try {
      // 先释放旧会话再重建（相机硬件不允许多个 CaptureSession 并存）
      await this.releaseCameraSafe();
      try { entry.stopPipeline(); } catch (_) {}
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const aiId = entry.createYuvReceiver(640, 480);
      if (!aiId) { this.showToast('渲染管线创建失败'); return; }
      try { entry.setRotation(SENSOR_ROTATION); } catch (_) {}
      entry.attachPreviewSurface(previewId);
      this.lastAttachedPreviewId = previewId;
      await Promise.race([
        this.cameraService.switchTo(ctx, rawId, aiId, this.cameraPosition),
        new Promise<void>((resolve: () => void, reject: (e: Error) => void) => {
          setTimeout(() => { reject(new Error('timeout')); }, 8000);
        })
      ]);
      this.syncPipelineFrameSize();
      this.applyCameraRenderMode();
      this.refreshZoomRange();
      const z = Math.min(Math.max(this.zoomRatio, this.zoomMin), this.zoomMax);
      this.cameraService.setZoomRatio(z);
      entry.startPipeline();
      this.pollPreviewReady();
    } catch (e) {
      this.showToast('相机恢复失败，请重启应用重试');
    } finally {
      this.loading = false;
      this.switching = false;
    }
  }

  // ★ native 管线处理尺寸对齐实际选中的预览档位 + 预览层按显示帧比例铺满屏幕
  private syncPipelineFrameSize(): void {
    try {
      const sz = this.cameraService.getActivePreviewSize();
      if (sz && sz.length >= 2 && sz[0] > 0 && sz[1] > 0) {
        entry.updateFrameSize(sz[0], sz[1]);
      }
    } catch (_) {}
  }

  // ★ applyCameraRenderMode：旋转 = CameraDevice.cameraOrientation（后摄通常 90、
  //   前摄通常 270）；镜像 = 前置摄像头水平镜像（对齐自拍镜像预览）。
  //   最后按旋转后的显示帧比例铺满屏幕（cover 裁切，华为相机全屏观感）
  private applyCameraRenderMode(): void {
    let orient = SENSOR_ROTATION;
    try { orient = this.cameraService.getActiveOrientation(); } catch (_) {}
    if (orient !== 0 && orient !== 90 && orient !== 180 && orient !== 270) orient = SENSOR_ROTATION;
    try { entry.setRotation(orient); } catch (_) {}
    let mirror = false;
    try { mirror = this.cameraService.isFrontCamera(); } catch (_) {}
    try { entry.setMirror(mirror); } catch (_) {}
    // 旋转/镜像后取显示帧比例，铺满屏幕
    try {
      const fsz = entry.getFrameSize();
      if (fsz && fsz.length >= 2 && fsz[0] > 0 && fsz[1] > 0) {
        this.fitPreviewToCover(fsz[0] / fsz[1]);
      }
    } catch (_) {}
  }

  // ★ fitPreviewToCover：预览层按内容宽高比铺满屏幕（cover 模式）：
  //   内容相对屏幕更宽 → 高度铺满、左右溢出裁切；更窄 → 宽度铺满、上下裁切。
  //   溢出部分由外层 Stack clip 裁掉，无拉伸变形（华为相机全屏取景观感）
  private fitPreviewToCover(aspect: number): void {
    if (!(aspect > 0.05 && aspect < 20)) return;
    try {
      const d = display.getDefaultDisplaySync();
      const vpw = d.width / d.densityPixels;
      const vph = d.height / d.densityPixels;
      if (aspect >= vpw / vph) {
        this.previewH = Math.round(vph * 10) / 10;
        this.previewW = Math.round(vph * aspect * 10) / 10;
      } else {
        this.previewW = Math.round(vpw * 10) / 10;
        this.previewH = Math.round(vpw / aspect * 10) / 10;
      }
    } catch (_) {
      this.previewW = 0;
      this.previewH = 0;
    }
  }

  // ★ refreshZoomRange：按当前会话支持的硬变焦区间刷新上下限
  //   （不做人为 6.0 裁剪，能力范围内全量支持）
  private refreshZoomRange(): void {
    try {
      const range = this.cameraService.getZoomRange();
      if (range && range.length >= 2 && range[1] > range[0]) {
        this.zoomMin = range[0];
        this.zoomMax = range[1];
      } else {
        this.zoomMin = 1.0;
        this.zoomMax = 1.0;
      }
    } catch (_) {
      this.zoomMin = 1.0;
      this.zoomMax = 1.0;
    }
  }

  // ★ 双指捏合变焦：倍率交给系统硬件变焦（超范围由上下限夹紧）
  private applyPinchZoom(v: number): void {
    const clamped = Math.min(Math.max(v, this.zoomMin), this.zoomMax);
    if (Math.abs(clamped - this.zoomRatio) < 0.001) return;
    this.zoomRatio = clamped;
    this.cameraService.setZoomRatio(clamped);
  }

  // ★ stepZoom：底部 − / + 按钮步进变焦（步长 0.5，硬变焦全范围）
  private stepZoom(delta: number): void {
    if (!this.started || this.switching) return;
    const v = Math.min(Math.max(this.zoomRatio + delta, this.zoomMin), this.zoomMax);
    const rounded = Math.round(v * 10) / 10;
    if (Math.abs(rounded - this.zoomRatio) < 0.001) return;
    this.zoomRatio = rounded;
    this.cameraService.setZoomRatio(rounded);
  }

  // ★ pollPreviewReady：管线推流后稍等首帧上屏再撤黑遮罩
  private pollPreviewReady(): void {
    setTimeout(() => {
      if (this.started) this.previewReady = true;
    }, 800);
  }

  // ═══════════════ 实时人脸轮询 ═══════════════

  // ★ startFacePolling：350ms 轮询 native 人脸信息 JSON → 屏幕空间人脸数组
  //   （每脸坐标/年龄/颜值/分项，驱动人脸框上的彩色信息标签与分项评分卡）
  private startFacePolling(): void {
    this.stopFacePolling();
    this.faceTimer = setInterval(() => {
      if (!this.started || this.processing || this.resultVisible || !this.previewReady) {
        if (this.liveFaces.length > 0) this.liveFaces = [];
        return;
      }
      try {
        this.mapFaces(entry.getFaceInfo());
      } catch (_) {}
    }, 350);
  }

  private stopFacePolling(): void {
    if (this.faceTimer >= 0) {
      clearInterval(this.faceTimer);
      this.faceTimer = -1;
    }
  }

  // ★ lerp：线性插值（EMA 平滑基础）
  private lerp(a: number, b: number, t: number): number {
    return a + (b - a) * t;
  }

  // ★ smoothFace：单脸 EMA 平滑——位置 alpha 0.65（快速跟随，实时追踪画面；
  //   native 发布前已做过一次点位 EMA，此处收敛更快避免双重平滑拖影），
  //   数值 alpha 0.3（慢速收敛，年龄/颜值/分项稳定不闪跳）；无效值（-1）直通
  private smoothFace(prev: LiveFace, next: LiveFace): LiveFace {
    const posA = 0.65;
    const valA = 0.3;
    const comps: number[] = [];
    for (let c = 0; c < 7; c++) {
      const pv = prev.comps[c];
      const nv = next.comps[c];
      comps.push(pv >= 0 && nv >= 0 ? Math.round(this.lerp(pv, nv, valA)) : nv);
    }
    const face: LiveFace = {
      tid: next.tid,
      gender: next.gender >= 0 ? next.gender : prev.gender,
      age: prev.age >= 0 && next.age >= 0 ? Math.round(this.lerp(prev.age, next.age, valA)) : next.age,
      beauty: prev.beauty >= 0 && next.beauty >= 0 ?
        Math.round(this.lerp(prev.beauty, next.beauty, valA)) : next.beauty,
      comps: comps,
      boxX: this.lerp(prev.boxX, next.boxX, posA),
      boxY: this.lerp(prev.boxY, next.boxY, posA),
      boxW: this.lerp(prev.boxW, next.boxW, posA),
      boxH: this.lerp(prev.boxH, next.boxH, posA),
      labelX: Math.max(6, Math.min(this.lerp(prev.labelX, next.labelX, posA), this.screenW - 150)),
      labelY: Math.max(this.topInset + 8,
        Math.min(this.lerp(prev.labelY, next.labelY, posA), this.screenH - this.bottomInset - 310)),
      colorIdx: next.colorIdx
    };
    return face;
  }

  // ★ mapFaces：getFaceInfo JSON → 屏幕空间 LiveFace 数组。
  //   native 输出 display 像素坐标（dw/dh），预览层按同比例 cover 铺满屏幕，
  //   映射：屏幕坐标 = 预览层偏移 + display 坐标 × (预览尺寸/display 尺寸)。
  //   每脸按 trackId 做 EMA 平滑（见 smoothFace）；离场脸的平滑状态即删
  private mapFaces(json: string): void {
    try {
      const raw = JSON.parse(json) as FaceHudRaw;
      if (!raw || raw.count <= 0 || !raw.faces || raw.faces.length === 0 ||
        raw.dw <= 0 || raw.dh <= 0 ||
        this.previewW <= 0 || this.previewH <= 0 ||
        this.screenW <= 0 || this.screenH <= 0) {
        this.liveFaces = [];
        return;
      }
      const offX = (this.screenW - this.previewW) / 2;
      const offY = (this.screenH - this.previewH) / 2;
      const sx = this.previewW / raw.dw;
      const sy = this.previewH / raw.dh;
      const seen: number[] = [];
      const list: LiveFace[] = [];
      for (let i = 0; i < raw.faces.length; i++) {
        const fr = raw.faces[i];
        if (!fr || fr.w <= 0 || fr.h <= 0) continue;
        const comps: number[] = [-1, -1, -1, -1, -1, -1, -1];
        if (fr.comps && fr.comps.length >= 7) {
          for (let c = 0; c < 7; c++) {
            comps[c] = typeof fr.comps[c] === 'number' ? fr.comps[c] : -1;
          }
        }
        // 配色按跨帧跟踪 id 取（与 native 连线框一致），trackId 无效时退回序号
        const rawIdx = fr.tid > 0 ? fr.tid - 1 : i;
        const colorIdx = ((rawIdx % 6) + 6) % 6;
        const boxX = offX + fr.x * sx;
        const boxY = offY + fr.y * sy;
        const target: LiveFace = {
          tid: fr.tid,
          gender: typeof fr.gender === 'number' ? fr.gender : -1,
          age: typeof fr.age === 'number' ? fr.age : -1,
          beauty: typeof fr.beauty === 'number' ? fr.beauty : -1,
          comps: comps,
          boxX: boxX,
          boxY: boxY,
          boxW: fr.w * sx,
          boxH: fr.h * sy,
          // 标签锚定在人脸框左上角上方（留出分项卡空间并钳制在安全区内）
          labelX: Math.max(6, Math.min(boxX, this.screenW - 150)),
          labelY: Math.max(this.topInset + 8,
            Math.min(boxY - 38, this.screenH - this.bottomInset - 310)),
          colorIdx: colorIdx
        };
        seen.push(fr.tid);
        const prev = this.faceSmooth.get(fr.tid);
        if (prev) {
          const smoothed = this.smoothFace(prev, target);
          this.faceSmooth.set(fr.tid, smoothed);
          list.push(smoothed);
        } else {
          this.faceSmooth.set(fr.tid, target);
          list.push(target);
        }
      }
      // 离场脸：平滑状态立即清除（重新入镜从新值起，不残留旧位置）
      const stale: number[] = [];
      this.faceSmooth.forEach((v: LiveFace, k: number) => {
        if (seen.indexOf(k) < 0) stale.push(k);
      });
      for (let s = 0; s < stale.length; s++) {
        this.faceSmooth.delete(stale[s]);
      }
      this.liveFaces = list;
    } catch (_) {
      this.liveFaces = [];
    }
  }

  // ═══════════════ 模式切换与实时美颜下发 ═══════════════

  // ★ switchMode：模式切换统一入口。离开美颜模式 → 实时美颜全 0（管线零开销
  //   直通）；进入美颜模式 → 立即下发当前滑条强度（预览每帧即时生效）
  private switchMode(m: number): void {
    if (this.processing || this.resultVisible || m === this.mode) return;
    this.mode = m;
    if (m === 1) {
      this.beautyPanelOpen = true;  // 每次进美颜模式自动展开滑条面板
    }
    this.pushLiveBeauty();
  }

  // ★ pushLiveBeauty：美颜模式 → 下发四滑条强度；其他模式 → 全 0 关闭
  private pushLiveBeauty(): void {
    if (this.mode === 1) {
      this.beauty.setLive(this.skinSld, this.eyeSld, this.slimSld, this.whiteSld);
    } else {
      this.beauty.setLive(0, 0, 0, 0);
    }
  }

  // ═══════════════ 快门流程（三模式分派） ═══════════════

  private onShutter(): void {
    if (this.processing || this.resultVisible || this.switching || this.loading) return;
    if (this.mode === 0) {
      this.runScoreMode();
    } else if (this.mode === 1) {
      this.runBeautyMode();
    } else {
      this.runChallengeMode();
    }
  }

  // ★ captureFrame：取当前显示帧（内存序 RGBA，旋转/镜像已应用，与预览一致），
  //   连续 3 次尝试（管线忙时可能取到空帧）
  private async captureFrame(): Promise<CapturedFrame | null> {
    for (let attempt = 0; attempt < 3; attempt++) {
      try {
        const buf = entry.captureLatestFrame() as ArrayBuffer;
        const size = entry.getFrameSize() as number[];
        if (buf && buf.byteLength > 0 && size && size.length >= 2
          && size[0] > 0 && size[1] > 0) {
          const frame: CapturedFrame = { buf: buf, w: size[0], h: size[1] };
          return frame;
        }
      } catch (_) {}
      await new Promise<void>((resolve: () => void) => { setTimeout(resolve, 120); });
    }
    return null;
  }

  private makePixelMap(buf: ArrayBuffer, w: number, h: number): image.PixelMap | null {
    try {
      const opts: image.InitializationOptions = {
        size: { width: w, height: h },
        srcPixelFormat: image.PixelMapFormat.RGBA_8888,
        editable: false
      };
      return image.createPixelMapSync(buf, opts);
    } catch (_) {
      return null;
    }
  }

  // ★ 颜值模式：拍照 → 静图分析 → 评分结果卡（总分 + 7 分项 + 性别年龄）
  private async runScoreMode(): Promise<void> {
    this.processing = true;
    this.processText = '颜值分析中…';
    this.processDetail = '';
    try {
      const cap = await this.captureFrame();
      if (!cap) { this.showToast('相机未就绪，请稍后再试'); return; }
      const score = await this.beauty.analyze(cap.buf, cap.w, cap.h);
      if (!score) { this.showToast('未检测到人脸，请对准面部'); return; }
      const pm = this.makePixelMap(cap.buf, cap.w, cap.h);
      if (!pm) { this.showToast('图像处理失败'); return; }
      this.resultBuf = cap.buf;
      this.resultW = cap.w;
      this.resultH = cap.h;
      this.resultPm = pm;
      this.resultScore = score;
      this.beforeScore = -1;
      this.compareMode = false;
      this.facePairs = [];
      this.resultSaved = false;
      this.resultVisible = true;
    } finally {
      this.processing = false;
    }
  }

  // ★ 美颜模式（所见即所得）：四滑条实时美颜已在预览每帧生效，快门取
  //   "干净帧快照"（含实时美颜、不含人脸框连线）→ 静图评分 → 结果卡。
  //   不再对拍到的帧二次 applyBeauty（预览什么样照片就什么样，不叠加）
  private async runBeautyMode(): Promise<void> {
    this.processing = true;
    this.processText = '美颜拍照评分中…';
    this.processDetail = '';
    try {
      const cap = await this.captureFrame();
      if (!cap) { this.showToast('相机未就绪，请稍后再试'); return; }
      const score = await this.beauty.analyze(cap.buf, cap.w, cap.h);
      if (!score) { this.showToast('未检测到人脸，请对准面部'); return; }
      const pm = this.makePixelMap(cap.buf, cap.w, cap.h);
      if (!pm) { this.showToast('图像处理失败'); return; }
      this.resultBuf = cap.buf;
      this.resultW = cap.w;
      this.resultH = cap.h;
      this.resultPm = pm;
      this.resultScore = score;
      this.beforeScore = -1;
      this.compareMode = false;
      this.facePairs = [];
      this.resultSaved = false;
      this.resultVisible = true;
    } finally {
      this.processing = false;
    }
  }

  // ★ 满分挑战：拍照 → 原图多人脸评分 → 逐级加强美颜直至主体脸 ≥100 分
  //   （或阶梯用尽取最高）→ 前后对比卡（逐脸前后分数对比）。
  //   每级实时刷新 processText/processDetail（进度可见，不"卡死"观感）；
  //   多人入镜时全部脸逐一对分，主体（面积最大）脸驱动爬塔判定
  private async runChallengeMode(): Promise<void> {
    this.processing = true;
    this.processText = '满分挑战中…';
    this.processDetail = '';
    try {
      const cap = await this.captureFrame();
      if (!cap) { this.showToast('相机未就绪，请稍后再试'); return; }
      this.processDetail = '原图颜值评分中…';
      const beforeList = await this.beauty.analyzeMulti(cap.buf, cap.w, cap.h);
      if (beforeList.length === 0) { this.showToast('未检测到人脸，请对准面部'); return; }
      let bestRes: entry.BeautyApplyResult | null = null;
      let bestScores: BeautyScore[] = [];
      let bestMain = -1;
      for (let i = 0; i < CHALLENGE_LADDER.length; i++) {
        const step = CHALLENGE_LADDER[i];
        this.processText = `满分挑战 第${i + 1}/${CHALLENGE_LADDER.length} 级`;
        this.processDetail = `美颜强度 ${step[0]}/${step[1]}/${step[2]}/${step[3]} 应用中…`;
        const res = await this.beauty.apply(cap.buf, cap.w, cap.h,
          step[0], step[1], step[2], step[3]);
        if (!res) break;
        this.processDetail = '美颜后颜值评分中…';
        const scores = await this.beauty.analyzeMulti(res.buf, res.w, res.h);
        if (scores.length > 0) {
          const main = scores[0].total;
          // ★ 保留"主体脸得分最高"的一级——旧版无条件覆盖取最后一级
          //   （美颜最重、几何分最低），"美颜后分值更低"的逻辑根因
          if (bestMain < 0 || main > bestMain) {
            bestMain = main;
            bestRes = res;
            bestScores = scores;
          }
          this.processDetail = bestMain >= 0 ? `当前最高 ${bestMain} 分` : '';
          if (main >= 100) break;
        }
      }
      if (!bestRes || bestScores.length === 0) { this.showToast('AI 美颜失败，请重试'); return; }
      const afterPm = this.makePixelMap(bestRes.buf, bestRes.w, bestRes.h);
      const beforePm = this.makePixelMap(cap.buf, cap.w, cap.h);
      if (!afterPm || !beforePm) { this.showToast('图像处理失败'); return; }
      // 逐脸前后分数对（双端都按面积降序，同位下标即同一张脸）
      const pairs: string[] = [];
      const pairCount = Math.min(beforeList.length, bestScores.length);
      for (let i = 0; i < pairCount; i++) {
        const b = beforeList[i].total;
        const a = bestScores[i].total;
        pairs.push(`脸${i + 1}  ${b >= 0 ? `${b}` : '-'} → ${a >= 0 ? `${a}` : '-'} 分`);
      }
      this.facePairs = pairs;
      this.resultBuf = bestRes.buf;
      this.resultW = bestRes.w;
      this.resultH = bestRes.h;
      this.resultPm = afterPm;
      this.beforePm = beforePm;
      this.resultScore = bestScores[0];
      this.beforeScore = beforeList[0].total;
      this.compareMode = true;
      this.resultSaved = false;
      this.resultVisible = true;
    } finally {
      this.processing = false;
      this.processDetail = '';
    }
  }

  // ★ closeResult：关闭结果浮层（保留最近一张缩略图）
  private closeResult(): void {
    this.resultVisible = false;
    if (this.resultPm) this.thumbPm = this.resultPm;
  }

  // ★ saveResult：结果图（RGBA）→ JPEG → 系统图库
  private async saveResult(): Promise<void> {
    if (this.resultSaved || !this.resultBuf || this.resultW <= 0 || this.resultH <= 0) return;
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const path = await this.media.encodeJpeg(ctx, this.resultBuf, this.resultW, this.resultH);
    if (!path) { this.showToast('保存失败'); return; }
    const r = await this.media.saveToGallery(ctx, path);
    if (r.success) {
      this.resultSaved = true;
      this.showToast('已保存到图库');
    } else if (r.reason !== 'canceled') {
      this.showToast('保存失败');
    }
    try { if (fs.accessSync(path)) fs.unlinkSync(path); } catch (_) {}
  }

  // ═══════════════ Toast ═══════════════

  private showToast(msg: string): void {
    this.toastMsg = msg;
    this.clearToastTimer();
    this.toastTimer = setTimeout(() => { this.toastMsg = ''; }, 2200);
  }

  private clearToastTimer(): void {
    if (this.toastTimer >= 0) {
      clearTimeout(this.toastTimer);
      this.toastTimer = -1;
    }
  }

  // ═══════════════ @Builder 子结构 ═══════════════

  // ★ 美颜滑条行（@Builder 按引用传递：单对象字面量参数）
  @Builder
  SliderRow(p: SliderParam) {
    Row({ space: 10 }) {
      Text(p.label)
        .fontSize(13)
        .fontColor('#FFFFFF')
        .width(34)
        .textAlign(TextAlign.Center)
      Slider({ value: p.val, min: 0, max: 100, step: 1, style: SliderStyle.OutSet })
        .layoutWeight(1)
        .selectedColor('#FFFFFF')
        .trackColor('rgba(255,255,255,0.35)')
        .blockColor('#FFFFFF')
        .onChange((value: number, mode: SliderChangeMode) => {
          if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
            p.onchg(Math.round(value));
          } else {
            p.onchg(Math.round(value));
          }
        })
      Text(`${Math.round(p.val)}`)
        .fontSize(13)
        .fontColor('rgba(255,255,255,0.85)')
        .width(28)
        .textAlign(TextAlign.End)
    }
    .width('100%')
  }

  // ★ 评分分项标签行（7 分项横排小胶囊）
  @Builder
  CompChips(score: BeautyScore) {
    Row({ space: 6 }) {
      ForEach(COMP_LABELS, (label: string, idx: number) => {
        Column({ space: 2 }) {
          Text(label)
            .fontSize(10)
            .fontColor('rgba(255,255,255,0.65)')
          Text(score.comps[idx] >= 0 ? `${score.comps[idx]}` : '-')
            .fontSize(13)
            .fontWeight(FontWeight.Bold)
            .fontColor('#FFFFFF')
        }
        .padding({ left: 8, right: 8, top: 6, bottom: 6 })
        .borderRadius(10)
        .backgroundColor('rgba(255,255,255,0.12)')
      }, (label: string, idx: number) => `${label}_${idx}`)
    }
    .width('100%')
    .justifyContent(FlexAlign.Center)
  }

  // ★ 结果浮层单图列（大图 + 说明 + 分数）
  @Builder
  CompareImage(pm: image.PixelMap, caption: string, scoreText: string) {
    Column({ space: 6 }) {
      Image(pm)
        .width('100%')
        .layoutWeight(1)
        .objectFit(ImageFit.Contain)
        .borderRadius(16)
      Text(caption)
        .fontSize(12)
        .fontColor('rgba(255,255,255,0.65)')
      Text(scoreText)
        .fontSize(30)
        .fontWeight(FontWeight.Bold)
        .fontColor('#FFD54F')
    }
    .layoutWeight(1)
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  // ★ 结果浮层（照片为中心：大图 + 分数醒目 + 底部操作排）
  @Builder
  ResultOverlay() {
    Column()
      .width('100%')
      .height('100%')
      .backgroundColor('rgba(0,0,0,0.92)')
      .hitTestBehavior(HitTestMode.Block)

    Column() {
      if (this.compareMode) {
        // 满分挑战：前后对比
        Text(this.resultScore.total >= 100 ? '满分达成！' :
          (this.resultScore.total >= 0 ? `已达最高 ${this.resultScore.total} 分` : 'AI 美颜完成'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor('rgba(255,255,255,0.85)')
        if (this.beforePm) {
          Row({ space: 10 }) {
            this.CompareImage(this.beforePm, '美颜前', this.beforeScore >= 0 ? `${this.beforeScore}` : '-')
            this.CompareImage(this.resultPm as image.PixelMap, '美颜后', this.resultScore.total >= 0 ? `${this.resultScore.total}` : '-')
          }
          .width('100%')
          .layoutWeight(1)
        }
        // 多人入镜：逐脸前后分数对比胶囊（Flex 换行——多脸时不再溢出遮挡）
        if (this.facePairs.length > 0) {
          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Center }) {
            ForEach(this.facePairs, (pair: string, idx: number) => {
              Text(pair)
                .fontSize(11)
                .fontColor('#FFFFFF')
                .padding({ left: 12, right: 12, top: 5, bottom: 5 })
                .margin(3)
                .borderRadius(12)
                .backgroundColor('rgba(255,255,255,0.14)')
            }, (pair: string, idx: number) => `${pair}_${idx}`)
          }
          .width('100%')
          .margin({ top: 10 })
        }
      } else {
        // 颜值 / 美颜：大图 + 大分数
        Text(this.mode === 0 ? '颜值评分结果' : 'AI 美颜完成')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor('rgba(255,255,255,0.85)')
        if (this.resultPm) {
          Image(this.resultPm)
            .width('100%')
            .layoutWeight(1)
            .objectFit(ImageFit.Contain)
            .borderRadius(20)
            .margin({ top: 10 })
        }
        Row({ space: 12 }) {
          Text(this.resultScore.total >= 0 ? `${this.resultScore.total}` : '-')
            .fontSize(68)
            .fontWeight(FontWeight.Bold)
            .fontColor('#FFD54F')
          Column({ space: 3 }) {
            Text(this.resultScore.gender === 0 ? '女' : (this.resultScore.gender === 1 ? '男' : ''))
              .fontSize(15)
              .fontColor('#FFFFFF')
            if (this.resultScore.age >= 0) {
              Text(`${this.resultScore.age} 岁`)
                .fontSize(15)
                .fontColor('#FFFFFF')
            }
          }
          .alignItems(HorizontalAlign.Start)
        }
        .height(84)
        .alignItems(VerticalAlign.Center)
        .margin({ top: 10 })
        this.CompChips(this.resultScore)
      }

      // 底部操作排：保存 / 重拍
      Row({ space: 14 }) {
        Text(this.resultSaved ? '已保存' : '保存')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor('#1A1A1A')
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
          .padding({ top: 12, bottom: 12 })
          .borderRadius(24)
          .backgroundColor(this.resultSaved ? 'rgba(255,255,255,0.55)' : '#FFFFFF')
          .onClick(() => { this.saveResult(); })
        Text('重拍')
          .fontSize(15)
          .fontColor('#FFFFFF')
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
          .padding({ top: 11, bottom: 11 })
          .borderRadius(24)
          .border({ width: 1, color: 'rgba(255,255,255,0.55)' })
          .onClick(() => { this.closeResult(); })
      }
      .width('100%')
      .margin({ top: 14 })
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.topInset + 16, bottom: this.bottomInset + 16, left: 18, right: 18 })
    .justifyContent(FlexAlign.Center)
    .hitTestBehavior(HitTestMode.Default)
  }

  // ★ 处理中浮层（毛玻璃卡片）
  @Builder
  ProcessingOverlay() {
    Column()
      .width('100%')
      .height('100%')
      .backgroundColor('rgba(0,0,0,0.6)')
      .hitTestBehavior(HitTestMode.Block)
    Column({ space: 14 }) {
      LoadingProgress()
        .width(44)
        .height(44)
        .color('#FFFFFF')
      Text(this.processText)
        .fontSize(15)
        .fontColor('#FFFFFF')
      if (this.processDetail !== '') {
        Text(this.processDetail)
          .fontSize(12)
          .fontColor('rgba(255,255,255,0.75)')
      }
    }
    .padding({ left: 36, right: 36, top: 30, bottom: 30 })
    .borderRadius(26)
    .backgroundColor('rgba(25,25,25,0.45)')
    .backdropBlur(20)
  }

  // ★ 人脸信息浮层：每张脸一个彩色小标签（年龄+颜值分），锚定在人脸框上方；
  //   点击标签展开该脸的彩色分项评分卡（总分 + 7 分项彩色进度条）。
  //   配色按 trackId 取 FACE_PALETTE，与 native 连线框/外框同色
  @Builder
  FaceOverlayLayer() {
    Column() {
      // ① 人脸框热区：整框可点（点击弹出/收起该脸分项评分卡）；选中时显示
      //    与标签同色的圆角描边（华为相机聚焦框风格），未选中时透明不挡视线
      ForEach(this.liveFaces, (f: LiveFace) => {
        Column()
          .position({ x: f.boxX, y: f.boxY })
          .width(f.boxW > 0 ? f.boxW : 0)
          .height(f.boxH > 0 ? f.boxH : 0)
          .borderRadius(14)
          // 近透明底色：保证空白热区响应触摸测试（纯空容器不保证可点）
          .backgroundColor('rgba(0,0,0,0.01)')
          .border({
            width: 1.5,
            color: this.selectedTid === f.tid ? FACE_PALETTE[f.colorIdx] : 'rgba(255,255,255,0)'
          })
          .onClick(() => {
            this.selectedTid = this.selectedTid === f.tid ? -1 : f.tid;
          })
      }, (f: LiveFace) => `box_${f.tid}_${Math.round(f.boxX)}_${Math.round(f.boxY)}_${Math.round(f.boxW)}_${this.selectedTid === f.tid}`)
      // ② 标签 + 分项卡（渲染在后 → 覆盖热区上层，标签/卡片自身可点）
      ForEach(this.liveFaces, (f: LiveFace) => {
        Column({ space: 6 }) {
          // 小标签：颜值分 + 性别/年龄（点击展开/收起分项卡）
          Row({ space: 7 }) {
            Text(f.beauty >= 0 ? `${f.beauty}` : '-')
              .fontSize(16)
              .fontWeight(FontWeight.Bold)
              .fontColor(FACE_PALETTE[f.colorIdx])
            Text('分')
              .fontSize(10)
              .fontColor('rgba(255,255,255,0.75)')
            if (f.gender === 0 || f.gender === 1) {
              Text(f.gender === 0 ? '女' : '男')
                .fontSize(11)
                .fontColor('rgba(255,255,255,0.92)')
            }
            if (f.age >= 0) {
              Text(`${f.age}岁`)
                .fontSize(11)
                .fontColor('rgba(255,255,255,0.92)')
            }
          }
          .alignItems(VerticalAlign.Center)
          .padding({ left: 12, right: 12, top: 5, bottom: 5 })
          .borderRadius(15)
          .backgroundColor('rgba(12,12,12,0.55)')
          .backdropBlur(10)
          .border({ width: 1, color: FACE_PALETTE[f.colorIdx] })
          .onClick(() => {
            this.selectedTid = this.selectedTid === f.tid ? -1 : f.tid;
          })

          // 展开的彩色分项评分卡（总分大字 + 7 分项彩色进度条）
          if (this.selectedTid === f.tid) {
            Column({ space: 8 }) {
              Row({ space: 10 }) {
                Text('颜值')
                  .fontSize(11)
                  .fontColor('rgba(255,255,255,0.7)')
                Text(f.beauty >= 0 ? `${f.beauty}` : '-')
                  .fontSize(27)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(FACE_PALETTE[f.colorIdx])
                Column({ space: 1 }) {
                  Text(f.gender === 0 ? '女' : (f.gender === 1 ? '男' : ''))
                    .fontSize(12)
                    .fontColor('rgba(255,255,255,0.92)')
                  if (f.age >= 0) {
                    Text(`${f.age}岁`)
                      .fontSize(12)
                      .fontColor('rgba(255,255,255,0.92)')
                  }
                }
                .alignItems(HorizontalAlign.Start)
              }
              .width('100%')
              .alignItems(VerticalAlign.Bottom)

              ForEach(COMP_LABELS, (label: string, idx: number) => {
                Row({ space: 8 }) {
                  Text(label)
                    .fontSize(10)
                    .fontColor('rgba(255,255,255,0.75)')
                    .width(26)
                  Stack({ alignContent: Alignment.Start }) {
                    Column()
                      .width('100%')
                      .height(5)
                      .borderRadius(3)
                      .backgroundColor('rgba(255,255,255,0.16)')
                    Column()
                      .width(f.comps[idx] >= 0 ? `${f.comps[idx]}%` : '0%')
                      .height(5)
                      .borderRadius(3)
                      .backgroundColor(FACE_PALETTE[f.colorIdx])
                  }
                  .layoutWeight(1)
                  Text(f.comps[idx] >= 0 ? `${f.comps[idx]}` : '-')
                    .fontSize(11)
                    .fontWeight(FontWeight.Medium)
                    .fontColor('#FFFFFF')
                    .width(22)
                    .textAlign(TextAlign.End)
                }
                .width('100%')
                .alignItems(VerticalAlign.Center)
              }, (label: string, idx: number) => `${f.tid}_${label}_${idx}_${f.comps[idx]}`)
            }
            .width(196)
            .padding({ left: 14, right: 14, top: 12, bottom: 14 })
            .borderRadius(18)
            .backgroundColor('rgba(12,12,12,0.62)')
            .backdropBlur(16)
            .border({ width: 1, color: FACE_PALETTE[f.colorIdx] })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .position({ x: f.labelX, y: f.labelY })
      }, (f: LiveFace) => `${f.tid}_${Math.round(f.labelX)}_${Math.round(f.labelY)}_${f.beauty}_${f.age}_${this.selectedTid === f.tid}`)
    }
    .width('100%')
    .height('100%')
    .hitTestBehavior(HitTestMode.Transparent)
  }

  // ═══════════════ build()：全屏 Stack 层级结构 ═══════════════
  // 自下而上：① cam_raw 隐藏层（相机显示 surface）
  //           ② preview 推流层（cover 铺满 + 捏合变焦）
  //           ③ 顶部实时评分卡片 ④ 底部控制区（滑条/模式条/快门排）
  //           ⑤ Toast ⑥ loading/处理中/结果浮层
  build() {
    Stack({ alignContent: Alignment.Center }) {
      // ① cam_raw：相机原始输出层（不可见，仅提供 raw surface 给相机输出绑定）
      Stack() {
        XComponent({ id: 'cam_raw', type: XComponentType.SURFACE, controller: this.rawCtrl })
          .width('100%').height('100%')
      }
      .width('100%').height('100%')
      .opacity(0)
      .hitTestBehavior(HitTestMode.None)

      // ② preview：native 推流显示层（按内容比例 cover 铺满屏幕，溢出裁切）
      Stack({ alignContent: Alignment.Center }) {
        XComponent({ id: 'preview', type: XComponentType.SURFACE, controller: this.xcController })
          .width(this.previewW > 0 ? this.previewW : '100%')
          .height(this.previewH > 0 ? this.previewH : '100%')
          .onLoad(() => {
            setTimeout(() => {
              const rawId = this.rawCtrl.getXComponentSurfaceId();
              const previewId = this.xcController.getXComponentSurfaceId();
              if (rawId && previewId) this.startCamera(rawId, previewId);
            }, 300);
          })
        // 捏合变焦触摸层（与预览同尺寸，ClickEvent 坐标即预览本地坐标）；
        // 单击画面：先收起展开的分项卡，美颜模式下再收起滑条面板（实时效果保留）
        Column()
          .width(this.previewW > 0 ? this.previewW : '100%')
          .height(this.previewH > 0 ? this.previewH : '100%')
          // 近透明底色：保证空白区域响应触摸/手势测试（纯空容器不保证）
          .backgroundColor('rgba(0,0,0,0.01)')
          .gesture(PinchGesture({ fingers: 2 })
            .onActionStart((event: GestureEvent) => {
              this.pinchStartZoom = this.zoomRatio;
            })
            .onActionUpdate((event: GestureEvent) => {
              this.applyPinchZoom(this.pinchStartZoom * event.scale);
            }))
          .onClick(() => {
            if (this.selectedTid >= 0) {
              this.selectedTid = -1;
            } else if (this.mode === 1 && this.beautyPanelOpen) {
              this.beautyPanelOpen = false;
            }
          })
        // 未就绪黑遮罩
        if (!this.previewReady) {
          Column()
            .width('100%').height('100%')
            .backgroundColor('#000000')
            .hitTestBehavior(HitTestMode.Transparent)
        }
      }
      .width('100%').height('100%')
      .clip(true)

      // ③ 人脸信息浮层：每脸彩色标签（年龄+颜值），点击展开彩色分项评分卡
      if (this.liveFaces.length > 0 && !this.resultVisible && !this.processing) {
        this.FaceOverlayLayer()
      }

      // ④ 底部控制区（透传触摸到预览层，控件自身可点）
      Column({ space: 16 }) {
        // 美颜模式：四项滑条毛玻璃面板（onChange 即改即推，实时美颜每帧生效）；
        // 点击画面收起（beautyPanelOpen），下方胶囊随时展开
        if (this.mode === 1 && this.beautyPanelOpen && !this.resultVisible && !this.processing) {
          Column({ space: 12 }) {
            this.SliderRow({ label: '美肤', val: this.skinSld, onchg: (v: number): void => { this.skinSld = v; this.pushLiveBeauty(); } })
            this.SliderRow({ label: '大眼', val: this.eyeSld, onchg: (v: number): void => { this.eyeSld = v; this.pushLiveBeauty(); } })
            this.SliderRow({ label: '瘦脸', val: this.slimSld, onchg: (v: number): void => { this.slimSld = v; this.pushLiveBeauty(); } })
            this.SliderRow({ label: '美白', val: this.whiteSld, onchg: (v: number): void => { this.whiteSld = v; this.pushLiveBeauty(); } })
          }
          .width('84%')
          .padding({ left: 22, right: 22, top: 16, bottom: 16 })
          .borderRadius(24)
          .backgroundColor('rgba(20,20,20,0.30)')
          .backdropBlur(24)
        }

        // 美颜面板收起时的展开胶囊（华为相机风格图标按钮：美化图标 + 文案）
        if (this.mode === 1 && !this.beautyPanelOpen && !this.resultVisible && !this.processing) {
          Row({ space: 6 }) {
            SymbolGlyph($r('sys.symbol.camera_beautify_fill'))
              .fontSize(18)
              .fontColor(['#FFFFFF'])
            Text('美颜')
              .fontSize(13)
              .fontColor('#FFFFFF')
          }
          .alignItems(VerticalAlign.Center)
          .padding({ left: 14, right: 14, top: 7, bottom: 7 })
          .borderRadius(17)
          .backgroundColor('rgba(255,255,255,0.18)')
          .backdropBlur(12)
          .onClick(() => { this.beautyPanelOpen = true; })
        }

        // 变焦胶囊排：− 当前倍率 +（捏合/按钮均走系统硬变焦，能力范围内全量支持）
        if (this.started && !this.processing && !this.resultVisible) {
          Row({ space: 12 }) {
            Text('−')
              .fontSize(19)
              .fontColor('#FFFFFF')
              .width(34).height(34)
              .textAlign(TextAlign.Center)
              .borderRadius(17)
              .backgroundColor('rgba(255,255,255,0.16)')
              .onClick(() => { this.stepZoom(-0.5); })
            Text(`${this.zoomRatio.toFixed(1)}×`)
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor('#FFFFFF')
              .constraintSize({ minWidth: 64 })
              .textAlign(TextAlign.Center)
              .padding({ top: 8, bottom: 8 })
              .borderRadius(18)
              .backgroundColor('rgba(15,15,15,0.35)')
              .backdropBlur(10)
            Text('+')
              .fontSize(17)
              .fontColor('#FFFFFF')
              .width(34).height(34)
              .textAlign(TextAlign.Center)
              .borderRadius(17)
              .backgroundColor('rgba(255,255,255,0.16)')
              .onClick(() => { this.stepZoom(0.5); })
          }
          .alignItems(VerticalAlign.Center)
        }

        // 模式条（颜值 / 美颜 / 满分挑战）——统一走 switchMode：
        //   进出美颜模式同步开启/关闭实时美颜
        Row({ space: 8 }) {
          Text('颜值')
            .fontSize(14)
            .fontWeight(this.mode === 0 ? FontWeight.Bold : FontWeight.Normal)
            .fontColor(this.mode === 0 ? '#FFFFFF' : 'rgba(255,255,255,0.60)')
            .padding({ left: 18, right: 18, top: 7, bottom: 7 })
            .borderRadius(18)
            .backgroundColor(this.mode === 0 ? 'rgba(255,255,255,0.20)' : 'rgba(255,255,255,0)')
            .onClick(() => { this.switchMode(0); })
          Text('美颜')
            .fontSize(14)
            .fontWeight(this.mode === 1 ? FontWeight.Bold : FontWeight.Normal)
            .fontColor(this.mode === 1 ? '#FFFFFF' : 'rgba(255,255,255,0.60)')
            .padding({ left: 18, right: 18, top: 7, bottom: 7 })
            .borderRadius(18)
            .backgroundColor(this.mode === 1 ? 'rgba(255,255,255,0.20)' : 'rgba(255,255,255,0)')
            .onClick(() => { this.switchMode(1); })
          Text('满分挑战')
            .fontSize(14)
            .fontWeight(this.mode === 2 ? FontWeight.Bold : FontWeight.Normal)
            .fontColor(this.mode === 2 ? '#FFFFFF' : 'rgba(255,255,255,0.60)')
            .padding({ left: 18, right: 18, top: 7, bottom: 7 })
            .borderRadius(18)
            .backgroundColor(this.mode === 2 ? 'rgba(255,255,255,0.20)' : 'rgba(255,255,255,0)')
            .onClick(() => { this.switchMode(2); })
        }

        // 快门排：图库缩略 | 大快门 | 翻转摄像头
        Row() {
          // 图库缩略（保存后显示最近结果缩略图；未保存时显示图库图标）
          Stack() {
            if (this.thumbPm) {
              Image(this.thumbPm)
                .width('100%').height('100%')
                .objectFit(ImageFit.Cover)
                .borderRadius(12)
            } else {
              SymbolGlyph($r('sys.symbol.picture'))
                .fontSize(22)
                .fontColor(['rgba(255,255,255,0.75)'])
            }
          }
          .width(50).height(50)
          .borderRadius(12)
          .backgroundColor('rgba(255,255,255,0.16)')
          .onClick(() => { this.showToast('请在图库查看 Beauty_ 开头的照片'); })

          // 大快门（外环 + 内芯；Column+borderRadius 实现，兼容低版本 SDK）
          Stack() {
            Column()
              .width(78).height(78)
              .borderRadius(39)
              .border({ width: 4, color: '#FFFFFF' })
            Column()
              .width(60).height(60)
              .borderRadius(30)
              .backgroundColor(this.processing || this.resultVisible ? 'rgba(255,255,255,0.55)' : '#FFFFFF')
          }
          .onClick(() => { this.onShutter(); })

          // 翻转摄像头（华为相机同款：白色圆形按钮 + 翻转相机符号图标）
          Stack() {
            SymbolGlyph($r('sys.symbol.switch_camera'))
              .fontSize(24)
              .fontColor(['#FFFFFF'])
          }
          .width(50).height(50)
          .borderRadius(25)
          .backgroundColor('rgba(255,255,255,0.16)')
          .onClick(() => {
            this.selectCamera(this.cameraPosition === 0 ? 1 : 0);
          })
        }
        .width('80%')
        .alignItems(VerticalAlign.Center)
        .justifyContent(FlexAlign.SpaceBetween)
      }
      .width('100%')
      .height('100%')
      .padding({ bottom: this.bottomInset + 20 })
      .justifyContent(FlexAlign.End)
      .hitTestBehavior(HitTestMode.Transparent)

      // ⑤ Toast
      if (this.toastMsg !== '') {
        Text(this.toastMsg)
          .fontSize(14)
          .fontColor('#FFFFFF')
          .padding({ left: 18, right: 18, top: 10, bottom: 10 })
          .borderRadius(18)
          .backgroundColor('rgba(0,0,0,0.7)')
          .position({ x: '50%', y: '72%' })
          .translate({ x: '-50%' })
          .hitTestBehavior(HitTestMode.None)
      }

      // ⑥ 浮层：loading / 处理中 / 结果
      LoadingOverlay({ visible: this.loading })
      if (this.processing) {
        this.ProcessingOverlay()
      }
      if (this.resultVisible) {
        this.ResultOverlay()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#000000')
  }
}
