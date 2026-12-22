// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ Index.ets —— AiBeauty 颜值测试机主页面                                        ║
// ╠═══════════════════════════════════════════════════════════════════════════╣
// ║ 【页面职责】全屏相机取景（华为相机风格）+ 三大模式：                          ║
// ║   ① 颜值：实时人脸检测评分（顶部玻璃卡片 500ms 轮询），快门 → 评分结果卡      ║
// ║   ② 美颜：三项自研 AI 美颜滑条（光滑/大眼/瘦脸），快门 → 美颜结果卡          ║
// ║   ③ 颜值挑战：逐步加强美颜直至颜值 100 分，展示前后对比                        ║
// ║ 【帧链路】CameraService 双 PreviewOutput（cam_raw 显示 surface +             ║
// ║   createYuvReceiver 接收 surface）→ native 管线（NV21→RGBA→旋转镜像）        ║
// ║   → preview XComponent 推流上屏；captureLatestFrame 取显示帧供评分/美颜      ║
// ╚═══════════════════════════════════════════════════════════════════════════╝
import { common, Want, bundleManager, abilityAccessCtrl, PermissionRequestResult, Permissions } from '@kit.AbilityKit';
import { window, display } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';
import { preferences } from '@kit.ArkData';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import entry from 'libentry.so';
import { CameraService } from '../camera/CameraService';
import { BeautyEngine } from '../beauty/BeautyEngine';
import { CelebDb, StarHit, StarPart } from '../beauty/CelebDb';
import { StarFxSpec, StarTransitionFx } from '../components/StarTransitionFx';
import { LoadingOverlay } from '../components/LoadingOverlay';
import { BeautyProgressEffect } from '../components/BeautyProgressEffect';
import { BeautyScore, COMP_LABELS, FACE_PALETTE, FaceHudRaw, LiveFace, PhotoFaceInfo, emptyBeautyScore } from '../common/Types';

// ★ 相似分项配色（脸型/眼睛/眉毛/鼻子/嘴型各一根不同颜色的线）
const STAR_PART_COLORS: string[] = ['#5AD1FF', '#FFB86B', '#B48DFF', '#5AE6B0', '#FF8FB1'];

// ★ 相机传感器默认旋转角（相机档位 init 后按 CameraDevice.cameraOrientation 校正）
const SENSOR_ROTATION = 90;

// ★ 分项评分条配色：7 个维度各自一条不同颜色的进度条，便于快速区分
const COMP_BAR_COLORS: string[] = [
  '#FF6B8A', '#FFB347', '#FFE066', '#7DE2A8', '#5AD1FF', '#9B8CFF', '#FF8FD8'
];

// ★ 隐私同意标记存储（AGC 审核硬性要求：同意前不申请任何权限）
const PRIVACY_STORE = 'beauty_privacy';
const PRIVACY_KEY = 'privacyAgreed';
// ★ 上次选择的照片（URI + 沙箱副本）：下次启动恢复缩略图、点缩略图直接打开评分
const PHOTO_STORE = 'beauty_photo';
const PHOTO_URI_KEY = 'lastPhotoUri';
const PHOTO_PATH_KEY = 'lastPhotoPath';

// ★ 拍照帧封装（captureFrame 产物）
interface CapturedFrame {
  buf: ArrayBuffer;
  w: number;
  h: number;
}

// ★ 双结果：当前造型 + 人脸相似
interface StarBoth {
  style: StarHit[];
  face: StarHit[];
}

// ★ 滑条面板行参数（@Builder 按引用传递）
//   color：每个滑条各自的主题色（标签/进度/滑块同色，便于快速区分三项功能）
interface SliderParam {
  label: string;
  val: number;
  color: string;
  onchg: (v: number) => void;
}

// ★ 美颜三项滑条主题色：光滑=青蓝 / 大眼=琥珀 / 瘦脸=玫粉
//   （取自华为美学配色，深色毛玻璃面板上对比度均 ≥ 4.5:1）
const SLIDER_COLORS: string[] = ['#4CE7FF', '#FFC53D', '#FF8FB1'];

// ★ 详情页人脸特写裁切结果（native cropFaceFrame 返回）
interface FaceCropResult {
  buf: ArrayBuffer;
  w: number;
  h: number;
}

// ★ 颜值挑战细项提升（主体脸 7 分项：挑战前 → 挑战后 + 增量）
interface CompDelta {
  label: string;
  before: number;
  after: number;
  delta: number;
}

// ★ AI 气质评估维度（基于人脸几何与表情线索的启发式评分，娱乐参考）
interface TraitScore {
  label: string;
  value: number;
}

@Entry
@Component
struct Index {
  // ───────── 服务与控制器 ─────────
  private cameraService: CameraService = new CameraService();
  private beauty: BeautyEngine = new BeautyEngine();
  private rawCtrl: XComponentController = new XComponentController();
  private xcController: XComponentController = new XComponentController();
  private lastAttachedPreviewId: string = '';
  // ★ 折叠屏尺寸变化监听（展开/折叠会重建窗口与 surface，需重建相机链路）
  private winRef: window.Window | null = null;
  private resizeTimer: number = -1;

  // ───────── 相机状态 ─────────
  @State started: boolean = false;
  @State switching: boolean = false;
  @State loading: boolean = false;
  @State previewReady: boolean = false;
  @State cameraPosition: number = 1;   // 0=后置 1=前置（首次启动默认前置自拍）
  @State previewW: number = 0;         // 预览层尺寸（内容比例铺满屏幕，裁切溢出）
  @State previewH: number = 0;
  @State zoomRatio: number = 1.0;
  @State zoomIsDigital: boolean = false;   // 前置无硬件变焦 → 应用级数字变焦
  // 快门按压/回弹动画
  @State shutterScale: number = 1.0;
  @State shutterRingScale: number = 1.0;
  @State shutterRingOpacity: number = 0.0;
  @State shutterPressed: boolean = false;
  @State camDenied: boolean = false;       // 相机权限被拒（展示授权引导卡片）
  private pinchStartZoom: number = 1.0;
  private zoomMin: number = 1.0;   // 硬/数字变焦下限（按会话能力刷新）
  private zoomMax: number = 1.0;   // 硬/数字变焦上限（按会话能力刷新）

  // ───────── 模式与实时人脸 ─────────
  @State mode: number = 3;             // 0=颜值 1=美颜 2=颜值挑战 3=相似明星（默认）
  @State liveFaces: LiveFace[] = [];   // 实时人脸（屏幕空间，含年龄/颜值/分项）
  @State selectedTid: number = -1;     // 点击展开分项评分卡的人脸 trackId
  // ★ 详情跟踪：选中某人后仅详情页持续裁切该脸特写，主画面不变焦
  @State detailPm: image.PixelMap | null = null;   // 详情页人脸特写（随跟踪刷新）
  @State freezePm: image.PixelMap | null = null;   // 挑战/评分：点击瞬间冻结帧（静止上屏）
  private detailTimer: number = -1;
  private cropX: number = 0;      // 选中脸的原始检测框（像素，干净帧坐标系）
  private cropY: number = 0;
  private cropW: number = 0;
  private cropH: number = 0;
  // ★ 详情特写刷新去抖：框基本不动时不重建 PixelMap，降低 UI 线程抖动/闪烁
  private lastCropX: number = -1;
  private lastCropY: number = -1;
  private lastCropW: number = -1;
  private lastCropH: number = -1;
  private detailTick: number = 0;
  // ★ 详情特写双缓冲：两块 PixelMap 交替写入，避免每帧新建/释放导致闪烁与卡顿
  private detailPmB: image.PixelMap | null = null;
  private detailBufW: number = 0;
  private detailBufH: number = 0;
  private detailFlip: boolean = false;
  private detailBusy: boolean = false;
  @State detailTab: number = 0;                // 0=7 维评分 1=AI 气质 2=AI 心情
  private detailTabLock: boolean = false;      // 切换动画进行中（期间暂停人脸特写刷新，避免抢帧卡顿）
  @State beautyPanelOpen: boolean = true;  // 美颜滑条面板展开开关（点画面收起）
  private faceTimer: number = -1;
  private screenW: number = 0;         // 屏幕尺寸（vp，坐标映射用）
  private screenH: number = 0;
  // ★ 后台返回标记：退后台时相机被系统收回，回前台需重建链路
  private needResume: boolean = false;
  // ★ 每张脸的上一帧平滑状态（按 trackId）：位置快速跟随（实时追踪），
  //   年龄/颜值/分项慢速收敛（数据稳定不跳变）——EMA 权衡"跟得上"与"不闪跳"
  private faceSmooth: Map<number, LiveFace> = new Map();

  // ───────── 美颜滑条（0~100，默认值取"自然微调"档） ─────────
  @State skinSld: number = 55;   // 光滑（皮肤质感，替代旧美肤）
  @State eyeSld: number = 18;    // 大眼（默认克制，符合自然审美）
  @State slimSld: number = 25;   // 瘦脸（自然级）
  @State whiteSld: number = 0;   // 美白已移除（保留字段置 0，不参与任何计算）
  @State beautyEnabled: boolean = true;  // 美颜效果总开关（关闭后实时预览还原原图）

  // ───────── 处理中 / 结果浮层 ─────────
  @State processing: boolean = false;
  @State processText: string = '';
  @State processDetail: string = '';        // 处理进度明细（颜值挑战逐级实时刷新）
  @State resultVisible: boolean = false;
  @State compareMode: boolean = false;       // 颜值挑战：前后对比布局
  @State resultScore: BeautyScore = emptyBeautyScore();
  @State beforeScore: number = -1;
  @State facePairs: string[] = [];           // 颜值挑战：逐脸前后分数对比文案
  @State compDeltas: CompDelta[] = [];       // 颜值挑战：主体脸 7 分项提升明细
  @State resultPm: image.PixelMap | null = null;
  @State beforePm: image.PixelMap | null = null;
  @State thumbPm: image.PixelMap | null = null;
  // ───────── 相册选图评分（AGC 审核要求：图库图标需能选中照片评分）─────────
  //   与实时相机同能力：照片上叠加人脸框/分数胶囊，点击人脸展开三页签详情
  @State photoVisible: boolean = false;
  @State photoBusy: boolean = false;
  @State photoPm: image.PixelMap | null = null;      // 展示图（原图，长边上限 2400 防 OOM）
  @State photoW: number = 0;                          // 展示图像素宽
  @State photoH: number = 0;
  @State anaW: number = 0;                            // 分析图像素宽（人脸框坐标系）
  @State anaH: number = 0;
  @State photoFaces: PhotoFaceInfo[] = [];            // 照片人脸（框坐标在分析图坐标系）
  @State photoAreaW: number = 0;                      // 照片展示区域（vp，onAreaChange 采样）
  @State photoAreaH: number = 0;
  @State photoSelIdx: number = -1;                    // 当前选中人脸序号（-1=未选中；默认 0=序号1）
  @State photoTab: number = 0;                        // 照片详情页签：0/1/2
  @State photoSelPm: image.PixelMap | null = null;    // 选中人脸特写（照片裁切）
  // ★ 详情数据用基础类型状态承载：@Builder 的普通对象参数不会随状态刷新，
  //   改为卡片直接读 @State，切脸时详情必随之切换
  @State photoSelScore: number = -1;
  @State photoSelGender: number = -1;
  @State photoSelAge: number = -1;
  @State photoComps: number[] = [-1, -1, -1, -1, -1, -1, -1];
  private lastPhotoUri: string = '';                  // 上次选择的原图 uri（下次打开图库默认选中）
  private photoPref: preferences.Preferences | null = null;
  private lastPhotoPath: string = '';                  // 上次照片的沙箱副本（启动恢复缩略图/直接评分）
  private photoCleanPm: image.PixelMap | null = null; // 干净原图（不含 106 连线）：详情特写裁切用
  private resultBuf: ArrayBuffer | null = null;
  private resultW: number = 0;
  private resultH: number = 0;

  // ───────── 相似明星 ─────────
  private celebDb: CelebDb = new CelebDb();
  @State starReady: boolean = false;
  @State starCount: number = 0;
  @State starUpdating: boolean = false;
  @State starUpdatePending: boolean = false;   // 网络失败待重试
  @State starHasNewDb: boolean = false;        // 远端有新版本
  @State starUpdateStatus: string = '';        // 更新状态提示
  private starVerCheckAt: number = 0;
  private starStatusTimer: number = -1;
  private starUpdateRetry: number = 0;
  private starUpdateTimer: number = -1;
  @State starResultVisible: boolean = false;
  @State starFacePm: image.PixelMap | null = null;   // 当前人脸特写
  @State starPhotoPm: image.PixelMap | null = null;  // 最相似明星经典照
  @State starHits: StarHit[] = [];                   // 相似度排行
  @State starTopName: string = '';
  @State starTopSim: number = -1;
  @State starTopMeta: string = '';
  @State starSelIdx: number = 0;                     // 当前查看的排行榜条目
  @State starFxName: string = '';
  @State starBgOpacity: number = 1;
  @State starFxOpacity: number = 1;
  @State starFxScale: number = 1;
  @State starFxRotZ: number = 0;
  @State starFxRotY: number = 0;
  @State starFxX: number = 0;
  @State starFxY: number = 0;
  @State starFlash: number = 0;
  @State starCardScale: number = 1;
  @State starPhotoLoading: boolean = false;
  @State starFromPhoto: boolean = false;   // 从相册详情进入：返回时回详情卡
  @State starFaceGender: number = -1;
  @State starFaceAge: number = -1;
  // ★ 双结果：0=当前造型（最佳样本+几何），1=人脸相似（多样本身份融合）
  @State starTab: number = 1;
  @State starPageDx: number = 0;
  @State starPageOpacity: number = 1;
  @State starStyleHits: StarHit[] = [];
  @State starFaceHits: StarHit[] = [];
  @State starStyleSel: number = 0;
  @State starTabGlow: boolean = false;
  @State starLineX: number = 0;          // 明星库状态条的滑动光点位置
  @State starLineW: number = 160;        // 状态条实际宽度（vp）
  private starLineTimer: number = -1;
  @State shutterPulse: number = 0.96;    // 快门中心放射脉冲
  @State shutterPulseOpacity: number = 0.50;
  private shutterPulseTimer: number = -1;
  @State starFaceSel: number = 0;
  // 最近一次比对输入（更新明星库后原地重算，不返回详情页）
  private starQBuf: ArrayBuffer | null = null;
  private starQW: number = 0;
  private starQH: number = 0;
  private starQPts: number[] = [];
  private starQGender: number = -1;

  // ───────── 安全区与提示 ─────────
  @State topInset: number = 0;
  @State bottomInset: number = 0;
  @State toastMsg: string = '';
  private toastTimer: number = -1;
  // ★ 颜值挑战预检提示：非正常人脸（不完整/闭眼/多脸/距离/光线等）先提示再拦下
  @State challengeWarn: string = '';
  private warnTimer: number = -1;

  // ═══════════════ 隐私同意门（AGC 审核硬性要求：同意前不申请任何权限）═══════════════
  // privacyVisible：隐私同意弹窗可见；privacyConsentDone：已同意（拦相机 XComponent onLoad 等敏感能力）
  @State privacyVisible: boolean = false;
  private privacyConsentDone: boolean = false;
  private privacyPref: preferences.Preferences | null = null;

  // ═══════════════ 生命周期 ═══════════════

  async aboutToAppear(): Promise<void> {
    // 安全区（沉浸布局下顶部状态栏/底部手势条高度，控件避让用）
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((win: window.Window) => {
        const sysArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
        this.topInset = this.getUIContext().px2vp(sysArea.topRect.height);
        const navArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
        this.bottomInset = this.getUIContext().px2vp(navArea.bottomRect.height);
        // ★ 保持屏幕常亮：相机实时预览期间不允许息屏（评分/挑战时被锁屏会中断）
        try { win.setWindowKeepScreenOn(true); } catch (_) {}
        // ★ 折叠屏展开/折叠：窗口尺寸变化 → 更新坐标基准并重建相机链路，
        //   否则 XComponent surface 尺寸变了、相机会话还绑在旧 surface 上，
        //   预览会定格在最后一帧（"折叠后画面卡死"）
        this.winRef = win;
        try {
          win.on('windowSizeChange', (size: window.Size) => {
            const vw = this.getUIContext().px2vp(size.width);
            const vh = this.getUIContext().px2vp(size.height);
            if (Math.abs(vw - this.screenW) < 3 && Math.abs(vh - this.screenH) < 3) return;
            this.screenW = vw;
            this.screenH = vh;
            this.scheduleCameraRebuild();
          });
        } catch (_) {}
      }).catch((): void => {});
    } catch (_) {}

    // 屏幕尺寸（vp）：人脸框 display 像素坐标 → 屏幕坐标映射用
    try {
      const d = display.getDefaultDisplaySync();
      this.screenW = d.width / d.densityPixels;
      this.screenH = d.height / d.densityPixels;
    } catch (_) {}

    // ★ 隐私同意门（AGC 审核硬性要求）：先读取同意标志；
    //   未同意不加载模型、不启动相机、不申请任何权限，只弹隐私弹窗
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    let agreed = false;
    try {
      this.privacyPref = await preferences.getPreferences(ctx, PRIVACY_STORE);
      agreed = await this.privacyPref.get(PRIVACY_KEY, false) as boolean;
    } catch (e) {
      const err = e as Error;
      console.warn(`[Index] privacy prefs load failed: ${err.message}`);
    }
    if (!agreed) {
      this.privacyConsentDone = false;
      this.privacyVisible = true;
      return;
    }
    this.privacyConsentDone = true;
    this.initAiModels(ctx);
    this.startStarLineLoop();
    this.startShutterPulseLoop();
  }

  // ★ 快门中心放射脉冲：从白色圆形按钮中心持续扩散的圆环
  private startShutterPulseLoop(): void {
    if (this.shutterPulseTimer >= 0) return;
    this.shutterPulseTimer = setInterval(() => {
      this.shutterPulse = 0.96;
      this.shutterPulseOpacity = 0.50;
      this.getUIContext().animateTo({ duration: 1500, curve: Curve.EaseOut }, () => {
        this.shutterPulse = 1.34;
        this.shutterPulseOpacity = 0;
      });
    }, 1650);
  }

  // ★ 明星库状态条：粉色光点在线条上循环滑动（类似下载进度光点）
  private startStarLineLoop(): void {
    if (this.starLineTimer >= 0) return;
    this.starLineTimer = setInterval(() => {
      this.starLineX = 0;
      const end = Math.max(24, this.starLineW - 7);
      this.getUIContext().animateTo({ duration: 1100, curve: Curve.Linear }, () => {
        this.starLineX = end;
      });
    }, 1280);
  }

  // ★ 同意后初始化：人脸三模型加载（异步；就绪前实时评分/拍照评分返回未就绪，不阻塞相机）
  private initAiModels(ctx: common.UIAbilityContext): void {
    this.beauty.init(ctx).then((ok: boolean) => {
      if (!ok) this.showToast('人脸模型加载失败，请重启应用重试');
    });
    // ★ 相似明星库：优先沙箱中更新过的库，回退 rawfile 内置库
    this.celebDb.init(ctx).then((n: number) => {
      this.starCount = n;
      this.starReady = n > 0;
      if (n > 0) this.refreshStarDbVersion(ctx);
    });
    // ★ 恢复上次选择的照片（沙箱副本）：启动即显示缩略图，点缩略图直接评分
    this.restoreLastPhoto(ctx);
  }

  // ★ restoreLastPhoto：读取上次照片记录 → 解码 320 缩略图 → thumbPm
  private async restoreLastPhoto(ctx: common.UIAbilityContext): Promise<void> {
    try {
      this.photoPref = await preferences.getPreferences(ctx, PHOTO_STORE);
      const uri = await this.photoPref.get(PHOTO_URI_KEY, '') as string;
      const path = await this.photoPref.get(PHOTO_PATH_KEY, '') as string;
      if (uri !== '') this.lastPhotoUri = uri;
      if (path === '' || !fs.accessSync(path)) return;
      this.lastPhotoPath = path;
      const pm = await this.loadPickedPixelMap(path, 320);
      if (pm) this.thumbPm = pm;
    } catch (e) {
      const err = e as Error;
      console.warn(`[Index] restoreLastPhoto failed: ${err.message}`);
    }
  }

  // ★ saveLastPhoto：把最近一次选择的照片复制到沙箱并记住 URI，
  //   下次启动/下次打开图库都用它（图库 URI 授权可能过期，副本保证可读）
  private async saveLastPhoto(ctx: common.UIAbilityContext, src: string,
    uri: string): Promise<void> {
    try {
      const dst = `${ctx.filesDir}/last_photo.jpg`;
      let f: fs.File | null = null;
      try {
        f = fs.openSync(src, fs.OpenMode.READ_ONLY);
        fs.copyFileSync(f.fd, dst);
      } finally {
        if (f) {
          try { fs.closeSync(f); } catch (_) {}
        }
      }
      this.lastPhotoPath = dst;
      this.lastPhotoUri = uri;
      if (!this.photoPref) {
        this.photoPref = await preferences.getPreferences(ctx, PHOTO_STORE);
      }
      await this.photoPref.put(PHOTO_URI_KEY, uri);
      await this.photoPref.put(PHOTO_PATH_KEY, dst);
      await this.photoPref.flush();
    } catch (e) {
      const err = e as Error;
      console.warn(`[Index] saveLastPhoto failed: ${err.message}`);
    }
  }

  // ★ 读取本地版本并检查远端是否有新版（后台，不阻塞 UI）
  private async refreshStarDbVersion(ctx: common.UIAbilityContext): Promise<void> {
    await this.celebDb.loadLocalVersion(ctx);
    const r = await this.celebDb.checkRemoteVersion();
    this.starVerCheckAt = Date.now();
    if (r === 1) {
      this.starHasNewDb = true;
      if (this.starUpdateStatus === '') this.starUpdateStatus = '发现新版明星库';
    } else if (r === 0) {
      this.starHasNewDb = false;
    }
  }

  // ★ 隐私同意：落盘同意标志后继续初始化（此后相机 onLoad 才会启动链路并申请权限）
  private async onPrivacyAgree(): Promise<void> {
    this.privacyVisible = false;
    this.privacyConsentDone = true;
    try {
      if (this.privacyPref) {
        await this.privacyPref.put(PRIVACY_KEY, true);
        await this.privacyPref.flush();
      }
    } catch (e) {
      const err = e as Error;
      console.warn(`[Index] privacy prefs save failed: ${err.message}`);
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.initAiModels(ctx);
    // 弹窗期间 XComponent 已 onLoad（被同意门拦下），同意后手动启动相机链路
    setTimeout(() => {
      const rawId = this.rawCtrl.getXComponentSurfaceId();
      const previewId = this.xcController.getXComponentSurfaceId();
      if (rawId && previewId && !this.started && !this.loading) this.startCamera(rawId, previewId);
    }, 200);
  }

  // ★ 隐私拒绝：不同意则不提供任何服务，直接退出应用
  private onPrivacyDecline(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      ctx.terminateSelf();
    } catch (_) {}
  }

  aboutToDisappear(): void {
    this.stopFacePolling();
    this.stopDetailLoop();
    if (this.starLineTimer >= 0) {
      clearInterval(this.starLineTimer);
      this.starLineTimer = -1;
    }
    if (this.shutterPulseTimer >= 0) {
      clearInterval(this.shutterPulseTimer);
      this.shutterPulseTimer = -1;
    }
    if (this.starUpdateTimer >= 0) {
      clearTimeout(this.starUpdateTimer);
      this.starUpdateTimer = -1;
    }
    if (this.starStatusTimer >= 0) {
      clearTimeout(this.starStatusTimer);
      this.starStatusTimer = -1;
    }
    try { entry.stopPipeline(); } catch (_) {}
    this.cameraService.release();
    this.clearToastTimer();
    if (this.warnTimer >= 0) {
      clearTimeout(this.warnTimer);
      this.warnTimer = -1;
    }
    if (this.resizeTimer >= 0) {
      clearTimeout(this.resizeTimer);
      this.resizeTimer = -1;
    }
    if (this.winRef) {
      try { this.winRef.off('windowSizeChange'); } catch (_) {}
      this.winRef = null;
    }
  }

  // ★ scheduleCameraRebuild：折叠/展开等尺寸突变后，等布局稳定再重建相机
  //   （防抖 500ms，避免折叠过程中的多次尺寸回调反复释放/重建会话）
  private scheduleCameraRebuild(): void {
    if (this.resizeTimer >= 0) clearTimeout(this.resizeTimer);
    this.resizeTimer = setTimeout(() => {
      this.resizeTimer = -1;
      if (this.camDenied) { this.retryCamera(); return; }
      if (!this.started) return;
      this.resumeCamera();
    }, 500);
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
    } else if (this.camDenied) {
      // 从系统设置返回：权限已开启则自动重建相机链路
      this.retryCamera();
    }
  }

  // ★ 退后台标记：返回键/主页键把应用切后台时系统收回相机，
  //   回前台需重建相机链路（见 onPageShow）
  onPageHide(): void {
    if (this.started) this.needResume = true;
  }

  // ★ 系统返回键：优先关闭界面内的浮层，而不是直接切后台——
  //   颜值挑战处理中/结果卡时误触返回会把应用切后台，相机被系统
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

  // ═══════════════ 相机权限（应用市场合规：使用时申请 + 拒绝引导） ═══════════════

  // ★ ensureCameraPermission：相机功能真正被使用前才申请权限。
  //   已授权 → 直接放行；未授权 → 弹系统授权框（首次）；用户拒绝返回 false，
  //   UI 展示授权引导卡（可去系统设置开启）。
  private async ensureCameraPermission(): Promise<boolean> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const at = abilityAccessCtrl.createAtManager();
      const status = at.checkAccessTokenSync(ctx.applicationInfo.accessTokenId, 'ohos.permission.CAMERA');
      if (status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        this.camDenied = false;
        return true;
      }
      const perms: Permissions[] = ['ohos.permission.CAMERA'];
      const data: PermissionRequestResult = await at.requestPermissionsFromUser(ctx, perms);
      const ok = data.authResults.length > 0 && data.authResults[0] === 0;
      this.camDenied = !ok;
      return ok;
    } catch (e) {
      const err = e as Error;
      console.warn(`[Index] ensureCameraPermission failed: ${err.message}`);
      this.camDenied = true;
      return false;
    }
  }

  // ★ openAppSettings：跳系统设置 → 本应用详情页（权限管理入口）
  private async openAppSettings(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const info: bundleManager.BundleInfo = await bundleManager.getBundleInfoForSelf(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      const params: Record<string, Object> = { 'pushParams': info.name };
      const want: Want = {
        bundleName: 'com.huawei.hmos.settings',
        abilityName: 'com.huawei.hmos.settings.MainAbility',
        uri: 'application_info_entry',
        parameters: params
      };
      await ctx.startAbility(want);
    } catch (e) {
      const err = e as Error;
      console.warn(`[Index] openAppSettings failed: ${err.message}`);
      this.showToast('请到 设置 > 应用 > 颜值评分器 开启相机权限');
    }
  }

  // ★ retryCamera：权限引导后重试启动相机链路
  private retryCamera(): void {
    if (!this.privacyConsentDone) return;
    if (this.switching || this.loading) return;
    const rawId = this.rawCtrl.getXComponentSurfaceId();
    const previewId = this.xcController.getXComponentSurfaceId();
    if (rawId && previewId) this.startCamera(rawId, previewId);
    else this.showToast('相机未就绪，请稍后重试');
  }

  // ═══════════════ 相机生命周期 ═══════════════

  // ★ startCamera：首次启动相机链路（preview XComponent onLoad 后调用）
  private async startCamera(rawDisplayId: string, previewDisplayId: string): Promise<void> {
    // ★ 隐私同意门兜底：未同意不启动相机、不申请权限
    if (!this.privacyConsentDone) return;
    if (this.switching) return;
    this.switching = true;
    this.loading = true;
    this.previewReady = false;
    try {
      // 使用相机前才申请权限（应用市场合规：不在启动瞬间索取）
      if (!(await this.ensureCameraPermission())) {
        this.showToast('未授予相机权限，无法预览');
        return;
      }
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
    if (!(await this.ensureCameraPermission())) {
      this.showToast('未授予相机权限');
      return;
    }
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
      if (!this.zoomIsDigital) this.cameraService.setZoomRatio(1.0);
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
    if (!(await this.ensureCameraPermission())) return;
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
      this.zoomRatio = z;
      if (!this.zoomIsDigital) this.cameraService.setZoomRatio(z);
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

  // ★ refreshZoomRange：按当前会话能力刷新变焦上下限。
  //   有硬件变焦（后摄通常 1~10×）→ 全量交给系统；系统 CameraKit 前置摄像头
  //   不支持 setZoomRatio（range 恒 [1,1]）→ 前置退回应用级数字变焦（1~5×），
  //   由预览 scale + 取帧中心裁切实现，保证"前置也能变焦"
  private refreshZoomRange(): void {
    try {
      const range = this.cameraService.getZoomRange();
      if (range && range.length >= 2 && range[1] > range[0] + 0.01) {
        this.zoomMin = range[0];
        this.zoomMax = range[1];
        this.zoomIsDigital = false;
        return;
      }
    } catch (_) {}
    if (this.cameraPosition === 1) {
      this.zoomMin = 1.0;
      this.zoomMax = 5.0;
      this.zoomIsDigital = true;
    } else {
      this.zoomMin = 1.0;
      this.zoomMax = 1.0;
      this.zoomIsDigital = false;
    }
  }

  // ★ applyZoom：变焦统一入口——硬件变焦下发系统；数字变焦只改预览缩放
  //   （拍摄取帧在 captureFrame 里按同一倍率中心裁切，所见即所得）
  private applyZoom(v: number): void {
    if (!this.started || this.switching) return;
    const clamped = Math.min(Math.max(v, this.zoomMin), this.zoomMax);
    const rounded = Math.round(clamped * 10) / 10;
    if (Math.abs(rounded - this.zoomRatio) < 0.001) return;
    this.zoomRatio = rounded;
    if (!this.zoomIsDigital) this.cameraService.setZoomRatio(rounded);
  }

  // ★ 双指捏合变焦（手势比例 × 起始倍率，统一走 applyZoom）
  private applyPinchZoom(v: number): void {
    this.applyZoom(v);
  }

  // ★ stepZoom：底部 − / + 按钮步进变焦（步长 0.5）
  private stepZoom(delta: number): void {
    this.applyZoom(this.zoomRatio + delta);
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
      pd: prev.pd >= 0 && next.pd >= 0 ?
        Math.round(this.lerp(prev.pd, next.pd, valA)) : next.pd,
      pdRatio: prev.pdRatio >= 0 && next.pdRatio >= 0 ?
        this.lerp(prev.pdRatio, next.pdRatio, valA) : next.pdRatio,
      pdMm: prev.pdMm >= 0 && next.pdMm >= 0 ?
        this.lerp(prev.pdMm, next.pdMm, valA) : next.pdMm,
      distCm: prev.distCm >= 0 && next.distCm >= 0 ?
        Math.round(this.lerp(prev.distCm, next.distCm, valA)) : next.distCm,
      bright: prev.bright >= 0 && next.bright >= 0 ?
        Math.round(this.lerp(prev.bright, next.bright, valA)) : next.bright,
      eyeOpen: prev.eyeOpen >= 0 && next.eyeOpen >= 0 ?
        Math.round(this.lerp(prev.eyeOpen, next.eyeOpen, valA)) : next.eyeOpen,
      // 时序去抖：需两次轮询（约 1s）结果一致才采用，避免单帧噪声误报
      glasses: prev.glasses === next.glasses ? next.glasses : 0,
      comps: comps,
      boxX: this.lerp(prev.boxX, next.boxX, posA),
      boxY: this.lerp(prev.boxY, next.boxY, posA),
      boxW: this.lerp(prev.boxW, next.boxW, posA),
      boxH: this.lerp(prev.boxH, next.boxH, posA),
      labelX: Math.max(6, Math.min(this.lerp(prev.labelX, next.labelX, posA), this.screenW - 210)),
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
      // 数字变焦时预览层被 scale 放大：有效显示尺寸 = 预览尺寸 × 变焦倍率，
      // 映射同步放大（人脸框/标签与放大后的画面严格对齐）；
      // ★ 主画面只用用户自己的变焦倍率；选中详情不改变主画面构图
      const baseDz = this.zoomIsDigital ? this.zoomRatio : 1.0;
      const followOn = this.selectedTid >= 0;
      const dz = baseDz;
      const effW = this.previewW * dz;
      const effH = this.previewH * dz;
      const offX = (this.screenW - effW) / 2;
      const offY = (this.screenH - effH) / 2;
      const sx = effW / raw.dw;
      const sy = effH / raw.dh;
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
        const pdScreen = (typeof fr.pd === 'number' && fr.pd > 0) ?
          fr.pd * (sx + sy) / 2 : -1;
        const pdRatio = (typeof fr.pd === 'number' && fr.pd > 0 && fr.w > 0) ?
          fr.pd / fr.w : -1;
        // ★ 距镜头 / 瞳距(mm) 估算（针孔相机模型，均带经验常数）：
        //   ① 距离：瞳距视差（IPD 均值 63mm）与脸宽视差（脸宽均值 145mm）两路
        //      按 0.6/0.4 融合，抵消单一口径的个体偏差；
        //   ② 瞳距：IPD_mm = pd_px · dist_cm · 10 / f_px，把像素瞳距换算成
        //      物理毫米，并钳制在成人合理区间 45~80mm；
        //   ③ 变焦校正：硬件变焦会把画面同比例放大（pd/脸宽随之变大），必须
        //      先除以硬件倍率还原到 1× 视差，否则距离会成比例偏小；数字变焦只
        //      放大显示层、不改变检测帧，不参与校正；跟随放大同样不参与。
        const focalPx = 0.70 * raw.dw;
        const zoomForDist = this.zoomIsDigital ? 1.0 : Math.max(1.0, this.zoomRatio);
        const pd1x = (typeof fr.pd === 'number' && fr.pd > 0) ? fr.pd / zoomForDist : -1;
        const faceW1x = fr.w > 0 ? fr.w / zoomForDist : -1;
        const distPd = pd1x > 0 ? focalPx * 6.3 / pd1x : -1;
        const distFace = faceW1x > 0 ? focalPx * 14.5 / faceW1x : -1;
        let distCm = -1;
        if (distPd > 0 && distFace > 0) distCm = Math.round(0.6 * distPd + 0.4 * distFace);
        else if (distPd > 0) distCm = Math.round(distPd);
        else if (distFace > 0) distCm = Math.round(distFace);
        let pdMm = -1;
        if (pd1x > 0 && distCm > 0 && focalPx > 0) {
          const mm = pd1x * distCm * 10 / focalPx;
          pdMm = Math.round(Math.max(45, Math.min(80, mm)));
        }
        const target: LiveFace = {
          tid: fr.tid,
          gender: typeof fr.gender === 'number' ? fr.gender : -1,
          age: typeof fr.age === 'number' ? fr.age : -1,
          beauty: typeof fr.beauty === 'number' ? fr.beauty : -1,
          pd: pdScreen,
          pdMm: pdMm,
          pdRatio: pdRatio,
          distCm: distCm,
          bright: typeof fr.bright === 'number' ? fr.bright : -1,
          eyeOpen: typeof fr.eyeOpen === 'number' ? fr.eyeOpen : -1,
      glasses: typeof fr.glasses === 'number' ? fr.glasses : 0,
          comps: comps,
          boxX: boxX,
          boxY: boxY,
          boxW: fr.w * sx,
          boxH: fr.h * sy,
          // 标签锚定在人脸框左上角上方（留出分项卡空间并钳制在安全区内）
          labelX: Math.max(6, Math.min(boxX, this.screenW - 250)),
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
      // ★ 详情跟踪：主画面保持不动（不缩放、不平移），只把选中脸的原始
      //   检测框持续写回 crop 字段，供右侧详情页裁切"固定捕捉"的特写。
      if (followOn) {
        let found = false;
        for (let i = 0; i < list.length; i++) {
          if (list[i].tid === this.selectedTid) { found = true; break; }
        }
        for (let i = 0; i < list.length; i++) {
          if (list[i].tid === this.selectedTid) {
            // 用 EMA 平滑后的人脸框反推原始检测坐标 → 裁切框稳定不抖，减少闪烁
            const lf = list[i];
            this.cropX = (lf.boxX - offX) / sx;
            this.cropY = (lf.boxY - offY) / sy;
            this.cropW = lf.boxW / sx;
            this.cropH = lf.boxH / sy;
            break;
          }
        }
        // 选中脸离场：解除选中，避免详情页停留在旧人脸
        if (!found) {
          this.selectedTid = -1;
          this.clearDetailPm();
          this.stopDetailLoop();
        }
      }
      this.liveFaces = list;
    } catch (_) {
      this.liveFaces = [];
    }
  }

  // ★ 脸宽估算（mm）：瞳距实测值 ÷ 瞳距占脸宽比；任一未知返回 -1
  private faceWidthMm(f: LiveFace): number {
    if (f.pdMm <= 0 || f.pdRatio <= 0) return -1;
    return Math.round(f.pdMm / f.pdRatio);
  }

  // ★ AI 气质评估：用已有关键点分项 + 睁眼度做加权启发式计算。
  //   仅作娱乐性气质参考，不构成心理测评或身份判断。
  private traitsOf(f: LiveFace): TraitScore[] {
    return this.traitsOfComps(f.comps, f.eyeOpen);
  }

  // ★ traitsOfComps：气质计算核心（comps + 睁眼度输入，实时/照片共用）
  private traitsOfComps(c: number[], eoRaw: number): TraitScore[] {
    const mouth = c[4] >= 0 ? c[4] : 50;
    const eye = c[1] >= 0 ? c[1] : 50;
    const brow = c[2] >= 0 ? c[2] : 50;
    const sym = c[0] >= 0 ? c[0] : 50;
    const thirds = c[5] >= 0 ? c[5] : 50;
    const skin = c[6] >= 0 ? c[6] : 50;
    const eo = eoRaw >= 0 ? eoRaw : 50;
    const smile = 0.45 * mouth + 0.35 * eo + 0.20 * eye;
    const gaze = 0.70 * eo + 0.30 * eye;
    const affinity = 0.40 * smile + 0.30 * eo + 0.30 * sym;
    const confidence = 0.40 * sym + 0.30 * thirds + 0.30 * eo;
    const gentle = 0.40 * skin + 0.30 * brow + 0.30 * mouth;
    return [
      { label: '笑容感染力', value: Math.round(Math.max(0, Math.min(100, smile))) },
      { label: '眼神专注', value: Math.round(Math.max(0, Math.min(100, gaze))) },
      { label: '亲和力', value: Math.round(Math.max(0, Math.min(100, affinity))) },
      { label: '自信度', value: Math.round(Math.max(0, Math.min(100, confidence))) },
      { label: '温柔度', value: Math.round(Math.max(0, Math.min(100, gentle))) }
    ];
  }

  private traitSummary(ts: TraitScore[]): string {
    let best: TraitScore = ts[0];
    let weak: TraitScore = ts[0];
    for (let i = 1; i < ts.length; i++) {
      if (ts[i].value > best.value) best = ts[i];
      if (ts[i].value < weak.value) weak = ts[i];
    }
    const tail = weak.value < 45 ? `待提升：${weak.label}` : `相对短板：${weak.label}`;
    return `优势：${best.label} · ${tail}`;
  }

  private traitAdvice(ts: TraitScore[]): string {
    let weak: TraitScore = ts[0];
    for (let i = 1; i < ts.length; i++) {
      if (ts[i].value < weak.value) weak = ts[i];
    }
    if (weak.label === '笑容感染力') return '建议：对镜练习自然微笑，放松嘴角与苹果肌，拍照时保持轻微微笑。';
    if (weak.label === '眼神专注') return '建议：保证充足睡眠，注视镜头练习眼神交流，避免频繁眨眼或向下看。';
    if (weak.label === '亲和力') return '建议：放松眉间与下颌，配合轻微微笑，能明显减少距离感。';
    if (weak.label === '自信度') return '建议：抬头挺胸、正对镜头，保持肩颈放松与稳定视线。';
    return '建议：保持规律作息与皮肤护理，柔和眉形与表情能提升温和感。';
  }

  private traitLevel(v: number): string {
    if (v >= 70) return '优势';
    if (v >= 45) return '均衡';
    return '待提升';
  }

  private traitColor(v: number): string {
    if (v >= 70) return '#7DE2A8';
    if (v >= 45) return '#FFD750';
    return '#FF8A8A';
  }

  // ★ AI 心情评估：与气质同源、但走"情绪状态"口径的 6 项启发式预判。
  //   输入仍是 7 分项 + 睁眼度 + 人脸亮度（无新增采集，纯端侧计算），
  //   仅作娱乐性预判，不构成心理测评或医疗诊断。
  private moodsOf(f: LiveFace): TraitScore[] {
    return this.moodsOfComps(f.comps, f.eyeOpen, f.bright);
  }

  // ★ moodsOfComps：心情计算核心（实时/照片共用；照片无亮度/睁眼度时取中性值）
  private moodsOfComps(c: number[], eoRaw: number, brightRaw: number): TraitScore[] {
    const mouth = c[4] >= 0 ? c[4] : 50;
    const eye = c[1] >= 0 ? c[1] : 50;
    const brow = c[2] >= 0 ? c[2] : 50;
    const sym = c[0] >= 0 ? c[0] : 50;
    const thirds = c[5] >= 0 ? c[5] : 50;
    const skin = c[6] >= 0 ? c[6] : 50;
    const eo = eoRaw >= 0 ? eoRaw : 50;
    // 人脸平均亮度（0~255）归一化到 0~100，用于判断精神/气色
    const light = brightRaw >= 0 ? Math.max(0, Math.min(100, brightRaw * 100 / 235)) : 55;
    const joy = 0.50 * mouth + 0.30 * eo + 0.20 * brow;
    const relax = 0.40 * brow + 0.30 * sym + 0.30 * mouth;
    const focus = 0.60 * eo + 0.25 * eye + 0.15 * thirds;
    const vitality = 0.40 * skin + 0.30 * light + 0.30 * eo;
    const calm = 0.40 * thirds + 0.35 * sym + 0.25 * brow;
    const warm = 0.45 * mouth + 0.30 * sym + 0.25 * skin;
    return [
      { label: '愉悦度', value: Math.round(Math.max(0, Math.min(100, joy))) },
      { label: '放松度', value: Math.round(Math.max(0, Math.min(100, relax))) },
      { label: '专注度', value: Math.round(Math.max(0, Math.min(100, focus))) },
      { label: '精气神', value: Math.round(Math.max(0, Math.min(100, vitality))) },
      { label: '从容感', value: Math.round(Math.max(0, Math.min(100, calm))) },
      { label: '亲和度', value: Math.round(Math.max(0, Math.min(100, warm))) }
    ];
  }

  // ★ 心情总体预判：先看精气神（疲惫与否），再看愉悦/放松组合出情绪名
  private moodHeadline(ms: TraitScore[]): string {
    const joy = ms[0].value;
    const relax = ms[1].value;
    const vitality = ms[3].value;
    if (vitality < 42) return '预判心情：略显疲惫';
    if (relax < 42) return '预判心情：有点紧绷';
    if (joy >= 68) return '预判心情：轻松愉悦';
    if (joy >= 50) return '预判心情：平和偏愉快';
    return '预判心情：平静安稳';
  }

  private moodAdvice(ms: TraitScore[]): string {
    let weak: TraitScore = ms[0];
    for (let i = 1; i < ms.length; i++) {
      if (ms[i].value < weak.value) weak = ms[i];
    }
    if (weak.label === '愉悦度') return '建议：让嘴角轻抬做一次微笑，配合深呼吸，情绪会更快回到愉悦区间。';
    if (weak.label === '放松度') return '建议：松开眉心和下颌，缓慢呼一口气，肩颈放下来会更放松。';
    if (weak.label === '专注度') return '建议：眼睛平视镜头、连续注视 3 秒，别频繁眨眼或低头看屏幕。';
    if (weak.label === '精气神') return '建议：补足睡眠与饮水，面向自然光拍摄，气色和眼神都会更亮。';
    if (weak.label === '从容感') return '建议：拍摄前做两次深呼吸，头位回正、下巴微收，状态更从容。';
    return '建议：放松面部肌肉并保持轻微微笑，亲近感会明显提升。';
  }

  // ★ selectFace：人脸选中统一入口（标签/人脸框/画面点击共用）。
  //   重复点击同一人 = 取消选中并解除跟随锁定（预览平移/放大立即还原）
  private selectFace(tid: number): void {
    if (this.selectedTid === tid) {
      this.selectedTid = -1;
      this.clearDetailPm();
      this.stopDetailLoop();
    } else {
      this.selectedTid = tid;
      this.detailTab = 0;
      this.clearDetailPm();
      this.startDetailLoop();
    }
  }

  // ★ switchDetailTab：详情页分段切换统一入口。
  //   不用 Swiper（会整页重排 + 抢帧导致卡顿），改用两个轻量页叠放做
  //   透明度/位移过渡；动画期间暂停人脸特写刷新，切完再恢复。
  private switchDetailTab(idx: number): void {
    if (this.detailTab === idx || this.detailTabLock) return;
    this.detailTabLock = true;
    this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
      this.detailTab = idx;
    });
    setTimeout(() => {
      this.detailTabLock = false;
    }, 240);
  }

  // ★ startDetailLoop：选中人脸后循环从干净帧裁一张人脸特写，
  //   裁切框随跟踪结果更新 → 详情页里"固定捕捉"这张脸，画面移动也不丢。
  private startDetailLoop(): void {
    this.stopDetailLoop();
    this.lastCropX = -1;
    this.lastCropY = -1;
    this.lastCropW = -1;
    this.lastCropH = -1;
    this.detailTick = 0;
    this.updateDetail();
    this.detailTimer = setInterval(() => {
      this.updateDetail();
    }, 130);
  }

  private stopDetailLoop(): void {
    if (this.detailTimer >= 0) {
      clearInterval(this.detailTimer);
      this.detailTimer = -1;
    }
    this.releaseDetailBuffers();
  }

  private releaseDetailBuffers(): void {
    const a = this.detailPm;
    const b = this.detailPmB;
    this.detailPm = null;
    this.detailPmB = null;
    this.detailBufW = 0;
    this.detailBufH = 0;
    this.detailFlip = false;
    if (a) {
      setTimeout(() => {
        try { a.release(); } catch (_) {}
      }, 150);
    }
    if (b) {
      setTimeout(() => {
        try { b.release(); } catch (_) {}
      }, 150);
    }
  }

  private clearDetailPm(): void {
    this.releaseDetailBuffers();
  }

  private makeEditablePixelMap(buf: ArrayBuffer, w: number, h: number): image.PixelMap | null {
    try {
      const opts: image.InitializationOptions = {
        size: { width: w, height: h },
        srcPixelFormat: image.PixelMapFormat.RGBA_8888,
        editable: true
      };
      return image.createPixelMapSync(buf, opts);
    } catch (_) {
      return null;
    }
  }

  private async updateDetail(): Promise<void> {
    if (this.selectedTid < 0 || this.cropW <= 0 || this.cropH <= 0 || this.detailBusy) return;
    if (this.detailTabLock) return;  // 切换动画期间不刷新特写，保证过渡顺滑
    this.detailTick++;
    this.detailBusy = true;
    try {
      const buf = entry.captureLatestFrame() as ArrayBuffer;
      const size = entry.getFrameSize() as number[];
      if (!buf || buf.byteLength <= 0 || !size || size.length < 2) return;
      const fw = size[0];
      const fh = size[1];
      const r = entry.cropFaceFrame(buf, fw, fh, Math.round(this.cropX),
        Math.round(this.cropY), Math.round(this.cropW), Math.round(this.cropH)) as FaceCropResult;
      if (!r || !r.buf || r.w <= 0 || r.h <= 0) return;
      const sizeChanged = this.detailPm === null || this.detailPmB === null ||
        Math.abs(r.w - this.detailBufW) > Math.max(8, Math.round(this.detailBufW * 0.08)) ||
        Math.abs(r.h - this.detailBufH) > Math.max(8, Math.round(this.detailBufH * 0.08));
      if (sizeChanged) {
        this.releaseDetailBuffers();
        const a = this.makeEditablePixelMap(r.buf, r.w, r.h);
        const b = this.makeEditablePixelMap(r.buf, r.w, r.h);
        if (a && b) {
          this.detailPm = a;
          this.detailPmB = b;
          this.detailBufW = r.w;
          this.detailBufH = r.h;
          this.detailFlip = false;
        }
      } else {
        const target = this.detailFlip ? this.detailPmB : this.detailPm;
        if (target) {
          await target.writeAllPixelsFromBuffer(r.buf);
          this.detailPm = target;
          this.detailFlip = !this.detailFlip;
        }
      }
      this.lastCropX = this.cropX;
      this.lastCropY = this.cropY;
      this.lastCropW = this.cropW;
      this.lastCropH = this.cropH;
    } catch (_) {
    } finally {
      this.detailBusy = false;
    }
  }

  // ═══════════════ 模式切换与实时美颜下发 ═══════════════

  // ★ switchMode：模式切换统一入口。离开美颜模式 → 实时美颜全 0（管线零开销
  //   直通）；进入美颜模式 → 立即下发当前滑条强度（预览每帧即时生效）
  private switchMode(m: number): void {
    if (this.processing || this.resultVisible || this.starResultVisible || m === this.mode) return;
    this.mode = m;
    if (m === 1) {
      this.beautyPanelOpen = true;  // 每次进美颜模式自动展开滑条面板
    }
    if (m !== 3) this.starResultVisible = false;
    // 进入相似明星：后台检查是否有新版；上次失败则再试一轮
    if (m === 3 && this.starReady &&
      Date.now() - this.starVerCheckAt > 60000) {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.refreshStarDbVersion(ctx);
    }
    if (m === 3 && this.starUpdatePending && !this.starUpdating &&
      this.starUpdateTimer < 0) {
      this.starUpdateTimer = setTimeout(() => {
        this.starUpdateTimer = -1;
        if (this.starUpdatePending) this.updateStarDb(true);
      }, 800);
    }
    this.pushLiveBeauty();
  }

  // ★ pushLiveBeauty：美颜模式且总开关开启 → 下发四滑条强度；
  //   关闭或非美颜模式 → 全 0（实时预览还原原图）
  private pushLiveBeauty(): void {
    if (this.mode === 1 && this.beautyEnabled) {
      this.beauty.setLive(this.skinSld, this.eyeSld, this.slimSld, 0);
    } else {
      this.beauty.setLive(0, 0, 0, 0);
    }
  }

  // ★ mainLiveFace：取画面中面积最大的脸作为拍摄建议主体
  private mainLiveFace(): LiveFace | null {
    let best: LiveFace | null = null;
    let area = 0;
    for (let i = 0; i < this.liveFaces.length; i++) {
      const f = this.liveFaces[i];
      const a = f.boxW * f.boxH;
      if (a > area) {
        area = a;
        best = f;
      }
    }
    return best;
  }

  // ★ shootGuideText：实时拍摄建议（距离/人脸完整性/光线三要素，明确可执行）
  //   自拍常规距离 20~35cm（前置广角下脸占比约 40%~65%，五官完整、畸变小）；
  //   亮度区间 80~200（低于 80 偏暗、高于 200 易过曝）。
  //   ★ 完整性只看人脸框是否真的出了屏幕边界，不再用"底部控制区预留 250"
  //     之类误判条件（脸在下半屏但完整时会被误报"下巴不在画面"）。
  private shootGuideText(): string {
    const f = this.mainLiveFace();
    if (f === null) {
      return '请正对镜头 · 建议距离 20–35cm · 光线均匀';
    }
    // ★ 距离 / 光线 / 眼镜都只是"建议"：只做提示，绝不拦截拍摄与挑战
    const parts: string[] = [];
    const clipped = f.boxX < 1 || f.boxX + f.boxW > this.screenW - 1 ||
      f.boxY < 1 || f.boxY + f.boxH > this.screenH - 1;
    if (clipped) {
      parts.push('人脸超出画面 · 请稍后退，让额头和下巴完整入镜');
    }
    if (f.bright >= 0 && f.bright < 80) {
      parts.push(`光线偏暗（亮度${f.bright}）· 建议面向光源`);
    } else if (f.bright > 200) {
      parts.push(`光线过亮（亮度${f.bright}）· 建议避开强光`);
    }
    if (f.distCm > 0 && f.distCm > 45) {
      parts.push(`距离偏远（${f.distCm}cm）· 建议靠近至 20–35cm`);
    } else if (f.distCm > 0 && f.distCm < 18) {
      parts.push(`距离过近（${f.distCm}cm）· 建议后退至 20–35cm`);
    }
    if (f.glasses === 2) {
      parts.push('疑似墨镜 · 建议摘下眼镜后重试');
    } else if (f.glasses === 1) {
      parts.push('疑似眼镜 · 识别不准时建议摘下');
    }
    if (parts.length === 0) {
      if (f.distCm > 0) return `距离合适 ${f.distCm}cm · 光线良好 · 保持稳定`;
      return '请正对镜头 · 建议距离 20–35cm · 光线均匀';
    }
    return parts.join(' · ');
  }

  // ★ shootGuideGood：当前是否满足"距离 + 完整性 + 光线"全部条件
  private shootGuideGood(): boolean {
    const f = this.mainLiveFace();
    if (f === null) return false;
    const clipped = f.boxX < 1 || f.boxX + f.boxW > this.screenW - 1 ||
      f.boxY < 1 || f.boxY + f.boxH > this.screenH - 1;
    if (clipped) return false;
    if (f.bright >= 0 && (f.bright < 80 || f.bright > 200)) return false;
    if (f.distCm > 0 && (f.distCm < 18 || f.distCm > 45)) return false;
    return true;
  }

  // ★ precheckChallenge：颜值挑战前预检——把人脸不完整 / 闭眼 / 多张脸 /
  //   距离异常 / 光线异常 / 人脸过小或过大 / 五官质量差等非正常情况一次性
  //   收集成清单返回；返回空串表示可开始挑战。宁可提前拦下，也不拿一张
  //   拍歪/闭眼/不完整的脸去评分，避免出怪异结果。
  private precheckChallenge(): string {
    const probs: string[] = [];
    if (this.liveFaces.length === 0) {
      return '未检测到人脸 · 请正对镜头，让整张脸进入取景框';
    }
    if (this.liveFaces.length > 1) {
      probs.push('检测到多张人脸 · 请单人入镜后再挑战');
    }
    const f = this.mainLiveFace();
    if (f === null) {
      return '未检测到清晰人脸 · 请正对镜头后重试';
    }
    // ★ 眼镜/墨镜只给建议，不拦截挑战（拦截项见下方硬性问题）
    // 人脸完整性：框是否真的出了屏幕边界
    if (f.boxX < 1 || f.boxX + f.boxW > this.screenW - 1 ||
      f.boxY < 1 || f.boxY + f.boxH > this.screenH - 1) {
      probs.push('人脸不完整 · 请后退让额头和下巴完整入镜');
    }
    // ★ 人脸大小同样只是建议，不拦截
    // ★ 距离 / 光线：仅顶部提示建议，不拦截拍摄与挑战
    // 闭眼：睁眼度显著偏小（<15）视为未睁眼
    if (f.eyeOpen >= 0 && f.eyeOpen < 15) {
      probs.push('检测到闭眼 · 请睁眼看向镜头后再挑战');
    }
    // 五官质量：模型未给出有效分项时提示调整姿势
    if (f.beauty < 0 || f.comps[0] < 0) {
      probs.push('人脸识别质量不佳 · 请正脸、摘掉遮挡物后重试');
    }
    return probs.join('\n');
  }

  // ★ showChallengeWarn：展示挑战预检提示（4 秒后自动消失）
  private showChallengeWarn(msg: string): void {
    this.challengeWarn = msg;
    if (this.warnTimer >= 0) clearTimeout(this.warnTimer);
    this.warnTimer = setTimeout(() => {
      this.challengeWarn = '';
      this.warnTimer = -1;
    }, 4200);
  }

  // ★ beautyInfo：当前美颜参数摘要（画面上常驻信息条 + 美颜结果卡复用）
  private beautyInfo(): string {
    if (!this.beautyEnabled) return '美颜效果已关闭';
    return `光滑 ${this.skinSld} · 大眼 ${this.eyeSld} · 瘦脸 ${this.slimSld}`;
  }

  // ═══════════════ 快门流程（三模式分派） ═══════════════

  // ★ 快门回弹波纹：松开时外环扩散淡出，模拟"咔嚓"压缩感
  private playShutterPulse(): void {
    this.shutterRingScale = 1.0;
    this.shutterRingOpacity = 0.65;
    this.getUIContext().animateTo({ duration: 340, curve: Curve.EaseOut }, () => {
      this.shutterRingScale = 1.45;
      this.shutterRingOpacity = 0.0;
    });
  }



  private onShutter(): void {
    if (this.processing || this.resultVisible || this.starResultVisible ||
      this.switching || this.loading) return;    if (this.mode === 0) {
      this.runScoreMode();
    } else if (this.mode === 1) {
      this.runBeautyMode();
    } else if (this.mode === 2) {
      this.runChallengeMode();
    } else {
    this.runStarMode(true);
    }
  }

  // ★ captureFrame：取当前显示帧（内存序 RGBA，旋转/镜像已应用，与预览一致），
  //   连续 3 次尝试（管线忙时可能取到空帧）；数字变焦（前置）按预览倍率
  //   中心裁切，保证拍到的画面与取景一致
  private async captureFrame(): Promise<CapturedFrame | null> {
    for (let attempt = 0; attempt < 3; attempt++) {
      try {
        let buf = entry.captureLatestFrame() as ArrayBuffer;
        const size = entry.getFrameSize() as number[];
        if (buf && buf.byteLength > 0 && size && size.length >= 2
          && size[0] > 0 && size[1] > 0) {
          const w = size[0];
          const h = size[1];
          if (this.zoomIsDigital && this.zoomRatio > 1.01) {
            try {
              const zbuf = entry.cropZoomFrame(buf, w, h, this.zoomRatio) as ArrayBuffer;
              if (zbuf && zbuf.byteLength === buf.byteLength) buf = zbuf;
            } catch (_) {}
          }
          const frame: CapturedFrame = { buf: buf, w: w, h: h };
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
      this.compDeltas = [];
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
      this.compDeltas = [];
      this.resultVisible = true;
    } finally {
      this.processing = false;
    }
  }

  // ★ 颜值挑战：拍照 → native 多方案择优出一张尽量高分的图 → 前后对比卡。
  //   native（challengeBeauty）：从同一张原图分别套用多组"实时美颜同款算子"
  //   强度（光滑/大眼/瘦脸，由弱到强、含不同侧重），逐组独立检测评分，
  //   取主体脸分数最高的一组输出。全程不做几何变形累积，画面与美颜模式一致，
  //   从根上杜绝多轮重采样导致的模糊/扭曲。
  //   ArkTS 负责取帧、结果渲染、逐脸前后总分与主体脸 7 分项提升明细
  private async runChallengeMode(): Promise<void> {
    // ★ 预检：非正常人脸先拦下并充分提示，不拿异常脸去评分
    const warn = this.precheckChallenge();
    if (warn !== '') {
      this.showChallengeWarn(warn);
      return;
    }
    this.processing = true;
    this.processText = '颜值挑战中…';
    this.processDetail = '';
    try {
      const cap = await this.captureFrame();
      if (!cap) { this.showToast('相机未就绪，请稍后再试'); return; }
      // ★ 点击瞬间冻结画面：用这一刻的帧作为静止底图，避免处理过程中镜头
      //   继续运动导致"看到的和评分的不是同一张脸"
      this.freezePm = this.makePixelMap(cap.buf, cap.w, cap.h);
      this.processText = '颜值挑战中…';
      this.processDetail = '多方案自然美颜择优（实时美颜同款算子）…';
      const outcome = await this.beauty.challenge(cap.buf, cap.w, cap.h);
      if (!outcome) { this.showToast('未检测到人脸，请对准面部'); return; }
      const afterPm = this.makePixelMap(outcome.buf, outcome.w, outcome.h);
      const beforePm = this.makePixelMap(cap.buf, cap.w, cap.h);
      if (!afterPm || !beforePm) { this.showToast('图像处理失败'); return; }
      // 逐脸前后分数对（双端均按面积降序，同位下标即同一张脸）
      const pairs: string[] = [];
      const pairCount = Math.min(outcome.before.length, outcome.after.length);
      for (let i = 0; i < pairCount; i++) {
        const b = outcome.before[i].total;
        const a = outcome.after[i].total;
        pairs.push(`脸${i + 1}  ${b >= 0 ? `${b}` : '-'} → ${a >= 0 ? `${a}` : '-'} 分`);
      }
      this.facePairs = pairs;
      // 主体脸 7 分项提升明细（挑战前 → 挑战后 + 增量），UI 逐项展示
      const deltas: CompDelta[] = [];
      if (outcome.before.length > 0 && outcome.after.length > 0) {
        const bComps = outcome.before[0].comps;
        const aComps = outcome.after[0].comps;
        for (let c = 0; c < COMP_LABELS.length; c++) {
          const bv = bComps[c];
          const av = aComps[c];
          const d: CompDelta = {
            label: COMP_LABELS[c],
            before: bv,
            after: av,
            delta: (bv >= 0 && av >= 0) ? av - bv : 0
          };
          deltas.push(d);
        }
      }
      this.compDeltas = deltas;
      this.resultBuf = outcome.buf;
      this.resultW = outcome.w;
      this.resultH = outcome.h;
      this.resultPm = afterPm;
      this.beforePm = beforePm;
      this.resultScore = outcome.after[0];
      this.beforeScore = outcome.before[0].total;
      this.compareMode = true;
      this.resultVisible = true;
    } finally {
      this.processing = false;
      this.processDetail = '';
      this.freezePm = null;
    }
  }

  // ═══════════════ 相似明星 ═══════════════

  // ★ runStarMode：拍照 → 静图 106 点 → native 明星库检索 → 当前人脸 vs
  //   最相似明星经典照 + 相似度。明星库未更新时仍展示当前人脸并引导更新。
  private async runStarMode(fromDetail: boolean = false): Promise<void> {
    this.processing = true;
    this.processText = '明星比对中…';
    this.processDetail = this.starReady ? `已加载 ${this.starCount} 位明星` : '明星库未就绪';
    try {
      const cap = await this.captureFrame();
      if (!cap) { this.showToast('相机未就绪，请稍后再试'); return; }
      this.freezePm = this.makePixelMap(cap.buf, cap.w, cap.h);
      const res = await this.beauty.analyzePhotoFaces(cap.buf, cap.w, cap.h);
      if (res.faces.length === 0) { this.showToast('未检测到人脸，请对准面部'); return; }
      const f = res.faces[0];
      this.starFaceGender = f.gender;
      this.starFaceAge = f.age;
      // 分析图坐标 → 拍摄帧像素坐标（native 长边 >1280 时会降采样送检）
      const sw = res.dw > 0 ? cap.w / res.dw : 1;
      const sh = res.dh > 0 ? cap.h / res.dh : 1;
      let facePm: image.PixelMap | null = null;
      try {
        const crop = entry.cropFaceFrame(cap.buf, cap.w, cap.h,
          Math.round(f.x * sw), Math.round(f.y * sh),
          Math.round(f.w * sw), Math.round(f.h * sh));
        if (crop && crop.w > 0) facePm = this.makePixelMap(crop.buf, crop.w, crop.h);
      } catch (_) {}
      // 从实时详情卡进入时，直接用详情卡那张特写，保证两页缩略图一致
      this.starFacePm = (fromDetail && this.detailPm) ? this.detailPm : facePm;

      // ★ SFace 相似度：关键点换算到拍摄帧坐标，帧 + 点一起交给 native
      const ptsFrame: number[] = [];
      for (let pi = 0; pi + 1 < f.points.length; pi += 2) {
        ptsFrame.push(f.points[pi] * sw);
        ptsFrame.push(f.points[pi + 1] * sh);
      }
      const both = this.matchBoth(cap.buf, cap.w, cap.h, ptsFrame, f.gender, f.points);
      this.starQBuf = cap.buf;
      this.starQW = cap.w;
      this.starQH = cap.h;
      this.starQPts = ptsFrame;
      this.starQGender = f.gender;
      this.applyStarResults(both.style, both.face);
      // ★ 先立刻展示结果与过渡动画，明星照片异步加载（不再等网络/解码）
      this.playStarFx();
      this.starFromPhoto = false;
    } finally {
      this.processing = false;
      this.processDetail = '';
      this.freezePm = null;
    }
  }

  // ★ runStarFromPhoto：相册详情页 → 对当前选中人脸做相似明星比对。
  //   用干净原图（无 106 连线）读取 RGBA，关键点从分析坐标映射到照片坐标。
  private async runStarFromPhoto(): Promise<void> {
    if (this.processing || this.starUpdating) return;
    const idx = this.photoSelIdx;
    if (idx < 0 || idx >= this.photoFaces.length) {
      this.showToast('请先在照片上点选一张人脸');
      return;
    }
    if (!this.photoCleanPm || this.photoW <= 0 || this.photoH <= 0) {
      this.showToast('照片未就绪，请重新选择');
      return;
    }
    const f = this.photoFaces[idx];
    this.starFaceGender = f.gender;
    this.starFaceAge = f.age;
    if (!f.points || f.points.length < 212) {
      this.showToast('该人脸关键点不足，请换一张正面照片');
      return;
    }
    this.processing = true;
    this.processText = '明星比对中…';
    this.processDetail = `照片人脸 ${idx + 1}/${this.photoFaces.length}`;
    try {
      const buf = new ArrayBuffer(this.photoW * this.photoH * 4);
      await this.photoCleanPm.readPixelsToBuffer(buf);
      const sx = this.anaW > 0 ? this.photoW / this.anaW : 1;
      const sy = this.anaH > 0 ? this.photoH / this.anaH : 1;
      const ptsFrame: number[] = [];
      for (let pi = 0; pi + 1 < f.points.length; pi += 2) {
        ptsFrame.push(f.points[pi] * sx);
        ptsFrame.push(f.points[pi + 1] * sy);
      }
      // ★ 缩略图必须与上一页详情卡的人脸特写完全一致：直接复用 photoSelPm，
      //   只有它缺失时才退回 native 裁切（避免两边裁切比例不同导致"不是同一张脸"）
      let facePm: image.PixelMap | null = this.photoSelPm;
      if (!facePm) {
        try {
          const crop = entry.cropFaceFrame(buf, this.photoW, this.photoH,
            Math.round(f.x * sx), Math.round(f.y * sy),
            Math.round(f.w * sx), Math.round(f.h * sy));
          if (crop && crop.w > 0) facePm = this.makePixelMap(crop.buf, crop.w, crop.h);
        } catch (_) {}
      }
      // 相册路径：photoSelPm 已是详情卡那张特写，直接使用
      this.starFacePm = facePm;
      const both = this.matchBoth(buf, this.photoW, this.photoH, ptsFrame, f.gender, f.points);
      this.starQBuf = buf;
      this.starQW = this.photoW;
      this.starQH = this.photoH;
      this.starQPts = ptsFrame;
      this.starQGender = f.gender;
      this.applyStarResults(both.style, both.face);
      this.starFromPhoto = true;
      this.playStarFx();
    } finally {
      this.processing = false;
      this.processDetail = '';
    }
  }

  // ★ runStarFromLive：实时人脸详情卡 → 相似明星。
  //   直接走相机快门同款流程（取帧 + 静图分析 + SFace 比对）。
  private runStarFromLive(): void {
    if (this.selectedTid < 0) {
      this.showToast('请先点选一张人脸');
      return;
    }
    if (this.processing || this.starUpdating) return;
    this.runStarMode();
  }

  // ★ playStarFx：随机 10 种入场过渡动画之一（StarTransitionFx 提供参数）
  private playStarFx(): void {
    const fx: StarFxSpec = StarTransitionFx.pick();
    this.starFxName = fx.name;
    this.starFxOpacity = fx.fromOpacity;
    this.starFxScale = fx.fromScale;
    this.starFxRotZ = fx.fromRotateZ;
    this.starFxRotY = fx.fromRotateY;
    this.starFxX = fx.fromX;
    this.starFxY = fx.fromY;
    this.starBgOpacity = 0;
    this.starFlash = fx.flash ? 0.9 : 0;
    this.starCardScale = 1;
    this.starResultVisible = true;
    setTimeout(() => {
      this.getUIContext().animateTo({
        duration: fx.duration, curve: fx.curve, delay: fx.delay
      }, () => {
        this.starFxOpacity = 1;
        this.starFxScale = 1;
        this.starFxRotZ = 0;
        this.starFxRotY = 0;
        this.starFxX = 0;
        this.starFxY = 0;
        this.starBgOpacity = 1;
        this.starFlash = 0;
      });
    }, 16);
  }

  // ★ selectStar：点击排行榜切换当前查看的明星，并刷新照片/分项详情
  private selectStar(idx: number): void {
    if (idx < 0 || idx >= this.starHits.length) return;
    if (idx === this.starSelIdx && this.starPhotoPm !== null) return;
    this.starSelIdx = idx;
    if (this.starTab === 0) this.starStyleSel = idx;
    else this.starFaceSel = idx;
    const hit = this.starHits[idx];
    this.starTopName = hit.name;
    this.starTopSim = hit.sim;
    this.starTopMeta = this.starMetaText(hit);
    this.starPhotoPm = null;
    this.starPhotoLoading = true;
    this.loadStarPhotoFor(idx);
    // 切换小动效：卡片轻弹一下
    this.starCardScale = 0.94;
    setTimeout(() => {
      this.getUIContext().animateTo({ duration: 220, curve: Curve.EaseOut }, () => {
        this.starCardScale = 1;
      });
    }, 0);
  }

  private async loadStarPhotoFor(idx: number): Promise<void> {
    const hit = this.starHits[idx];
    if (!hit) return;
    if (this.starSelIdx === idx) this.starPhotoLoading = true;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const pm = await this.celebDb.loadStarPhoto(ctx, hit);
      if (this.starSelIdx === idx) {
        this.starPhotoPm = pm;
        this.starPhotoLoading = false;
      }
    } catch (_) {
      if (this.starSelIdx === idx) this.starPhotoLoading = false;
    }
  }

  // ★ 当前选中明星的分项相似度 / 余弦（UI 直接读取，切榜即刷新）
  private starSelectedParts(): StarPart[] {
    if (this.starSelIdx >= 0 && this.starSelIdx < this.starHits.length) {
      return this.starHits[this.starSelIdx].parts;
    }
    return [];
  }

  // ★ 分项线颜色 / 是否属于相似度最高的 3 项（文字高亮）
  private starPartColor(idx: number): string {
    return STAR_PART_COLORS[idx % STAR_PART_COLORS.length];
  }

  private starPartIsTop3(p: StarPart): boolean {
    if (p.sim < 0) return false;
    const parts = this.starSelectedParts();
    let better = 0;
    for (let i = 0; i < parts.length; i++) {
      if (parts[i].sim > p.sim) better++;
    }
    return better < 3;
  }

  private starSelectedCos(): number {
    if (this.starSelIdx >= 0 && this.starSelIdx < this.starHits.length) {
      return this.starHits[this.starSelIdx].cos;
    }
    return -1;
  }

  // ★ 当前照片人脸的性别/年龄（显示在我方照片下方）
  private starFaceCaption(): string {
    const g = this.starFaceGender === 0 ? '女' :
      (this.starFaceGender === 1 ? '男' : '');
    const a = this.starFaceAge > 0 ? `${this.starFaceAge}岁` : '';
    if (g !== '' && a !== '') return `${g} · ${a}`;
    if (g !== '') return g;
    if (a !== '') return a;
    return '人脸';
  }

  // ★ updateStarDb：从 GitHub 下载加密明星库 → C++ 解密 → 立即生效
  private async updateStarDb(auto: boolean = false, fromOverlay: boolean = false): Promise<void> {
    if (this.starUpdating || (this.processing && !auto && !fromOverlay)) return;
    this.starUpdating = true;
    if (!auto && !fromOverlay) {
      this.processing = true;
      this.processText = '更新明星数据库…';
      this.processDetail = '正在从 GitHub 下载并解密（最多重试 3 次）…';
    }
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      // ★ 手动/结果页更新：先比对版本号，已最新则不重复下载
      if (!auto) {
        this.setStarStatus('正在检查新版本…');
        const v = await this.celebDb.checkRemoteVersion();
        if (v === 0) {
          this.starHasNewDb = false;
          this.setStarStatus(`已是最新版本（${this.starCount} 位）`, 4000);
          this.showToast(`已是最新版本（${this.starCount} 位明星）`);
          return;
        }
        if (v === 1) this.starHasNewDb = true;
      }
      this.setStarStatus('正在下载并解密…');
      const n = await this.celebDb.updateFromGithub(ctx);
      this.starCount = this.celebDb.total();
      this.starReady = this.starCount > 0;
      if (n > 0) {        this.starUpdatePending = false;
        this.starUpdateRetry = 0;
        this.starHasNewDb = false;
        if (this.starUpdateTimer >= 0) {
          clearTimeout(this.starUpdateTimer);
          this.starUpdateTimer = -1;
        }
        if (fromOverlay && this.starResultVisible) {
          this.rerunStarMatch();
          this.setStarStatus(`已更新到 ${n} 位，已重新比对`, 5000);
          this.showToast(`明星库已更新：${n} 位，已重新比对`);
        } else {
          this.setStarStatus(`已更新到 ${n} 位`, 5000);
          this.showToast(`明星库已更新：${n} 位明星`);
        }
        this.starVerCheckAt = Date.now();
      } else if (n === -1) {
        this.starHasNewDb = false;
        this.starUpdatePending = false;
        this.starUpdateRetry = 0;
        this.setStarStatus(`已是最新版本（${this.starCount} 位）`, 4000);
        this.showToast(`已是最新版本（${this.starCount} 位明星）`);
      } else {
        // 3 次都失败：不破坏本地库，标记待重试，稍后自动再试
        this.starUpdatePending = true;
        this.setStarStatus(this.starUpdateRetry > 0 ?
          `更新失败，仍在后台重试（${this.starUpdateRetry}/3）` :
          '更新失败，保留本地库，稍后自动重试', 6000);
        this.showToast('更新失败（已重试 3 次），保留本地库，稍后自动重试');
        this.scheduleStarUpdateRetry();
      }
    } finally {
      if (!auto && !fromOverlay) {
        this.processing = false;
        this.processDetail = '';
      }
      this.starUpdating = false;
    }
  }

  private setStarStatus(msg: string, clearMs: number = 0): void {
    this.starUpdateStatus = msg;
    if (this.starStatusTimer >= 0) {
      clearTimeout(this.starStatusTimer);
      this.starStatusTimer = -1;
    }
    if (clearMs > 0) {
      this.starStatusTimer = setTimeout(() => {
        this.starStatusTimer = -1;
        if (this.starUpdatePending) {
          this.starUpdateStatus = '更新失败，稍后自动重试';
        } else {
          this.starUpdateStatus = '';
        }
      }, clearMs);
    }
  }

  // ★ rerunStarMatch：用最近一次的人脸输入在原地重新比对（更新库后刷新结果）
  private rerunStarMatch(): void {
    if (!this.starQBuf || this.starQPts.length < 212) return;
    const both = this.matchBoth(this.starQBuf, this.starQW, this.starQH,
      this.starQPts, this.starQGender, this.starQPts);
    this.applyStarResults(both.style, both.face);
    this.starCardScale = 0.94;
    setTimeout(() => {
      this.getUIContext().animateTo({ duration: 220, curve: Curve.EaseOut }, () => {
        this.starCardScale = 1;
      });
    }, 0);
  }

  // ★ matchBoth：一次输入同时算两种结果 —— 当前造型（mode 0）/ 人脸相似（mode 1）
  private matchBoth(buf: ArrayBuffer, w: number, h: number, pts: number[],
    gender: number, fallbackPts: number[]): StarBoth {
    let style = this.celebDb.matchFrame(buf, w, h, pts, gender, 10, 0);
    let face = this.celebDb.matchFrame(buf, w, h, pts, gender, 10, 1);
    if (style.length === 0) style = this.celebDb.match(fallbackPts, 10, 0);
    if (face.length === 0) face = this.celebDb.match(fallbackPts, 10, 1);
    const both: StarBoth = { style: style, face: face };
    return both;
  }

  // ★ applyStarResults：保存两套结果，默认展示"人脸相似"页
  private applyStarResults(style: StarHit[], face: StarHit[]): void {
    this.starStyleHits = style;
    this.starFaceHits = face.length > 0 ? face : style;
    this.starStyleSel = 0;
    this.starFaceSel = 0;
    this.starTab = 1;
    this.selectStarList(this.starFaceHits, 0);
  }

  // ★ selectStarList：把某套榜单切换为当前展示（Top 信息 + 明星照片）
  private selectStarList(list: StarHit[], sel: number): void {
    this.starHits = list;
    this.starPhotoPm = null;
    if (list.length === 0) {
      this.starSelIdx = -1;
      this.starTopName = '';
      this.starTopSim = -1;
      this.starTopMeta = '';
      return;
    }
    const idx = Math.max(0, Math.min(sel, list.length - 1));
    this.starSelIdx = idx;
    this.starTopName = list[idx].name;
    this.starTopSim = list[idx].sim;
    this.starTopMeta = this.starMetaText(list[idx]);
    this.loadStarPhotoFor(idx);
  }

  // ★ switchStarTab：滑动/点按切换两种结果，带方向感滑动淡入动画
  private switchStarTab(tab: number): void {
    const next = tab < 0 ? 0 : (tab > 1 ? 1 : tab);
    if (next === this.starTab || this.starUpdating) return;
    const dir = next > this.starTab ? 1 : -1;
    if (this.starTab === 0) this.starStyleSel = this.starSelIdx;
    else this.starFaceSel = this.starSelIdx;
    this.starTab = next;
    this.starTabGlow = true;   // 切换时指示线亮起，滑动结束后回落
    this.getUIContext().animateTo({ duration: 120, curve: Curve.EaseIn }, () => {
      this.starPageDx = -34 * dir;
      this.starPageOpacity = 0.2;
    });
    setTimeout(() => {
      const list = next === 0 ? this.starStyleHits : this.starFaceHits;
      const sel = next === 0 ? this.starStyleSel : this.starFaceSel;
      this.selectStarList(list, sel);
      this.starPageDx = 34 * dir;
      this.getUIContext().animateTo({ duration: 200, curve: Curve.Friction }, () => {
        this.starPageDx = 0;
        this.starPageOpacity = 1;
      });
    }, 120);
    setTimeout(() => {
      this.starTabGlow = false;
    }, 300);
  }

  // ★ 失败后自动重试：每 2 分钟一次，最多 3 轮；仍失败则等下次进入相似明星再试
  private scheduleStarUpdateRetry(): void {
    if (this.starUpdateTimer >= 0) return;
    if (this.starUpdateRetry >= 3) return;
    this.starUpdateRetry++;
    this.starUpdateTimer = setTimeout(() => {
      this.starUpdateTimer = -1;
      if (this.starUpdatePending) this.updateStarDb(true);
    }, 120000);
  }

  private starMetaText(hit: StarHit): string {
    const countries: string[] = ['中国', '亚洲', '欧美', '其他'];
    const eras: string[] = ['当代', '近现代', '历史'];
    const g = hit.gender === 0 ? '女' : (hit.gender === 1 ? '男' : '');
    const c = countries[hit.country >= 0 && hit.country < 4 ? hit.country : 3];
    const e = eras[hit.era >= 0 && hit.era < 3 ? hit.era : 0];
    const parts: string[] = [];
    if (g !== '') parts.push(g);
    parts.push(c);
    parts.push(e);
    return parts.join(' · ');
  }

  private closeStarResult(): void {
    this.starResultVisible = false;
    this.starFacePm = null;
    this.starPhotoPm = null;
    this.starHits = [];
    this.starStyleHits = [];
    this.starFaceHits = [];
    this.starStyleSel = 0;
    this.starFaceSel = 0;
    this.starPageDx = 0;
    this.starPageOpacity = 1;
    this.starTopName = '';
    this.starTopSim = -1;
    this.starTopMeta = '';
    this.starFaceGender = -1;
    this.starFaceAge = -1;
    this.starSelIdx = 0;
    this.starBgOpacity = 1;
    this.starFxOpacity = 1;
    this.starFxScale = 1;
    this.starFxRotZ = 0;
    this.starFxRotY = 0;
    this.starFxX = 0;
    this.starFxY = 0;
    this.starFlash = 0;
    this.starCardScale = 1;
    this.starPhotoLoading = false;
    this.starFromPhoto = false;
    this.starQBuf = null;
    this.starQPts = [];
    this.starQW = 0;
    this.starQH = 0;
    this.starQGender = -1;
  }

  // ★ pickPhotoFromGallery：拉起系统图库选择器（PhotoViewPicker）选择 1 张照片
  //   → 解码为 RGBA → 端侧人脸分析评分 → 相册评分浮层展示（可返回相机/重新选择）。
  //   AGC 审核问题修复：原实现仅跳转图库应用、无法选图，现改为可选中并评分。
  private async pickPhotoFromGallery(): Promise<void> {
    if (this.photoBusy) return;
    let uri = '';
    try {
      const picker = new photoAccessHelper.PhotoViewPicker();
      const opts: photoAccessHelper.PhotoSelectOptions = {
        MIMEType: photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE,
        maxSelectNumber: 1,
        isPhotoTakingSupported: false,
        isEditSupported: false
      };
      // 默认选中上次选择过的原图（preselectedUris）：打开图库时直接跳转并选中该照片。
      // ★ 先校验 URI 是否仍可读：不存在/授权过期则不带预选，正常打开图库（不退出）。
      let preselectOk = false;
      if (this.lastPhotoUri !== '') {
        try { preselectOk = fs.accessSync(this.lastPhotoUri); } catch (_) { preselectOk = false; }
      }
      if (preselectOk) {
        opts.preselectedUris = [this.lastPhotoUri];
      }
      let res: photoAccessHelper.PhotoSelectResult;
      try {
        res = await picker.select(opts);
      } catch (_) {
        // 预选 URI 失效等异常：去掉预选再打开一次，保证图库仍能正常使用
        opts.preselectedUris = [];
        res = await picker.select(opts);
      }
      if (!res.photoUris || res.photoUris.length === 0) return;
      uri = res.photoUris[0];
    } catch (e) {
      const err = e as Error;
      console.warn(`[Index] pickPhoto canceled/failed: ${err.message}`);
      this.showToast('未能打开相册，请重试');
      return;
    }
    this.photoBusy = true;
    try {
      await this.analyzePhotoSource(uri, uri);
    } finally {
      this.photoBusy = false;
    }
  }

  // ★ openLastPhoto：点击缩略图 → 直接打开上次选择的照片评分（不再弹图库）
  private async openLastPhoto(): Promise<void> {
    if (this.photoBusy) return;
    if (this.lastPhotoPath === '' || !fs.accessSync(this.lastPhotoPath)) {
      await this.pickPhotoFromGallery();
      return;
    }
    this.photoBusy = true;
    try {
      await this.analyzePhotoSource(this.lastPhotoPath, '');
    } finally {
      this.photoBusy = false;
    }
  }

  // ★ analyzePhotoSource：照片（图库 uri 或沙箱路径）→ 端侧人脸分析 → 评分浮层。
  //   rememberUri 非空表示刚由图库选择：复制到沙箱并记住，下次启动恢复缩略图。
  private async analyzePhotoSource(src: string, rememberUri: string): Promise<void> {
    try {
      // ① 展示图：解码到长边 1280（与检测同分辨率：106 点连线直接画进像素，
      //   屏幕上看到的照片就是带识别框的成品，零映射误差）
      const disp = await this.loadPickedPixelMap(src, 1280);
      if (!disp) {
        this.showToast('图片读取失败，请换一张');
        return;
      }
      const dinfo = await disp.getImageInfo();
      const dw = this.decodeLen(dinfo.size.width);
      const dh = this.decodeLen(dinfo.size.height);
      if (dw <= 0 || dh <= 0) {
        this.showToast('图片读取失败，请换一张');
        return;
      }
      const buf = new ArrayBuffer(dw * dh * 4);
      await disp.readPixelsToBuffer(buf);
      const res = await this.beauty.analyzePhotoFaces(buf, dw, dh);
      const faces = res.faces;
      if (faces.length === 0) {
        this.showToast('未检测到人脸，请换一张正面清晰的照片');
        return;
      }
      // ② native 在照片上绘制 106 点连线框（与摄像头同款连线），得到成品图
      let shown = disp;
      const annotated = await this.beauty.annotatePhoto(buf, dw, dh);
      if (annotated) {
        const pm = this.makePixelMap(annotated, dw, dh);
        if (pm) shown = pm;
      }
      this.photoPm = shown;
      this.photoCleanPm = disp;
      this.photoW = dw;
      this.photoH = dh;
      // 框坐标以 native 实际检测尺寸（dw/dh）为坐标系
      this.anaW = res.dw;
      this.anaH = res.dh;
      this.photoFaces = faces;
      this.photoSelIdx = -1;
      this.photoTab = 0;
      this.photoSelPm = null;
      this.thumbPm = shown;
      this.photoVisible = true;
      // 默认选中序号 1（面积最大的主脸）：直接展开详情，与实时相机体验一致
      this.photoSelectFace(0);
      if (rememberUri !== '') {
        const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
        await this.saveLastPhoto(ctx, src, rememberUri);
      }
    } catch (e) {
      const err = e as Error;
      console.warn(`[Index] photo score failed: ${err.message}`);
      this.showToast('照片评分失败，请重试');
    }
  }

  // ★ decodeLen：尺寸/区域长度统一取整（防 NaN/浮点，坐标系换算更稳）
  private decodeLen(v: number): number {
    if (typeof v !== 'number' || !isFinite(v) || v <= 0) return 0;
    return Math.round(v);
  }

  // ★ areaLen：onAreaChange 的 Length（number | string）→ 数值 vp（解析失败返回 0）
  private areaLen(v: Length): number {
    if (typeof v === 'number') {
      return isFinite(v) ? v : 0;
    }
    if (typeof v === 'string') {
      const f = parseFloat(v);
      return isNaN(f) ? 0 : f;
    }
    return 0;
  }

  // ★ loadPickedPixelMap：图库 uri → RGBA_8888 PixelMap（maxSide 限制长边）
  private async loadPickedPixelMap(uri: string, maxSide: number): Promise<image.PixelMap | null> {
    let file: fs.File | null = null;
    let src: image.ImageSource | null = null;
    try {
      file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      src = image.createImageSource(file.fd);
      const info = await src.getImageInfo();
      const ow = info.size.width;
      const oh = info.size.height;
      if (ow <= 0 || oh <= 0) return null;
      const scale = Math.min(1, maxSide / Math.max(ow, oh));
      const dw = Math.max(1, Math.round(ow * scale));
      const dh = Math.max(1, Math.round(oh * scale));
      const dopts: image.DecodingOptions = {
        desiredSize: { width: dw, height: dh },
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888
      };
      return await src.createPixelMap(dopts);
    } catch (e) {
      const err = e as Error;
      console.warn(`[Index] loadPickedPixelMap failed: ${err.message}`);
      return null;
    } finally {
      if (src) { try { src.release(); } catch (_) {} }
      if (file) { try { fs.closeSync(file); } catch (_) {} }
    }
  }

  // ★ closePhoto：关闭相册评分浮层 → 返回实时相机取景
  private closePhoto(): void {
    if (this.starResultVisible) this.closeStarResult();
    this.photoVisible = false;
    this.photoPm = null;
    this.photoCleanPm = null;
    this.photoFaces = [];
    this.photoSelIdx = -1;
    this.photoSelPm = null;
    this.photoSelScore = -1;
    this.photoSelGender = -1;
    this.photoSelAge = -1;
    this.photoComps = [-1, -1, -1, -1, -1, -1, -1];
  }

  // ★ photoScale：照片像素 → 展示区域 vp 的等比缩放系数（Contain 布局）
  private photoScale(): number {
    if (this.photoW <= 0 || this.photoH <= 0 || this.photoAreaW <= 0 || this.photoAreaH <= 0) return 0;
    return Math.min(this.photoAreaW / this.photoW, this.photoAreaH / this.photoH);
  }

  private photoOffX(): number {
    const s = this.photoScale();
    return (this.photoAreaW - this.photoW * s) / 2;
  }

  private photoOffY(): number {
    const s = this.photoScale();
    return (this.photoAreaH - this.photoH * s) / 2;
  }

  // ★ photoFaceToScreen：分析图人脸框 → 展示区域 vp 坐标
  private photoFaceX(f: PhotoFaceInfo): number {
    if (this.anaW <= 0) return 0;
    return this.photoOffX() + f.x * this.photoScale() * (this.photoW / this.anaW);
  }

  private photoFaceY(f: PhotoFaceInfo): number {
    if (this.anaH <= 0) return 0;
    return this.photoOffY() + f.y * this.photoScale() * (this.photoH / this.anaH);
  }

  private photoFaceW(f: PhotoFaceInfo): number {
    if (this.anaW <= 0) return 0;
    return f.w * this.photoScale() * (this.photoW / this.anaW);
  }

  private photoFaceH(f: PhotoFaceInfo): number {
    if (this.anaH <= 0) return 0;
    return f.h * this.photoScale() * (this.photoH / this.anaH);
  }

  private photoColorIdx(tid: number): number {
    for (let i = 0; i < this.photoFaces.length; i++) {
      if (this.photoFaces[i].tid === tid) return i;
    }
    return 0;
  }

  // ★ photoFaceIndex：当前选中人脸序号（0 基；未选中返回 -1）——详情卡关联展示用
  private photoFaceIndex(tid: number): number {
    for (let i = 0; i < this.photoFaces.length; i++) {
      if (this.photoFaces[i].tid === tid) return i;
    }
    return -1;
  }

  // ★ photoGlassesHint：照片整体眼镜提示（任一人脸疑似眼镜/墨镜时给出建议）
  private photoGlassesHint(): string {
    let code = 0;
    for (let i = 0; i < this.photoFaces.length; i++) {
      code = Math.max(code, this.photoFaces[i].glasses);
    }
    if (code === 2) return '检测到疑似墨镜 · 无法准确识别五官，建议摘下眼镜后重试';
    if (code === 1) return '检测到疑似眼镜 · 反光可能影响评分，识别不准建议摘下眼镜重试';
    return '';
  }

  // ★ photoSelGlasses：当前选中人脸的眼镜判定码（0/1/2）
  private photoSelGlasses(): number {
    if (this.photoSelIdx < 0 || this.photoSelIdx >= this.photoFaces.length) return 0;
    return this.photoFaces[this.photoSelIdx].glasses;
  }

  // ★ photoSelectFace：照片人脸选中（按序号；展开三页签详情 + 裁切特写）；
  //   重复点击同一张脸 = 收起详情
  private photoSelectFace(idx: number): void {
    if (this.photoSelIdx === idx) {
      this.photoSelIdx = -1;
      this.photoSelPm = null;
      return;
    }
    if (idx < 0 || idx >= this.photoFaces.length) return;
    const pf = this.photoFaces[idx];
    this.photoSelIdx = idx;
    this.photoTab = 0;
    this.photoSelPm = null;
    // 同步该脸的详情数据（基础类型状态：卡片随切脸实时刷新）
    this.photoSelScore = pf.beauty;
    this.photoSelGender = pf.gender;
    this.photoSelAge = pf.age;
    this.photoComps = pf.comps.slice();
    this.cropFacePreview(pf);
  }

  // ★ cropFacePreview：从展示图裁切人脸区域（外扩 25%）作为详情特写
  private async cropFacePreview(f: PhotoFaceInfo): Promise<void> {
    // ★ 一律从“干净原图”裁切：详情特写不出现任何识别框/连线
    const src = this.photoCleanPm ? this.photoCleanPm : this.photoPm;
    if (!src || this.anaW <= 0) return;
    const k = this.photoW / this.anaW;
    let cx = f.x * k;
    let cy = f.y * k;
    let cw = f.w * k;
    let ch = f.h * k;
    const ex = cw * 0.25;
    const ey = ch * 0.25;
    cx = Math.max(0, cx - ex);
    cy = Math.max(0, cy - ey);
    cw = Math.min(this.photoW - cx, cw + ex * 2);
    ch = Math.min(this.photoH - cy, ch + ey * 2);
    if (cw < 2 || ch < 2) return;
    try {
      const region: image.Region = {
        x: Math.round(cx),
        y: Math.round(cy),
        size: { width: Math.round(cw), height: Math.round(ch) }
      };
      // crop 为原地裁剪：先 clone 一份再裁，避免破坏展示用原图
      const dup = await src.clone();
      await dup.crop(region);
      if (this.photoSelPm) { try { this.photoSelPm.release(); } catch (_) {} }
      this.photoSelPm = dup;
    } catch (e) {
      const err = e as Error;
      console.warn(`[Index] cropFacePreview failed: ${err.message}`);
    }
  }

  // ★ closeResult：关闭结果浮层（保留最近一张缩略图）
  private closeResult(): void {
    this.resultVisible = false;
    if (this.resultPm) this.thumbPm = this.resultPm;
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
        .fontWeight(FontWeight.Medium)
        .fontColor(p.color)
        .width(34)
        .textAlign(TextAlign.Center)
      Slider({ value: p.val, min: 0, max: 100, step: 1, style: SliderStyle.OutSet })
        .layoutWeight(1)
        .selectedColor(p.color)
        .trackColor('rgba(255,255,255,0.20)')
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
        .fontWeight(FontWeight.Medium)
        .fontColor('#FFFFFF')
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
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.78)')
          Text(score.comps[idx] >= 0 ? `${score.comps[idx]}` : '-')
            .fontSize(13)
            .fontWeight(FontWeight.Bold)
            .fontColor('#FFFFFF')
        }
        .padding({ left: 8, right: 8, top: 6, bottom: 6 })
        .borderRadius(10)
        .backgroundColor('rgba(255,255,255,0.10)')
      }, (label: string, idx: number) => `${label}_${idx}`)
    }
    .width('100%')
    .justifyContent(FlexAlign.Center)
  }

  // ★ 结果浮层单图列（大图 + 说明 + 分数）
  @Builder
  CompareImage(pm: image.PixelMap, caption: string, scoreText: string) {
    Column({ space: 6 }) {
      Stack({ alignContent: Alignment.BottomStart }) {
        Image(pm)
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Contain)
          .borderRadius(16)
        Text('AI生成')
          .fontSize(13)
          .fontColor('#FFFFFF')
          .padding({ left: 8, right: 8, top: 3, bottom: 3 })
          .backgroundColor('rgba(0,0,0,0.62)')
          .borderRadius(8)
          .margin(10)
      }
      .width('100%')
      .layoutWeight(1)
      Text(caption)
        .fontSize(12)
        .fontColor('rgba(255,255,255,0.78)')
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
        // 颜值挑战：前后对比
        Text(this.resultScore.total >= 100 ? '评分完成！' :
          (this.resultScore.total >= 0 ? `当前得分 ${this.resultScore.total} 分` : 'AI 美颜完成'))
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
                .fontSize(12)
                .fontColor('#FFFFFF')
                .padding({ left: 12, right: 12, top: 5, bottom: 5 })
                .margin(3)
                .borderRadius(12)
                .backgroundColor('rgba(255,255,255,0.10)')
            }, (pair: string, idx: number) => `${pair}_${idx}`)
          }
          .width('100%')
          .margin({ top: 10 })
        }
        // 主体脸 7 分项提升明细：每项显示 前→后 与 增量（正增量高亮）
        if (this.compDeltas.length > 0) {
          Column({ space: 6 }) {
            Text('主体脸细项提升')
              .fontSize(12)
              .fontColor('rgba(255,255,255,0.78)')
            Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Center }) {
              ForEach(this.compDeltas, (d: CompDelta, idx: number) => {
                Row({ space: 5 }) {
                  Text(d.label)
                    .fontSize(12)
                    .fontColor('rgba(255,255,255,0.78)')
                  Text(`${d.before >= 0 ? d.before : '-'}→${d.after >= 0 ? d.after : '-'}`)
                    .fontSize(12)
                    .fontColor('#FFFFFF')
                  Text(d.delta > 0 ? `+${d.delta}` : `${d.delta}`)
                    .fontSize(12)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(d.delta > 0 ? '#00EBB2' :
                      (d.delta < 0 ? '#FF7A7A' : 'rgba(255,255,255,0.78)'))
                }
                .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                .margin(3)
                .borderRadius(10)
                .backgroundColor('rgba(255,255,255,0.10)')
              }, (d: CompDelta, idx: number) => `${d.label}_${idx}_${d.before}_${d.after}`)
            }
            .width('100%')
          }
          .width('100%')
          .margin({ top: 8 })
        }
      } else {
        // 颜值 / 美颜：大图 + 大分数
        Text(this.mode === 0 ? '颜值评分结果' : 'AI 美颜完成')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor('rgba(255,255,255,0.85)')
        // 美颜结果卡：显示本次美颜参数（"美颜过后屏幕显示美颜信息"）
        if (this.mode === 1) {
          Text(this.beautyInfo())
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.78)')
            .margin({ top: 4 })
        }
        if (this.resultPm) {
          Stack({ alignContent: Alignment.BottomStart }) {
            Image(this.resultPm)
              .width('100%')
              .height('100%')
              .objectFit(ImageFit.Contain)
              .borderRadius(20)
            Text('AI生成')
              .fontSize(14)
              .fontColor('#FFFFFF')
              .padding({ left: 9, right: 9, top: 4, bottom: 4 })
              .backgroundColor('rgba(0,0,0,0.62)')
              .borderRadius(8)
              .margin(12)
          }
          .width('100%')
          .layoutWeight(1)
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

      // 底部操作：完成 / 重拍（应用不提供 AI 生成图片的保存/导出）
      Row({ space: 14 }) {
        Text('完成')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor('#1A1A1A')
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
          .padding({ top: 12, bottom: 12 })
          .borderRadius(24)
          .backgroundColor('#FFFFFF')
          .onClick(() => { this.closeResult(); })
        Text('重拍')
          .fontSize(15)
          .fontColor('#FFFFFF')
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
          .padding({ top: 11, bottom: 11 })
          .borderRadius(24)
          .border({ width: 1, color: 'rgba(255,255,255,0.20)' })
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

  // ★ 相似明星结果浮层：当前人脸 vs 最相似明星经典照 + 相似度 + TopN 排行
  @Builder
  StarOverlay() {
    // 背景遮罩（随入场动画淡入）
    Column()
      .width('100%')
      .height('100%')
      .backgroundColor('rgba(0,0,0,0.94)')
      .opacity(this.starBgOpacity)
      .hitTestBehavior(HitTestMode.Block)

    Column({ space: 10 }) {
      Text('你最像哪位明星')
        .fontSize(17)
        .fontWeight(FontWeight.Bold)
        .fontColor('#FFFFFF')

      // ★ 双结果切换：无边框文字 + 底部滑动指示线（点按/左右滑动内容均可）
      Column({ space: 5 }) {
        Row() {
          Text('当前造型')
            .fontSize(14)
            .fontWeight(this.starTab === 0 ? FontWeight.Bold : FontWeight.Medium)
            .fontColor(this.starTab === 0 ? '#FF8FB1' : 'rgba(255,255,255,0.62)')
            .layoutWeight(1)
            .height(30)
            .textAlign(TextAlign.Center)
            .animation({ duration: 220, curve: Curve.EaseOut })
            .onClick(() => { this.switchStarTab(0); })
          Text('人脸相似')
            .fontSize(14)
            .fontWeight(this.starTab === 1 ? FontWeight.Bold : FontWeight.Medium)
            .fontColor(this.starTab === 1 ? '#FF8FB1' : 'rgba(255,255,255,0.62)')
            .layoutWeight(1)
            .height(30)
            .textAlign(TextAlign.Center)
            .animation({ duration: 220, curve: Curve.EaseOut })
            .onClick(() => { this.switchStarTab(1); })
        }
        .width('100%')

        Stack({ alignContent: Alignment.Start }) {
          Row() {
            Column()
              .width(26)
              .height(2)
              .borderRadius(1)
              .backgroundColor('#FF6B8A')
              .shadow({
                radius: this.starTabGlow ? 12 : 4,
                color: this.starTabGlow ? 'rgba(255,140,175,0.95)' : 'rgba(255,107,138,0.45)'
              })
          }
          .width('50%')
          .justifyContent(FlexAlign.Center)
          .translate({ x: this.starTab === 0 ? '0%' : '100%' })
          .animation({ duration: 240, curve: Curve.Friction })
        }
        .width('100%')
        .height(2)
      }
      .width('100%')

      // ★ 固定区：两张对比图 + 总分，不随下方内容滚动
      Column({ space: 12 }) {
          // 双图对比：我 vs 当前选中的明星
          Row({ space: 12 }) {
            Column({ space: 7 }) {
              Stack({ alignContent: Alignment.Center }) {
                Column()
                  .width('100%').height('100%')
                  .borderRadius(16)
                  .backgroundColor('rgba(255,255,255,0.10)')
                if (this.starFacePm) {
                  Image(this.starFacePm)
                    .width('100%').height('100%')
                    .objectFit(ImageFit.Contain)
                    .borderRadius(16)
                    .syncLoad(true)
                    .draggable(false)
                }
              }
              .width('100%')
              .layoutWeight(1)
              .borderRadius(16)
              .clip(true)
              .border({ width: 1, color: 'rgba(255,255,255,0.20)' })
              Text(this.starFaceCaption())
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor('rgba(255,255,255,0.88)')
            }
            .layoutWeight(1)
            .height('100%')

            Column({ space: 7 }) {
              Stack({ alignContent: Alignment.Center }) {
                Column()
                  .width('100%').height('100%')
                  .borderRadius(16)
                  .backgroundColor('rgba(255,255,255,0.10)')
                if (this.starPhotoPm) {
                  Image(this.starPhotoPm)
                    .width('100%').height('100%')
                    .objectFit(ImageFit.Cover)
                    .borderRadius(16)
                    .syncLoad(true)
                    .draggable(false)
                } else if (this.starPhotoLoading) {
                  Column({ space: 6 }) {
                    LoadingProgress()
                      .width(28)
                      .height(28)
                      .color('#FF8FB1')
                    Text('照片加载中…')
                      .fontSize(12)
                      .fontColor('rgba(255,255,255,0.78)')
                  }
                  .justifyContent(FlexAlign.Center)
                  .alignItems(HorizontalAlign.Center)
                } else {
                  Text('暂无照片')
                    .fontSize(12)
                    .fontColor('rgba(255,255,255,0.78)')
                }
              }
              .width('100%')
              .layoutWeight(1)
              .borderRadius(16)
              .clip(true)
              .border({ width: 1, color: 'rgba(242,84,125,0.55)' })
              Text(this.starTopName !== '' ? this.starTopName : '暂无匹配')
                .fontSize(14)
                .fontWeight(FontWeight.Bold)
                .fontColor('#FFFFFF')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .layoutWeight(1)
            .height('100%')
          }
          .width('100%')
          .height(260)
          .alignItems(VerticalAlign.Center)
          .scale({ x: this.starCardScale, y: this.starCardScale })

          if (this.starTopSim >= 0) {
            Row() {
              Text(this.starTopSim.toFixed(2))
                .fontSize(44)
                .fontWeight(FontWeight.Bold)
                .fontColor('#FFD54F')
              Text('%')
                .fontSize(17)
                .fontColor('#FFD54F')
                .margin({ left: 2, bottom: 8 })
              Text('相似度')
                .fontSize(12)
                .fontColor('rgba(255,255,255,0.78)')
                .margin({ left: 8, bottom: 10 })
              Blank()
              Text(this.starTopMeta)
                .fontSize(12)
                .fontColor('rgba(255,255,255,0.78)')
                .margin({ bottom: 10 })
            }
            .width('100%')
            .alignItems(VerticalAlign.Bottom)
          }
      }
      .width('100%')

      // ★ 滚动区：分项详情 + 排行榜（上方两张照片保持不动）
      Scroll() {
        Column({ space: 12 }) {

          // 相似数据详情：分项进度条 + 余弦
          if (this.starHits.length > 0) {
            Column({ space: 6 }) {
              Row() {
                Text(this.starTab === 1 ? '五官相似度（辅助参考）' : '造型相似数据')
                  .fontSize(12)
                  .fontWeight(FontWeight.Medium)
                  .fontColor('#FFFFFF')
                Blank()
                Text(this.starSelectedCos() >= 0 ?
                  `余弦 ${this.starSelectedCos().toFixed(3)}` : '余弦 -')
                  .fontSize(12)
                  .fontColor('rgba(255,255,255,0.78)')
              }
              .width('100%')
              ForEach(this.starSelectedParts(), (p: StarPart, idx: number) => {
                Row({ space: 8 }) {
                  Text(p.label)
                    .fontSize(12)
                    .fontWeight(this.starPartIsTop3(p) ? FontWeight.Bold : FontWeight.Regular)
                    .fontColor(this.starPartIsTop3(p) ? this.starPartColor(idx) :
                      'rgba(255,255,255,0.78)')
                    .width(34)
                  Progress({ value: p.sim >= 0 ? p.sim : 0, total: 100,
                    type: ProgressType.Linear })
                    .layoutWeight(1)
                    .color(this.starPartColor(idx))
                    .backgroundColor('rgba(255,255,255,0.10)')
                  Text(p.sim >= 0 ? `${p.sim}` : '-')
                    .fontSize(12)
                    .fontWeight(this.starPartIsTop3(p) ? FontWeight.Bold : FontWeight.Regular)
                    .fontColor(this.starPartIsTop3(p) ? this.starPartColor(idx) : '#FFFFFF')
                    .width(24)
                    .textAlign(TextAlign.End)
                }
                .width('100%')
                .height(20)
                .alignItems(VerticalAlign.Center)
              }, (p: StarPart, idx: number) => `${p.label}_${idx}_${p.sim}`)
            }
            .width('100%')
            .padding(10)
            .borderRadius(14)
            .backgroundColor('rgba(255,255,255,0.10)')
          }

          // 排行榜：点击任意一条切换当前查看的明星与详情
          if (this.starHits.length > 0) {
            Column({ space: 6 }) {
              Text('相似排行榜 · 点击切换查看')
                .fontSize(12)
                .fontColor('rgba(255,255,255,0.78)')
                .width('100%')
              ForEach(this.starHits, (hit: StarHit, idx: number) => {
                Row({ space: 10 }) {
                  Column()
                    .width(3)
                    .height(18)
                    .borderRadius(2)
                    .backgroundColor(idx === this.starSelIdx ? '#FF6B8A' : 'rgba(0,0,0,0)')
                  Text(`${idx + 1}`)
                    .fontSize(12)
                    .fontColor(idx === this.starSelIdx ? '#FF8FB1' : 'rgba(255,255,255,0.78)')
                    .width(22)
                    .textAlign(TextAlign.Center)
                  Text(hit.name)
                    .fontSize(13)
                    .fontColor('#FFFFFF')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                  Text(`${hit.sim.toFixed(2)}%`)
                    .fontSize(13)
                    .fontWeight(idx === this.starSelIdx ? FontWeight.Medium : FontWeight.Regular)
                    .fontColor(idx === this.starSelIdx ? '#FFFFFF' : 'rgba(255,255,255,0.78)')
                }
                .width('100%')
                .padding({ left: 6, right: 12, top: 8, bottom: 8 })
                .borderRadius(10)
                .backgroundColor(idx === this.starSelIdx ?
                  'rgba(255,255,255,0.10)' : 'rgba(0,0,0,0)')
                .onClick(() => { this.selectStar(idx); })
              }, (hit: StarHit, idx: number) => `${hit.name}_${idx}_${hit.sim}`)
            }
            .width('100%')
          }

          if (this.starHits.length === 0) {
            Text(this.starReady ? '未找到相似明星' : '明星库未就绪 · 请先更新明星数据库')
              .fontSize(13)
              .fontColor('#FFC857')
          }
        }
        .width('100%')
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .translate({ x: this.starPageDx })
      .opacity(this.starPageOpacity)
      .gesture(
        PanGesture({ direction: PanDirection.Horizontal, distance: 18 })
          .onActionEnd((e: GestureEvent) => {
            if (e.offsetX < -40) this.switchStarTab(this.starTab + 1);
            else if (e.offsetX > 40) this.switchStarTab(this.starTab - 1);
          })
      )

      if (this.starUpdateStatus !== '') {
        Text(this.starUpdateStatus)
          .fontSize(12)
          .fontColor(this.starUpdatePending ? '#FFC857' : 'rgba(255,255,255,0.80)')
          .width('100%')
          .textAlign(TextAlign.Center)
          .maxLines(2)
      }

      Row({ space: 10 }) {
        // 相册路径：返回照片详情页（不重开图库）；相机路径：关闭结果回到取景
        Text(this.starFromPhoto ? '返回照片' : '返回相机')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
          .layoutWeight(1)
          .height(44)
          .textAlign(TextAlign.Center)
          .borderRadius(24)
          .backgroundColor('rgba(0,0,0,0)')
          .border({ width: 1, color: 'rgba(255,255,255,0.20)' })
          .onClick(() => { this.closeStarResult(); })
        if (this.starUpdating) {
          Row({ space: 8 }) {
            LoadingProgress()
              .width(18)
              .height(18)
              .color('#FF8FB1')
            Text('更新中…')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor('#FF8FB1')
          }
          .layoutWeight(1)
          .height(44)
          .justifyContent(FlexAlign.Center)
          .borderRadius(24)
          .backgroundColor('rgba(0,0,0,0)')
          .border({ width: 1, color: 'rgba(255,143,177,0.85)' })
        } else {
          Text('更新明星')
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor('#FF8FB1')
            .layoutWeight(1)
            .height(44)
            .textAlign(TextAlign.Center)
            .borderRadius(24)
            .backgroundColor('rgba(0,0,0,0)')
            .border({ width: 1, color: 'rgba(255,143,177,0.85)' })
            .onClick(() => {
              this.updateStarDb(false, true);
            })
        }
      }
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.topInset + 16, bottom: this.bottomInset + 16, left: 18, right: 18 })
    .justifyContent(FlexAlign.Center)
    .opacity(this.starFxOpacity)
    .scale({ x: this.starFxScale, y: this.starFxScale })
    .rotate({ x: 0, y: this.starFxRotY !== 0 ? 1 : 0,
      z: this.starFxRotY !== 0 ? 0 : 1,
      angle: this.starFxRotY !== 0 ? this.starFxRotY : this.starFxRotZ,
      centerX: '50%', centerY: '45%', perspective: 900 })
    .translate({ x: this.starFxX, y: this.starFxY })
    .hitTestBehavior(HitTestMode.Default)

    // 闪白过场（仅部分动画）
    if (this.starFlash > 0) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#FFFFFF')
        .opacity(this.starFlash)
        .hitTestBehavior(HitTestMode.None)
    }
  }

  // ★ 相册照片详情卡（与实时详情卡同款三页签：7 维评分 / AI 气质 / AI 心情）
  @Builder
  PhotoDetailCard() {
    Column({ space: 5 }) {
      // 顶部：人脸特写（照片裁切）+ 总分/性别年龄
      Row({ space: 10 }) {
        Stack({ alignContent: Alignment.Center }) {
          Column()
            .width('100%')
            .height('100%')
            .borderRadius(10)
            .backgroundColor('rgba(255,255,255,0.10)')
          if (this.photoSelPm) {
            Image(this.photoSelPm)
              .width('100%')
              .height('100%')
              .objectFit(ImageFit.Contain)
              .syncLoad(true)
              .draggable(false)
          }
        }
        .width(72)
        .height(96)
        .borderRadius(10)
        .clip(true)
        Column({ space: 3 }) {
          Row() {
            Text(this.photoSelScore >= 0 ? `${this.photoSelScore}` : '-')
              .fontSize(26)
              .fontWeight(FontWeight.Bold)
              .fontColor(FACE_PALETTE[this.photoSelIdx >= 0 ? this.photoSelIdx % FACE_PALETTE.length : 0])
            Text('分')
              .fontSize(12)
              .fontColor('rgba(255,255,255,0.78)')
              .margin({ left: 2, bottom: 4 })
          }
          .alignItems(VerticalAlign.Bottom)
          Text(this.photoSelGender === 0 ? '女' : (this.photoSelGender === 1 ? '男' : '人脸'))
            .fontSize(12)
            .fontColor('#FFFFFF')
          if (this.photoSelAge >= 0) {
            Text(`${this.photoSelAge}岁`)
              .fontSize(12)
              .fontColor('rgba(255,255,255,0.82)')
          }
          Text(this.photoSelIdx >= 0 ?
            `人脸 ${this.photoSelIdx + 1}/${this.photoFaces.length} · 照片评分` : '照片评分')
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.78)')
            .maxLines(1)
            .margin({ top: 2 })
          if (this.photoSelGlasses() > 0) {
            Text(this.photoSelGlasses() === 2 ? '疑似墨镜 · 建议摘下后重试' : '疑似眼镜 · 识别可能不准')
              .fontSize(12)
              .fontColor('#FFD750')
              .maxLines(1)
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Column({ space: 4 }) {
          Text('相似明星')
            .fontSize(13)
            .fontWeight(FontWeight.Bold)
            .fontColor('#FFFFFF')
            .padding({ left: 15, right: 15, top: 8, bottom: 8 })
            .borderRadius(17)
            .linearGradient({ angle: 135, colors: [['#FF6B8A', 0.0], ['#9B8CFF', 1.0]] })
            .shadow({ radius: 10, color: 'rgba(242,84,125,0.5)', offsetY: 3 })
            .onClick(() => { this.runStarFromPhoto(); })
          Text('AI 撞脸')
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.78)')
        }
        .width(88)
        .height(96)
        .justifyContent(FlexAlign.Center)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // 分段切换：7 维评分 / AI 气质 / AI 心情
      Row() {
        Text('7 维评分')
          .layoutWeight(1)
          .height(26)
          .textAlign(TextAlign.Center)
          .fontSize(12)
          .fontWeight(this.photoTab === 0 ? FontWeight.Bold : FontWeight.Regular)
          .fontColor(this.photoTab === 0 ? '#101010' : 'rgba(255,255,255,0.78)')
          .borderRadius(13)
          .backgroundColor(this.photoTab === 0 ? '#FFFFFF' : 'rgba(255,255,255,0)')
          .onClick(() => { this.photoTab = 0; })
        Text('AI 气质')
          .layoutWeight(1)
          .height(26)
          .textAlign(TextAlign.Center)
          .fontSize(12)
          .fontWeight(this.photoTab === 1 ? FontWeight.Bold : FontWeight.Regular)
          .fontColor(this.photoTab === 1 ? '#101010' : 'rgba(255,255,255,0.78)')
          .borderRadius(13)
          .backgroundColor(this.photoTab === 1 ? '#FFFFFF' : 'rgba(255,255,255,0)')
          .onClick(() => { this.photoTab = 1; })
        Text('AI 心情')
          .layoutWeight(1)
          .height(26)
          .textAlign(TextAlign.Center)
          .fontSize(12)
          .fontWeight(this.photoTab === 2 ? FontWeight.Bold : FontWeight.Regular)
          .fontColor(this.photoTab === 2 ? '#101010' : 'rgba(255,255,255,0.78)')
          .borderRadius(13)
          .backgroundColor(this.photoTab === 2 ? '#FFFFFF' : 'rgba(255,255,255,0)')
          .onClick(() => { this.photoTab = 2; })
      }
      .width('100%')
      .padding(3)
      .borderRadius(16)
      .backgroundColor('rgba(255,255,255,0.10)')
      .border({ width: 1, color: 'rgba(255,255,255,0.20)' })

      // 三页叠放：切换只改透明度/位移，卡片高度不跳动
      Stack({ alignContent: Alignment.TopStart }) {
        // 页 1：7 维评分
        Column() {
          ForEach(COMP_LABELS, (label: string, idx: number) => {
            Row({ space: 7 }) {
              Text(label)
                .fontSize(12)
                .fontColor('rgba(255,255,255,0.82)')
                .width(26)
              Stack({ alignContent: Alignment.Start }) {
                Column()
                  .width('100%')
                  .height(4)
                  .borderRadius(2)
                  .backgroundColor('rgba(255,255,255,0.10)')
                Column()
                  .width(this.photoComps[idx] >= 0 ? `${this.photoComps[idx]}%` : '0%')
                  .height(4)
                  .borderRadius(2)
                  .backgroundColor(COMP_BAR_COLORS[idx % COMP_BAR_COLORS.length])
              }
              .layoutWeight(1)
              Text(this.photoComps[idx] >= 0 ? `${this.photoComps[idx]}` : '-')
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor('#FFFFFF')
                .width(22)
                .textAlign(TextAlign.End)
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }, (label: string, idx: number) => `p_${label}_${idx}_${this.photoComps[idx]}`)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.SpaceBetween)
        .opacity(this.photoTab === 0 ? 1 : 0)
        .translate({ x: this.photoTab === 0 ? 0 : -8 })
        .hitTestBehavior(this.photoTab === 0 ? HitTestMode.Default : HitTestMode.None)

        // 页 2：AI 气质
        Column({ space: 4 }) {
          ForEach(this.traitsOfComps(this.photoComps, -1), (t: TraitScore, idx: number) => {
            Row({ space: 6 }) {
              Text(t.label)
                .fontSize(12)
                .fontColor('rgba(255,255,255,0.80)')
                .width(62)
              Stack({ alignContent: Alignment.Start }) {
                Column()
                  .width('100%')
                  .height(3)
                  .borderRadius(2)
                  .backgroundColor('rgba(255,255,255,0.10)')
                Column()
                  .width(`${t.value}%`)
                  .height(3)
                  .borderRadius(2)
                  .backgroundColor(this.traitColor(t.value))
              }
              .layoutWeight(1)
              Text(this.traitLevel(t.value))
                .fontSize(12)
                .fontColor(this.traitColor(t.value))
                .width(34)
              Text(`${t.value}`)
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor('#FFFFFF')
                .width(20)
                .textAlign(TextAlign.End)
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }, (t: TraitScore, idx: number) => `p_${t.label}_${idx}_${t.value}`)
          Text(this.traitSummary(this.traitsOfComps(this.photoComps, -1)))
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.90)')
            .width('100%')
            .maxLines(1)
          Text(this.traitAdvice(this.traitsOfComps(this.photoComps, -1)))
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.78)')
            .lineHeight(13)
            .maxLines(2)
            .width('100%')
          Text('AI 生成 · 娱乐参考 · 非心理测评')
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.78)')
            .width('100%')
        }
        .width('100%')
        .opacity(this.photoTab === 1 ? 1 : 0)
        .translate({ x: this.photoTab === 1 ? 0 : -8 })
        .hitTestBehavior(this.photoTab === 1 ? HitTestMode.Default : HitTestMode.None)

        // 页 3：AI 心情
        Column({ space: 4 }) {
          ForEach(this.moodsOfComps(this.photoComps, -1, -1), (m: TraitScore, idx: number) => {
            Row({ space: 6 }) {
              Text(m.label)
                .fontSize(12)
                .fontColor('rgba(255,255,255,0.80)')
                .width(46)
              Stack({ alignContent: Alignment.Start }) {
                Column()
                  .width('100%')
                  .height(3)
                  .borderRadius(2)
                  .backgroundColor('rgba(255,255,255,0.10)')
                Column()
                  .width(`${m.value}%`)
                  .height(3)
                  .borderRadius(2)
                  .backgroundColor(this.traitColor(m.value))
              }
              .layoutWeight(1)
              Text(this.traitLevel(m.value))
                .fontSize(12)
                .fontColor(this.traitColor(m.value))
                .width(34)
              Text(`${m.value}`)
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor('#FFFFFF')
                .width(20)
                .textAlign(TextAlign.End)
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }, (m: TraitScore, idx: number) => `p_${m.label}_${idx}_${m.value}`)
          Text(this.moodHeadline(this.moodsOfComps(this.photoComps, -1, -1)))
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor('rgba(255,255,255,0.92)')
            .width('100%')
            .maxLines(1)
          Text(this.moodAdvice(this.moodsOfComps(this.photoComps, -1, -1)))
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.78)')
            .lineHeight(13)
            .maxLines(2)
            .width('100%')
          Text('AI 生成 · 娱乐参考 · 非心理测评')
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.78)')
            .width('100%')
        }
        .width('100%')
        .opacity(this.photoTab === 2 ? 1 : 0)
        .translate({ x: this.photoTab === 2 ? 0 : -8 })
        .hitTestBehavior(this.photoTab === 2 ? HitTestMode.Default : HitTestMode.None)
      }
      .width('100%')
      .height(150)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 10 })
    .borderRadius(16)
    .backgroundColor('rgba(16,16,18,0.94)')
    .border({ width: 1, color: FACE_PALETTE[this.photoSelIdx >= 0 ? this.photoSelIdx % FACE_PALETTE.length : 0] })
    .hitTestBehavior(HitTestMode.Default)
  }

  // ★ 相册评分浮层：照片 + 人脸框/分数胶囊（可点击展开详情）+ 返回相机/重新选择
  @Builder
  PhotoScoreOverlay() {
    Column()
      .width('100%')
      .height('100%')
      .backgroundColor('rgba(0,0,0,0.94)')
      .hitTestBehavior(HitTestMode.Block)

    Column() {
      // 顶栏：标题 + 返回相机
      Row() {
        Text('相册照片评分')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor('rgba(255,255,255,0.88)')
        Blank()
        Text('返回相机 ›')
          .fontSize(13)
          .fontColor('rgba(255,255,255,0.78)')
          .padding({ left: 10, right: 2, top: 6, bottom: 6 })
          .onClick(() => { this.closePhoto(); })
      }
      .width('100%')

      // ★ 眼镜/墨镜提示条：眼睛被遮挡会影响识别与评分
      if (this.photoGlassesHint() !== '') {
        Text(this.photoGlassesHint())
          .fontSize(12)
          .fontColor('#FFD750')
          .width('100%')
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .margin({ top: 6 })
          .borderRadius(10)
          .backgroundColor('rgba(255,215,80,0.12)')
          .border({ width: 1, color: 'rgba(255,215,80,0.35)' })
      }

      // 照片区：原图 + 人脸框 + 分数胶囊（点框/胶囊切换详情）
      Stack() {
        if (this.photoPm) {
          Image(this.photoPm)
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Contain)
            .draggable(false)
        }
        // ① 人脸框（选中实线 / 未选中虚线；点击切换详情）
        ForEach(this.photoFaces, (f: PhotoFaceInfo, idx: number) => {
          Column()
            .position({ x: this.photoFaceX(f), y: this.photoFaceY(f) })
            .width(this.photoFaceW(f) > 0 ? this.photoFaceW(f) : 0)
            .height(this.photoFaceH(f) > 0 ? this.photoFaceH(f) : 0)
            .backgroundColor('rgba(0,0,0,0.01)')
            .borderRadius(12)
            .border({
              width: this.photoSelIdx === idx ? 2 : 1.2,
              color: this.photoSelIdx === idx ? FACE_PALETTE[idx % FACE_PALETTE.length] : 'rgba(255,255,255,0.20)',
              style: this.photoSelIdx === idx ? BorderStyle.Solid : BorderStyle.Dashed
            })
            .onClick(() => { this.photoSelectFace(idx); })
        }, (f: PhotoFaceInfo, idx: number) => `pbox_${idx}_${Math.round(this.photoFaceX(f))}_${Math.round(this.photoFaceY(f))}_${this.photoSelIdx === idx}`)
        // ② 分数胶囊（锚定人脸框上方）
        ForEach(this.photoFaces, (f: PhotoFaceInfo, idx: number) => {
          Row({ space: 4 }) {
            Column()
              .width(6).height(6)
              .borderRadius(3)
              .backgroundColor(this.photoSelIdx === idx ? '#101010' : FACE_PALETTE[idx % FACE_PALETTE.length])
            Text() {
              Span(f.beauty >= 0 ? `${f.beauty}` : '-')
                .fontSize(15)
                .fontWeight(FontWeight.Bold)
                .fontColor(this.photoSelIdx === idx ? '#101010' : '#FFFFFF')
              Span(`分·${f.gender === 0 ? '女' : (f.gender === 1 ? '男' : '')}${f.age >= 0 ? `${f.age}岁` : ''}${f.glasses === 2 ? '·墨镜?' : (f.glasses === 1 ? '·眼镜?' : '')}`)
                .fontSize(12)
                .fontColor(this.photoSelIdx === idx ? 'rgba(16,16,16,0.85)' : 'rgba(255,255,255,0.88)')
            }
            .maxLines(1)
          }
          .alignItems(VerticalAlign.Center)
          .padding({ left: 8, right: 10, top: 4, bottom: 4 })
          .borderRadius(12)
          .backgroundColor(this.photoSelIdx === idx ? FACE_PALETTE[idx % FACE_PALETTE.length] : 'rgba(10,10,10,0.68)')
          .backdropBlur(8)
          .border({ width: 1, color: FACE_PALETTE[idx % FACE_PALETTE.length] })
          .position({
            x: Math.max(2, this.photoFaceX(f)),
            y: Math.max(2, this.photoFaceY(f) - 32)
          })
          .onClick(() => { this.photoSelectFace(idx); })
        }, (f: PhotoFaceInfo, idx: number) => `plab_${idx}_${Math.round(this.photoFaceY(f))}_${f.beauty}_${this.photoSelIdx === idx}`)
      }
      .width('100%')
      .layoutWeight(1)
      .margin({ top: 8 })
      .onAreaChange((o: Area, n: Area) => {
        this.photoAreaW = this.areaLen(n.width);
        this.photoAreaH = this.areaLen(n.height);
      })

      // 选中人脸的详情卡（三页签；直接读 @State，切脸即刷新）
      if (this.photoSelIdx >= 0) {
        this.PhotoDetailCard()
      }

      // 底部操作：返回相机（回到实时取景）/ 重新选择照片
      Row({ space: 14 }) {
        Text('返回相机')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor('#1A1A1A')
          .layoutWeight(1)
          .height(44)
          .textAlign(TextAlign.Center)
          .borderRadius(24)
          .backgroundColor('#FFFFFF')
          .onClick(() => { this.closePhoto(); })
        Text('重新选择')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
          .layoutWeight(1)
          .height(44)
          .textAlign(TextAlign.Center)
          .borderRadius(24)
          .backgroundColor('rgba(0,0,0,0)')
          .border({ width: 1, color: 'rgba(255,255,255,0.20)' })
          .onClick(() => {
            this.closePhoto();
            this.pickPhotoFromGallery();
          })
      }
      .width('100%')
      .margin({ top: 10 })
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.topInset + 12, bottom: this.bottomInset + 12, left: 14, right: 14 })
    .hitTestBehavior(HitTestMode.Default)

    // 评分处理中轻提示
    if (this.photoBusy) {
      Text('照片评分中…')
        .fontSize(13)
        .fontColor('#FFFFFF')
        .padding({ left: 18, right: 18, top: 10, bottom: 10 })
        .borderRadius(16)
        .backgroundColor('rgba(20,22,30,0.85)')
        .border({ width: 1, color: 'rgba(120,230,255,0.28)' })
        .position({ x: '50%', y: '50%' })
        .translate({ x: '-50%', y: '-50%' })
    }
  }

  // ★ 处理中浮层（毛玻璃卡片）
  @Builder
  ProcessingOverlay() {
    Stack({ alignContent: Alignment.Center }) {
      // 底色
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0,0,0,0.66)')
      // 科技感动效：上升光幕 + 随机特效 + 百分比 + 进度条
      BeautyProgressEffect()
      // 任务文案（放在百分比下方）
      Column({ space: 6 }) {
        Text(this.processText)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
        if (this.processDetail !== '') {
          Text(this.processDetail)
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.78)')
            .textAlign(TextAlign.Center)
            .maxLines(2)
        }
      }
      .padding({ left: 28, right: 28, top: 16, bottom: 18 })
      .borderRadius(20)
      .backgroundColor('rgba(20,22,30,0.55)')
      .backdropBlur(18)
      .border({ width: 1, color: 'rgba(120,230,255,0.28)' })
      .position({ x: '50%', y: '68%' })
      .translate({ x: '-50%' })
    }
    .width('100%')
    .height('100%')
    .hitTestBehavior(HitTestMode.Block)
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
            this.selectFace(f.tid);
          })
      }, (f: LiveFace) => `box_${f.tid}_${Math.round(f.boxX)}_${Math.round(f.boxY)}_${Math.round(f.boxW)}_${this.selectedTid === f.tid}`)
      // ② 标签 + 分项卡（渲染在后 → 覆盖热区上层，标签/卡片自身可点）
      //   ★ 多脸降噪：未选中的脸只显示一个"分数小胶囊"，不再铺开年龄/瞳距
      //     信息条（多人场景会大面积遮挡画面）；完整信息只在点击选中后展示。
      ForEach(this.liveFaces, (f: LiveFace) => {
        Column({ space: 6 }) {
          if (this.selectedTid !== f.tid) {
            // 未选中：信息框单行——「70分 · 男22岁 · 距22cm · 瞳距66mm」，
            //   用 Span 拼成一段文字并限宽，保证永不溢出胶囊底色。
            Row({ space: 4 }) {
              Column()
                .width(6).height(6)
                .borderRadius(3)
                .backgroundColor(FACE_PALETTE[f.colorIdx])
              Text() {
                Span(f.beauty >= 0 ? `${f.beauty}` : '-')
                  .fontSize(16)
                  .fontWeight(FontWeight.Bold)
                  .fontColor('#FFFFFF')
                Span(`分·${f.gender === 0 ? '女' : (f.gender === 1 ? '男' : '')}${f.age >= 0 ? `${f.age}岁` : ''}·距${f.distCm >= 0 ? `${f.distCm}cm` : '--'}·瞳${f.pdMm >= 0 ? `${Math.round(f.pdMm)}mm` : '--'}`)
                  .fontSize(12)
                  .fontColor('rgba(255,255,255,0.88)')
              }
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .constraintSize({ maxWidth: 170 })
            }
            .alignItems(VerticalAlign.Center)
            .padding({ left: 9, right: 11, top: 5, bottom: 5 })
            .borderRadius(13)
            .backgroundColor('rgba(10,10,10,0.62)')
            .backdropBlur(8)
            .border({ width: 1, color: FACE_PALETTE[f.colorIdx] })
            .onClick(() => {
              this.selectFace(f.tid);
            })
          } else {
            // 选中：右侧固定详情页——顶部展示 native 裁切的实时人脸特写
            //（循环刷新，人脸移动也固定捕捉），下方总分/数据/分项
            Column({ space: 5 }) {
              // 顶部一行：左人脸特写 + 右总分/性别年龄。
              // 特写用 ImageFit.Contain（Cover 会按容器比例裁掉额头/下巴），
              // 容器取 3:4 竖版比例贴合人脸裁切框，尽量少留黑边。
              Row({ space: 10 }) {
                Stack({ alignContent: Alignment.Center }) {
                  Column()
                    .width('100%')
                    .height('100%')
                    .borderRadius(10)
                    .backgroundColor('rgba(255,255,255,0.10)')
                  if (this.detailPm) {
                    Image(this.detailPm)
                      .width('100%')
                      .height('100%')
                      .objectFit(ImageFit.Contain)
                      .syncLoad(true)
                      .draggable(false)
                  }
                }
                .width(84)
                .height(112)
                .borderRadius(10)
                .clip(true)
                Column({ space: 3 }) {
                  Row() {
                    Text(f.beauty >= 0 ? `${f.beauty}` : '-')
                      .fontSize(30)
                      .fontWeight(FontWeight.Bold)
                      .fontColor(FACE_PALETTE[f.colorIdx])
                      .maxLines(1)
                    Text('分')
                      .fontSize(12)
                      .fontColor('rgba(255,255,255,0.78)')
                      .margin({ left: 2, bottom: 5 })
                      .maxLines(1)
                  }
                  .alignItems(VerticalAlign.Bottom)
                  Text(f.gender === 0 ? '女' : (f.gender === 1 ? '男' : '人脸'))
                    .fontSize(12)
                    .fontColor('#FFFFFF')
                  if (f.age >= 0) {
                    Text(`${f.age}岁`)
                      .fontSize(12)
                      .fontColor('rgba(255,255,255,0.82)')
                  }
                  Text('实时评分')
                    .fontSize(12)
                    .fontColor('rgba(255,255,255,0.78)')
                    .margin({ top: 2 })
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                Column({ space: 4 }) {
                  Text('相似明星')
                    .fontSize(12)
                    .fontWeight(FontWeight.Bold)
                    .fontColor('#FFFFFF')
                    .padding({ left: 13, right: 13, top: 7, bottom: 7 })
                    .borderRadius(16)
                    .linearGradient({ angle: 135, colors: [['#FF6B8A', 0.0], ['#9B8CFF', 1.0]] })
                    .shadow({ radius: 9, color: 'rgba(242,84,125,0.5)', offsetY: 2 })
                    .onClick(() => { this.runStarFromLive(); })
                  Text('AI 撞脸')
                    .fontSize(12)
                    .fontColor('rgba(255,255,255,0.78)')
                }
                .width(78)
                .height(112)
                .justifyContent(FlexAlign.Center)
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              // 摘要两行：瞳距 / 距镜（第一行）、脸宽 / 瞳距占脸宽比（第二行）。
              // 「比 0.53」这类单字缩写看不懂，这里写全称并补上脸宽。
              Text(`瞳距 ${f.pdMm >= 0 ? Math.round(f.pdMm).toString() + 'mm' : '-'} · 距镜 ${f.distCm >= 0 ? f.distCm.toString() + 'cm' : '-'}`)
                .fontSize(12)
                .fontColor('rgba(255,255,255,0.82)')
                .width('100%')
                .maxLines(1)
              Text(`脸宽 ${this.faceWidthMm(f) >= 0 ? this.faceWidthMm(f).toString() + 'mm' : '-'} · 瞳距占脸宽 ${f.pdRatio >= 0 ? f.pdRatio.toFixed(2) : '-'}`)
                .fontSize(12)
                .fontColor('rgba(255,255,255,0.82)')
                .width('100%')
                .maxLines(1)

              // 分段切换：7 维评分 / AI 气质 / AI 心情（点击切换，轻量过渡）
              // ★ 分段控件：外层浅色胶囊 + 三格等宽，选中格填充白色（深色字）。
              //   等宽保证三项平分整行，视觉比三个散落的按钮更整齐、更耐看。
              Row() {
                Text('7 维评分')
                  .layoutWeight(1)
                  .height(28)
                  .textAlign(TextAlign.Center)
                  .fontSize(12)
                  .fontWeight(this.detailTab === 0 ? FontWeight.Bold : FontWeight.Regular)
                  .fontColor(this.detailTab === 0 ? '#101010' : 'rgba(255,255,255,0.78)')
                  .borderRadius(14)
                  .backgroundColor(this.detailTab === 0 ? '#FFFFFF' : 'rgba(255,255,255,0)')
                  .onClick(() => { this.switchDetailTab(0); })
                Text('AI 气质')
                  .layoutWeight(1)
                  .height(28)
                  .textAlign(TextAlign.Center)
                  .fontSize(12)
                  .fontWeight(this.detailTab === 1 ? FontWeight.Bold : FontWeight.Regular)
                  .fontColor(this.detailTab === 1 ? '#101010' : 'rgba(255,255,255,0.78)')
                  .borderRadius(14)
                  .backgroundColor(this.detailTab === 1 ? '#FFFFFF' : 'rgba(255,255,255,0)')
                  .onClick(() => { this.switchDetailTab(1); })
                Text('AI 心情')
                  .layoutWeight(1)
                  .height(28)
                  .textAlign(TextAlign.Center)
                  .fontSize(12)
                  .fontWeight(this.detailTab === 2 ? FontWeight.Bold : FontWeight.Regular)
                  .fontColor(this.detailTab === 2 ? '#101010' : 'rgba(255,255,255,0.78)')
                  .borderRadius(14)
                  .backgroundColor(this.detailTab === 2 ? '#FFFFFF' : 'rgba(255,255,255,0)')
                  .onClick(() => { this.switchDetailTab(2); })
              }
              .width('100%')
              .padding(3)
              .borderRadius(17)
              .backgroundColor('rgba(255,255,255,0.10)')
              .border({ width: 1, color: 'rgba(255,255,255,0.20)' })
              .margin({ top: 1 })

              // ★ 三个页面叠放（不用 Swiper：Swiper 切换会整页重排 + 抢帧，
              //    在小卡片里明显卡顿）。通过透明度/位移过渡，切换只重绘两块轻量区域。
              //    三页共用同一高度，切换时卡片不跳动、内容也不裁切。
              Stack({ alignContent: Alignment.TopStart }) {
                // 页 1：7 维评分（7 行在固定高度内均分，避免底部空一大块）
                Column() {
                  ForEach(COMP_LABELS, (label: string, idx: number) => {
                    Row({ space: 7 }) {
                      Text(label)
                        .fontSize(12)
                        .fontColor('rgba(255,255,255,0.82)')
                        .width(26)
                      Stack({ alignContent: Alignment.Start }) {
                        Column()
                          .width('100%')
                          .height(4)
                          .borderRadius(2)
                          .backgroundColor('rgba(255,255,255,0.10)')
                        Column()
                          .width(f.comps[idx] >= 0 ? `${f.comps[idx]}%` : '0%')
                          .height(4)
                          .borderRadius(2)
                          .backgroundColor(COMP_BAR_COLORS[idx % COMP_BAR_COLORS.length])
                      }
                      .layoutWeight(1)
                      Text(f.comps[idx] >= 0 ? `${f.comps[idx]}` : '-')
                        .fontSize(12)
                        .fontWeight(FontWeight.Medium)
                        .fontColor('#FFFFFF')
                        .width(22)
                        .textAlign(TextAlign.End)
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)
                  }, (label: string, idx: number) => `${f.tid}_${label}_${idx}_${f.comps[idx]}`)
                }
                .width('100%')
                .height('100%')
                .justifyContent(FlexAlign.SpaceBetween)
                .opacity(this.detailTab === 0 ? 1 : 0)
                .translate({ x: this.detailTab === 0 ? 0 : -8 })
                .hitTestBehavior(this.detailTab === 0 ? HitTestMode.Default : HitTestMode.None)

                // 页 2：AI 气质评估
                Column({ space: 4 }) {
                  ForEach(this.traitsOf(f), (t: TraitScore, idx: number) => {
                    Row({ space: 6 }) {
                      Text(t.label)
                        .fontSize(12)
                        .fontColor('rgba(255,255,255,0.80)')
                        .width(62)
                      Stack({ alignContent: Alignment.Start }) {
                        Column()
                          .width('100%')
                          .height(3)
                          .borderRadius(2)
                          .backgroundColor('rgba(255,255,255,0.10)')
                        Column()
                          .width(`${t.value}%`)
                          .height(3)
                          .borderRadius(2)
                          .backgroundColor(this.traitColor(t.value))
                      }
                      .layoutWeight(1)
                      Text(this.traitLevel(t.value))
                        .fontSize(12)
                        .fontColor(this.traitColor(t.value))
                        .width(34)
                      Text(`${t.value}`)
                        .fontSize(12)
                        .fontWeight(FontWeight.Medium)
                        .fontColor('#FFFFFF')
                        .width(20)
                        .textAlign(TextAlign.End)
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)
                  }, (t: TraitScore, idx: number) => `${f.tid}_${t.label}_${idx}_${t.value}`)
                  Text(this.traitSummary(this.traitsOf(f)))
                    .fontSize(12)
                    .fontColor('rgba(255,255,255,0.90)')
                    .width('100%')
                    .maxLines(1)
                  Text(this.traitAdvice(this.traitsOf(f)))
                    .fontSize(12)
                    .fontColor('rgba(255,255,255,0.78)')
                    .lineHeight(13)
                    .maxLines(2)
                    .width('100%')
                  Text('AI 生成 · 娱乐参考 · 非心理测评')
                    .fontSize(12)
                    .fontColor('rgba(255,255,255,0.78)')
                    .width('100%')
                }
                .width('100%')
                .opacity(this.detailTab === 1 ? 1 : 0)
                .translate({ x: this.detailTab === 1 ? 0 : -8 })
                .hitTestBehavior(this.detailTab === 1 ? HitTestMode.Default : HitTestMode.None)

                // 页 3：AI 心情预判
                Column({ space: 4 }) {
                  ForEach(this.moodsOf(f), (m: TraitScore, idx: number) => {
                    Row({ space: 6 }) {
                      Text(m.label)
                        .fontSize(12)
                        .fontColor('rgba(255,255,255,0.80)')
                        .width(46)
                      Stack({ alignContent: Alignment.Start }) {
                        Column()
                          .width('100%')
                          .height(3)
                          .borderRadius(2)
                          .backgroundColor('rgba(255,255,255,0.10)')
                        Column()
                          .width(`${m.value}%`)
                          .height(3)
                          .borderRadius(2)
                          .backgroundColor(this.traitColor(m.value))
                      }
                      .layoutWeight(1)
                      Text(this.traitLevel(m.value))
                        .fontSize(12)
                        .fontColor(this.traitColor(m.value))
                        .width(34)
                      Text(`${m.value}`)
                        .fontSize(12)
                        .fontWeight(FontWeight.Medium)
                        .fontColor('#FFFFFF')
                        .width(20)
                        .textAlign(TextAlign.End)
                    }
                    .width('100%')
                    .alignItems(VerticalAlign.Center)
                  }, (m: TraitScore, idx: number) => `${f.tid}_${m.label}_${idx}_${m.value}`)
                  Text(this.moodHeadline(this.moodsOf(f)))
                    .fontSize(12)
                    .fontWeight(FontWeight.Medium)
                    .fontColor('rgba(255,255,255,0.92)')
                    .width('100%')
                    .maxLines(1)
                  Text(this.moodAdvice(this.moodsOf(f)))
                    .fontSize(12)
                    .fontColor('rgba(255,255,255,0.78)')
                    .lineHeight(13)
                    .maxLines(2)
                    .width('100%')
                  Text('AI 生成 · 娱乐参考 · 非心理测评')
                    .fontSize(12)
                    .fontColor('rgba(255,255,255,0.78)')
                    .width('100%')
                }
                .width('100%')
                .opacity(this.detailTab === 2 ? 1 : 0)
                .translate({ x: this.detailTab === 2 ? 0 : -8 })
                .hitTestBehavior(this.detailTab === 2 ? HitTestMode.Default : HitTestMode.None)
              }
              .width('100%')
              .height(166)
            }
            .width(320)
            .padding({ left: 12, right: 12, top: 8, bottom: 10 })
            .borderRadius(16)
            .backgroundColor('rgba(10,10,10,0.72)')
            .backdropBlur(16)
            .border({ width: 1, color: FACE_PALETTE[f.colorIdx] })
            // 卡片自身拦截触摸：避免点击卡片（切页签/滑条）继续下传到预览层
            // 触发"点画面收起详情"，造成误关闭。
            // ★ 只能用 Default：Block 会连子节点一起吞掉，页签的 onClick 永远不触发。
            .hitTestBehavior(HitTestMode.Default)
          }
        }
        .alignItems(HorizontalAlign.Start)
        .position({
          x: this.selectedTid === f.tid ? Math.max(8, this.screenW - 336) : f.labelX,
          y: this.selectedTid === f.tid ? this.topInset + 64 : f.labelY
        })
      }, (f: LiveFace) => `${f.tid}_${Math.round(f.labelX)}_${Math.round(f.labelY)}_${f.beauty}_${f.age}_${this.selectedTid === f.tid}`)
    }
    .width('100%')
    .height('100%')
    // ★ 用 None 而不是 Transparent：None 只让"自身"不拦截，子节点（标签/详情卡）
    //   依旧正常响应；而 Transparent 会把事件继续下传给预览层，导致点详情卡里的
    //   页签时预览层的"点画面收起详情"同时触发 → 一按就关掉详情。
    .hitTestBehavior(HitTestMode.None)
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
          // 数字变焦（前置）：预览面按倍率放大，外层 Stack clip 裁掉溢出
          .scale({
            x: this.zoomIsDigital ? this.zoomRatio : 1.0,
            y: this.zoomIsDigital ? this.zoomRatio : 1.0
          })
          .onLoad(() => {
            // ★ 隐私同意前不触碰相机/权限（AGC 审核硬性要求）；
            //   首次同意后由 onPrivacyAgree 手动启动相机链路
            if (!this.privacyConsentDone) return;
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
              this.selectFace(this.selectedTid);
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

      // ②.5 挑战/评分冻结帧：处理期间用点击瞬间的静止帧盖住实时预览，
      //     画面不再随镜头运动，评分对象与所见一致
      if (this.processing && this.freezePm) {
        Image(this.freezePm)
          .width('100%').height('100%')
          .objectFit(ImageFit.Cover)
          .hitTestBehavior(HitTestMode.None)
      }

      // ③ 人脸信息浮层：每脸彩色标签（年龄+颜值），点击展开彩色分项评分卡
      if (this.liveFaces.length > 0 && !this.resultVisible && !this.processing) {
        this.FaceOverlayLayer()
      }

      // ③.4 拍摄建议条：常驻显示"建议距离 45–70cm + 光线/完整性"明确提示，
      //     满足条件变绿，否则琥珀色提醒（按主体脸实时计算）
      if (!this.resultVisible && !this.processing && !this.camDenied) {
        Row({ space: 7 }) {
          SymbolGlyph(this.shootGuideGood() ? $r('sys.symbol.checkmark') :
            $r('sys.symbol.camera'))
            .fontSize(13)
            .fontColor([this.shootGuideGood() ? '#5BE38B' : '#FFC857'])
          Text(this.shootGuideText())
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.94)')
            .maxLines(1)
        }
        .alignItems(VerticalAlign.Center)
        .padding({ left: 12, right: 12, top: 6, bottom: 6 })
        .borderRadius(15)
        .backgroundColor('rgba(12,14,18,0.55)')
        .backdropBlur(12)
        .border({ width: 1, color: this.shootGuideGood() ? 'rgba(91,227,139,0.55)' : 'rgba(255,200,87,0.45)' })
        .position({ x: '50%', y: this.topInset + 12 })
        .translate({ x: '-50%' })
        .hitTestBehavior(HitTestMode.None)
      }

      // ③.5 美颜信息条：美颜模式下顶部常驻显示当前三项强度——
      //     收起滑条面板后仍能看到"美颜已开启、强度多少"，实时效果可对照
      if (this.mode === 1 && !this.resultVisible && !this.processing) {
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.camera_beautify_fill'))
            .fontSize(13)
            .fontColor(['#FFFFFF'])
          Text(this.beautyInfo())
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.92)')
        }
        .alignItems(VerticalAlign.Center)
        .padding({ left: 12, right: 12, top: 6, bottom: 6 })
        .borderRadius(15)
        .backgroundColor('rgba(15,15,15,0.42)')
        .backdropBlur(12)
        .border({ width: 1, color: 'rgba(255,255,255,0.20)' })
        .position({ x: '50%', y: this.topInset + 54 })
        .translate({ x: '-50%' })
        .hitTestBehavior(HitTestMode.None)
      }

      // ④ 底部控制区（透传触摸到预览层，控件自身可点）
      Column({ space: 16 }) {
        // 美颜模式：四项滑条毛玻璃面板（onChange 即改即推，实时美颜每帧生效）；
        // 点击画面收起（beautyPanelOpen），下方胶囊随时展开
        if (this.mode === 1 && this.beautyPanelOpen && !this.resultVisible && !this.processing) {
          Column({ space: 12 }) {
            this.SliderRow({ label: '光滑', val: this.skinSld, color: SLIDER_COLORS[0], onchg: (v: number): void => { this.skinSld = v; this.pushLiveBeauty(); } })
            this.SliderRow({ label: '大眼', val: this.eyeSld, color: SLIDER_COLORS[1], onchg: (v: number): void => { this.eyeSld = v; this.pushLiveBeauty(); } })
            this.SliderRow({ label: '瘦脸', val: this.slimSld, color: SLIDER_COLORS[2], onchg: (v: number): void => { this.slimSld = v; this.pushLiveBeauty(); } })
            // 开关 + 确认同一行：关闭后实时预览立即还原原图
            Row({ space: 10 }) {
              Text('美颜效果')
                .fontSize(13)
                .fontColor('rgba(255,255,255,0.92)')
              Toggle({ type: ToggleType.Switch, isOn: this.beautyEnabled })
                .selectedColor('#FFFFFF')
                .switchPointColor('#1A1A1A')
                .onChange((on: boolean) => {
                  this.beautyEnabled = on;
                  this.pushLiveBeauty();
                })
              Blank()
              Text('确认')
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor('#1A1A1A')
                .padding({ left: 26, right: 26, top: 8, bottom: 8 })
                .borderRadius(18)
                .backgroundColor('#FFFFFF')
                .onClick(() => { this.beautyPanelOpen = false; })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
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
          .backgroundColor('rgba(255,255,255,0.10)')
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
              .backgroundColor('rgba(255,255,255,0.10)')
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
              .backgroundColor('rgba(255,255,255,0.10)')
              .onClick(() => { this.stepZoom(0.5); })
          }
          .alignItems(VerticalAlign.Center)
        }

        // 相似明星：明星库状态 + 更新按钮（从 GitHub 下载加密库，C++ 解密）
        if (this.mode === 3 && !this.starResultVisible && !this.processing) {
          Column({ space: 4 }) {
            Row({ space: 8 }) {
              Text(this.starReady ? `明星库 ${this.starCount} 位` : '明星库未就绪')
                .fontSize(12)
                .fontColor(this.starReady ? 'rgba(255,255,255,0.78)' : '#FFC857')
              if (this.starHasNewDb) {
                Text('有新版本')
                  .fontSize(12)
                  .fontColor('#1A1A1A')
                  .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                  .borderRadius(8)
                  .backgroundColor('#FFB240')
              }
              if (this.starUpdating) {
                Row({ space: 5 }) {
                  LoadingProgress()
                    .width(14)
                    .height(14)
                    .color('#FF8FB1')
                  Text('更新中…')
                    .fontSize(12)
                    .fontColor('#FF8FB1')
                }
                .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                .borderRadius(14)
                .backgroundColor('rgba(255,107,138,0.12)')
              } else {
                Text('更新明星数据库')
                  .fontSize(12)
                  .fontWeight(FontWeight.Medium)
                  .fontColor('#FF8FB1')
                  .padding({ left: 14, right: 14, top: 6, bottom: 6 })
                  .borderRadius(14)
                  .backgroundColor('rgba(255,107,138,0.12)')
                  .onClick(() => { this.updateStarDb(); })
              }
            }
            .alignItems(VerticalAlign.Center)
            // ★ 无背景框：浅灰细线覆盖整行 + 粉色发光点循环滑动
            Stack({ alignContent: Alignment.Start }) {
              Column()
                .width('100%')
                .height(2)
                .borderRadius(1)
                .backgroundColor('rgba(255,255,255,0.22)')
              Stack({ alignContent: Alignment.Center }) {
                Column()
                  .width(10)
                  .height(10)
                  .borderRadius(5)
                  .backgroundColor('rgba(255,107,138,0.55)')
                  .blur(4)
                Column()
                  .width(6)
                  .height(6)
                  .borderRadius(3)
                  .backgroundColor('#FF8FB1')
                  .shadow({ radius: 8, color: 'rgba(255,107,138,0.95)' })
                Column()
                  .width(2)
                  .height(2)
                  .borderRadius(1)
                  .backgroundColor('#FFFFFF')
              }
              .width(10)
              .height(10)
              .translate({ x: this.starLineX, y: -4 })
            }
            .width('100%')
            .height(10)
            .onAreaChange((_: Area, n: Area) => {
              this.starLineW = this.areaLen(n.width);
            })
            if (this.starUpdateStatus !== '') {
              Text(this.starUpdateStatus)
                .fontSize(12)
                .fontColor(this.starUpdatePending ? '#FFC857' : 'rgba(255,255,255,0.78)')
                .maxLines(2)
            }
          }
          .alignItems(HorizontalAlign.Start)
        }

        // 模式条（相似明星 / 颜值 / 美颜 / 颜值挑战）——默认相似明星排第一
        Row({ space: 6 }) {
          Text('相似明星')
            .fontSize(13)
            .fontWeight(this.mode === 3 ? FontWeight.Bold : FontWeight.Medium)
            .fontColor(this.mode === 3 ? '#F0417B' : 'rgba(255,255,255,0.82)')
            .padding({ left: 11, right: 11, top: 8, bottom: 8 })
            .borderRadius(20)
            .backgroundColor(this.mode === 3 ? '#FFFFFF' : 'rgba(255,255,255,0.10)')
            .onClick(() => { this.switchMode(3); })
          Text('颜值')
            .fontSize(13)
            .fontWeight(this.mode === 0 ? FontWeight.Bold : FontWeight.Medium)
            .fontColor(this.mode === 0 ? '#F0417B' : 'rgba(255,255,255,0.82)')
            .padding({ left: 11, right: 11, top: 8, bottom: 8 })
            .borderRadius(20)
            .backgroundColor(this.mode === 0 ? '#FFFFFF' : 'rgba(255,255,255,0.10)')
            .onClick(() => { this.switchMode(0); })
          Text('美颜')
            .fontSize(13)
            .fontWeight(this.mode === 1 ? FontWeight.Bold : FontWeight.Medium)
            .fontColor(this.mode === 1 ? '#F0417B' : 'rgba(255,255,255,0.82)')
            .padding({ left: 11, right: 11, top: 8, bottom: 8 })
            .borderRadius(20)
            .backgroundColor(this.mode === 1 ? '#FFFFFF' : 'rgba(255,255,255,0.10)')
            .onClick(() => { this.switchMode(1); })
          Text('颜值挑战')
            .fontSize(13)
            .fontWeight(this.mode === 2 ? FontWeight.Bold : FontWeight.Medium)
            .fontColor(this.mode === 2 ? '#F0417B' : 'rgba(255,255,255,0.82)')
            .padding({ left: 11, right: 11, top: 8, bottom: 8 })
            .borderRadius(20)
            .backgroundColor(this.mode === 2 ? '#FFFFFF' : 'rgba(255,255,255,0.10)')
            .onClick(() => { this.switchMode(2); })
        }

        // 快门排：图库缩略 | 大快门 | 翻转摄像头
        Row() {
          // 图库入口：点击拉起系统图库选择器，选中照片后本地评分（返回相机可回到实时取景）
          Stack() {
            if (this.thumbPm) {
              Image(this.thumbPm)
                .width('100%').height('100%')
                .objectFit(ImageFit.Cover)
                .borderRadius(26)
            } else {
              SymbolGlyph($r('sys.symbol.picture'))
                .fontSize(22)
                .fontColor(['#FF8FB1'])
            }
          }
          .width(52).height(52)
          .borderRadius(26)
          .backgroundColor('rgba(15,15,15,0.35)')
          .backdropBlur(10)
          .border({ width: 1.5, color: 'rgba(255,107,138,0.65)' })
          .onClick(() => { this.openLastPhoto(); })

          // 大快门：渐变光圈（参考 AppVideoDown 圆形图标）+ 按压/弹起双色
          Stack() {
            // 中心放射脉冲：从圆形快门中心持续向外扩散的细环
            Column()
              .width(78).height(78)
              .borderRadius(39)
              .border({ width: 1.5, color: 'rgba(255,143,177,0.55)' })
              .scale({ x: this.shutterPulse, y: this.shutterPulse })
              .opacity(this.shutterPulseOpacity)
              .hitTestBehavior(HitTestMode.None)
            // 松开时的扩散波纹
            Column()
              .width(86).height(86)
              .borderRadius(43)
              .border({ width: 2, color: '#FF8FB1' })
              .scale({ x: this.shutterRingScale, y: this.shutterRingScale })
              .opacity(this.shutterRingOpacity)
              .hitTestBehavior(HitTestMode.None)
            // 常态光圈：粉 → 玫粉 → 紫（统一粉色风格）
            Column()
              .width(86).height(86)
              .borderRadius(43)
              .linearGradient({ angle: 135,
                colors: [['#FFB3C9', 0.0], ['#FF6B8A', 0.55], ['#B48DFF', 1.0]] })
              .opacity(this.shutterPressed ? 0 : 1)
              .shadow({ radius: 16, color: 'rgba(155,107,255,0.55)', offsetY: 2 })
            // 按压光圈：深玫粉 → 浅粉（与常态区分）
            Column()
              .width(86).height(86)
              .borderRadius(43)
              .linearGradient({ angle: 135,
                colors: [['#FF3F79', 0.0], ['#FF9DBB', 1.0]] })
              .opacity(this.shutterPressed ? 1 : 0)
              .shadow({ radius: 20, color: 'rgba(255,107,138,0.65)', offsetY: 2 })
            // 内芯：iOS 风格扁平白 + 顶部反射过渡色（按压转为浅粉）
            Column()
              .width(68).height(68)
              .borderRadius(34)
              .linearGradient({
                angle: 160,
                colors: this.processing || this.resultVisible ?
                  [['rgba(255,255,255,0.30)', 0.0], ['rgba(255,255,255,0.14)', 1.0]] :
                  (this.shutterPressed ?
                    [['#FFF3F8', 0.0], ['#FFD3E2', 0.55], ['#FFB8CD', 1.0]] :
                    [['#FFFFFF', 0.0], ['#F7F9FC', 0.55], ['#E7ECF4', 1.0]])
              })
              .border({ width: 0.5, color: 'rgba(255,255,255,0.85)' })
              .shadow({ radius: 6, color: 'rgba(0,0,0,0.10)', offsetY: 1 })
            // 顶部高光，增加玻璃反射质感
            Column()
              .width(42).height(16)
              .borderRadius(8)
              .linearGradient({ angle: 180,
                colors: [['rgba(255,255,255,0.75)', 0.0], ['rgba(255,255,255,0)', 1.0]] })
              .translate({ y: -15 })
              .hitTestBehavior(HitTestMode.None)
            // 下方柔和反光，让中间有"过渡色"层次
            Column()
              .width(34).height(10)
              .borderRadius(5)
              .linearGradient({ angle: 0,
                colors: [['rgba(255,143,177,0)', 0.0], ['rgba(255,143,177,0.20)', 1.0]] })
              .translate({ y: 18 })
              .hitTestBehavior(HitTestMode.None)
          }
          .scale({ x: this.shutterScale, y: this.shutterScale })
          .onTouch((event: TouchEvent) => {
            if (event.type === TouchType.Down) {
              this.getUIContext().animateTo({ duration: 100, curve: Curve.EaseOut }, () => {
                this.shutterPressed = true;
                this.shutterScale = 0.86;
                this.shutterRingOpacity = 0.45;
                this.shutterRingScale = 0.92;
              });
            } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
              this.getUIContext().animateTo({ duration: 280, curve: Curve.Friction }, () => {
                this.shutterPressed = false;
                this.shutterScale = 1.0;
                this.shutterRingOpacity = 0;
                this.shutterRingScale = 1.0;
              });
              if (event.type === TouchType.Up) {
                this.playShutterPulse();
                this.onShutter();
              }
            }
          })

          // 翻转摄像头：圆形玻璃钮；前置=人像图标+薄荷绿，后置=相机图标+天蓝
          Column({ space: 2 }) {
            if (this.cameraPosition === 1) {
              SymbolGlyph($r('sys.symbol.person_fill'))
                .fontSize(22)
                .fontColor(['#00EBB2'])
            } else {
              SymbolGlyph($r('sys.symbol.camera_fill'))
                .fontSize(22)
                .fontColor(['#50AAFF'])
            }
            Text(this.cameraPosition === 1 ? '前置' : '后置')
              .fontSize(12)
              .fontColor(this.cameraPosition === 1 ? '#00EBB2' : '#50AAFF')
          }
          .width(52).height(52)
          .borderRadius(26)
          .justifyContent(FlexAlign.Center)
          .backgroundColor('rgba(15,15,15,0.35)')
          .backdropBlur(10)
          .border({ width: 1.5, color: this.cameraPosition === 1 ?
            'rgba(0,235,178,0.65)' : 'rgba(80,170,255,0.65)' })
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

      // ⑤.5 颜值挑战预检提示卡：一次列全不正常情况，明确可执行
      if (this.challengeWarn !== '') {
        Column({ space: 10 }) {
          Row({ space: 9 }) {
            Column() {
              Text('!')
                .fontSize(15)
                .fontWeight(FontWeight.Bold)
                .fontColor('#1A1A1A')
            }
            .width(24).height(24).borderRadius(12)
            .backgroundColor('#FFB240')
            .justifyContent(FlexAlign.Center)
            Text('暂时无法开始颜值挑战')
              .fontSize(16)
              .fontWeight(FontWeight.Bold)
              .fontColor('#FFFFFF')
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          Text(this.challengeWarn)
            .fontSize(13)
            .fontColor('rgba(255,255,255,0.92)')
            .lineHeight(21)
            .textAlign(TextAlign.Start)
            .width('100%')
          Text('请按提示调整，稳定后再次点击「颜值挑战」')
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.78)')
            .width('100%')
        }
        .width(292)
        .padding({ left: 18, right: 18, top: 16, bottom: 16 })
        .borderRadius(16)
        .backgroundColor('rgba(28,28,30,0.95)')
        .border({ width: 1, color: 'rgba(255,178,64,0.75)' })
        .position({ x: '50%', y: '42%' })
        .translate({ x: '-50%' })
        .hitTestBehavior(HitTestMode.None)
      }

      // ⑥ 浮层：权限引导 / loading / 处理中 / 结果
      if (this.camDenied && !this.resultVisible) {
        Column({ space: 14 }) {
          SymbolGlyph($r('sys.symbol.camera'))
            .fontSize(38)
            .fontColor(['#4CE7FF'])
          Text('需要相机权限')
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor('#FFFFFF')
          Text('相机用于实时人脸识别、美颜与颜值挑战。未授权时仅相机功能不可用。')
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.78)')
            .textAlign(TextAlign.Center)
            .lineHeight(18)
          Button('去设置开启')
            .fontSize(14)
            .fontColor('#10131C')
            .backgroundColor('#FFFFFF')
            .width('100%')
            .height(42)
            .borderRadius(21)
            .onClick(() => { this.openAppSettings(); })
          Button('重新授权')
            .fontSize(13)
            .fontColor('#FFFFFF')
            .backgroundColor('rgba(255,255,255,0.10)')
            .width('100%')
            .height(42)
            .borderRadius(21)
            .onClick(() => { this.retryCamera(); })
        }
        .width('82%')
        .padding({ left: 22, right: 22, top: 24, bottom: 20 })
        .borderRadius(22)
        .backgroundColor('rgba(16,18,26,0.94)')
        .border({ width: 1, color: 'rgba(76,231,255,0.45)' })
      }
      LoadingOverlay({ visible: this.loading })
      if (this.processing) {
        this.ProcessingOverlay()
      }
      if (this.resultVisible) {
        this.ResultOverlay()
      }
      if (this.photoVisible || this.photoBusy) {
        this.PhotoScoreOverlay()
      }
      if (this.starResultVisible) {
        this.StarOverlay()
      }

      // ⑦ 隐私同意门（AGC 审核：同意前不申请任何权限、不初始化任何敏感能力）
      if (this.privacyVisible) {
        Column() {
          Column() {
            Text($r('app.string.privacy_title'))
              .fontSize(20)
              .fontColor('#FFFFFF')
              .fontWeight(FontWeight.Bold)
            Text($r('app.string.privacy_body'))
              .fontSize(14)
              .fontColor('#B8C0CC')
              .margin({ top: 16 })
              .lineHeight(22)
              .textAlign(TextAlign.Start)
              .width('100%')
            Row({ space: 12 }) {
              Button($r('app.string.privacy_decline'))
                .fontSize(15)
                .fontColor('#8E97A3')
                .backgroundColor('rgba(255,255,255,0.10)')
                .borderRadius(22)
                .height(44)
                .layoutWeight(1)
                .onClick((): void => { this.onPrivacyDecline(); })
              Button($r('app.string.privacy_agree'))
                .fontSize(15)
                .fontColor('#FFFFFF')
                .backgroundColor('#F2547D')
                .borderRadius(22)
                .height(44)
                .layoutWeight(1)
                .onClick((): void => { this.onPrivacyAgree(); })
            }
            .width('100%')
            .margin({ top: 24 })
          }
          .width('86%')
          .padding({ left: 22, right: 22, top: 26, bottom: 22 })
          .backgroundColor('#16191F')
          .borderRadius(20)
          .alignItems(HorizontalAlign.Center)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .backgroundColor('#0B0D10')
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#000000')
  }
}















