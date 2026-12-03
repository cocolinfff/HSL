import { common } from '@kit.AbilityKit';
import { picker, fileUri } from '@kit.CoreFileKit';
import { router } from '@kit.ArkUI';
import {
  RuntimePack, InstallResult, listRuntimePacks, activeRuntimeId, setActiveRuntime,
  removeRuntimePack, installRuntimeZip, downloadRuntime
} from '../common/Runtime';
import { storeInit, loadLauncherSettings } from '../common/Store';
import {
  ThemePalette, RadiusTokens, getThemePalette, getRadiusTokens,
  ProgressInfo, formatBytes, formatDateTime
} from '../common/Theme';

@Entry
@Component
struct RuntimePage {
  @State theme: ThemePalette = getThemePalette('blue');
  @State radius: RadiusTokens = getRadiusTokens('sharp');
  @State packs: RuntimePack[] = [];
  @State active: string = '';
  @State url: string = '';
  @State status: string = '';
  @State busy: boolean = false;
  @State progressPhase: string = '';
  @State progressDetail: string = '';
  @State progressPercent: number = -1;

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir);
    this.refresh();
  }

  onPageShow(): void {
    this.refresh();
  }

  private refresh(): void {
    const s = loadLauncherSettings();
    this.theme = getThemePalette(s.uiTheme);
    this.radius = getRadiusTokens(s.uiRadius);
    this.packs = listRuntimePacks();
    this.active = activeRuntimeId();
  }

  private setProgress(info: ProgressInfo): void {
    this.progressPhase = info.phase;
    this.progressDetail = info.detail;
    this.progressPercent = info.percent;
    this.status = info.phase + ' · ' + info.detail;
  }

  private async importZip(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const p = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.selectMode = picker.DocumentSelectMode.FILE;
      opt.fileSuffixFilters = ['.zip'];
      const uris: string[] = await p.select(opt);
      if (uris.length === 0) {
        return;
      }
      const fu = new fileUri.FileUri(uris[0]);
      await this.install(fu.path, 'import:' + fu.name);
    } catch (e) {
      this.status = '选择文件失败';
    }
  }

  private async install(zipPath: string, source: string): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.setProgress({ phase: '安装运行时', detail: '准备解压…', percent: -1 });
    const res: InstallResult = await installRuntimeZip(
      zipPath,
      source,
      (msg: string) => { this.status = msg; },
      (info: ProgressInfo) => { this.setProgress(info); }
    );
    this.busy = false;
    this.status = res.message;
    if (res.ok) {
      this.getUIContext().getPromptAction().showToast({ message: res.message });
    }
    this.refresh();
  }

  private async download(): Promise<void> {
    if (this.busy || this.url.trim().length === 0) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.busy = true;
    this.setProgress({ phase: '下载运行时', detail: '正在连接…', percent: -1 });
    const res: InstallResult = await downloadRuntime(
      ctx,
      this.url.trim(),
      (msg: string) => { this.status = msg; },
      (info: ProgressInfo) => { this.setProgress(info); }
    );
    this.busy = false;
    this.status = res.message;
    this.refresh();
  }

  @Builder
  packCard(p: RuntimePack) {
    Row() {
      Circle({ width: 8, height: 8 })
        .fill(p.id === this.active ? this.theme.accent : this.theme.dim)
        .margin({ right: 12 })

      Column({ space: 4 }) {
        Row({ space: 8 }) {
          Text(p.id).fontSize(14).fontColor(p.id === this.active ? this.theme.onAccentSoft : this.theme.fg).fontWeight(FontWeight.Medium)
          Text('v' + p.version)
            .fontSize(11).fontColor(p.id === this.active ? this.theme.accent : this.theme.fgSub)
            .backgroundColor(p.id === this.active ? this.theme.bgCard : this.theme.bgInput)
            .padding({ left: 7, right: 7, top: 2, bottom: 2 }).borderRadius(this.radius.chip)
          if (p.id === this.active) {
            Text('使用中')
              .fontSize(10).fontColor(this.theme.ok).backgroundColor(this.theme.okSoft)
              .padding({ left: 7, right: 7, top: 2, bottom: 2 }).borderRadius(this.radius.chip)
          }
          Text(formatBytes(p.bytes))
            .fontSize(10).fontColor(this.theme.info).backgroundColor(this.theme.infoSoft)
            .padding({ left: 7, right: 7, top: 2, bottom: 2 }).borderRadius(this.radius.chip)
        }
        Text('安装于 ' + formatDateTime(p.installedAt))
          .fontSize(11).fontColor(this.theme.dim)
      }
      .alignItems(HorizontalAlign.Start).layoutWeight(1)

      Row({ space: 8 }) {
        Button(p.id === this.active ? '当前' : '启用', { type: ButtonType.Normal })
          .backgroundColor(p.id === this.active ? this.theme.btnSec : this.theme.accent)
          .fontColor(p.id === this.active ? this.theme.dim : this.theme.accentText)
          .fontSize(12).height(32).borderRadius(this.radius.btn).padding({ left: 12, right: 12 })
          .enabled(p.id !== this.active)
          .onClick(() => {
            setActiveRuntime(p.id);
            this.refresh();
          })
        Button('删除', { type: ButtonType.Normal })
          .backgroundColor(this.theme.errSoft).fontColor(this.theme.err)
          .fontSize(12).height(32).borderRadius(this.radius.btn).padding({ left: 12, right: 12 })
          .onClick(() => {
            removeRuntimePack(p.id);
            this.refresh();
          })
      }
    }
    .width('100%')
    .padding(12)
    .borderRadius(this.radius.item)
    .backgroundColor(p.id === this.active ? this.theme.accentSoft : this.theme.bgCardAlt)
  }

  build() {
    Column() {
      Row() {
        Text('运行时管理').fontSize(18).fontColor(this.theme.fg).fontWeight(FontWeight.Medium).layoutWeight(1)
        Button('返回', { type: ButtonType.Normal })
          .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg).fontSize(12).height(34)
          .borderRadius(this.radius.btn).padding({ left: 16, right: 16 })
          .onClick(() => router.back())
      }
      .width('100%')
      .height(58)
      .padding({ left: 20, right: 20 })
      .backgroundColor(this.theme.bgDock)
      .border({ width: { bottom: 1 }, color: this.theme.border })

      Scroll() {
        Column({ space: 14 }) {
          Column({ space: 12 }) {
            Text('安装运行时包').fontSize(15).fontColor(this.theme.fg).fontWeight(FontWeight.Medium)
            Row({ space: 10 }) {
              TextInput({ text: this.url, placeholder: '输入运行时 .zip 链接（https://…）' })
                .layoutWeight(1).height(38).backgroundColor(this.theme.bgInput).fontColor(this.theme.fg).fontSize(12)
                .placeholderColor(this.theme.dim).borderRadius(this.radius.input)
                .onChange((v: string) => { this.url = v; })
              Button('下载安装', { type: ButtonType.Normal })
                .backgroundColor(this.theme.accent).fontColor(this.theme.accentText).fontWeight(FontWeight.Medium)
                .fontSize(12).height(38).borderRadius(this.radius.btn).padding({ left: 14, right: 14 })
                .enabled(!this.busy && this.url.trim().length > 0)
                .onClick(() => { this.download(); })
              Button('本地 .zip', { type: ButtonType.Normal })
                .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg)
                .fontSize(12).height(38).borderRadius(this.radius.btn).padding({ left: 14, right: 14 })
                .enabled(!this.busy)
                .onClick(() => { this.importZip(); })
            }.width('100%')

            if (this.busy) {
              Column({ space: 6 }) {
                Row() {
                  Text(this.progressPhase).fontSize(12).fontColor(this.theme.accent).fontWeight(FontWeight.Medium)
                  Blank()
                  Text(this.progressPercent >= 0 ? (this.progressPercent.toString() + '%') : '处理中…')
                    .fontSize(12).fontColor(this.theme.fgSub)
                }.width('100%')
                Progress({
                  value: this.progressPercent >= 0 ? this.progressPercent : 35,
                  total: 100,
                  type: ProgressType.Linear
                })
                  .width('100%').height(5).color(this.theme.accent).backgroundColor(this.theme.bgTrack)
                  .style({ strokeWidth: 5, enableSmoothEffect: true })
                Text(this.progressDetail).fontSize(11).fontColor(this.theme.dim)
              }
              .width('100%').padding(12).borderRadius(this.radius.item).backgroundColor(this.theme.bgCardAlt)
            } else if (this.status.length > 0) {
              Text(this.status)
                .fontSize(12)
                .fontColor(this.theme.fgSub)
                .padding(12)
                .width('100%')
                .borderRadius(this.radius.item)
                .backgroundColor(this.theme.bgCardAlt)
            }
          }
          .width('100%').padding(16).borderRadius(this.radius.card).backgroundColor(this.theme.bgCard)
          .border({ width: 1, color: this.theme.border }).alignItems(HorizontalAlign.Start)

          Column({ space: 10 }) {
            Text('已安装 (' + this.packs.length.toString() + ')')
              .fontSize(15).fontColor(this.theme.fg).fontWeight(FontWeight.Medium)

            if (this.packs.length === 0) {
              Text('未安装外部运行时包，当前使用内置运行时。').fontSize(12).fontColor(this.theme.dim).padding(10)
            } else {
              ForEach(this.packs, (p: RuntimePack) => {
                this.packCard(p)
              }, (p: RuntimePack) => p.id + '_' + p.installedAt.toString())
            }
          }
          .width('100%').padding(16).borderRadius(this.radius.card).backgroundColor(this.theme.bgCard)
          .border({ width: 1, color: this.theme.border }).alignItems(HorizontalAlign.Start)
        }
        .padding(18)
        .width('100%')
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgRoot)
  }
}
