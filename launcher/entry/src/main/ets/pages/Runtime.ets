import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { picker, fileUri } from '@kit.CoreFileKit';
import { router } from '@kit.ArkUI';
import {
  RuntimeChannel, RuntimeImportResult, detectAll, importRuntimePackage,
  channelLabel, channelSupportsDll
} from '../common/Runtimes';
import {
  storeInit, loadLauncherSettings, saveLauncherSettings, LauncherSettings, filesDir
} from '../common/Store';
import {
  ThemePalette, RadiusTokens, resolveThemePalette, getRadiusTokens, formatBytes
} from '../common/Theme';

@Entry
@Component
struct RuntimePage {
  @StorageProp('hslSystemColorMode') @Watch('onColorModeChange') systemColorMode: number =
    ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
  @State theme: ThemePalette = resolveThemePalette('crimson', ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
  @State radius: RadiusTokens = getRadiusTokens('sharp');
  @State channels: RuntimeChannel[] = [];
  @State active: string = 'aot';
  @State status: string = '';
  @State busy: boolean = false;
  @State detail: string = '';

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir, ctx.resourceManager);
    this.refresh();
  }

  onColorModeChange(): void {
    const s: LauncherSettings = loadLauncherSettings();
    this.theme = resolveThemePalette(s.uiTheme, this.systemColorMode);
  }

  onPageShow(): void {
    this.refresh();
  }

  private refresh(): void {
    const s: LauncherSettings = loadLauncherSettings();
    this.theme = resolveThemePalette(s.uiTheme, this.systemColorMode);
    this.radius = getRadiusTokens(s.uiRadius);
    this.active = s.runtimeChannel;
    this.channels = detectAll();
  }

  private select(channel: string): void {
    try {
      const s: LauncherSettings = loadLauncherSettings();
      s.runtimeChannel = channel;
      saveLauncherSettings(s);
      this.refresh();
      this.status = '已切换到 ' + channelLabel(channel);
    } catch (e) {
      this.status = '切换失败';
    }
  }

  private async pick(): Promise<void> {
    if (this.busy) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    let uri: string = '';
    let name: string = '';
    try {
      const p = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.selectMode = picker.DocumentSelectMode.FILE;
      opt.fileSuffixFilters = ['.hap', '.zip'];
      const uris: string[] = await p.select(opt);
      if (uris.length === 0) {
        return;
      }
      const fu = new fileUri.FileUri(uris[0]);
      // Keep the picker URI: its temporary read grant covers Desktop/Documents,
      // where the bare path is not readable. importRuntimePackage() falls back
      // to fu.path if the URI cannot be opened.
      uri = uris[0];
      name = fu.name;
    } catch (e) {
      hilog.error(0x3301, 'HSLRuntimePage', 'pick failed: %{public}s', JSON.stringify(e));
      this.status = '选择文件失败';
      return;
    }

    this.busy = true;
    this.status = '正在安装运行时…';
    const res: RuntimeImportResult = await importRuntimePackage(uri, name, (msg: string) => {
      this.status = msg;
    });
    this.busy = false;
    this.status = res.message;
    this.detail = res.ok && !res.installed
      ? ('安装包位置：' + res.hapPath + '\n本机尚未安装该运行时。普通应用无法自行安装系统应用包，请用系统方式安装后回到本页刷新（开发机可用 hdc：bm install -p <该路径>）。')
      : '';
    this.getUIContext().getPromptAction().showToast({ message: res.message });
    this.refresh();
  }

  @Builder
  channelCard(c: RuntimeChannel) {
    Row() {
      Circle({ width: 8, height: 8 })
        .fill(c.installed ? (c.channel === this.active ? this.theme.accent : this.theme.ok) : this.theme.dim)
        .margin({ right: 12 })

      Column({ space: 4 }) {
        Row({ space: 8 }) {
          Text(c.label).fontSize(14)
            .fontColor(c.channel === this.active ? this.theme.onAccentSoft : this.theme.fg)
            .fontWeight(FontWeight.Medium)
          Text(c.installed
            ? ('已安装 ' + c.versionName)
            : (c.downloaded ? '已下载（待安装）' : '未安装'))
            .fontSize(11)
            .fontColor(c.installed ? this.theme.ok : (c.downloaded ? this.theme.warn : this.theme.dim))
            .backgroundColor(c.installed ? this.theme.okSoft : (c.downloaded ? this.theme.warnSoft : this.theme.bgInput))
            .padding({ left: 7, right: 7, top: 2, bottom: 2 })
            .borderRadius(this.radius.chip)
          if (c.channel === this.active) {
            Text('使用中').fontSize(10).fontColor(this.theme.accent).backgroundColor(this.theme.bgCard)
              .padding({ left: 7, right: 7, top: 2, bottom: 2 }).borderRadius(this.radius.chip)
          }
        }
        Row({ space: 6 }) {
          Text(channelSupportsDll(c.channel) ? '支持 C# DLL Mod / Harmony' : '仅资源 Mod（.pck）')
            .fontSize(10)
            .fontColor(channelSupportsDll(c.channel) ? this.theme.ok : this.theme.dim)
            .backgroundColor(channelSupportsDll(c.channel) ? this.theme.okSoft : this.theme.bgInput)
            .padding({ left: 7, right: 7, top: 2, bottom: 2 })
            .borderRadius(this.radius.chip)
        }
        Text(c.detail).fontSize(11).fontColor(this.theme.dim)
        if (c.hapPath.length > 0) {
          Text('安装包 ' + formatBytes(0)).fontSize(10).fontColor(this.theme.dim).visibility(Visibility.None)
        }
      }
      .alignItems(HorizontalAlign.Start).layoutWeight(1)

      Button(c.channel === this.active ? '当前' : '使用', { type: ButtonType.Normal })
        .backgroundColor(c.channel === this.active ? this.theme.btnSec : this.theme.accent)
        .fontColor(c.channel === this.active ? this.theme.dim : this.theme.accentText)
        .fontSize(12).height(32).borderRadius(this.radius.btn).padding({ left: 14, right: 14 })
        .enabled(c.channel !== this.active)
        .onClick(() => { this.select(c.channel); })
    }
    .width('100%')
    .padding(12)
    .borderRadius(this.radius.item)
    .backgroundColor(c.channel === this.active ? this.theme.accentSoft : this.theme.bgCardAlt)
  }

  build() {
    Column() {
      Row() {
        Text('运行时').fontSize(18).fontColor(this.theme.fg).fontWeight(FontWeight.Medium).layoutWeight(1)
        Button('返回', { type: ButtonType.Normal })
          .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg).fontSize(12).height(34)
          .borderRadius(this.radius.btn).padding({ left: 16, right: 16 })
          .onClick(() => { router.back(); })
      }
      .width('100%')
      .height(58)
      .padding({ left: 20, right: 20 })
      .backgroundColor(this.theme.bgDock)
      .border({ width: { bottom: 1 }, color: this.theme.border })

      Scroll() {
        Column({ space: 14 }) {
          Column({ space: 10 }) {
            Row() {
              Text('安装运行时').fontSize(15).fontColor(this.theme.fg).fontWeight(FontWeight.Medium).layoutWeight(1)
              Button('安装包（.hap / .zip）', { type: ButtonType.Normal })
                .backgroundColor(this.theme.accent).fontColor(this.theme.accentText)
                .fontWeight(FontWeight.Medium).fontSize(12).height(34)
                .borderRadius(this.radius.btn).padding({ left: 14, right: 14 })
                .enabled(!this.busy)
                .onClick(() => { this.pick(); })
            }.width('100%')

            Text('运行时是独立的应用包：稳定版（AOT，只支持资源 Mod）与测试版（CoreCLR，支持 C# DLL Mod）。' +
              '导入的 .hap 需要先用 HoKit 或开发者证书签名并在系统中安装，「已下载（待安装）」表示文件已就绪。' +
              '安装后在下面切换即可；存档与 Mod 目录在各通道之间共享（Download/HSL/instances/<实例>）。')
              .fontSize(11).fontColor(this.theme.dim).width('100%')

            if (this.busy) {
              Row({ space: 8 }) {
                LoadingProgress().width(16).height(16).color(this.theme.accent)
                Text(this.status).fontSize(12).fontColor(this.theme.fgSub).layoutWeight(1)
              }.width('100%')
            } else if (this.status.length > 0) {
              Text(this.status).fontSize(12).fontColor(this.theme.fgSub)
                .padding(10).width('100%').borderRadius(this.radius.item)
                .backgroundColor(this.theme.bgCardAlt)
            }
            if (this.detail.length > 0) {
              Text(this.detail).fontSize(11).fontColor(this.theme.dim)
                .padding(10).width('100%').borderRadius(this.radius.item)
                .backgroundColor(this.theme.bgInput)
            }
          }
          .width('100%').padding(16).borderRadius(this.radius.card).backgroundColor(this.theme.bgCard)
          .border({ width: 1, color: this.theme.border }).alignItems(HorizontalAlign.Start)

          Column({ space: 10 }) {
            Text('已安装运行时').fontSize(15).fontColor(this.theme.fg).fontWeight(FontWeight.Medium)
            ForEach(this.channels, (c: RuntimeChannel) => {
              this.channelCard(c)
            }, (c: RuntimeChannel) => c.channel + '_' + c.versionCode.toString())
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
