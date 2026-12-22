// ═══════════════════════════════════════════════════════════════════
// StarDbStatus —— 明星库状态：文字 + 无框更新按钮 + 整行浅灰线（粉色光点循环）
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

  @State private lineX: number = 0;
  @State private lineW: number = 160;
  private timer: number = -1;

  aboutToAppear(): void {
    this.timer = setInterval(() => {
      this.lineX = 0;
      const end = Math.max(24, this.lineW - 7);
      this.getUIContext().animateTo({ duration: 1100, curve: Curve.Linear }, () => {
        this.lineX = end;
      });
    }, 1280);
  }

  aboutToDisappear(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  build() {
    Column({ space: 4 }) {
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
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .borderRadius(14)
          .backgroundColor('rgba(255,107,138,0.12)')
        } else {
          Text('更新明星数据库')
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor('#FF8FB1')
            .padding({ left: 14, right: 14, top: 6, bottom: 6 })
            .borderRadius(14)
            .backgroundColor('rgba(255,107,138,0.12)')
            .onClick(() => { this.onUpdate(); })
        }
      }
      .alignItems(VerticalAlign.Center)

      // 整行浅灰细线 + 粉色发光点循环滑动
      Stack({ alignContent: Alignment.Start }) {
        Column()
          .width('100%')
          .height(2)
          .borderRadius(1)
          .backgroundColor('rgba(255,255,255,0.22)')
        Stack({ alignContent: Alignment.Center }) {
          Column()
            .width(10)
            .height(10)
            .borderRadius(5)
            .backgroundColor('rgba(255,107,138,0.55)')
            .blur(4)
          Column()
            .width(6)
            .height(6)
            .borderRadius(3)
            .backgroundColor('#FF8FB1')
            .shadow({ radius: 8, color: 'rgba(255,107,138,0.95)' })
          Column()
            .width(2)
            .height(2)
            .borderRadius(1)
            .backgroundColor('#FFFFFF')
        }
        .width(10)
        .height(10)
        .translate({ x: this.lineX, y: -4 })
      }
      .width('100%')
      .height(10)
      .onAreaChange((_: Area, n: Area) => {
        const w = parseFloat(`${n.width}`);
        if (isFinite(w) && w > 0) this.lineW = w;
      })

      if (this.status !== '') {
        Text(this.status)
          .fontSize(12)
          .fontColor(this.pending ? '#FFC857' : 'rgba(255,255,255,0.78)')
          .maxLines(2)
      }
    }
    .alignItems(HorizontalAlign.Start)
  }
}
