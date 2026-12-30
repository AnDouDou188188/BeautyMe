// ★ 拍照产物管理：native 抓当前合成帧（RGBA）→ JPEG → 系统图库。
//   命名统一 Beauty_年月日_时分秒；保存链路纯 ArkTS（photoAccessHelper
//   直接入库），权限被拒时回退系统保存弹窗（SaveUIExtensionAbility）
import { common } from '@kit.AbilityKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { image } from '@kit.ImageKit';
import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { drawing, common2D } from '@kit.ArkGraphics2D';

/** 保存结果原因分类 */
export type SaveReason = 'success' | 'canceled' | 'timeout' | 'not_exist' | 'unknown';

/** 保存到相册的结果 */
export interface SaveResult {
  success: boolean;
  reason: SaveReason;
  errorCode?: number;
}

export class MediaController {
  // ★ AIGC 合规：显式标识（图片左下角「照片AI生成」，字高 ≥ 最短边 5%）
  private drawAigcLabel(pixelMap: image.PixelMap, w: number, h: number): void {
    const canvas = new drawing.Canvas(pixelMap);
    const fontSize = Math.max(24, Math.floor(Math.min(w, h) * 0.05));
    const font = new drawing.Font();
    font.setSize(fontSize);
    const blob = drawing.TextBlob.makeFromString('照片AI生成', font, drawing.TextEncoding.TEXT_ENCODING_UTF8);
    const b = blob.bounds();
    const textW = b.right - b.left;
    const textH = b.bottom - b.top;
    const pad = Math.floor(fontSize * 0.35);
    const margin = Math.floor(Math.min(w, h) * 0.03);
    const left = margin;
    const top = h - margin - textH - pad * 2;
    const rect: common2D.Rect = {
      left: left,
      top: top,
      right: left + textW + pad * 2,
      bottom: top + textH + pad * 2
    };
    const brush = new drawing.Brush();
    brush.setColor(150, 0, 0, 0);
    canvas.attachBrush(brush);
    canvas.drawRoundRect(new drawing.RoundRect(rect, 12, 12));
    brush.setColor(255, 255, 255, 255);
    canvas.attachBrush(brush);
    canvas.drawTextBlob(blob, left + pad, top + pad - b.top);
    canvas.detachBrush();
  }

  // ★ AIGC 合规：隐式标识（JPEG 元数据 AIGC JSON，见《标识方法》附录 E）
  private asciiBytes(s: string): Uint8Array {
    const out = new Uint8Array(s.length);
    for (let i = 0; i < s.length; i++) {
      out[i] = s.charCodeAt(i) & 0xFF;
    }
    return out;
  }

  private insertJpegAigc(data: ArrayBuffer): ArrayBuffer {
    const uid = `com.beauty.ayf-${Date.now()}-${Math.floor(Math.random() * 1000000)}`;
    const json = `{"AIGC":{"Label":"1","ContentProducer":"AiBeauty","ProduceID":"${uid}",` +
      `"ReservedCode1":"","ContentPropagator":"AiBeauty","PropagateID":"${uid}","ReservedCode2":""}}`;
    const xmp = `<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>` +
      `<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">` +
      `<rdf:Description rdf:about="" xmlns:AIGC="http://www.w3.org/ns/aigc" AIGC:AIGC='${json}'/>` +
      `</rdf:RDF></x:xmpmeta><?xpacket end="w"?>`;
    const xmpHead = 'http://ns.adobe.com/xap/1.0/\u0000';
    const xmpPayload = this.asciiBytes(xmpHead + xmp);
    const comPayload = this.asciiBytes('AIGC:' + json);
    const src = new Uint8Array(data);
    const app1Len = xmpPayload.length + 2;
    const comLen = comPayload.length + 2;
    const total = src.length + 4 + xmpPayload.length + 4 + comPayload.length;
    const out = new Uint8Array(total);
    let p = 0;
    out[p] = 0xFF; out[p + 1] = 0xD8; p += 2;
    out[p] = 0xFF; out[p + 1] = 0xE1; p += 2;
    out[p] = (app1Len >> 8) & 0xFF; out[p + 1] = app1Len & 0xFF; p += 2;
    out.set(xmpPayload, p); p += xmpPayload.length;
    out[p] = 0xFF; out[p + 1] = 0xFE; p += 2;
    out[p] = (comLen >> 8) & 0xFF; out[p + 1] = comLen & 0xFF; p += 2;
    out.set(comPayload, p); p += comPayload.length;
    out.set(src.subarray(2), p);
    return out.buffer;
  }

  // ★ 专用命名：Beauty_年月日_时分秒（鸿蒙第三方应用无法在媒体库自建目录，
  //   用 Beauty_日期 命名让图库按日分组可辨识）
  private buildBeautyTitle(): string {
    const d = new Date();
    const p2 = (v: number): string => v < 10 ? '0' + v.toString() : v.toString();
    return `Beauty_${d.getFullYear()}${p2(d.getMonth() + 1)}${p2(d.getDate())}_` +
      `${p2(d.getHours())}${p2(d.getMinutes())}${p2(d.getSeconds())}`;
  }

  // ★ encodeJpeg：RGBA 像素 → 沙箱 JPEG（返回路径，失败返回 null）。
  //   buf 为 native 管线产物（内存序 RGBA，captureLatestFrame/applyBeauty 输出）
  async encodeJpeg(ctx: common.UIAbilityContext, buf: ArrayBuffer,
    w: number, h: number): Promise<string | null> {
    let pixelMap: image.PixelMap | null = null;
    let packer: image.ImagePacker | null = null;
    try {
      const opts: image.InitializationOptions = {
        size: { width: w, height: h },
        srcPixelFormat: image.PixelMapFormat.RGBA_8888,
        editable: true
      };
      pixelMap = image.createPixelMapSync(buf, opts);
      this.drawAigcLabel(pixelMap, w, h);
      packer = image.createImagePacker();
      const data = await packer.packing(pixelMap, { format: 'image/jpeg', quality: 95 });
      const withMeta = this.insertJpegAigc(data);
      const path = `${ctx.cacheDir}/beauty_${Date.now()}.jpg`;
      const f = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      fs.writeSync(f.fd, withMeta);
      fs.closeSync(f);
      return path;
    } catch (e) {
      const err = e as BusinessError;
      console.error(`[MediaController] encodeJpeg failed: ${err.message}`);
      return null;
    } finally {
      if (packer) { packer.release(); }
      if (pixelMap) { pixelMap.release(); }
    }
  }

  /**
   * 保存文件到系统相册
   * ① 直接入库（无弹窗，需 ohos.permission.WRITE_IMAGEVIDEO）；
   *   权限被拒时回退系统保存确认弹窗（无需权限，需用户点击确认）
   */
  async saveToGallery(ctx: common.UIAbilityContext, srcPath: string): Promise<SaveResult> {
    try {
      if (!fs.accessSync(srcPath)) {
        console.error(`[MediaController] file not exist: ${srcPath}`);
        return { success: false, reason: 'not_exist' };
      }

      // ① 直接入库（无弹窗）
      try {
        const srcUri = fileUri.getUriFromPath(srcPath);
        const helper = photoAccessHelper.getPhotoAccessHelper(ctx);
        const req = photoAccessHelper.MediaAssetChangeRequest.createImageAssetRequest(ctx, srcUri);
        await helper.applyChanges(req);
        console.info(`[MediaController] direct save ok: ${srcPath}`);
        return { success: true, reason: 'success' };
      } catch (e1) {
        const err1 = e1 as BusinessError;
        console.warn(`[MediaController] direct save failed: ${err1.code} ${err1.message}, fallback to dialog`);
      }

      // ② 回退：系统保存确认弹窗（URI 必须由 getUriFromPath 生成，
      //    手工拼的 URI 无应用授权 authority → 保存扩展收到空 fds 报 uris invalid）
      const helper = photoAccessHelper.getPhotoAccessHelper(ctx);
      let desFileUris: Array<string> = [];
      let dialogErr: BusinessError | null = null;
      for (let attempt = 0; attempt < 2; attempt++) {
        try {
          const srcUri = fileUri.getUriFromPath(srcPath).toString();
          desFileUris = await helper.showAssetsCreationDialog(
            [srcUri],
            [{
              title: this.buildBeautyTitle(),
              fileNameExtension: 'jpg',
              photoType: photoAccessHelper.PhotoType.IMAGE,
              subtype: photoAccessHelper.PhotoSubtype.DEFAULT,
            }]
          );
          dialogErr = null;
          break;
        } catch (e2) {
          const err2 = e2 as BusinessError;
          console.error(`[MediaController] save dialog attempt ${attempt} failed: ${err2.code} ${err2.message}`);
          if (err2.code === 14000011 && attempt === 0) {
            await new Promise<void>((resolve: () => void) => { setTimeout(resolve, 1500); });
            continue;
          }
          dialogErr = err2;
          break;
        }
      }
      if (dialogErr !== null) {
        if (dialogErr.code === 14000011) {
          return { success: false, reason: 'timeout', errorCode: dialogErr.code };
        }
        return { success: false, reason: 'unknown', errorCode: dialogErr.code };
      }

      // 用户确认保存
      if (desFileUris && desFileUris.length > 0) {
        const destUri = desFileUris[0];
        const srcFile = fs.openSync(srcPath, fs.OpenMode.READ_ONLY);
        const destFile = fs.openSync(destUri, fs.OpenMode.READ_WRITE);
        fs.copyFileSync(srcFile.fd, destFile.fd);
        fs.closeSync(srcFile);
        fs.closeSync(destFile);
        return { success: true, reason: 'success' };
      }

      // 返回空数组：用户主动取消
      console.warn(`[MediaController] save to gallery canceled by user`);
      return { success: false, reason: 'canceled' };
    } catch (e) {
      const err = e as BusinessError;
      console.error(`[MediaController] saveToGallery failed: ${err.code} ${err.message}`);
      return { success: false, reason: 'unknown', errorCode: err.code };
    }
  }
}
