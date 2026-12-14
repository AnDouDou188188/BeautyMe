// ╔═══════════════════════════════════════════════════════════════════════════╗
// ║ BeautyProgressEffect —— 处理中科技感动效（Canvas 20fps）                      ║
// ╠═══════════════════════════════════════════════════════════════════════════╣
// ║ 【视觉】底部向上升起的渐变光幕（高度随进度增长）+ 随机特效（星点/涟漪/     ║
// ║   光斑/扫描线 四选一）+ 中央百分比 + 底部进度条 + 四角科技取景框。          ║
// ║ 【进度】native 任务是单次秒级调用，无真实回调 → 用渐近曲线逼近 92%，        ║
// ║   任务完成、组件卸载时立即消失，不会出现"卡在 100%"的观感。                ║
// ╚═══════════════════════════════════════════════════════════════════════════╝

// ★ 动效粒子（位置归一化到画布宽高，尺寸随画布缩放）
class FxParticle {
  x: number = 0;
  y: number = 0;
  r: number = 0;
  vy: number = 0;
  a: number = 0;
  phase: number = 0;
  constructor(x: number, y: number, r: number, vy: number, a: number, phase: number) {
    this.x = x;
    this.y = y;
    this.r = r;
    this.vy = vy;
    this.a = a;
    this.phase = phase;
  }
}

@Component
export struct BeautyProgressEffect {
  private ctx: CanvasRenderingContext2D =
    new CanvasRenderingContext2D(new RenderingContextSettings(true));
  @State private pct: number = 4;
  private timer: number = -1;
  private style: number = 0;
  private frame: number = 0;
  private parts: FxParticle[] = [];

  aboutToAppear(): void {
    this.style = Math.floor(Math.random() * 4);
    const n = 26;
    for (let i = 0; i < n; i++) {
      const rnd = Math.random();
      this.parts.push(new FxParticle(
        rnd,
        Math.random(),
        1.2 + Math.random() * 2.6,
        0.004 + Math.random() * 0.010,
        0.35 + Math.random() * 0.55,
        Math.random() * Math.PI * 2
      ));
    }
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
    // 渐近逼近 92%：前期快、后期慢，观感与真实耗时解耦
    if (this.pct < 92) {
      this.pct = this.pct + (92 - this.pct) * 0.022 + 0.12;
      if (this.pct > 92) this.pct = 92;
    }
    for (let i = 0; i < this.parts.length; i++) {
      const p = this.parts[i];
      p.y -= p.vy;
      if (p.y < -0.05) {
        p.y = 1.05;
        p.x = Math.random();
      }
    }
    this.draw();
  }

  private drawVeil(w: number, h: number): void {
    const top = h * (1 - this.pct / 100);
    const g = this.ctx.createLinearGradient(0, h, 0, top);
    g.addColorStop(0, 'rgba(46,196,255,0.30)');
    g.addColorStop(0.55, 'rgba(120,108,255,0.16)');
    g.addColorStop(1, 'rgba(255,110,190,0.0)');
    this.ctx.fillStyle = g;
    this.ctx.fillRect(0, top, w, h - top);
    // 光幕前沿亮线
    this.ctx.strokeStyle = 'rgba(140,240,255,0.75)';
    this.ctx.lineWidth = 1.5;
    this.ctx.beginPath();
    this.ctx.moveTo(0, top);
    this.ctx.lineTo(w, top);
    this.ctx.stroke();
  }

  private drawStars(w: number, h: number): void {
    for (let i = 0; i < this.parts.length; i++) {
      const p = this.parts[i];
      const tw = 0.55 + 0.45 * Math.sin(this.frame * 0.15 + p.phase);
      this.ctx.fillStyle = `rgba(180,240,255,${(p.a * tw).toFixed(3)})`;
      this.ctx.beginPath();
      this.ctx.arc(p.x * w, p.y * h, p.r, 0, Math.PI * 2);
      this.ctx.fill();
    }
  }

  private drawRipples(w: number, h: number): void {
    const cx = w / 2;
    const cy = h * 0.62;
    for (let k = 0; k < 5; k++) {
      const ph = (this.frame * 0.012 + k * 0.2) % 1;
      const rad = ph * w * 0.62;
      this.ctx.strokeStyle = `rgba(120,225,255,${(0.30 * (1 - ph)).toFixed(3)})`;
      this.ctx.lineWidth = 1.5;
      this.ctx.beginPath();
      this.ctx.arc(cx, cy, rad, 0, Math.PI * 2);
      this.ctx.stroke();
    }
    for (let i = 0; i < this.parts.length; i++) {
      const p = this.parts[i];
      this.ctx.fillStyle = `rgba(255,255,255,${(p.a * 0.35).toFixed(3)})`;
      this.ctx.fillRect(p.x * w, p.y * h, p.r, p.r);
    }
  }

  private drawGlow(w: number, h: number): void {
    for (let i = 0; i < this.parts.length; i += 2) {
      const p = this.parts[i];
      const x = p.x * w;
      const y = p.y * h;
      const g = this.ctx.createRadialGradient(x, y, 0, x, y, p.r * 18);
      g.addColorStop(0, `rgba(150,230,255,${(p.a * 0.28).toFixed(3)})`);
      g.addColorStop(1, 'rgba(150,230,255,0)');
      this.ctx.fillStyle = g;
      this.ctx.beginPath();
      this.ctx.arc(x, y, p.r * 18, 0, Math.PI * 2);
      this.ctx.fill();
    }
  }

  private drawScan(w: number, h: number): void {
    const off = (this.frame * 2.2) % 26;
    this.ctx.strokeStyle = 'rgba(120,220,255,0.10)';
    this.ctx.lineWidth = 1;
    for (let y = h - off; y > -26; y -= 26) {
      this.ctx.beginPath();
      this.ctx.moveTo(0, y);
      this.ctx.lineTo(w, y);
      this.ctx.stroke();
    }
    this.ctx.strokeStyle = 'rgba(140,240,255,0.55)';
    this.ctx.lineWidth = 2;
    const sy = h - ((this.frame * 5.5) % h);
    this.ctx.beginPath();
    this.ctx.moveTo(0, sy);
    this.ctx.lineTo(w, sy);
    this.ctx.stroke();
  }

  private drawCorners(w: number, h: number): void {
    const m = 26;
    const len = 22;
    this.ctx.strokeStyle = 'rgba(150,235,255,0.55)';
    this.ctx.lineWidth = 2;
    this.ctx.beginPath();
    this.ctx.moveTo(m, m + len); this.ctx.lineTo(m, m); this.ctx.lineTo(m + len, m);
    this.ctx.moveTo(w - m - len, m); this.ctx.lineTo(w - m, m); this.ctx.lineTo(w - m, m + len);
    this.ctx.moveTo(m, h - m - len); this.ctx.lineTo(m, h - m); this.ctx.lineTo(m + len, h - m);
    this.ctx.moveTo(w - m - len, h - m); this.ctx.lineTo(w - m, h - m); this.ctx.lineTo(w - m, h - m - len);
    this.ctx.stroke();
  }

  private draw(): void {
    const w = this.ctx.width;
    const h = this.ctx.height;
    if (w <= 0 || h <= 0) return;
    this.ctx.clearRect(0, 0, w, h);
    this.drawVeil(w, h);
    if (this.style === 0) this.drawStars(w, h);
    else if (this.style === 1) this.drawRipples(w, h);
    else if (this.style === 2) this.drawGlow(w, h);
    else this.drawScan(w, h);
    this.drawCorners(w, h);
    // 中央百分比
    const txt = `${Math.round(this.pct)}%`;
    this.ctx.fillStyle = 'rgba(255,255,255,0.96)';
    this.ctx.font = 'bold 52px sans-serif';
    this.ctx.textAlign = 'center';
    this.ctx.textBaseline = 'middle';
    this.ctx.fillText(txt, w / 2, h * 0.50);
    this.ctx.fillStyle = 'rgba(255,255,255,0.55)';
    this.ctx.font = '13px sans-serif';
    this.ctx.fillText('AI BEAUTY ENGINE', w / 2, h * 0.50 + 48);
    // 底部进度条
    const bw = w * 0.56;
    const bx = (w - bw) / 2;
    const by = h * 0.76;
    this.ctx.fillStyle = 'rgba(255,255,255,0.16)';
    this.ctx.fillRect(bx, by, bw, 4);
    const bg = this.ctx.createLinearGradient(bx, by, bx + bw, by);
    bg.addColorStop(0, '#5FF3FF');
    bg.addColorStop(1, '#FF6FB8');
    this.ctx.fillStyle = bg;
    this.ctx.fillRect(bx, by, bw * this.pct / 100, 4);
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
