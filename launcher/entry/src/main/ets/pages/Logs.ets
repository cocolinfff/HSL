import { common } from '@kit.AbilityKit';
import { router } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import { storeInit, filesDir } from '../common/Store';
import {
  BG_ROOT, BG_DOCK, BG_CARD, BG_CARD_ALT, BG_INPUT, BORDER, BORDER_HI,
  FG, FG_SUB, DIM, ACCENT, BTN_SEC, ERR, ERR_SOFT, OK, OK_SOFT, formatBytes
} from '../common/Theme';

interface LogFile {
  name: string;
  size: number;
  isCrash: boolean;
}

const NAMES: string[] = ['crash.txt', 'stderr.log', 'stdout.log',
  'crash.txt.prev', 'stderr.log.prev', 'stdout.log.prev', 'mp_host.txt', 'seccomp.log'];

@Entry
@Component
struct Logs {
  @State files: LogFile[] = [];
  @State current: string = '';
  @State content: string = '';
  @State note: string = '';

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir);
    this.refresh();
  }

  private refresh(): void {
    const out: LogFile[] = [];
    for (let i = 0; i < NAMES.length; i++) {
      try {
        const p: string = filesDir() + '/' + NAMES[i];
        let ok: boolean = false;
        try {
          fs.statSync(p);
          ok = true;
        } catch (e) {
        }
        if (ok) {
          const sz: number = fs.statSync(p).size;
          out.push({
            name: NAMES[i],
            size: sz,
            isCrash: NAMES[i].startsWith('crash.txt') && sz > 0
          });
        }
      } catch (e) {
      }
    }
    this.files = out;
    if (this.current.length > 0) {
      this.open(this.current);
    } else if (out.length > 0) {
      this.open(out[0].name);
    }
  }

  private open(name: string): void {
    this.current = name;
    try {
      const p: string = filesDir() + '/' + name;
      const text: string = fs.readTextSync(p);
      const limit: number = 48000;
      this.content = text.length > limit ? ('…(仅显示最后 48 KB)\n' + text.slice(text.length - limit)) : text;
      this.note = '';
    } catch (e) {
      this.content = '';
      this.note = '读取失败: ' + JSON.stringify(e);
    }
  }

  build() {
    Column() {
      Row() {
        Column() {
          Text('运行与崩溃日志').fontSize(20).fontColor(FG).fontWeight(FontWeight.Bold)
          Text('查看 :game 进程输出的 stdout / stderr / crash.txt 诊断记录').fontSize(12).fontColor(DIM).margin({ top: 2 })
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)

        Row({ space: 8 }) {
          Button('刷新', { type: ButtonType.Normal })
            .backgroundColor(BTN_SEC).fontColor(FG).fontSize(12).height(34)
            .borderRadius(9).border({ width: 1, color: BORDER }).padding({ left: 14, right: 14 })
            .onClick(() => this.refresh())
          Button('返回启动器', { type: ButtonType.Normal })
            .backgroundColor(BTN_SEC).fontColor(FG).fontSize(12).height(34)
            .borderRadius(9).border({ width: 1, color: BORDER }).padding({ left: 14, right: 14 })
            .onClick(() => router.back())
        }
      }
      .width('100%')
      .height(62)
      .padding({ left: 20, right: 20 })
      .backgroundColor(BG_DOCK)
      .border({ width: { bottom: 1 }, color: BORDER })

      Row({ space: 14 }) {
        Column({ space: 4 }) {
          Text('日志文件 (' + this.files.length.toString() + ')')
            .fontSize(12).fontColor(DIM).padding({ left: 8, top: 6, bottom: 6 })
          ForEach(this.files, (f: LogFile) => {
            Row() {
              if (f.isCrash) {
                Circle({ width: 6, height: 6 }).fill(ERR).margin({ right: 6 })
              }
              Text(f.name)
                .fontSize(13)
                .fontColor(f.name === this.current ? ACCENT : (f.isCrash ? ERR : FG))
                .fontWeight(f.name === this.current ? FontWeight.Bold : FontWeight.Normal)
                .layoutWeight(1)
              Text(formatBytes(f.size)).fontSize(11).fontColor(DIM)
            }
            .width('100%')
            .padding({ top: 10, bottom: 10, left: 10, right: 10 })
            .backgroundColor(f.name === this.current ? BG_CARD_ALT : Color.Transparent)
            .border({ width: 1, color: f.name === this.current ? BORDER_HI : Color.Transparent })
            .borderRadius(8)
            .onClick(() => this.open(f.name))
          }, (f: LogFile) => f.name + '_' + f.size.toString())

          if (this.files.length === 0) {
            Text('还没有日志文件。请先启动一次游戏后再回来查看。')
              .fontSize(12).fontColor(DIM).padding(10).lineHeight(18)
          }
        }
        .width(250)
        .height('100%')
        .padding(10)
        .borderRadius(14)
        .backgroundColor(BG_CARD)
        .border({ width: 1, color: BORDER })
        .alignItems(HorizontalAlign.Start)

        Column() {
          if (this.current.length === 0) {
            Column() {
              Text('选择左侧日志文件查看详细输出').fontSize(13).fontColor(DIM)
            }.width('100%').height('100%').justifyContent(FlexAlign.Center)
          } else {
            Row() {
              Text(this.current).fontSize(13).fontColor(ACCENT).fontWeight(FontWeight.Medium).layoutWeight(1)
              Text(this.content.length.toString() + ' 字符').fontSize(11).fontColor(DIM)
            }.width('100%').margin({ bottom: 8 })

            Scroll() {
              Text(this.content.length > 0 ? this.content : '(空文件)')
                .fontSize(11)
                .fontColor(FG_SUB)
                .fontFamily('monospace')
                .lineHeight(17)
                .width('100%')
                .padding(12)
                .wordBreak(WordBreak.BREAK_ALL)
            }
            .layoutWeight(1)
            .width('100%')
            .borderRadius(10)
            .backgroundColor(BG_INPUT)
            .border({ width: 1, color: BORDER })
            .scrollBar(BarState.Auto)

            if (this.note.length > 0) {
              Text(this.note).fontSize(11).fontColor(ERR).margin({ top: 6 })
            }
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        .padding(14)
        .borderRadius(14)
        .backgroundColor(BG_CARD)
        .border({ width: 1, color: BORDER })
        .height('100%')
      }
      .layoutWeight(1)
      .width('100%')
      .padding(18)
      .alignItems(VerticalAlign.Top)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(BG_ROOT)
  }
}
