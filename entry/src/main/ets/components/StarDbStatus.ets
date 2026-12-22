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

  // 小幅度波浪 + 逐渐消失的尾部光点
  private draw(): void {
    const w = this.ctx.width;
    const h = this.ctx.height;
    if (w <= 0 || h <= 0) return;
    this.ctx.clearRect(0, 0, w, h);
    const cy = h * 0.55;
    // 浅灰底线
    this.ctx.strokeStyle = 'rgba(255,255,255,0.22)';
    this.ctx.lineWidth = 1.5;
    this.ctx.beginPath();
    this.ctx.moveTo(0, cy);
    this.ctx.lineTo(w, cy);
    this.ctx.stroke();

    const t = (this.frame * 0.011) % 1;      // 头部 0→1 循环
    const hx = t * w;
    const wave = (x: number): number => cy - Math.sin(x / w * Math.PI * 4) * 1.6;
    // 尾巴（长度约 26px，逐段变淡）
    for (let k = 1; k <= 10; k++) {
      const x = hx - k * 2.6;
      if (x < 0) continue;
      const a = 0.42 * (1 - k / 11);
      this.ctx.fillStyle = `rgba(255,143,177,${a.toFixed(3)})`;
      this.ctx.beginPath();
      this.ctx.arc(x, wave(x), 1.8 - k * 0.08, 0, Math.PI * 2);
      this.ctx.fill();
    }
    // 头部光点
    const g = this.ctx.createRadialGradient(hx, wave(hx), 0, hx, wave(hx), 7);
    g.addColorStop(0, 'rgba(255,255,255,0.95)');
    g.addColorStop(0.45, 'rgba(255,143,177,0.90)');
    g.addColorStop(1, 'rgba(255,107,138,0)');
    this.ctx.fillStyle = g;
    this.ctx.beginPath();
    this.ctx.arc(hx, wave(hx), 7, 0, Math.PI * 2);
    this.ctx.fill();
    this.ctx.fillStyle = '#FFFFFF';
    this.ctx.beginPath();
    this.ctx.arc(hx, wave(hx), 1.4, 0, Math.PI * 2);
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
