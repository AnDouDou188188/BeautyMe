// ═══════════════════════════════════════════════════════════════════
// BeautyProgressEffect —— 处理中动效：渐变圆环进度 + 光点指示 + 柔和氛围光
//   去掉了上升横条/底部进度条，只保留中央圆环与呼吸光晕，更时尚克制。
// ═══════════════════════════════════════════════════════════════════
@Component
export struct BeautyProgressEffect {
  private ctx: CanvasRenderingContext2D =
    new CanvasRenderingContext2D(new RenderingContextSettings(true));
  @State private pct: number = 4;
  private timer: number = -1;
  private frame: number = 0;
  private orbit: number = 0;

  aboutToAppear(): void {
    this.orbit = Math.random() * Math.PI * 2;
    this.timer = setInterval(() => {
      this.tick();
    }, 50);
  }

  aboutToDisappear(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  private tick(): void {
    this.frame++;
    // 渐近逼近 92%：前期快、后期慢，观感贴合真实耗时
    // 接近完成时也保持缓慢前进，避免长时间卡在固定百分比
    if (this.pct < 98) {
      const gap = 98 - this.pct;
      this.pct = this.pct + gap * 0.018 + (gap < 6 ? 0.03 : 0.10);
      if (this.pct > 98) this.pct = 98;
    }
    this.draw();
  }

  private mix(c1: number[], c2: number[], t: number): string {
    const r = Math.round(c1[0] + (c2[0] - c1[0]) * t);
    const g = Math.round(c1[1] + (c2[1] - c1[1]) * t);
    const b = Math.round(c1[2] + (c2[2] - c1[2]) * t);
    return `rgb(${r},${g},${b})`;
  }

  // 沿进度插值：青 → 紫 → 玫粉
  private ringColor(t: number): string {
    if (t < 0.55) {
      return this.mix([99, 230, 255], [140, 123, 255], t / 0.55);
    }
    return this.mix([140, 123, 255], [255, 111, 184], (t - 0.55) / 0.45);
  }

  private drawAmbient(w: number, h: number, cx: number, cy: number, R: number): void {
    // 中央柔光呼吸
    const pulse = 0.86 + 0.14 * Math.sin(this.frame * 0.10);
    const g = this.ctx.createRadialGradient(cx, cy, R * 0.2, cx, cy, R * 2.1 * pulse);
    g.addColorStop(0, 'rgba(255,111,184,0.16)');
    g.addColorStop(0.45, 'rgba(140,123,255,0.10)');
    g.addColorStop(1, 'rgba(99,230,255,0.0)');
    this.ctx.fillStyle = g;
    this.ctx.beginPath();
    this.ctx.arc(cx, cy, R * 2.1 * pulse, 0, Math.PI * 2);
    this.ctx.fill();

    // 外圈缓慢旋转的细光弧，增加精致感
    const a0 = this.orbit + this.frame * 0.010;
    for (let i = 0; i < 3; i++) {
      const a = a0 + i * (Math.PI * 2 / 3);
      this.ctx.strokeStyle = i === 0 ? 'rgba(255,143,177,0.20)' : 'rgba(140,200,255,0.14)';
      this.ctx.lineWidth = 1.2;
      this.ctx.beginPath();
      this.ctx.arc(cx, cy, R + 16, a, a + 0.55);
      this.ctx.stroke();
    }
  }

  private drawRing(w: number, h: number): void {
    const cx = w / 2;
    const cy = h * 0.44;
    const R = Math.min(w, h) * 0.155;
    const lw = Math.max(5, R * 0.065);

    this.drawAmbient(w, h, cx, cy, R);

    // 轨道
    this.ctx.strokeStyle = 'rgba(255,255,255,0.12)';
    this.ctx.lineWidth = lw;
    this.ctx.beginPath();
    this.ctx.arc(cx, cy, R, 0, Math.PI * 2);
    this.ctx.stroke();

    // 渐变进度弧：分段绘制，颜色沿进度平滑过渡
    const start = -Math.PI / 2;
    const sweep = Math.PI * 2 * this.pct / 100;
    const seg = 140;
    this.ctx.lineWidth = lw;
    this.ctx.lineCap = 'round';
    for (let i = 0; i < seg; i++) {
      const t0 = i / seg;
      const t1 = (i + 1) / seg;
      this.ctx.strokeStyle = this.ringColor(t0);
      this.ctx.beginPath();
      this.ctx.arc(cx, cy, R, start + sweep * t0, start + sweep * t1 + 0.006);
      this.ctx.stroke();
    }

    // 当前进度光点：外层光晕 + 白色亮点
    const ang = start + sweep;
    const px = cx + Math.cos(ang) * R;
    const py = cy + Math.sin(ang) * R;
    const glow = this.ctx.createRadialGradient(px, py, 0, px, py, lw * 2.6);
    glow.addColorStop(0, 'rgba(255,255,255,0.95)');
    glow.addColorStop(0.35, 'rgba(255,143,177,0.75)');
    glow.addColorStop(1, 'rgba(255,111,184,0)');
    this.ctx.fillStyle = glow;
    this.ctx.beginPath();
    this.ctx.arc(px, py, lw * 2.6, 0, Math.PI * 2);
    this.ctx.fill();
    this.ctx.fillStyle = '#FFFFFF';
    this.ctx.beginPath();
    this.ctx.arc(px, py, lw * 0.42, 0, Math.PI * 2);
    this.ctx.fill();

    // 中央百分比
    const txt = `${Math.round(this.pct)}%`;
    this.ctx.textAlign = 'center';
    this.ctx.textBaseline = 'middle';
    this.ctx.fillStyle = 'rgba(255,255,255,0.97)';
    this.ctx.font = `bold ${Math.round(R * 0.52)}px sans-serif`;
    this.ctx.fillText(txt, cx, cy - R * 0.04);
    this.ctx.fillStyle = 'rgba(255,255,255,0.55)';
    this.ctx.font = `${Math.round(R * 0.13)}px sans-serif`;
    this.ctx.fillText('AI BEAUTY', cx, cy + R * 0.38);
  }

  private draw(): void {
    const w = this.ctx.width;
    const h = this.ctx.height;
    if (w <= 0 || h <= 0) return;
    this.ctx.clearRect(0, 0, w, h);
    this.drawRing(w, h);
  }

  build() {
    Canvas(this.ctx)
      .width('100%')
      .height('100%')
      .onReady(() => {
        this.draw();
      })
      .hitTestBehavior(HitTestMode.None)
  }
}

