// ★ StarTransitionFx：相似明星结果的 10 种入场过渡动画（随机一种）。
//   纯数据类：页面读取 spec 里的起始值，用 animateTo 把状态推到终值，
//   不持有 UI 状态，避免与页面 V1 状态管理混用。
export interface StarFxSpec {
  id: number;
  name: string;
  duration: number;     // 动画时长 ms
  delay: number;        // 延迟 ms
  curve: Curve;
  fromOpacity: number;  // 起始透明度
  fromScale: number;    // 起始缩放
  fromRotateZ: number;  // 起始平面旋转（deg）
  fromRotateY: number;  // 起始 3D 翻转（deg）
  fromX: number;        // 起始水平位移（vp）
  fromY: number;        // 起始垂直位移（vp）
  dimStart: number;     // 背景遮罩起始不透明度
  flash: boolean;       // 是否叠加闪白过场
}

export class StarTransitionFx {
  static readonly ALL: StarFxSpec[] = [
    // 01 星芒绽放：从小放大 + 淡入
    { id: 1, name: '星芒绽放', duration: 460, delay: 0, curve: Curve.FastOutSlowIn,
      fromOpacity: 0.0, fromScale: 0.62, fromRotateZ: 0, fromRotateY: 0,
      fromX: 0, fromY: 0, dimStart: 0.0, flash: false },
    // 02 云端上浮：自下而上
    { id: 2, name: '云端上浮', duration: 420, delay: 0, curve: Curve.EaseOut,
      fromOpacity: 0.0, fromScale: 0.96, fromRotateZ: 0, fromRotateY: 0,
      fromX: 0, fromY: 70, dimStart: 0.0, flash: false },
    // 03 流光下坠：自上而下
    { id: 3, name: '流光下坠', duration: 420, delay: 0, curve: Curve.EaseOut,
      fromOpacity: 0.0, fromScale: 0.96, fromRotateZ: 0, fromRotateY: 0,
      fromX: 0, fromY: -70, dimStart: 0.0, flash: false },
    // 04 右侧滑入
    { id: 4, name: '侧影滑入', duration: 400, delay: 0, curve: Curve.FastOutSlowIn,
      fromOpacity: 0.0, fromScale: 1.0, fromRotateZ: 0, fromRotateY: 0,
      fromX: 110, fromY: 0, dimStart: 0.0, flash: false },
    // 05 左侧滑入
    { id: 5, name: '逆光滑入', duration: 400, delay: 0, curve: Curve.FastOutSlowIn,
      fromOpacity: 0.0, fromScale: 1.0, fromRotateZ: 0, fromRotateY: 0,
      fromX: -110, fromY: 0, dimStart: 0.0, flash: false },
    // 06 3D 翻牌
    { id: 6, name: '镜像翻牌', duration: 560, delay: 0, curve: Curve.EaseOut,
      fromOpacity: 0.15, fromScale: 0.98, fromRotateZ: 0, fromRotateY: 82,
      fromX: 0, fromY: 0, dimStart: 0.0, flash: false },
    // 07 旋转定格
    { id: 7, name: '旋转定格', duration: 480, delay: 0, curve: Curve.FastOutSlowIn,
      fromOpacity: 0.0, fromScale: 0.80, fromRotateZ: -10, fromRotateY: 0,
      fromX: 0, fromY: 0, dimStart: 0.0, flash: false },
    // 08 弹性心跳
    { id: 8, name: '弹性心跳', duration: 620, delay: 0, curve: Curve.Friction,
      fromOpacity: 0.0, fromScale: 0.48, fromRotateZ: 0, fromRotateY: 0,
      fromX: 0, fromY: 0, dimStart: 0.0, flash: false },
    // 09 闪白登场
    { id: 9, name: '闪白登场', duration: 380, delay: 40, curve: Curve.EaseOut,
      fromOpacity: 0.0, fromScale: 1.06, fromRotateZ: 0, fromRotateY: 0,
      fromX: 0, fromY: 0, dimStart: 0.0, flash: true },
    // 10 聚光收束：略大回缩
    { id: 10, name: '聚光收束', duration: 340, delay: 0, curve: Curve.Smooth,
      fromOpacity: 0.0, fromScale: 1.18, fromRotateZ: 0, fromRotateY: 0,
      fromX: 0, fromY: 0, dimStart: 0.0, flash: false }
  ];

  // ★ pick：随机一种（Math.random 足够，无重复约束）
  static pick(): StarFxSpec {
    const i = Math.floor(Math.random() * StarTransitionFx.ALL.length);
    return StarTransitionFx.ALL[i];
  }
}
