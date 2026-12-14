// ★ 手机内置相机会话管理（@ohos.multimedia.camera / CameraKit）——BeautyMe 版：
//   仅前后置手机摄像头（USB/UVC 已移除）。
//   职责：预览档位选择（上限 1080p）、双 PreviewOutput 输出
//   （XComponent 显示 surface + ImageReceiver surface 送 native 管线）、
//   变焦范围查询；init/switchTo 把实际选中设备的传感器角度、位置、
//   预览尺寸暴露给 Index.ets——渲染侧据此决定旋转/镜像与 native 管线对齐
import { camera } from '@kit.CameraKit';
import { common } from '@kit.AbilityKit';

export class CameraService {
  private cameraManager: camera.CameraManager | null = null;
  // ★ 当前相机会话：init/switchTo 各建一个，release 后置空
  private captureSession: camera.CaptureSession | null = null;
  // ★ 当前会话支持的变焦区间（捏合手势夹紧用）
  private zoomRange: [number, number] = [1.0, 1.0];
  // ★ 当前会话实际选中的相机设备信息（供渲染侧决定旋转/镜像）
  private activeOrientation: number = 0;
  private activePosition: camera.CameraPosition = camera.CameraPosition.CAMERA_POSITION_BACK;
  // ★ 当前会话实际选中的预览档位尺寸：init 完成后 Index 用它对齐 native 管线
  private activePreviewSize: [number, number] = [640, 480];
  // ★ 当前会话选中摄像头的型号描述（如"手机后置主摄"）
  private activeLabel: string = '手机后置主摄';

  // ★ init：按 position（0=后置 1=前置）选择设备并配置会话
  async init(context: common.UIAbilityContext,
    displaySurfaceId: string,
    secondSurfaceId: string,
    position: number): Promise<void> {
    this.cameraManager = camera.getCameraManager(context);
    const target = this.pickDevice(position);
    if (!target) throw new Error('no camera available');

    // ★ 记录实际选中设备：cameraOrientation 供渲染旋转、cameraPosition 供前摄镜像判断
    this.activeOrientation = target.cameraOrientation;
    this.activePosition = target.cameraPosition;
    this.activeLabel = this.describeDevice(target);
    console.info(`[CameraService] target cameraId=${target.cameraId} ` +
      `orientation=${target.cameraOrientation} position=${target.cameraPosition} ` +
      `label=${this.activeLabel}`);

    await this.configureSession(target, displaySurfaceId, secondSurfaceId);
  }

  // ★ switchTo：切换前后摄的唯一入口——先完整 release 旧会话再重建
  //   （相机硬件不支持两个 CaptureSession 并存，必须先释放后重建）
  async switchTo(context: common.UIAbilityContext,
    displaySurfaceId: string,
    secondSurfaceId: string,
    position: number): Promise<void> {
    await this.release();
    this.cameraManager = camera.getCameraManager(context);
    await this.init(context, displaySurfaceId, secondSurfaceId, position);
  }

  // ★ pickDevice：按位置枚举设备（前后摄）；找不到目标位置时回退任意可用摄像头
  private pickDevice(position: number): camera.CameraDevice | null {
    const mgr = this.cameraManager;
    if (!mgr) return null;
    const cams = mgr.getSupportedCameras();
    const want = position === 1
      ? camera.CameraPosition.CAMERA_POSITION_FRONT
      : camera.CameraPosition.CAMERA_POSITION_BACK;
    let fallback: camera.CameraDevice | null = null;
    for (let i = 0; i < cams.length; i++) {
      if (cams[i].cameraPosition === want) return cams[i];
      if (!fallback) fallback = cams[i];
    }
    return fallback;
  }

  // ★ configureSession：组装会话——input + 显示 PreviewOutput + 推理 PreviewOutput
  //   （双 surface 均为 PreviewOutput），输出挂载必须在 beginConfig/commitConfig 之间完成
  private async configureSession(device: camera.CameraDevice,
    displaySurfaceId: string,
    secondSurfaceId: string): Promise<void> {
    const mgr = this.cameraManager;
    if (!mgr) throw new Error('cameraManager null');

    const input = mgr.createCameraInput(device);
    await input.open();

    const cap = mgr.getSupportedOutputCapability(device, camera.SceneMode.NORMAL_PHOTO);
    const displayProfile = this.pickPreviewProfile(cap.previewProfiles);
    console.info(`[CameraService] displayProfile ${displayProfile.size.width}x${displayProfile.size.height} ` +
      `fmt=${displayProfile.format}`);
    // ★ 记录实际选中的预览档位：init 完成后 Index 用它对齐 native 管线处理尺寸
    this.activePreviewSize = [displayProfile.size.width, displayProfile.size.height];
    const displayOutput = mgr.createPreviewOutput(displayProfile, displaySurfaceId);
    const aiProfile = this.pickPreviewProfile(cap.previewProfiles);
    const secondOutput = mgr.createPreviewOutput(aiProfile, secondSurfaceId);

    this.captureSession = mgr.createCaptureSession();
    this.captureSession.beginConfig();
    this.captureSession.addInput(input);
    this.captureSession.addOutput(displayOutput);
    this.captureSession.addOutput(secondOutput);
    await this.captureSession.commitConfig();
    await this.captureSession.start();

    try {
      const ps = this.captureSession as Object as camera.PhotoSession;
      const range = ps.getZoomRatioRange();
      if (range && range.length >= 2) this.zoomRange = [range[0], range[1]];
    } catch (_) {}
  }

  // ★ 分辨率策略：取摄像头支持的最高分辨率；上限 1280x720——
  //   实时美颜（磨皮双边 + 大眼/瘦脸 remap）在相机回调线程逐帧执行，
  //   1080p 竖屏（2MP）下美颜耗时接近帧预算导致预览掉帧/抖动；720p
  //   （0.9MP）让美颜耗时降到一半以下，取景明显更顺畅（画质轻微变软，
  //   自拍观感可接受）。面积并列时取更宽的
  private pickPreviewProfile(profiles: camera.Profile[]): camera.Profile {
    const CAP = 1280 * 720;
    let best: camera.Profile | null = null;
    let bestArea = -1;
    for (let i = 0; i < profiles.length; i++) {
      const p = profiles[i];
      const area = p.size.width * p.size.height;
      if (area > CAP) continue;
      const better = best === null || area > bestArea
        || (area === bestArea && p.size.width > best.size.width);
      if (better) {
        best = p;
        bestArea = area;
      }
    }
    return best !== null ? best : profiles[0];
  }

  // ★ 变焦下发：捏合手势换算出的倍率直接交给系统（超范围由系统夹紧）
  setZoomRatio(ratio: number): void {
    if (!this.captureSession) return;
    try {
      const ps = this.captureSession as Object as camera.PhotoSession;
      ps.setZoomRatio(ratio);
    } catch (_) {}
  }

  getZoomRange(): [number, number] { return this.zoomRange; }

  // ★ 摄像头型号描述：位置（前置/后置）+ 类型（主摄/广角/长焦/深感）
  private describeDevice(d: camera.CameraDevice): string {
    let pos = '手机';
    if (d.cameraPosition === camera.CameraPosition.CAMERA_POSITION_FRONT) pos = '手机前置';
    else if (d.cameraPosition === camera.CameraPosition.CAMERA_POSITION_BACK) pos = '手机后置';
    let type = '主摄';
    if (d.cameraType === camera.CameraType.CAMERA_TYPE_WIDE_ANGLE) type = '广角';
    else if (d.cameraType === camera.CameraType.CAMERA_TYPE_ULTRA_WIDE) type = '超广角';
    else if (d.cameraType === camera.CameraType.CAMERA_TYPE_TELEPHOTO) type = '长焦';
    else if (d.cameraType === camera.CameraType.CAMERA_TYPE_TRUE_DEPTH) type = '深感';
    return pos + type;
  }

  getActiveLabel(): string { return this.activeLabel; }
  // ★ 当前会话选中设备的传感器安装角度（CameraDevice.cameraOrientation）
  getActiveOrientation(): number { return this.activeOrientation; }
  // ★ 当前会话实际选中的预览档位尺寸（宽x高，相机坐标系）
  getActivePreviewSize(): [number, number] { return this.activePreviewSize; }
  // ★ 当前会话选中设备的位置
  getActivePosition(): camera.CameraPosition { return this.activePosition; }
  // ★ 是否前置摄像头（渲染需要水平镜像，对齐前摄自拍镜像预览）
  isFrontCamera(): boolean {
    return this.activePosition === camera.CameraPosition.CAMERA_POSITION_FRONT;
  }

  // ★ release：停止并释放当前会话（异常吞掉——切换路径上不允许半路抛出）
  async release(): Promise<void> {
    if (this.captureSession) {
      try { await this.captureSession.stop(); } catch (_) {}
      try { await this.captureSession.release(); } catch (_) {}
      this.captureSession = null;
    }
  }
}
