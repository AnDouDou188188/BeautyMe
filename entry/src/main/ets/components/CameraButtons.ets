import { image } from '@kit.ImageKit';

// 相册入口：圆形粉色描边缩略图
@Component
export struct GalleryButton {
  @Prop thumb: image.PixelMap | null = null;
  onTap: () => void = () => {};

  build() {
    Stack() {
      if (this.thumb) {
        Image(this.thumb)
          .width('100%').height('100%')
          .objectFit(ImageFit.Cover)
          .borderRadius(26)
      } else {
        SymbolGlyph($r('sys.symbol.picture'))
          .fontSize(22)
          .fontColor(['#FF8FB1'])
      }
    }
    .width(52).height(52)
    .borderRadius(26)     // 这里是圆形按钮，保留圆形
    .backgroundColor('rgba(15,15,15,0.35)')
    .backdropBlur(10)
    .border({ width: 1.5, color: 'rgba(255,107,138,0.65)' })
    .onClick(() => { this.onTap(); })
  }
}

// 前后摄像头切换：前置人像/薄荷绿，后置相机/天蓝
@Component
export struct CameraSwitchButton {
  @Prop camPos: number = 1;
  onTap: () => void = () => {};

  build() {
    Column({ space: 2 }) {
      if (this.camPos === 1) {
        SymbolGlyph($r('sys.symbol.person_fill'))
          .fontSize(22)
          .fontColor(['#00EBB2'])
      } else {
        SymbolGlyph($r('sys.symbol.camera_fill'))
          .fontSize(22)
          .fontColor(['#50AAFF'])
      }
      Text(this.camPos === 1 ? '前置' : '后置')
        .fontSize(12)
        .fontColor(this.camPos === 1 ? '#00EBB2' : '#50AAFF')
    }
    .width(52).height(52)
    .borderRadius(26)     // 圆形按钮
    .justifyContent(FlexAlign.Center)
    .backgroundColor('rgba(15,15,15,0.35)')
    .backdropBlur(10)
    .border({ width: 1.5, color: this.camPos === 1 ?
      'rgba(0,235,178,0.65)' : 'rgba(80,170,255,0.65)' })
    .onClick(() => { this.onTap(); })
  }
}

