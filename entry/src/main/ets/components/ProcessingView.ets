import { BeautyProgressEffect } from './BeautyProgressEffect';

// 处理中浮层：圆环进度 + 任务文案
@Component
export struct ProcessingView {
  @Prop title: string = '';
  @Prop detail: string = '';

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('rgba(0,0,0,0.66)')
      BeautyProgressEffect()
      Column({ space: 6 }) {
        Text(this.title)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
        if (this.detail !== '') {
          Text(this.detail)
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.78)')
            .textAlign(TextAlign.Center)
            .maxLines(2)
        }
      }
      .padding({ left: 28, right: 28, top: 16, bottom: 18 })
      .borderRadius(10)
      .backgroundColor('rgba(20,22,30,0.55)')
      .backdropBlur(18)
      .border({ width: 1, color: 'rgba(120,230,255,0.28)' })
      .position({ x: '50%', y: '68%' })
      .translate({ x: '-50%' })
    }
    .width('100%')
    .height('100%')
    .hitTestBehavior(HitTestMode.Block)
  }
}
