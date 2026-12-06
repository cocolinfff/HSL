import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { router } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  storeInit, resolveLogFile, loadLauncherSettings, listInstances, instanceLogsDir
} from '../common/Store';
import {
  ThemePalette, RadiusTokens, resolveThemePalette, getRadiusTokens, formatBytes
} from '../common/Theme';

interface LogFile {
  name: string;
  path: string;
  size: number;
  isCrash: boolean;
}

const NAMES: string[] = ['crash.txt', 'stderr.log', 'stdout.log',
  'crash.txt.prev', 'stderr.log.prev', 'stdout.log.prev', 'mp_host.txt', 'seccomp.log'];
// The runtime app writes its engine/CoreCLR logs into <instance>/logs, so those
// must be listed next to the shell-side ones (otherwise "no logs" after a crash).
const INSTANCE_NAMES: string[] = ['stderr.log', 'stdout.log', 'crash.txt',
  'hostfxr.log', 'clr.log', 'mm.log'];

@Entry
@Component
struct Logs {
  @StorageProp('hslSystemColorMode') @Watch('onColorModeChange') systemColorMode: number =
    ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
  @State theme: ThemePalette = resolveThemePalette('crimson', ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
  @State radius: RadiusTokens = getRadiusTokens('sharp');
  @State files: LogFile[] = [];
  @State current: string = '';
  @State content: string = '';
  @State note: string = '';

  onColorModeChange(): void {
    const s = loadLauncherSettings();
    this.theme = resolveThemePalette(s.uiTheme, this.systemColorMode);
  }

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir, ctx.resourceManager);
    this.refresh();
  }

  private refresh(): void {
    const s = loadLauncherSettings();
    this.theme = resolveThemePalette(s.uiTheme, this.systemColorMode);
    this.radius = getRadiusTokens(s.uiRadius);
    const out: LogFile[] = [];
    for (let i = 0; i < NAMES.length; i++) {
      try {
        const p: string = resolveLogFile(NAMES[i]);
        if (p.length > 0) {
          const sz: number = fs.statSync(p).size;
          out.push({
            name: NAMES[i],
            path: p,
            size: sz,
            isCrash: NAMES[i].startsWith('crash.txt') && sz > 0
          });
        }
      } catch (e) {
      }
    }
    const instances = listInstances();
    for (let i = 0; i < instances.length; i++) {
      const dir: string = instanceLogsDir(instances[i].id);
      for (let j = 0; j < INSTANCE_NAMES.length; j++) {
        const path: string = dir + '/' + INSTANCE_NAMES[j];
        try {
          const sz: number = fs.statSync(path).size;
          out.push({
            name: instances[i].name + ' / ' + INSTANCE_NAMES[j],
            path: path,
            size: sz,
            isCrash: INSTANCE_NAMES[j].startsWith('crash.txt') && sz > 0
          });
        } catch (e) {
        }
      }
    }
    this.files = out;
    if (this.current.length > 0) {
      this.open(this.current);
    } else if (out.length > 0) {
      this.open(out[0].name);
    }
  }

  private pathOf(name: string): string {
    for (let i = 0; i < this.files.length; i++) {
      if (this.files[i].name === name) {
        return this.files[i].path;
      }
    }
    return resolveLogFile(name);
  }

  private open(name: string): void {
    this.current = name;
    try {
      const p: string = this.pathOf(name);
      if (p.length === 0) {
        this.content = '';
        this.note = '文件不存在';
        return;
      }
      const text: string = fs.readTextSync(p);
      const limit: number = 48000;
      this.content = text.length > limit ? ('…(仅显示最后 48 KB)\n' + text.slice(text.length - limit)) : text;
      this.note = '';
    } catch (e) {
      this.content = '';
      this.note = '读取失败';
    }
  }

  build() {
    Column() {
      Row() {
        Text('运行日志').fontSize(18).fontColor(this.theme.fg).fontWeight(FontWeight.Medium).layoutWeight(1)
        Row({ space: 8 }) {
          Button('刷新', { type: ButtonType.Normal })
            .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg).fontSize(12).height(34)
            .borderRadius(this.radius.btn).padding({ left: 16, right: 16 })
            .onClick(() => this.refresh())
          Button('返回', { type: ButtonType.Normal })
            .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg).fontSize(12).height(34)
            .borderRadius(this.radius.btn).padding({ left: 16, right: 16 })
            .onClick(() => router.back())
        }
      }
      .width('100%')
      .height(58)
      .padding({ left: 20, right: 20 })
      .backgroundColor(this.theme.bgDock)
      .border({ width: { bottom: 1 }, color: this.theme.border })

      Row({ space: 14 }) {
        Column({ space: 4 }) {
          Text('文件 (' + this.files.length.toString() + ')')
            .fontSize(12).fontColor(this.theme.dim).padding({ left: 10, top: 6, bottom: 6 })
          ForEach(this.files, (f: LogFile) => {
            Row() {
              if (f.isCrash) {
                Circle({ width: 6, height: 6 }).fill(this.theme.err).margin({ right: 6 })
              }
              Text(f.name)
                .fontSize(12)
                .fontColor(f.name === this.current ? this.theme.onAccentSoft : (f.isCrash ? this.theme.err : this.theme.fg))
                .fontWeight(f.name === this.current ? FontWeight.Medium : FontWeight.Normal)
                .layoutWeight(1)
              Text(formatBytes(f.size)).fontSize(10).fontColor(this.theme.dim)
            }
            .width('100%')
            .padding({ top: 9, bottom: 9, left: 10, right: 10 })
            .backgroundColor(f.name === this.current ? this.theme.accentSoft : Color.Transparent)
            .borderRadius(this.radius.item)
            .onClick(() => this.open(f.name))
          }, (f: LogFile) => f.name + '_' + f.size.toString())

          if (this.files.length === 0) {
            Text('暂无日志').fontSize(12).fontColor(this.theme.dim).padding(10)
          }
        }
        .width(236)
        .height('100%')
        .padding(10)
        .borderRadius(this.radius.card)
        .backgroundColor(this.theme.bgCard)
        .border({ width: 1, color: this.theme.border })
        .alignItems(HorizontalAlign.Start)

        Column() {
          if (this.current.length === 0) {
            Column() {
              Text('选择左侧文件查看日志').fontSize(13).fontColor(this.theme.dim)
            }.width('100%').height('100%').justifyContent(FlexAlign.Center)
          } else {
            Row() {
              Text(this.current).fontSize(13).fontColor(this.theme.accent).fontWeight(FontWeight.Medium).layoutWeight(1)
              Text(this.content.length.toString() + ' 字符').fontSize(11).fontColor(this.theme.dim)
            }.width('100%').margin({ bottom: 8 })

            Scroll() {
              Text(this.content.length > 0 ? this.content : '(空)')
                .fontSize(11)
                .fontColor(this.theme.fgSub)
                .fontFamily('monospace')
                .lineHeight(17)
                .width('100%')
                .padding(12)
                .wordBreak(WordBreak.BREAK_ALL)
            }
            .layoutWeight(1)
            .width('100%')
            .borderRadius(this.radius.item)
            .backgroundColor(this.theme.bgInput)
            .scrollBar(BarState.Auto)

            if (this.note.length > 0) {
              Text(this.note).fontSize(11).fontColor(this.theme.err).margin({ top: 6 })
            }
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        .padding(14)
        .borderRadius(this.radius.card)
        .backgroundColor(this.theme.bgCard)
        .border({ width: 1, color: this.theme.border })
        .height('100%')
      }
      .layoutWeight(1)
      .width('100%')
      .padding(16)
      .alignItems(VerticalAlign.Top)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgRoot)
  }
}
