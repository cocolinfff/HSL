import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { router } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  storeInit, resolveLogFile, loadLauncherSettings, listInstances, instanceLogsDir,
  globalUserDataDir, sandboxRoot, filesDir
} from '../common/Store';
import {
  ThemePalette, RadiusTokens, resolveThemePalette, getRadiusTokens, formatBytes
} from '../common/Theme';

interface LogFile {
  name: string;
  path: string;
  size: number;
  mtime: number;
  isCrash: boolean;
}

const APP_FILES_FALLBACK: string = '/data/storage/el2/base/files';
const NAMES: string[] = [
  'crash.txt', 'crash.txt.prev', 'stderr.log', 'stdout.log',
  'runtime_boot.log', 'seccomp.log', 'godot.log',
  'stderr.log.prev', 'stdout.log.prev', 'mp_host.txt'
];
// The runtime app writes its engine/CoreCLR logs into <instance>/logs, so those
// must be listed next to the shell-side ones (otherwise "no logs" after a crash).
const INSTANCE_NAMES: string[] = ['godot.log', 'stderr.log', 'stdout.log', 'crash.txt',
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
  @State winW: number = 0;
  @State winH: number = 0;
  private logScroller: Scroller = new Scroller();

  private isShortViewport(): boolean {
    if (this.winH > 0) {
      return this.winH < 520;
    }
    return deviceInfo.deviceType === 'phone';
  }

  private isNarrowWidth(): boolean {
    return this.winW > 0 && this.winW < 580;
  }

  onColorModeChange(): void {
    const s = loadLauncherSettings();
    this.theme = resolveThemePalette(s.uiTheme, this.systemColorMode);
  }

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    let appFiles: string = '';
    try {
      appFiles = ctx.getApplicationContext().filesDir;
    } catch (e) {
    }
    storeInit(ctx.filesDir, ctx.resourceManager, appFiles);
    this.refresh();
  }

  private hasLogName(out: LogFile[], name: string): boolean {
    for (let i = 0; i < out.length; i++) {
      if (out[i].name === name) {
        return true;
      }
    }
    return false;
  }

  private addFileIfExists(out: LogFile[], seenPaths: string[], name: string, path: string,
    isCrash: boolean, dupTag: string = ''): void {
    if (path.length === 0 || seenPaths.indexOf(path) >= 0) {
      return;
    }
    try {
      const st = fs.statSync(path);
      if (st.isDirectory()) {
        return;
      }
      seenPaths.push(path);
      let uniqueName: string = name;
      if (this.hasLogName(out, uniqueName)) {
        if (dupTag.length > 0 && !this.hasLogName(out, name + ' (' + dupTag + ')')) {
          uniqueName = name + ' (' + dupTag + ')';
        } else {
          let suffix: number = 2;
          while (this.hasLogName(out, name + ' (' + suffix.toString() + ')')) {
            suffix++;
          }
          uniqueName = name + ' (' + suffix.toString() + ')';
        }
      }
      out.push({
        name: uniqueName,
        path: path,
        size: st.size,
        mtime: st.mtime,
        isCrash: isCrash && st.size > 0
      });
    } catch (e) {
    }
  }

  private pickDefaultLog(out: LogFile[]): string {
    if (out.length === 0) {
      return '';
    }
    for (let i = 0; i < out.length; i++) {
      const f: LogFile = out[i];
      if (f.isCrash && f.size > 0 && !f.name.endsWith('.prev')) {
        return f.name;
      }
    }
    for (let i = 0; i < out.length; i++) {
      if (out[i].isCrash && out[i].size > 0) {
        return out[i].name;
      }
    }
    let bootLog: LogFile | undefined = undefined;
    let newestGodot: LogFile | undefined = undefined;
    for (let i = 0; i < out.length; i++) {
      const f: LogFile = out[i];
      if (f.size <= 0) {
        continue;
      }
      if (f.name === 'runtime_boot.log' || f.name.startsWith('runtime_boot.log (')) {
        if (bootLog === undefined || f.mtime > bootLog.mtime) {
          bootLog = f;
        }
      } else if (f.name === 'godot.log' || f.name.startsWith('godot.log (') ||
        f.name.indexOf(' / godot.log') >= 0) {
        if (newestGodot === undefined || f.mtime > newestGodot.mtime) {
          newestGodot = f;
        }
      }
    }
    if (bootLog !== undefined && (newestGodot === undefined || bootLog.mtime > newestGodot.mtime)) {
      return bootLog.name;
    }
    if (newestGodot !== undefined) {
      return newestGodot.name;
    }
    for (let i = 0; i < out.length; i++) {
      if (out[i].size > 0) {
        return out[i].name;
      }
    }
    return out[0].name;
  }

  private scanDir(out: LogFile[], seenPaths: string[], dir: string, names: string[], dupTag: string): void {
    if (dir.length === 0) {
      return;
    }
    for (let i = 0; i < names.length; i++) {
      const name: string = names[i];
      this.addFileIfExists(out, seenPaths, name, dir + '/' + name, name.startsWith('crash.txt'), dupTag);
    }
  }

  private scan(): LogFile[] {
    const out: LogFile[] = [];
    const seenPaths: string[] = [];
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    let appFilesDir: string = '';
    try {
      appFilesDir = ctx.getApplicationContext().filesDir;
    } catch (e) {
    }
    if (appFilesDir.length === 0) {
      appFilesDir = APP_FILES_FALLBACK;
    }
    // crash_guard.cpp writes crash.txt / stdout.log / stderr.log / seccomp.log
    // to ApplicationContext.filesDir (/data/storage/el2/base/files), whereas
    // hsl_runtime.cpp writes runtime_boot.log to UIAbilityContext.filesDir (entry).
    this.scanDir(out, seenPaths, appFilesDir, NAMES, '');
    if (appFilesDir !== APP_FILES_FALLBACK) {
      this.scanDir(out, seenPaths, APP_FILES_FALLBACK, NAMES, 'app');
    }
    this.scanDir(out, seenPaths, sandboxRoot(), NAMES, 'entry');
    this.scanDir(out, seenPaths, filesDir(), NAMES, 'HSL');

    const userData: string = globalUserDataDir();
    if (userData.length > 0) {
      this.addFileIfExists(out, seenPaths, 'godot.log', userData + '/logs/godot.log', false, 'userdata');
    }
    const instances = listInstances();
    for (let i = 0; i < instances.length; i++) {
      const dir: string = instanceLogsDir(instances[i].id);
      for (let j = 0; j < INSTANCE_NAMES.length; j++) {
        const path: string = dir + '/' + INSTANCE_NAMES[j];
        this.addFileIfExists(
          out,
          seenPaths,
          instances[i].name + ' / ' + INSTANCE_NAMES[j],
          path,
          INSTANCE_NAMES[j].startsWith('crash.txt')
        );
      }
    }
    return out;
  }

  private refresh(): void {
    const s = loadLauncherSettings();
    this.theme = resolveThemePalette(s.uiTheme, this.systemColorMode);
    this.radius = getRadiusTokens(s.uiRadius);
    const out: LogFile[] = this.scan();
    this.files = out;
    let keepCurrent: boolean = false;
    if (this.current.length > 0) {
      for (let i = 0; i < out.length; i++) {
        if (out[i].name === this.current) {
          keepCurrent = true;
          break;
        }
      }
    }
    if (keepCurrent) {
      this.open(this.current);
    } else {
      const defName: string = this.pickDefaultLog(out);
      if (defName.length > 0) {
        this.open(defName);
      } else {
        this.current = '';
        this.content = '';
        this.note = '';
      }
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
    const switched: boolean = this.current !== name;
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
      if (switched) {
        this.logScroller.scrollEdge(Edge.Top);
      }
    } catch (e) {
      this.content = '';
      this.note = '读取失败';
    }
  }

  @Builder
  logFilesPanel() {
    Column({ space: 4 }) {
      Text('文件 (' + this.files.length.toString() + ')')
        .fontSize(12)
        .fontColor(this.theme.dim)
        .padding({
          left: 8,
          top: this.isShortViewport() ? 3 : 6,
          bottom: this.isShortViewport() ? 3 : 6
        })
      Scroll() {
        Column({ space: 4 }) {
          ForEach(this.files, (f: LogFile) => {
            Row({ space: 4 }) {
              if (f.isCrash) {
                Circle({ width: 6, height: 6 }).fill(this.theme.err).margin({ right: 2 })
              }
              Text(f.name)
                .fontSize(this.isShortViewport() ? 11 : 12)
                .fontColor(f.name === this.current ? this.theme.onAccentSoft : (f.isCrash ? this.theme.err : this.theme.fg))
                .fontWeight(f.name === this.current ? FontWeight.Medium : FontWeight.Normal)
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
              Text(formatBytes(f.size))
                .fontSize(10)
                .fontColor(this.theme.dim)
                .flexShrink(0)
            }
            .width('100%')
            .padding({
              top: this.isShortViewport() ? 6 : 9,
              bottom: this.isShortViewport() ? 6 : 9,
              left: 8,
              right: 8
            })
            .backgroundColor(f.name === this.current ? this.theme.accentSoft : Color.Transparent)
            .borderRadius(this.radius.item)
            .onClick(() => this.open(f.name))
          }, (f: LogFile) => f.name + '_' + f.size.toString() + '_' + f.mtime.toString())

          if (this.files.length === 0) {
            Text('暂无日志').fontSize(12).fontColor(this.theme.dim).padding(10)
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      }
      .layoutWeight(1)
      .width('100%')
      .align(Alignment.TopStart)
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width(this.isNarrowWidth() ? '100%' : (this.isShortViewport() ? 192 : 236))
    .height(this.isNarrowWidth() ? 128 : '100%')
    .padding(this.isShortViewport() ? 7 : 10)
    .borderRadius(this.radius.card)
    .backgroundColor(this.theme.bgCard)
    .border({ width: 1, color: this.theme.border })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  logViewerPanel() {
    Column() {
      if (this.current.length === 0) {
        Column() {
          Text('选择文件查看日志').fontSize(13).fontColor(this.theme.dim)
        }.width('100%').height('100%').justifyContent(FlexAlign.Center)
      } else {
        Row({ space: 8 }) {
          Text(this.current)
            .fontSize(this.isShortViewport() ? 12 : 13)
            .fontColor(this.theme.accent)
            .fontWeight(FontWeight.Medium)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          Text(this.content.length.toString() + ' 字符')
            .fontSize(11)
            .fontColor(this.theme.dim)
            .flexShrink(0)
          if (this.content.length > 0) {
            Button('跳到底部', { type: ButtonType.Normal })
              .backgroundColor(this.theme.btnSec)
              .fontColor(this.theme.fg)
              .fontSize(11)
              .height(this.isShortViewport() ? 24 : 26)
              .borderRadius(this.radius.btn)
              .padding({ left: 10, right: 10 })
              .onClick(() => this.logScroller.scrollEdge(Edge.Bottom))
          }
        }
        .width('100%')
        .margin({ bottom: this.isShortViewport() ? 5 : 8 })
        .alignItems(VerticalAlign.Center)

        Scroll(this.logScroller) {
          Text(this.content.length > 0 ? this.content : '(空)')
            .fontSize(11)
            .fontColor(this.theme.fgSub)
            .fontFamily('monospace')
            .lineHeight(17)
            .width('100%')
            .padding(this.isShortViewport() ? 9 : 12)
            .wordBreak(WordBreak.BREAK_ALL)
            .copyOption(CopyOptions.LocalDevice)
        }
        .layoutWeight(1)
        .width('100%')
        .align(Alignment.TopStart)
        .borderRadius(this.radius.item)
        .backgroundColor(this.theme.bgInput)
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring)

        if (this.note.length > 0) {
          Text(this.note).fontSize(11).fontColor(this.theme.err).margin({ top: 6 })
        }
      }
    }
    .alignItems(HorizontalAlign.Start)
    .layoutWeight(1)
    .padding(this.isShortViewport() ? 9 : 14)
    .borderRadius(this.radius.card)
    .backgroundColor(this.theme.bgCard)
    .border({ width: 1, color: this.theme.border })
    .height('100%')
  }

  build() {
    Column() {
      Row() {
        Text('运行日志')
          .fontSize(this.isShortViewport() ? 16 : 18)
          .fontColor(this.theme.fg)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        Row({ space: 8 }) {
          Button('刷新', { type: ButtonType.Normal })
            .backgroundColor(this.theme.btnSec)
            .fontColor(this.theme.fg)
            .fontSize(this.isShortViewport() ? 11 : 12)
            .height(this.isShortViewport() ? 28 : 34)
            .borderRadius(this.radius.btn)
            .padding({ left: this.isShortViewport() ? 12 : 16, right: this.isShortViewport() ? 12 : 16 })
            .onClick(() => this.refresh())
          Button('返回', { type: ButtonType.Normal })
            .backgroundColor(this.theme.btnSec)
            .fontColor(this.theme.fg)
            .fontSize(this.isShortViewport() ? 11 : 12)
            .height(this.isShortViewport() ? 28 : 34)
            .borderRadius(this.radius.btn)
            .padding({ left: this.isShortViewport() ? 12 : 16, right: this.isShortViewport() ? 12 : 16 })
            .onClick(() => router.back())
        }
      }
      .width('100%')
      .height(this.isShortViewport() ? 42 : 58)
      .padding({ left: this.isShortViewport() ? 12 : 20, right: this.isShortViewport() ? 12 : 20 })
      .backgroundColor(this.theme.bgDock)
      .border({ width: { bottom: 1 }, color: this.theme.border })
      .alignItems(VerticalAlign.Center)

      if (this.isNarrowWidth()) {
        Column({ space: 8 }) {
          this.logFilesPanel()
          Row() {
            this.logViewerPanel()
          }
          .layoutWeight(1)
          .width('100%')
        }
        .layoutWeight(1)
        .width('100%')
        .padding(8)
        .alignItems(HorizontalAlign.Start)
      } else {
        Row({ space: this.isShortViewport() ? 8 : 14 }) {
          this.logFilesPanel()
          this.logViewerPanel()
        }
        .layoutWeight(1)
        .width('100%')
        .padding(this.isShortViewport() ? 8 : 16)
        .alignItems(VerticalAlign.Top)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgRoot)
    .onAreaChange((_oldVal: Area, newVal: Area) => {
      const w: number = Number(newVal.width);
      const h: number = Number(newVal.height);
      if (w > 0 && w !== this.winW) {
        this.winW = w;
      }
      if (h > 0 && h !== this.winH) {
        this.winH = h;
      }
    })
  }
}
