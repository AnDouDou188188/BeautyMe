// ★ AI 视觉控制中枢：ArkTS 侧对 native（libentry.so）识别产出的唯一轮询入口。
//   native 侧自行跑 YOLO/OCR/水深/动态检测并把结果写入共享状态；本控制器
//   以 120ms 定时轮询拉取：检测框（getLatestResults）、动态等级、水深、
//   OCR 文本与进度、推理计数（算 fps），经过滤/聚合后经回调分发给
//   Index.ets 画框、计数 HUD、语音播报与自动录像触发
import entry from 'libentry.so';
import { Det, Merged, CountInfo } from '../common/Types';

// ★ VisionController：轮询生命周期管理 + 数据加工（阈值过滤/类别聚合/排序）
export class VisionController {
  // ★ 轮询定时器句柄：stop 后置 -1（-1 = 未在轮询）
  private pollTimer: number = -1;
  // ★ fps 统计基准：每满 1s 用推理计数差值算一次帧率
  private lastFpsTime: number = 0;
  private lastInfer: number = 0;
  // ★ 当前模型的类别表（label 下标 → 中文名；name 为语音播报契约，始终中文）
  private modelLabels: string[] = [];
  // ★ 英文类别表（label 下标 → 英文名；langEn 时作为 dname 显示，缺省回退中文）
  private modelLabelsEn: string[] = [];
  // ★ 界面语言是否为英文（决定 dname 取中/英）
  private langEn: boolean = false;
  // ★ 置信度阈值：低于该值的检测框在 ArkTS 侧再过滤一道
  private confThresh: number = 0.25;
  private yoloEnabled: boolean = true;
  // ★ 变化签名：帧间结果无实质变化时跳过分发，避免 120ms 轮询把主线程刷爆
  //   （框坐标取整 + 类别 + 数量构成签名；分数抖动不触发 UI 刷新）
  private lastSig: string = '~';

  // ★ 近 1 秒推理帧率（HUD 显示）
  public fps: number = 0;
  // ★ OCR 去重：文本/进度变化才触发回调，避免每 120ms 刷一次 UI
  private lastOcrText: string = '';
  private lastOcrProgress: string = '';
  public onResult?: (list: Det[], merged: Merged[], motionLevel: number, depthCm: number) => void;
  public onFpsUpdate?: (fps: number) => void;
  public onOcrText?: (text: string) => void;
  // ★ OCR 识别进度（done/total）：供 HUD"识别中"徽标显示
  public onOcrProgress?: (done: number, total: number) => void;

  // ★ setConfig：切换模型/调整置信度后同步过滤参数（Index 在模型切换时调用）
  //   labelsEn+langEn 供 dname（界面语言显示名）组装；英文表缺失时回退中文
  setConfig(labels: string[], labelsEn: string[], langEn: boolean, conf: number, yoloEnabled: boolean) {
    this.modelLabels = labels;
    this.modelLabelsEn = labelsEn;
    this.langEn = langEn;
    this.confThresh = conf;
    this.yoloEnabled = yoloEnabled;
    // 模型/阈值可能改变过滤结果：作废签名，强制下一轮重新分发
    this.lastSig = '~';
  }

  // ★ setLangEn：界面语言切换（中⇄英）——仅翻 langEn 并作废签名，
  //   下一轮轮询按新语言组装 dname 重新分发（HUD 徽标即时换语言）
  setLangEn(en: boolean) {
    if (this.langEn === en) return;
    this.langEn = en;
    this.lastSig = '~';
  }

  // ★ setYoloEnabled：YOLO 总开关——同时下发 native（停推理省电）与本地过滤
  setYoloEnabled(enabled: boolean) {
    this.yoloEnabled = enabled;
    // 开关切换作废签名：确保下一轮重新分发（清空或恢复检测框）
    this.lastSig = '~';
    try { entry.setYoloEnabled(enabled); } catch (_) {}
  }

  // ★ start：启动 120ms 轮询循环（先 stop 防重复启动）；
  //   轮询体内所有 native 调用均有 try 兜底，单次异常不会中断循环
  start() {
    this.stop();
    this.lastFpsTime = Date.now();
    this.lastInfer = entry.getInferCount() as number;

    const poll = (): void => {
      try {
        const raw = entry.getLatestResults() as number[][];
        const motionLevel = entry.getMotionLevel() as number;
        const depthCm = entry.getDepthCm() as number;
        this.consume(raw, motionLevel, depthCm);

        const ocrText = entry.getOcrText() as string;
        if (ocrText !== this.lastOcrText) {
          this.lastOcrText = ocrText;
          this.onOcrText?.(ocrText);
        }

        // ★ OCR 识别进度：只在变化时回调（HUD 识别中徽标显示 done/total）
        const prog = entry.getOcrProgress() as number[];
        if (prog && prog.length >= 2) {
          const key = `${prog[0]}/${prog[1]}`;
          if (key !== this.lastOcrProgress) {
            this.lastOcrProgress = key;
            this.onOcrProgress?.(prog[0], prog[1]);
          }
        }

        const now = Date.now();
        if (now - this.lastFpsTime >= 1000) {
          const cur = entry.getInferCount() as number;
          this.fps = cur - this.lastInfer;
          this.lastInfer = cur;
          this.lastFpsTime = now;
          this.onFpsUpdate?.(this.fps);
        }
      } catch (_) {}
      this.pollTimer = setTimeout(poll, 120);
    };
    this.pollTimer = setTimeout(poll, 120);
  }

  // ★ stop：停轮询（页面隐藏/切后台时调用，回到前台重新 start）
  stop() {
    if (this.pollTimer !== -1) { clearTimeout(this.pollTimer); this.pollTimer = -1; }
  }

  // ★ consume：native 裸数组 → Det 列表的加工线：
  //   过滤残行/低置信 → 查类别名 → 同类聚合（CountInfo→Merged）→
  //   按均分/得分降序排序（HUD 统计顺序与画框优先级依据）
  private consume(raw: number[][], motionLevel: number, depthCm: number): void {
    if (!this.yoloEnabled) {
      // ★ 关闭态同样做变化检测：motion/depth 不变就不重复分发空结果
      const sigOff = `off|${Math.round(motionLevel)}|${Math.round(depthCm)}`;
      if (sigOff === this.lastSig) return;
      this.lastSig = sigOff;
      this.onResult?.([], [], motionLevel, depthCm);
      return;
    }

    const list: Det[] = [];
    const map: Map<number, CountInfo> = new Map();

    for (let i = 0; i < raw.length; i++) {
      const d = raw[i];
      if (!d || d.length < 6) continue;
      const label = Math.floor(d[5]);
      const score = d[4];
      if (score < this.confThresh) continue;

      // ★ name=中文（TTS 契约）；dname=界面语言显示名（langEn 且英文表有效时取英文）
      const name = label >= 0 && label < this.modelLabels.length ? this.modelLabels[label] : `目标${label}`;
      const dname = this.langEn && label >= 0 && label < this.modelLabelsEn.length
        ? this.modelLabelsEn[label] : name;
      const det: Det = { label, name, dname, score, x: d[0], y: d[1], w: d[2], h: d[3] };
      list.push(det);

      let e = map.get(label);
      if (!e) { e = { count: 0, total: 0, name, dname }; map.set(label, e); }
      e.count++; e.total += score;
    }

    // ★ 变化签名：整数化框坐标 + 类别 + 数量（分数抖动不算变化）。
    //   签名与上轮一致 → 本次不分发，@State 不写、组件树不重刷，
    //   静止场景下主线程零轮询负担（点击响应时延 ≤100ms 达标关键）
    let sig = `${Math.round(motionLevel)}|${Math.round(depthCm)}|${list.length}`;
    for (let i = 0; i < list.length; i++) {
      const d = list[i];
      sig += `|${d.label},${Math.round(d.x)},${Math.round(d.y)},${Math.round(d.w)},${Math.round(d.h)}`;
    }
    if (sig === this.lastSig) return;
    this.lastSig = sig;

    const merged: Merged[] = [];
    map.forEach((v: CountInfo, k: number) => {
      const m: Merged = { label: k, name: v.name, dname: v.dname, count: v.count, avgScore: v.total / v.count };
      merged.push(m);
    });
    merged.sort((a, b) => b.avgScore - a.avgScore);
    list.sort((a, b) => b.score - a.score);

    this.onResult?.(list, merged, motionLevel, depthCm);
  }
}