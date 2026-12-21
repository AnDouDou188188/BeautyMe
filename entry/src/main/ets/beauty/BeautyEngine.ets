// ★ BeautyEngine：人脸 AI / AI 美颜 native 能力的 ArkTS 封装。
//   职责：
//   1) 人脸三模型（SCRFD det_500m + 106 关键点 + 性别年龄）rawfile 提取到沙箱
//      + initFace 异步加载（进程内一次，之后 getFaceInfo/analyzeFaces/applyBeauty 共用）
//   2) analyzeFaces：静图人脸识别 + 颜值打分（拍照结果评分、满分挑战迭代）
//   3) applyBeauty：自研 AI 美颜（美肤/大眼/瘦脸/美白，端侧本地）
//   4) parseScore：native JSON → BeautyScore 归一化（ArkTS 严格类型安全）
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import entry from 'libentry.so';
import { FaceAnalyzeRaw, FaceRaw, BeautyScore, PhotoFaceInfo, PhotoAnalyzeResult, emptyBeautyScore } from '../common/Types';

// ★ ChallengeOutcome：满分挑战结果（native 闭环迭代输出，UI 对比展示用）
export interface ChallengeOutcome {
  buf: ArrayBuffer;      // 重塑输出像素（恒 RGBA_8888，历史最佳快照，永不劣于输入）
  w: number;
  h: number;
  iterations: number;    // 实际重塑轮数（0~10）
  before: BeautyScore[]; // 挑战前评分（按面积降序，主体脸在前）
  after: BeautyScore[];  // 挑战后评分（对输出 buf 复测，与展示图严格一致）
}

export class BeautyEngine {
  // 人脸模型加载成功标志（initFace 幂等保护：失败可重试）
  private faceReady: boolean = false;

  isReady(): boolean {
    return this.faceReady;
  }

  // ★ init：rawfile 三模型提取到沙箱 + native initFace + 打开实时检测/关闭连线框绘制
  async init(ctx: common.UIAbilityContext): Promise<boolean> {
    try {
      const detPath = await BeautyEngine.extractRawfile(ctx, 'models/det_500m.onnx');
      const lmPath = await BeautyEngine.extractRawfile(ctx, 'models/2d106det.onnx');
      const gaPath = await BeautyEngine.extractRawfile(ctx, 'models/genderage.onnx');
      const sfacePath = await BeautyEngine.extractRawfile(ctx, 'models/sface.onnx');
      const ok = await entry.initFace(detPath, lmPath, gaPath, sfacePath, 3);
      this.faceReady = ok;
      if (ok) {
        try { entry.setFaceEnabled(true); } catch (_) {}
        // ★ 实时人脸框：预览画面直接绘制 106 点连线框 + 框上方
        //   "性别 年龄 颜值"标注（native 每帧绘制，多人脸按 trackId 独立配色）
        try { entry.setFaceDrawEnabled(true); } catch (_) {}
      }
      return ok;
    } catch (e) {
      const err = e as BusinessError;
      console.error(`[BeautyEngine] init failed: ${err.message}`);
      return false;
    }
  }

  // ★ extractRawfile：rawfile 资源解包到沙箱（已存在直接复用），返回沙箱绝对路径。
  //   models/ 子目录拼进文件名（models_det_500m.onnx），全部平铺在 filesDir 下
  private static async extractRawfile(ctx: common.UIAbilityContext, name: string): Promise<string> {
    const dest = `${ctx.filesDir}/${name.replace('/', '_')}`;
    let exist = false;
    try { exist = fs.accessSync(dest); } catch (_) { exist = false; }
    if (!exist) {
      const data = await ctx.resourceManager.getRawFileContent(name);
      const file = fs.openSync(dest, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, data.buffer);
      fs.closeSync(file);
    }
    return dest;
  }

  // ★ analyze：静图颜值分析。buf 为内存序 RGBA 像素（本应用管线产物恒非 BGRA）。
  //   未检出人脸返回 null（调用方提示"未检测到人脸"）
  async analyze(buf: ArrayBuffer, w: number, h: number): Promise<BeautyScore | null> {
    try {
      const json = await entry.analyzeFaces(buf, w, h, false);
      return BeautyEngine.parseScore(json);
    } catch (e) {
      const err = e as BusinessError;
      console.error(`[BeautyEngine] analyze failed: ${err.message}`);
      return null;
    }
  }

  // ★ apply：AI 美颜。skin/eye/slim/white 各 0~100；失败返回 null
  async apply(buf: ArrayBuffer, w: number, h: number,
    skin: number, eye: number, slim: number, white: number): Promise<entry.BeautyApplyResult | null> {
    try {
      return await entry.applyBeauty(buf, w, h, false, skin, eye, slim, white);
    } catch (e) {
      const err = e as BusinessError;
      console.error(`[BeautyEngine] apply failed: ${err.message}`);
      return null;
    }
  }

  // ★ analyzePhotoFaces：相册静图多人脸分析（保留人脸框几何）。
  //   返回按面积降序（主体脸在前）+ native 实际检测尺寸 dw/dh（框坐标系）；
  //   无人脸返回空数组
  async analyzePhotoFaces(buf: ArrayBuffer, w: number, h: number): Promise<PhotoAnalyzeResult> {
    const list: PhotoFaceInfo[] = [];
    const out: PhotoAnalyzeResult = { faces: list, dw: w, dh: h };
    try {
      const json = await entry.analyzeFaces(buf, w, h, false);
      const raw = JSON.parse(json) as FaceAnalyzeRaw;
      if (!raw || !raw.ready || raw.count <= 0 || !raw.faces || raw.faces.length === 0) {
        return out;
      }
      // native 长边 >1280 时降采样送检：框坐标属于 dw/dh，而非传入的 w/h
      if (typeof raw.dw === 'number' && raw.dw > 0) out.dw = raw.dw;
      if (typeof raw.dh === 'number' && raw.dh > 0) out.dh = raw.dh;
      const faces: FaceRaw[] = raw.faces.slice();
      faces.sort((a: FaceRaw, b: FaceRaw): number => (b.w * b.h) - (a.w * a.h));
      for (let i = 0; i < faces.length; i++) {
        const f = faces[i];
        if (!f || f.w <= 0 || f.h <= 0) continue;
        const comps: number[] = [-1, -1, -1, -1, -1, -1, -1];
        if (f.comps && f.comps.length >= 7) {
          for (let c = 0; c < 7; c++) {
            comps[c] = typeof f.comps[c] === 'number' ? f.comps[c] : -1;
          }
        }
        const info: PhotoFaceInfo = {
          // 静图检测的 native trackId 不稳定（同图多脸可能同为 0），
          // 这里统一用排序后下标作为唯一身份，保证"点哪张脸选哪张脸"
          tid: i,
          gender: typeof f.gender === 'number' ? f.gender : -1,
          age: typeof f.age === 'number' ? f.age : -1,
          beauty: typeof f.beauty === 'number' ? f.beauty : -1,
          comps: comps,
          x: f.x,
          y: f.y,
          w: f.w,
          h: f.h,
          points: BeautyEngine.flattenLandmarks(f.lmk),
          glasses: typeof f.glasses === 'number' ? f.glasses : 0
        };
        list.push(info);
      }
      return out;
    } catch (e) {
      const err = e as BusinessError;
      console.error(`[BeautyEngine] analyzePhotoFaces failed: ${err.message}`);
      return out;
    }
  }

  // ★ annotatePhoto：相册静图 106 点连线框（native 直接绘制到像素，
  //   与实时预览同一套连线，保证与检测坐标零误差）。失败返回 null
  async annotatePhoto(buf: ArrayBuffer, w: number, h: number): Promise<ArrayBuffer | null> {
    try {
      return await entry.drawStillFaces(buf, w, h);
    } catch (e) {
      const err = e as BusinessError;
      console.error(`[BeautyEngine] annotatePhoto failed: ${err.message}`);
      return null;
    }
  }

  // ★ setLive：实时美颜参数下发（美颜模式滑条 onChange 即调，预览每帧即时生效；
  //   退出美颜模式传全 0 关闭实时美颜，管线零开销直通）
  setLive(skin: number, eye: number, slim: number, white: number): void {
    try { entry.setLiveBeauty(skin, eye, slim, white); } catch (_) {}
  }

  // ★ analyzeMulti：静图多人脸颜值分析（满分挑战用：全部脸的前后对比）。
  //   返回按面积降序排列的评分数组（最大脸在前），无人脸返回空数组
  async analyzeMulti(buf: ArrayBuffer, w: number, h: number): Promise<BeautyScore[]> {
    try {
      const json = await entry.analyzeFaces(buf, w, h, false);
      return BeautyEngine.parseScoreList(json);
    } catch (e) {
      const err = e as BusinessError;
      console.error(`[BeautyEngine] analyzeMulti failed: ${err.message}`);
      return [];
    }
  }

  // ★ flattenLandmarks：[x,y][] → 扁平 [x0,y0,x1,y1,...]（严格类型校验，缺省返回空数组）
  private static flattenLandmarks(lmk: number[][] | undefined): number[] {
    const out: number[] = [];
    if (!lmk || lmk.length === 0) return out;
    for (let i = 0; i < lmk.length; i++) {
      const p = lmk[i];
      if (!p || p.length < 2) continue;
      out.push(typeof p[0] === 'number' ? p[0] : 0);
      out.push(typeof p[1] === 'number' ? p[1] : 0);
    }
    return out;
  }

  // ★ challenge：满分挑战。native 闭环迭代（检测 → 理想几何重塑 + 肤质完美化
  //   → 复测 → 主脸分更高则快照，最多 10 轮，≥99.5 提前收敛）。
  //   无脸/关键点缺失/模型未就绪/前后解析为空均返回 null
  async challenge(buf: ArrayBuffer, w: number, h: number): Promise<ChallengeOutcome | null> {    try {
      const r = await entry.challengeBeauty(buf, w, h, false);
      if (!r) return null;
      const before = BeautyEngine.parseScoreList(r.before);
      const after = BeautyEngine.parseScoreList(r.after);
      if (before.length === 0 || after.length === 0) return null;
      const outcome: ChallengeOutcome = {
        buf: r.buf,
        w: r.w,
        h: r.h,
        iterations: r.iterations,
        before: before,
        after: after
      };
      return outcome;
    } catch (e) {
      const err = e as BusinessError;
      console.error(`[BeautyEngine] challenge failed: ${err.message}`);
      return null;
    }
  }

  // ★ parseScoreList：native JSON → 多人脸评分数组（按面积降序）。
  //   结构非法/无人脸返回空数组
  static parseScoreList(json: string): BeautyScore[] {
    const list: BeautyScore[] = [];
    try {
      const raw = JSON.parse(json) as FaceAnalyzeRaw;
      if (!raw || !raw.ready || raw.count <= 0 || !raw.faces || raw.faces.length === 0) {
        return list;
      }
      // 面积降序（主体脸在前）
      const faces: FaceRaw[] = raw.faces.slice();
      faces.sort((a: FaceRaw, b: FaceRaw): number => (b.w * b.h) - (a.w * a.h));
      for (let i = 0; i < faces.length; i++) {
        const f = faces[i];
        if (!f || f.w <= 0 || f.h <= 0) continue;
        const score: BeautyScore = emptyBeautyScore();
        score.total = typeof f.beauty === 'number' ? f.beauty : -1;
        score.gender = typeof f.gender === 'number' ? f.gender : -1;
        score.age = typeof f.age === 'number' ? f.age : -1;
        if (f.comps && f.comps.length >= 7) {
          for (let c = 0; c < 7; c++) {
            score.comps[c] = typeof f.comps[c] === 'number' ? f.comps[c] : -1;
          }
        }
        list.push(score);
      }
      return list;
    } catch (_) {
      return list;
    }
  }

  // ★ parseScore：native JSON → BeautyScore。JSON.parse 结果先按原始接口收窄，
  //   字段逐一经类型/空值校验后拷入严格模型；结构非法/无人脸返回 null
  static parseScore(json: string): BeautyScore | null {
    try {
      const raw = JSON.parse(json) as FaceAnalyzeRaw;
      if (!raw || !raw.ready || raw.count <= 0 || !raw.faces || raw.faces.length === 0) {
        return null;
      }
      // 取画面中面积最大的人脸（多人入镜时主体优先）
      let main: FaceRaw | null = null;
      let maxArea = -1;
      for (let i = 0; i < raw.faces.length; i++) {
        const f = raw.faces[i];
        const area = (f && f.w > 0 && f.h > 0) ? f.w * f.h : -1;
        if (area > maxArea) {
          maxArea = area;
          main = f;
        }
      }
      if (!main) return null;
      const score: BeautyScore = emptyBeautyScore();
      score.total = typeof main.beauty === 'number' ? main.beauty : -1;
      score.gender = typeof main.gender === 'number' ? main.gender : -1;
      score.age = typeof main.age === 'number' ? main.age : -1;
      if (main.comps && main.comps.length >= 7) {
        for (let i = 0; i < 7; i++) {
          score.comps[i] = typeof main.comps[i] === 'number' ? main.comps[i] : -1;
        }
      }
      return score;
    } catch (_) {
      return null;
    }
  }
}
