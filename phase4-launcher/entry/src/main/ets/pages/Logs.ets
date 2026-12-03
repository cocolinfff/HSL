import { common } from '@kit.AbilityKit';
import { router } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import { storeInit, filesDir } from '../common/Store';

const BG: string = '#0E0F13';
const CARD: string = '#171922';
const FG: string = '#E8E9EE';
const DIM: string = '#8A8F9E';
const ACCENT: string = '#C9A227';

interface LogFile {
  name: string;
  size: number;
}

const NAMES: string[] = ['crash.txt', 'stderr.log', 'stdout.log',
  'crash.txt.prev', 'stderr.log.prev', 'stdout.log.prev', 'mp_host.txt'];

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
        if (fs.accessSync(p)) {
          out.push({ name: NAMES[i], size: fs.statSync(p).size });
        }
      } catch (e) {
      }
    }
    this.files = out;
    if (this.current.length > 0) {
      this.open(this.current);
    }
  }

  private open(name: string): void {
    this.current = name;
    try {
      const p: string = filesDir() + '/' + name;
      const text: string = fs.readTextSync(p);
      const limit: number = 40000;
      this.content = text.length > limit ? ('…(仅显示最后 40 KB)\n' + text.slice(text.length - limit)) : text;
      this.note = '';
    } catch (e) {
      this.content = '';
      this.note = '读取失败: ' + JSON.stringify(e);
    }
  }

  build() {
    Column() {
      Row() {
        Text('运行日志').fontSize(24).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
        Button('刷新').backgroundColor('#2A2E3A').fontColor(FG).height(36).margin({ right: 8 })
          .onClick(() => this.refresh())
        Button('返回').backgroundColor('#2A2E3A').fontColor(FG).height(36)
          .onClick(() => router.back())
      }
      .width('100%').padding({ left: 22, right: 22, top: 16, bottom: 10 })

      Row() {
        Column() {
          ForEach(this.files, (f: LogFile) => {
            Row() {
              Text(f.name).fontSize(14)
                .fontColor(f.name === this.current ? ACCENT : FG).layoutWeight(1)
              Text((f.size / 1024).toFixed(0) + ' KB').fontSize(12).fontColor(DIM)
            }
            .width('100%').padding({ top: 10, bottom: 10, left: 12, right: 12 })
            .backgroundColor(f.name === this.current ? '#222634' : Color.Transparent)
            .borderRadius(8)
            .onClick(() => this.open(f.name))
          }, (f: LogFile) => f.name)
          if (this.files.length === 0) {
            Text('还没有日志文件。启动一次游戏后再回来。').fontSize(13).fontColor(DIM).padding(12)
          }
        }
        .width(240).padding(8).borderRadius(12).backgroundColor(CARD).alignItems(HorizontalAlign.Start)

        Column() {
          if (this.current.length === 0) {
            Text('选择左侧文件查看内容').fontSize(13).fontColor(DIM)
          } else {
            Text(this.current).fontSize(12).fontColor(DIM).margin({ bottom: 6 })
            Scroll() {
              Text(this.content).fontSize(11).fontColor(FG).width('100%')
                .wordBreak(WordBreak.BREAK_ALL)
            }
            .layoutWeight(1).scrollBar(BarState.Auto)
            Text(this.note).fontSize(11).fontColor('#E57373')
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1).margin({ left: 14 }).padding(14)
        .borderRadius(12).backgroundColor(CARD).height('100%')
      }
      .layoutWeight(1).width('100%')
      .padding({ left: 22, right: 22, bottom: 22 })
      .alignItems(VerticalAlign.Top)
    }
    .width('100%').height('100%').backgroundColor(BG)
  }
}
