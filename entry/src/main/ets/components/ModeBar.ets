// 主界面模式条：四项等宽、小圆角
@Component
export struct ModeBar {
  @Prop mode: number = 3;
  onSwitch: (m: number) => void = () => {};

  build() {
    Row({ space: 6 }) {
      Text('相似明星')
        .fontSize(13)
        .fontWeight(this.mode === 3 ? FontWeight.Bold : FontWeight.Medium)
        .fontColor(this.mode === 3 ? '#F0417B' : 'rgba(255,255,255,0.82)')
        .layoutWeight(1)
        .height(34)
        .textAlign(TextAlign.Center)
        .borderRadius(10)
        .backgroundColor(this.mode === 3 ? '#FFFFFF' : 'rgba(255,255,255,0.10)')
        .onClick(() => { this.onSwitch(3); })
      Text('颜值')
        .fontSize(13)
        .fontWeight(this.mode === 0 ? FontWeight.Bold : FontWeight.Medium)
        .fontColor(this.mode === 0 ? '#F0417B' : 'rgba(255,255,255,0.82)')
        .layoutWeight(1)
        .height(34)
        .textAlign(TextAlign.Center)
        .borderRadius(10)
        .backgroundColor(this.mode === 0 ? '#FFFFFF' : 'rgba(255,255,255,0.10)')
        .onClick(() => { this.onSwitch(0); })
      Text('美颜')
        .fontSize(13)
        .fontWeight(this.mode === 1 ? FontWeight.Bold : FontWeight.Medium)
        .fontColor(this.mode === 1 ? '#F0417B' : 'rgba(255,255,255,0.82)')
        .layoutWeight(1)
        .height(34)
        .textAlign(TextAlign.Center)
        .borderRadius(10)
        .backgroundColor(this.mode === 1 ? '#FFFFFF' : 'rgba(255,255,255,0.10)')
        .onClick(() => { this.onSwitch(1); })
      Text('颜值挑战')
        .fontSize(13)
        .fontWeight(this.mode === 2 ? FontWeight.Bold : FontWeight.Medium)
        .fontColor(this.mode === 2 ? '#F0417B' : 'rgba(255,255,255,0.82)')
        .layoutWeight(1)
        .height(34)
        .textAlign(TextAlign.Center)
        .borderRadius(10)
        .backgroundColor(this.mode === 2 ? '#FFFFFF' : 'rgba(255,255,255,0.10)')
        .onClick(() => { this.onSwitch(2); })
    }
    .width('92%')
  }
}
