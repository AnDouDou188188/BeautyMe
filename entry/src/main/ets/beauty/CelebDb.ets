// ★ CelebDb：明星人脸库的 ArkTS 封装。
//   ① 启动时加载明星库（优先沙箱中"更新"过的文件，回退 rawfile 内置库）
//   ② 从 GitHub 下载更新明星库（RC4 加密二进制，解密/解析在 C++ celeb_db.cpp）
//   ③ 106 点关键点 → native 相似度检索（TopN）
//   ④ 明星经典照片按需下载并缓存到沙箱，转 PixelMap 供页面展示
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { image } from '@kit.ImageKit';
import { util } from '@kit.ArkTS';
import entry from 'libentry.so';

// ★ 明星库数据源：BeautyMe 仓库下的 celeb-data 目录（由 tools/celeb_db_builder.py 生成）。
//   仓库结构：
//     celeb-data/celebs.db               RC4 加密的明星库（名称/属性/106 点特征/照片路径）
//     celeb-data/photos/<id>.jpg         每个明星一张经典正面照
//   ★ 国内直连 raw.githubusercontent.com 经常被重置，这里按顺序尝试多个镜像，
//     哪个先成功就记住它，后续照片下载复用同一镜像。
export const CELEB_REPO_BASES: string[] = [
  'https://testingcf.jsdelivr.net/gh/AnDouDou188188/BeautyMe@main/celeb-data',
  'https://gcore.jsdelivr.net/gh/AnDouDou188188/BeautyMe@main/celeb-data',
  'https://gh-proxy.com/https://raw.githubusercontent.com/AnDouDou188188/BeautyMe/main/celeb-data',
  'https://ghproxy.net/https://raw.githubusercontent.com/AnDouDou188188/BeautyMe/main/celeb-data',
  'https://raw.githubusercontent.com/AnDouDou188188/BeautyMe/main/celeb-data'
];
export const CELEB_REPO_BASE: string = CELEB_REPO_BASES[0];

const DB_NAME = 'celebs.db';
const DB_DIR = 'celeb_db';
const PHOTO_DIR = 'celeb_photos';

// 取 "photos/000001_x.jpg" 的文件名（rawfile 内置照按文件名平铺）
function PathBasename(p: string): string {
  const i = p.lastIndexOf('/');
  return i >= 0 ? p.substring(i + 1) : p;
}

// ★ 相似度分项（106 点分区：脸型/眼睛/眉毛/鼻子/嘴型）
export interface StarPart {
  label: string;
  sim: number;
}

// ★ 单条明星匹配结果（native JSON 归一化后的严格类型）
export interface StarHit {
  name: string;
  gender: number;   // 0=女 1=男 -1=未知
  country: number;  // 0=中国 1=亚洲 2=欧美 3=其他
  era: number;      // 0=当代 1=近现代 2=历史
  photo: string;    // 仓库内相对路径（可为空）
  sim: number;      // 几何相似度 0~100
  cos: number;      // 余弦相似度 -1~1
  parts: StarPart[]; // 分项相似度
}

// ★ native 返回 JSON 的原始结构（解析中转）
interface StarPartRaw {
  k: string;
  v: number;
}

interface StarHitRaw {
  name: string;
  gender: number;
  country: number;
  era: number;
  photo: string;
  sim: number;
  cos: number;
  parts?: StarPartRaw[];
}

interface StarMatchRaw {
  ok: number;
  count: number;
  results: StarHitRaw[];
}

// ★ 数据库版本（celeb-data/version.json；用于判断是否有新版）
interface DbVersionRaw {
  version: number;
  count: number;
  updated: string;
}

export class CelebDb {
  private count: number = 0;
  private localVersion: number = 0;
  private remoteCount: number = 0;
  private activeBase: string = '';
  private photoCache: Map<string, image.PixelMap> = new Map<string, image.PixelMap>();
  private photoKeys: string[] = [];

  // ★ setBaseUrl：运行期指定数据源（例如换仓库/自建加速）
  setBaseUrl(url: string): void {
    if (url && url.length > 8) this.activeBase = url;
  }

  isReady(): boolean {
    return this.count > 0;
  }

  total(): number {
    return this.count;
  }

  // ★ sanity：特征健康度（1 正常 / 0 异常 / -1 未加载），用于自动丢弃旧坏库
  sanity(): number {
    try {
      const v = entry.celebSanity();
      return typeof v === 'number' ? v : -1;
    } catch (_) {
      return -1;
    }
  }

  // ★ readSandboxVersion：沙箱里已更新库的版本号（0=没有）
  private static readSandboxVersion(ctx: common.UIAbilityContext): number {
    try {
      const p = `${ctx.filesDir}/${DB_DIR}/version.txt`;
      if (!fs.accessSync(p)) return 0;
      let f: fs.File | null = null;
      try {
        f = fs.openSync(p, fs.OpenMode.READ_ONLY);
        const st = fs.statSync(p);
        const b = new ArrayBuffer(st.size);
        fs.readSync(f.fd, b);
        const v = parseInt(new util.TextDecoder('utf-8')
          .decode(new Uint8Array(b)).trim());
        return v > 0 ? v : 0;
      } finally {
        if (f) {
          try { fs.closeSync(f); } catch (_) {}
        }
      }
    } catch (_) {
      return 0;
    }
  }

  // ★ readRawfileVersion：本次安装内置库的版本号（0=读取失败）
  private async readRawfileVersion(ctx: common.UIAbilityContext): Promise<number> {
    try {
      const c = await ctx.resourceManager.getRawFileContent('models/celeb_version.json');
      const text = new util.TextDecoder('utf-8').decode(c);
      const raw = JSON.parse(text) as DbVersionRaw;
      return raw && typeof raw.version === 'number' ? raw.version : 0;
    } catch (_) {
      return 0;
    }
  }

  // ★ init：优先加载沙箱（更新过的库），没有则加载 rawfile 内置库。
  //   返回加载成功的明星数量（0=未加载）
  async init(ctx: common.UIAbilityContext): Promise<number> {
    try {
      const dest = `${ctx.filesDir}/${DB_DIR}/${DB_NAME}`;
      if (fs.accessSync(dest)) {
        // ★ 沙箱库可能比本次安装内置库旧（CDN 曾下发旧库）→ 内置更新时丢弃沙箱库
        const sbV = CelebDb.readSandboxVersion(ctx);
        const rawV = await this.readRawfileVersion(ctx);
        if (rawV > sbV) {
          try { fs.unlinkSync(dest); } catch (_) {}
          try { fs.unlinkSync(`${ctx.filesDir}/${DB_DIR}/version.txt`); } catch (_) {}
          this.localVersion = rawV;
          console.info(`[CelebDb] drop stale sandbox db ${sbV} -> ${rawV}`);
        } else {
          const buf = CelebDb.readFile(dest);
          if (buf && buf.byteLength > 0) {
            const n = CelebDb.loadBytes(buf);
            if (n > 0) {
              // ★ 自动修复：旧版 SFace 预处理错误会让所有特征高度相似，
              //   自检异常则丢弃沙箱库，回退到本次安装内置的新库
              if (this.sanity() === 0) {
                try { fs.unlinkSync(dest); } catch (_) {}
                try { fs.unlinkSync(`${ctx.filesDir}/${DB_DIR}/version.txt`); } catch (_) {}
                console.warn('[CelebDb] sandbox db features invalid -> dropped, fallback to rawfile');
              } else {
                this.count = n;
                return n;
              }
            }
          }
        }
      }
    } catch (e) {
      const err = e as BusinessError;
      console.warn(`[CelebDb] sandbox db load failed: ${err.message}`);
    }
    try {
      const content = await ctx.resourceManager.getRawFileContent(`models/${DB_NAME}`);
      const buf = CelebDb.copyToBuffer(content);
      const n = CelebDb.loadBytes(buf);
      this.count = n;
      console.info(`[CelebDb] loaded rawfile db: ${n} 位`);
      return n;
    } catch (e) {
      const err = e as BusinessError;
      console.warn(`[CelebDb] rawfile db missing: ${err.message}`);
      this.count = 0;
      return 0;
    }
  }

  // ★ loadLocalVersion：沙箱版本（更新过的库）优先，其次 rawfile 内置版本
  async loadLocalVersion(ctx: common.UIAbilityContext): Promise<number> {
    try {
      const p = `${ctx.filesDir}/${DB_DIR}/version.txt`;
      if (fs.accessSync(p)) {
        let f: fs.File | null = null;
        try {
          f = fs.openSync(p, fs.OpenMode.READ_ONLY);
          const stat = fs.statSync(p);
          const b = new ArrayBuffer(stat.size);
          fs.readSync(f.fd, b);
          const v = parseInt(new util.TextDecoder('utf-8')
            .decode(new Uint8Array(b)).trim());
          if (v > 0) {
            this.localVersion = v;
            return v;
          }
        } finally {
          if (f) {
            try { fs.closeSync(f); } catch (_) {}
          }
        }
      }
    } catch (_) {}
    try {
      const c = await ctx.resourceManager.getRawFileContent('models/celeb_version.json');
      const text = new util.TextDecoder('utf-8').decode(c);
      const raw = JSON.parse(text) as DbVersionRaw;
      if (raw && typeof raw.version === 'number') {
        this.localVersion = raw.version;
        return raw.version;
      }
    } catch (_) {}
    this.localVersion = 0;
    return 0;
  }

  // ★ checkRemoteVersion：1=有新版本，0=已最新，-1=网络失败
  async checkRemoteVersion(): Promise<number> {
    const v = await this.fetchRemoteVersion();
    if (v < 0) return -1;
    return v > this.localVersion ? 1 : 0;
  }

  // ★ fetchRemoteVersion：向所有镜像要 version.json，取最大版本号（-1=全部失败）。
  //   CDN 缓存新旧不一，只取第一个成功会长期读到旧库 → 表现为「一直没有更新」，
  //   所以必须比较全部镜像，并把最新镜像记为 activeBase 供后续下载使用。
  async fetchRemoteVersion(): Promise<number> {
    const bases: string[] = [];
    if (this.activeBase !== '') bases.push(this.activeBase);
    for (let i = 0; i < CELEB_REPO_BASES.length; i++) {
      const b = CELEB_REPO_BASES[i];
      let dup = false;
      for (let j = 0; j < bases.length; j++) {
        if (bases[j] === b) { dup = true; break; }
      }
      if (!dup) bases.push(b);
    }
    let best = -1;
    let bestBase = '';
    for (let i = 0; i < bases.length; i++) {
      const url = `${bases[i]}/version.json?v=${Date.now()}`;
      const data = await CelebDb.httpGet(url, 6);
      if (!data || data.byteLength < 2) continue;
      try {
        const text = new util.TextDecoder('utf-8').decode(new Uint8Array(data));
        const raw = JSON.parse(text) as DbVersionRaw;
        if (raw && typeof raw.version === 'number' && raw.version > best) {
          best = raw.version;
          bestBase = bases[i];
          this.remoteCount = typeof raw.count === 'number' ? raw.count : 0;
        }
      } catch (_) {}
    }
    if (bestBase !== '') this.activeBase = bestBase;
    return best;
  }

  // ★ saveLocalVersionAfterUpdate：把远端版本号写入沙箱，避免重复提示更新
  private async saveLocalVersionAfterUpdate(ctx: common.UIAbilityContext): Promise<void> {
    let raw: DbVersionRaw | null = null;
    const rv = await this.fetchRemoteVersion();
    if (rv > 0) {
      raw = { version: rv, count: this.count, updated: '' };
    }
    if (raw) {
      const dir = `${ctx.filesDir}/${DB_DIR}`;
      CelebDb.ensureDir(dir);
      let f: fs.File | null = null;
      try {
        f = fs.openSync(`${dir}/version.txt`,
          fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        fs.writeSync(f.fd, `${raw.version}`);
      } catch (_) {
      } finally {
        if (f) {
          try { fs.closeSync(f); } catch (_) {}
        }
      }
      this.localVersion = raw.version;
    }
  }

  // ★ updateFromGithub：从 GitHub 下载最新明星库 → 写入沙箱 → 重新解密加载。
  //   返回新库条数（0=失败，-1=远端不比本地新，调用方提示已最新）
  async updateFromGithub(ctx: common.UIAbilityContext): Promise<number> {
    // ★ 先比版本号：远端不比本地新就不下载，避免 CDN 缓存旧库把本地库降级
    const rv = await this.fetchRemoteVersion();
    if (rv > 0 && this.localVersion > 0 && rv <= this.localVersion) {
      return -1;
    }
    // ★ 3 轮重试（每轮内部还会依次尝试 4 个镜像），全部失败不破坏现有库
    for (let attempt = 1; attempt <= 3; attempt++) {
      const data = await this.fetchPath(DB_NAME, 12);
      if (data && data.byteLength >= 32) {
        // 先在内存中校验能解密（避免把坏文件写进沙箱、下次启动加载失败）
        const n = CelebDb.loadBytes(data);
        if (n > 0) {
          // ★ 特征自检：旧版错误特征（全员高度相似）直接拒收，避免把坏库写入沙箱
          if (this.sanity() === 0) {
            console.warn('[CelebDb] remote db features invalid, reject');
            this.activeBase = '';
          } else if (this.remoteCount > 0 && n !== this.remoteCount && attempt < 3) {
            console.warn(`[CelebDb] stale db ${n}/${this.remoteCount}, retry`);
            this.activeBase = '';
          } else {
            const dir = `${ctx.filesDir}/${DB_DIR}`;
            CelebDb.ensureDir(dir);
            CelebDb.writeFile(`${dir}/${DB_NAME}`, data);
            this.count = n;
            await this.saveLocalVersionAfterUpdate(ctx);
            return n;
          }
        }
      }
      console.warn(`[CelebDb] update attempt ${attempt}/3 failed`);
      if (attempt < 3) {
        await new Promise<void>((resolve: () => void) => {
          setTimeout(resolve, 1500 * attempt);
        });
      }
    }
    return 0;
  }

  // ★ fetchPath：按镜像顺序拉取 celeb-data 下的相对路径资源，
  //   成功后记住可用镜像；全部失败返回 null
  private async fetchPath(path: string, timeoutSec: number): Promise<ArrayBuffer | null> {
    const bases: string[] = [];
    if (this.activeBase !== '') bases.push(this.activeBase);
    for (let i = 0; i < CELEB_REPO_BASES.length; i++) {
      const b = CELEB_REPO_BASES[i];
      let dup = false;
      for (let j = 0; j < bases.length; j++) {
        if (bases[j] === b) { dup = true; break; }
      }
      if (!dup) bases.push(b);
    }
    for (let i = 0; i < bases.length; i++) {
      const fresh = (path === 'version.json' || path === DB_NAME) ? `?v=${Date.now()}` : '';
      const data = await CelebDb.httpGet(`${bases[i]}/${path}${fresh}`, timeoutSec);
      if (data && data.byteLength > 0) {
        this.activeBase = bases[i];
        return data;
      }
    }
    return null;
  }

  // ★ match：106 点关键点扁平数组（[x0,y0,...]）→ 相似明星 TopN
  match(points: number[], topK: number, mode: number = 0): StarHit[] {
    const list: StarHit[] = [];
    if (this.count <= 0 || !points || points.length < 212) return list;
    try {
      const json = entry.celebMatchPoints(points, topK, mode);
      const raw = JSON.parse(json) as StarMatchRaw;
      if (!raw || raw.ok !== 1 || !raw.results) return list;
      for (let i = 0; i < raw.results.length; i++) {
        const r = raw.results[i];
        if (!r) continue;
        const hit: StarHit = {
          name: typeof r.name === 'string' ? r.name : '',
          gender: typeof r.gender === 'number' ? r.gender : -1,
          country: typeof r.country === 'number' ? r.country : 3,
          era: typeof r.era === 'number' ? r.era : 0,
          photo: typeof r.photo === 'string' ? r.photo : '',
          sim: typeof r.sim === 'number' ? r.sim : -1,
          cos: typeof r.cos === 'number' ? r.cos : -1,
          parts: CelebDb.parseParts(r.parts)
        };
        list.push(hit);
      }
    } catch (e) {
      const err = e as BusinessError;
      console.error(`[CelebDb] match failed: ${err.message}`);
    }
    return list;
  }

  // ★ matchFrame：SFace 特征检索（推荐路径）。帧 + 106 点 + 性别 →
  //   native 算 128 维特征并匹配；同性别优先，异性明显更像时才参与。
  matchFrame(buf: ArrayBuffer, w: number, h: number, points: number[],
    gender: number, topK: number, mode: number = 0): StarHit[] {
    const list: StarHit[] = [];
    if (this.count <= 0 || !points || points.length < 212 || w < 8 || h < 8) return list;
    try {
      const json = entry.celebMatchFrame(buf, w, h, points, gender, topK, mode);
      const raw = JSON.parse(json) as StarMatchRaw;
      if (!raw || raw.ok !== 1 || !raw.results) return list;
      for (let i = 0; i < raw.results.length; i++) {
        const r = raw.results[i];
        if (!r) continue;
        const hit: StarHit = {
          name: typeof r.name === 'string' ? r.name : '',
          gender: typeof r.gender === 'number' ? r.gender : -1,
          country: typeof r.country === 'number' ? r.country : 3,
          era: typeof r.era === 'number' ? r.era : 0,
          photo: typeof r.photo === 'string' ? r.photo : '',
          sim: typeof r.sim === 'number' ? r.sim : -1,
          cos: typeof r.cos === 'number' ? r.cos : -1,
          parts: CelebDb.parseParts(r.parts)
        };
        list.push(hit);
      }
    } catch (e) {
      const err = e as BusinessError;
      console.error(`[CelebDb] matchFrame failed: ${err.message}`);
    }
    return list;
  }

  // ★ loadStarPhoto：明星经典照片 → PixelMap。
  //   顺序：内存缓存 → rawfile 内置照（最快，离线可用）→ 沙箱已下载 → 网络
  async loadStarPhoto(ctx: common.UIAbilityContext, hit: StarHit): Promise<image.PixelMap | null> {
    if (!hit.photo || hit.photo.length === 0) return null;
    const fileName = PathBasename(hit.photo);
    const cached = this.photoCache.get(fileName);
    if (cached) return cached;
    // ① 安装包内置照：本地解码，毫秒级，避免先走网络超时
    const local = await CelebDb.decodeRawfilePhoto(ctx, fileName);
    if (local) {
      this.putPhotoCache(fileName, local);
      return local;
    }
    // ② 沙箱已下载文件
    const safe = hit.photo.replace(/\//g, '_');
    const dir = `${ctx.filesDir}/${PHOTO_DIR}`;
    const dest = `${dir}/${safe}`;
    let exist = false;
    try { exist = fs.accessSync(dest); } catch (_) { exist = false; }
    if (exist) {
      const pm = await CelebDb.decodePhoto(dest);
      if (pm) {
        this.putPhotoCache(fileName, pm);
        return pm;
      }
    }
    // ③ 网络下载（只在本地确实没有时才发起）
    const data = await this.fetchPath(hit.photo, 20);
    if (!data || data.byteLength < 128) return null;
    CelebDb.ensureDir(dir);
    CelebDb.writeFile(dest, data);
    const pm = await CelebDb.decodePhoto(dest);
    if (pm) this.putPhotoCache(fileName, pm);
    return pm;
  }

  // ★ 照片 PixelMap 内存缓存（最多 12 张，切换排行榜不重复解码）
  private putPhotoCache(key: string, pm: image.PixelMap): void {
    if (this.photoCache.has(key)) {
      this.photoCache.set(key, pm);
      return;
    }
    if (this.photoKeys.length >= 12) {
      const old = this.photoKeys.shift();
      if (old !== undefined) {
        const oldPm = this.photoCache.get(old);
        if (oldPm) {
          try { oldPm.release(); } catch (_) {}
        }
        this.photoCache.delete(old);
      }
    }
    this.photoKeys.push(key);
    this.photoCache.set(key, pm);
  }

  // ★ decodeRawfilePhoto：rawfile/models/celeb_photos/<文件名> → PixelMap
  private static async decodeRawfilePhoto(ctx: common.UIAbilityContext,
    fileName: string): Promise<image.PixelMap | null> {
    try {
      const content = await ctx.resourceManager.getRawFileContent(
        `models/celeb_photos/${fileName}`);
      const buf = CelebDb.copyToBuffer(content);
      const src = image.createImageSource(buf);
      const info = await src.getImageInfo();
      const ow = info.size.width;
      const oh = info.size.height;
      if (ow <= 0 || oh <= 0) {
        src.release();
        return null;
      }
      const opts: image.DecodingOptions = {
        desiredSize: { width: 320, height: 320 },
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888
      };
      const pm = await src.createPixelMap(opts);
      src.release();
      return pm;
    } catch (e) {
      const err = e as BusinessError;
      console.warn(`[CelebDb] rawfile photo missing: ${fileName} ${err.message}`);
      return null;
    }
  }

  // ★ 分项 key（native 用 ASCII）→ 中文标签
  private static parseParts(rawParts: StarPartRaw[] | undefined): StarPart[] {
    const out: StarPart[] = [];
    if (!rawParts || rawParts.length === 0) return out;
    for (let i = 0; i < rawParts.length; i++) {
      const p = rawParts[i];
      if (!p) continue;
      let label = '其他';
      if (p.k === 'shape') label = '脸型';
      else if (p.k === 'eyes') label = '眼睛';
      else if (p.k === 'brows') label = '眉毛';
      else if (p.k === 'nose') label = '鼻子';
      else if (p.k === 'mouth') label = '嘴型';
      const part: StarPart = {
        label: label,
        sim: typeof p.v === 'number' ? p.v : -1
      };
      out.push(part);
    }
    return out;
  }

  // ★ 静态：ArrayBuffer → 明星库（native 解密 + 解析）
  private static loadBytes(buf: ArrayBuffer): number {
    try {
      const n = entry.celebLoadDb(buf);
      return typeof n === 'number' && n > 0 ? n : 0;
    } catch (e) {
      const err = e as BusinessError;
      console.error(`[CelebDb] load failed: ${err.message}`);
      return 0;
    }
  }

  // ★ httpGet：GET → ArrayBuffer（失败/非二进制返回 null）
  private static async httpGet(url: string, timeoutSec: number): Promise<ArrayBuffer | null> {
    const client = http.createHttp();
    try {
      const res = await client.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: timeoutSec * 1000,
        readTimeout: timeoutSec * 1000
      });
      if (res.responseCode !== 200 || !res.result) return null;
      if (res.result instanceof ArrayBuffer) {
        return res.result;
      }
      return null;
    } catch (e) {
      const err = e as BusinessError;
      console.warn(`[CelebDb] http failed: ${err.message} ${url}`);
      return null;
    } finally {
      try { client.destroy(); } catch (_) {}
    }
  }

  private static copyToBuffer(content: Uint8Array): ArrayBuffer {
    const out = new ArrayBuffer(content.byteLength);
    const view = new Uint8Array(out);
    view.set(content);
    return out;
  }

  private static readFile(path: string): ArrayBuffer | null {
    let file: fs.File | null = null;
    try {
      file = fs.openSync(path, fs.OpenMode.READ_ONLY);
      const stat = fs.statSync(path);
      const buf = new ArrayBuffer(stat.size);
      fs.readSync(file.fd, buf);
      return buf;
    } catch (_) {
      return null;
    } finally {
      if (file) { try { fs.closeSync(file); } catch (_) {} }
    }
  }

  private static writeFile(path: string, data: ArrayBuffer): void {
    let file: fs.File | null = null;
    try {
      file = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, data);
    } catch (e) {
      const err = e as BusinessError;
      console.error(`[CelebDb] write failed: ${err.message}`);
    } finally {
      if (file) { try { fs.closeSync(file); } catch (_) {} }
    }
  }

  private static ensureDir(dir: string): void {
    try { fs.mkdirSync(dir, true); } catch (_) {}
  }

  // ★ decodePhoto：照片文件 → PixelMap（长边 ≤ 720，省内存）
  private static async decodePhoto(path: string): Promise<image.PixelMap | null> {
    let file: fs.File | null = null;
    let src: image.ImageSource | null = null;
    try {
      file = fs.openSync(path, fs.OpenMode.READ_ONLY);
      src = image.createImageSource(file.fd);
      const info = await src.getImageInfo();
      const ow = info.size.width;
      const oh = info.size.height;
      if (ow <= 0 || oh <= 0) return null;
      const scale = Math.min(1, 720 / Math.max(ow, oh));
      const opts: image.DecodingOptions = {
        desiredSize: {
          width: Math.max(1, Math.round(ow * scale)),
          height: Math.max(1, Math.round(oh * scale))
        },
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888
      };
      return await src.createPixelMap(opts);
    } catch (e) {
      const err = e as BusinessError;
      console.warn(`[CelebDb] decode photo failed: ${err.message}`);
      return null;
    } finally {
      if (src) { try { src.release(); } catch (_) {} }
      if (file) { try { fs.closeSync(file); } catch (_) {} }
    }
  }
}

