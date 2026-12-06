import { pasteboard } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  ThemePalette, RadiusTokens, CRIMSON_LIGHT, getRadiusTokens
} from './Theme';

export const QUARK_BACKUP_TITLE: string = '夸克网盘备用下载';
export const QUARK_BACKUP_FILE: string = '「SlayTheSpire2.diet.zip」';
export const QUARK_BACKUP_URL: string = 'https://pan.quark.cn/s/32c3d01e413f';
export const QUARK_BACKUP_CODE: string = 'r5aj';
export const QUARK_BACKUP_TIP: string = '下载后点击「本地导入」或直接拖入启动器即可';
export const QUARK_BACKUP_COPY_TEXT: string =
  '「SlayTheSpire2.diet.zip」\n链接：https://pan.quark.cn/s/32c3d01e413f\n提取码：r5aj';

/** Writes the Quark Netdisk backup link and extraction code to the system pasteboard. */
export async function copyQuarkBackupToClipboard(): Promise<boolean> {
  try {
    const data: pasteboard.PasteData = pasteboard.createData(
      pasteboard.MIMETYPE_TEXT_PLAIN,
      QUARK_BACKUP_COPY_TEXT
    );
    const board: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
    await board.setData(data);
    return true;
  } catch (e) {
    hilog.error(0x3301, 'HSLQuark', 'pasteboard setData failed: %{public}s', JSON.stringify(e));
    return false;
  }
}

/** Compact Quark Netdisk badge icon button for download screen headers. */
@Component
export struct QuarkBackupButton {
  @Prop theme: ThemePalette = CRIMSON_LIGHT;
  @Prop radius: RadiusTokens = getRadiusTokens('sharp');
  btnHeight: number = 30;
  onOpen: () => void = () => {};
  @State hovered: boolean = false;

  build() {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 6 }) {
        Image($r('app.media.quark_icon'))
          .width(16)
          .height(16)
          .borderRadius(4)
          .objectFit(ImageFit.Contain)
        Text('夸克网盘')
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.theme.isDark ? '#8EC0FF' : '#1D5FE6')
      }
      .alignItems(VerticalAlign.Center)
    }
    .height(this.btnHeight)
    .borderRadius(this.radius.btn)
    .padding({ left: 10, right: 12 })
    .backgroundColor(this.theme.isDark ? '#182948' : '#EEF5FF')
    .border({
      width: 1,
      color: this.hovered
        ? (this.theme.isDark ? '#5C9EFF' : '#3B82F6')
        : (this.theme.isDark ? '#2D4C82' : '#C4DBFF')
    })
    .onHover((hover: boolean) => { this.hovered = hover; })
    .onClick(() => { this.onOpen(); })
  }
}

/** Modal dialog showing the Quark Netdisk backup download link, extraction code, and one-click copy. */
@Component
export struct QuarkBackupModal {
  @Prop theme: ThemePalette = CRIMSON_LIGHT;
  @Prop radius: RadiusTokens = getRadiusTokens('sharp');
  animMs: number = 180;
  onClose: () => void = () => {};
  @State copyFeedback: string = '';
  @State copyOk: boolean = false;
  private feedbackTimerId: number = -1;

  aboutToDisappear(): void {
    if (this.feedbackTimerId !== -1) {
      clearTimeout(this.feedbackTimerId);
      this.feedbackTimerId = -1;
    }
  }

  private async handleCopy(): Promise<void> {
    const ok: boolean = await copyQuarkBackupToClipboard();
    if (this.feedbackTimerId !== -1) {
      clearTimeout(this.feedbackTimerId);
      this.feedbackTimerId = -1;
    }
    if (ok) {
      this.copyOk = true;
      this.copyFeedback = '已复制到剪贴板';
      this.getUIContext().getPromptAction().showToast({ message: '已复制到剪贴板' });
    } else {
      this.copyOk = false;
      this.copyFeedback = '复制失败，请长按上方链接或提取码手动复制';
      this.getUIContext().getPromptAction().showToast({ message: '复制失败，请手动复制' });
    }
    this.feedbackTimerId = setTimeout((): void => {
      this.copyFeedback = '';
      this.feedbackTimerId = -1;
    }, 2600);
  }

  build() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.theme.bgOverlay)
        .onClick(() => { this.onClose(); })

      Column({ space: 14 }) {
        Row({ space: 10 }) {
          Image($r('app.media.quark_icon'))
            .width(32)
            .height(32)
            .borderRadius(this.radius.item)
            .objectFit(ImageFit.Contain)

          Column({ space: 2 }) {
            Text(QUARK_BACKUP_TITLE)
              .fontSize(17)
              .fontColor(this.theme.fg)
              .fontWeight(FontWeight.Medium)
            Text('国内高速网盘分流 · 备用获取 Diet 游戏包')
              .fontSize(11)
              .fontColor(this.theme.fgSub)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          Button('×', { type: ButtonType.Normal })
            .width(30)
            .height(30)
            .borderRadius(this.radius.btn)
            .fontSize(16)
            .fontColor(this.theme.fgSub)
            .backgroundColor(this.theme.btnSec)
            .onClick(() => { this.onClose(); })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Column({ space: 10 }) {
          Row({ space: 8 }) {
            Text(QUARK_BACKUP_FILE)
              .fontSize(13)
              .fontColor(this.theme.fg)
              .fontWeight(FontWeight.Medium)
              .copyOption(CopyOptions.LocalDevice)
            Text('Diet 精简包')
              .fontSize(10)
              .fontColor(this.theme.onAccentSoft)
              .backgroundColor(this.theme.accentSoft)
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
              .borderRadius(this.radius.chip)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Row({ space: 6 }) {
            Text('链接：')
              .fontSize(12)
              .fontColor(this.theme.dim)
            Text(QUARK_BACKUP_URL)
              .fontSize(12)
              .fontFamily('monospace')
              .fontColor(this.theme.isDark ? '#8EC0FF' : '#1D5FE6')
              .layoutWeight(1)
              .wordBreak(WordBreak.BREAK_ALL)
              .copyOption(CopyOptions.LocalDevice)
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)

          Row({ space: 6 }) {
            Text('提取码：')
              .fontSize(12)
              .fontColor(this.theme.dim)
            Text(QUARK_BACKUP_CODE)
              .fontSize(13)
              .fontFamily('monospace')
              .fontWeight(FontWeight.Bold)
              .fontColor(this.theme.onAccentSoft)
              .backgroundColor(this.theme.accentSoft)
              .padding({ left: 8, right: 8, top: 2, bottom: 2 })
              .borderRadius(this.radius.chip)
              .copyOption(CopyOptions.LocalDevice)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .padding(14)
        .borderRadius(this.radius.item)
        .backgroundColor(this.theme.bgCardAlt)
        .border({ width: 1, color: this.theme.border })
        .alignItems(HorizontalAlign.Start)

        Row({ space: 8 }) {
          Row()
            .width(3)
            .height(12)
            .borderRadius(1.5)
            .backgroundColor(this.theme.accent)
          Text(QUARK_BACKUP_TIP)
            .fontSize(11)
            .fontColor(this.theme.fgSub)
            .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: 8, bottom: 8 })
        .borderRadius(this.radius.item)
        .backgroundColor(this.theme.bgInput)
        .alignItems(VerticalAlign.Center)

        if (this.copyFeedback.length > 0) {
          Text(this.copyFeedback)
            .fontSize(12)
            .fontColor(this.copyOk ? this.theme.ok : this.theme.err)
            .fontWeight(FontWeight.Medium)
            .width('100%')
            .padding({ left: 10, right: 10, top: 8, bottom: 8 })
            .borderRadius(this.radius.item)
            .backgroundColor(this.copyOk ? this.theme.okSoft : this.theme.errSoft)
        }

        Row({ space: 10 }) {
          Button('关闭', { type: ButtonType.Normal })
            .height(38)
            .width(96)
            .borderRadius(this.radius.btn)
            .fontSize(13)
            .fontColor(this.theme.fgSub)
            .backgroundColor(this.theme.btnSec)
            .onClick(() => { this.onClose(); })

          Button('一键复制（链接 + 提取码）', { type: ButtonType.Normal })
            .height(38)
            .layoutWeight(1)
            .borderRadius(this.radius.btn)
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.theme.accentText)
            .backgroundColor(this.theme.accent)
            .onClick(() => { this.handleCopy(); })
        }
        .width('100%')
      }
      .width(460)
      .padding(20)
      .borderRadius(this.radius.modal)
      .backgroundColor(this.theme.bgCard)
      .border({ width: 1, color: this.theme.border })
      .shadow({ radius: 24, color: this.theme.isDark ? '#60000000' : '#28000000', offsetX: 0, offsetY: 8 })
      .transition(
        TransitionEffect.OPACITY
          .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }))
          .animation({ duration: this.animMs, curve: Curve.FastOutSlowIn })
      )
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.Center)
  }
}
