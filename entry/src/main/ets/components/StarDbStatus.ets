// ═══════════════════════════════════════════════════════════════════
// StarDbStatus —— 明星库状态（居中）+ 与文字同宽的波浪光点进度线
//   从 Index.ets 抽离，减少主页面体积。
// ═══════════════════════════════════════════════════════════════════
@Component
export struct StarDbStatus {
  @Prop ready: boolean = false;
  @Prop count: number = 0;
  @Prop hasNew: boolean = false;
  @Prop updating: boolean = false;
  @Prop status: string = '';
  @Prop pending: boolean = false;
  onUpdate: () => void = () => {};

  @State private rowW: number = 160;
  private ctx: CanvasRenderingContext2D =
    new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private timer: number = -1;
  private frame: number = 0;

  aboutToAppear(): void {
    this.timer = setInterval(() => {
      this.frame++;
      this.draw();
    }, 33);
  }

  aboutToDisappear(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  // 小幅度波浪尾迹：只留滑动经过的曲线，不画整条底线
  private draw(): void {
    const w = this.ctx.width;
    const h = this.ctx.height;
    if (w <= 0 || h <= 0) return;
    this.ctx.clearRect(0, 0, w, h);
    const cy = h * 0.55;
    const t = (this.frame * 0.011) % 1;
    const hx = t * w;
    const phase = this.frame * 0.12;
    const wave = (x: number): number => cy - Math.sin(x / w * Math.PI * 3 + phase) * 1.4;

    // 头部后方 34px 的波浪曲线，越靠后越淡
    const seg = 22;
    const step = 1.6;
    for (let k = 0; k < seg; k++) {
      const x1 = hx - (k + 1) * step;
      const x2 = hx - k * step;
      if (x1 < 0) break;
      const a = 0.45 * (1 - k / seg);
      this.ctx.strokeStyle = `rgba(255,143,177,${a.toFixed(3)})`;
      this.ctx.lineWidth = 1.1;
      this.ctx.lineCap = 'round';
      this.ctx.beginPath();
      this.ctx.moveTo(x1, wave(x1));
      this.ctx.lineTo(x2, wave(x2));
      this.ctx.stroke();
    }

    // 头部光点
    const g = this.ctx.createRadialGradient(hx, wave(hx), 0, hx, wave(hx), 6);
    g.addColorStop(0, 'rgba(255,255,255,0.95)');
    g.addColorStop(0.45, 'rgba(255,143,177,0.90)');
    g.addColorStop(1, 'rgba(255,107,138,0)');
    this.ctx.fillStyle = g;
    this.ctx.beginPath();
    this.ctx.arc(hx, wave(hx), 6, 0, Math.PI * 2);
    this.ctx.fill();
    this.ctx.fillStyle = '#FFFFFF';
    this.ctx.beginPath();
    this.ctx.arc(hx, wave(hx), 1.2, 0, Math.PI * 2);
    this.ctx.fill();
  }

  build() {
    Column({ space: 3 }) {
      Row({ space: 8 }) {
        Text(this.ready ? `明星库 ${this.count} 位` : '明星库未就绪')
          .fontSize(12)
          .fontColor(this.ready ? 'rgba(255,255,255,0.78)' : '#FFC857')
        if (this.hasNew) {
          Text('有新版本')
            .fontSize(12)
            .fontColor('#1A1A1A')
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(8)
            .backgroundColor('#FFB240')
        }
        if (this.updating) {
          Row({ space: 5 }) {
            LoadingProgress()
              .width(14)
              .height(14)
              .color('#FF8FB1')
            Text('更新中…')
              .fontSize(12)
              .fontColor('#FF8FB1')
          }
        } else {
          Text('更新明星数据库')
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor('#FF8FB1')
            .onClick(() => { this.onUpdate(); })
        }
      }
      .alignItems(VerticalAlign.Center)
      .onAreaChange((_: Area, n: Area) => {
        const w = parseFloat(`${n.width}`);
        if (isFinite(w) && w > 20) this.rowW = w;
      })

      // 与文字同宽的波浪光点线（不超出文字宽度）
      Canvas(this.ctx)
        .width(this.rowW)
        .height(12)
        .onReady(() => { this.draw(); })
        .hitTestBehavior(HitTestMode.None)

      if (this.status !== '') {
        Text(this.status)
          .fontSize(12)
          .fontColor(this.pending ? '#FFC857' : 'rgba(255,255,255,0.78)')
          .maxLines(2)
          .textAlign(TextAlign.Center)
      }
    }
    .alignItems(HorizontalAlign.Center)
  }
}
