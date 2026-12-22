// ═══════════════════════════════════════════════════════════════════
// ShutterButton —— 大快门：渐变光圈 + 中心放射脉冲 + 环间流动光点 + 按压反馈
//   从 Index.ets 抽离，减少主页面体积。
// ═══════════════════════════════════════════════════════════════════
@Component
export struct ShutterButton {
  @Prop disabled: boolean = false;   // 处理中/结果展示时变半透明
  onCapture: () => void = () => {};

  @State private pressed: boolean = false;
  @State private scaleV: number = 1.0;
  @State private ringScale: number = 1.0;
  @State private ringOpacity: number = 0.0;
  @State private pulse: number = 0.96;
  @State private pulseOpacity: number = 0.50;
  @State private flowAngle: number = 0;
  private pulseTimer: number = -1;
  private flowTimer: number = -1;

  aboutToAppear(): void {
    this.pulseTimer = setInterval(() => {
      this.pulse = 0.96;
      this.pulseOpacity = 0.50;
      this.getUIContext().animateTo({ duration: 1500, curve: Curve.EaseOut }, () => {
        this.pulse = 1.34;
        this.pulseOpacity = 0;
      });
    }, 1650);
    this.flowTimer = setInterval(() => {
      this.flowAngle = 0;
      this.getUIContext().animateTo({ duration: 2600, curve: Curve.Linear }, () => {
        this.flowAngle = 360;
      });
    }, 2700);
  }

  aboutToDisappear(): void {
    if (this.pulseTimer >= 0) {
      clearInterval(this.pulseTimer);
      this.pulseTimer = -1;
    }
    if (this.flowTimer >= 0) {
      clearInterval(this.flowTimer);
      this.flowTimer = -1;
    }
  }

  private releaseRipple(): void {
    this.ringScale = 1.0;
    this.ringOpacity = 0.65;
    this.getUIContext().animateTo({ duration: 420, curve: Curve.EaseOut }, () => {
      this.ringScale = 1.45;
      this.ringOpacity = 0.0;
    });
  }

  build() {
    Stack() {
      // 中心放射脉冲
      Column()
        .width(78).height(78)
        .borderRadius(39)
        .border({ width: 1.5, color: 'rgba(255,143,177,0.55)' })
        .scale({ x: this.pulse, y: this.pulse })
        .opacity(this.pulseOpacity)
        .hitTestBehavior(HitTestMode.None)

      // 松开时的扩散波纹
      Column()
        .width(86).height(86)
        .borderRadius(43)
        .border({ width: 2, color: '#FF8FB1' })
        .scale({ x: this.ringScale, y: this.ringScale })
        .opacity(this.ringOpacity)
        .hitTestBehavior(HitTestMode.None)

      // 常态光圈：粉 → 玫粉 → 紫
      Column()
        .width(86).height(86)
        .borderRadius(43)
        .linearGradient({ angle: 135,
          colors: [['#FFB3C9', 0.0], ['#FF6B8A', 0.55], ['#B48DFF', 1.0]] })
        .opacity(this.pressed ? 0 : 1)
        .shadow({ radius: 16, color: 'rgba(155,107,255,0.55)', offsetY: 2 })

      // 按压光圈：深玫粉 → 浅粉
      Column()
        .width(86).height(86)
        .borderRadius(43)
        .linearGradient({ angle: 135,
          colors: [['#FF3F79', 0.0], ['#FF9DBB', 1.0]] })
        .opacity(this.pressed ? 1 : 0)
        .shadow({ radius: 20, color: 'rgba(255,107,138,0.65)', offsetY: 2 })

      // 环间流动光点：沿外环与内芯之间匀速绕圈
      Stack({ alignContent: Alignment.TopStart }) {
        Column()
          .width(5).height(5)
          .borderRadius(3)
          .backgroundColor('#FFFFFF')
          .shadow({ radius: 9, color: 'rgba(255,180,210,0.95)' })
          .position({ x: 36, y: 2 })
      }
      .width(77).height(77)
      .rotate({ angle: this.flowAngle })
      .hitTestBehavior(HitTestMode.None)

      // 内芯：iOS 风格扁平白 + 反射过渡色
      Column()
        .width(68).height(68)
        .borderRadius(34)
        .linearGradient({
          angle: 160,
          colors: this.disabled ?
            [['rgba(255,255,255,0.30)', 0.0], ['rgba(255,255,255,0.14)', 1.0]] :
            (this.pressed ?
              [['#FFF3F8', 0.0], ['#FFD3E2', 0.55], ['#FFB8CD', 1.0]] :
              [['#FFFFFF', 0.0], ['#F7F9FC', 0.55], ['#E7ECF4', 1.0]])
        })
        .border({ width: 0.5, color: 'rgba(255,255,255,0.85)' })
        .shadow({ radius: 6, color: 'rgba(0,0,0,0.10)', offsetY: 1 })

      // 顶部高光
      Column()
        .width(42).height(16)
        .borderRadius(8)
        .linearGradient({ angle: 180,
          colors: [['rgba(255,255,255,0.75)', 0.0], ['rgba(255,255,255,0)', 1.0]] })
        .translate({ y: -15 })
        .hitTestBehavior(HitTestMode.None)
      // 底部柔和反光
      Column()
        .width(34).height(10)
        .borderRadius(5)
        .linearGradient({ angle: 0,
          colors: [['rgba(255,143,177,0)', 0.0], ['rgba(255,143,177,0.20)', 1.0]] })
        .translate({ y: 18 })
        .hitTestBehavior(HitTestMode.None)
    }
    .scale({ x: this.scaleV, y: this.scaleV })
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Down) {
        this.getUIContext().animateTo({ duration: 100, curve: Curve.EaseOut }, () => {
          this.pressed = true;
          this.scaleV = 0.86;
          this.ringOpacity = 0.45;
          this.ringScale = 0.92;
        });
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.getUIContext().animateTo({ duration: 280, curve: Curve.Friction }, () => {
          this.pressed = false;
          this.scaleV = 1.0;
          this.ringOpacity = 0;
          this.ringScale = 1.0;
        });
        if (event.type === TouchType.Up) {
          this.releaseRipple();
          this.onCapture();
        }
      }
    })
  }
}
