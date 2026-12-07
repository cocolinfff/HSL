import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { picker, fileUri } from '@kit.CoreFileKit';
import { router } from '@kit.ArkUI';
import { DownloadCancelToken } from '../common/Runtime';
import {
  RuntimeChannel, RuntimeImportResult, RuntimeKind, detectAll, importRuntimePackage,
  deleteRuntimeChannel, listInstalledChannels, channelLabel, channelShortLabel, CORECLR_CHANNEL
} from '../common/Runtimes';
import {
  storeInit, loadLauncherSettings, saveLauncherSettings, LauncherSettings
} from '../common/Store';
import {
  UpdateCheckResult, ComponentUpdateInfo, checkAllUpdates, updateRuntimeFromCheck,
  copyTextToClipboard, GITHUB_RELEASES_PAGE_URL
} from '../common/UpdateCheck';
import {
  ThemePalette, RadiusTokens, resolveThemePalette, getRadiusTokens, formatDateTime,
  formatBytes, ProgressInfo
} from '../common/Theme';

@Entry
@Component
struct RuntimePage {
  @StorageProp('hslSystemColorMode') @Watch('onColorModeChange') systemColorMode: number =
    ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
  @State theme: ThemePalette = resolveThemePalette('crimson', ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
  @State radius: RadiusTokens = getRadiusTokens('sharp');
  @State channels: RuntimeChannel[] = [];
  @State activeDefaultChannel: string = CORECLR_CHANNEL;
  @State status: string = '';
  @State busy: boolean = false;
  @State detail: string = '';
  @State checking: boolean = false;
  @State updating: boolean = false;
  @State updateResult: UpdateCheckResult | undefined = undefined;
  @State updateProgress: ProgressInfo = { phase: '', detail: '', percent: -1 };
  @State winW: number = 0;
  @State winH: number = 0;
  private cancelToken: DownloadCancelToken = { cancelled: false };

  private isShortViewport(): boolean {
    if (this.winH > 0) {
      return this.winH < 520;
    }
    return deviceInfo.deviceType === 'phone';
  }

  private isNarrowWidth(): boolean {
    return this.winW > 0 && this.winW < 600;
  }

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir, ctx.resourceManager);
    this.refresh();
  }

  aboutToDisappear(): void {
    if (this.updating) {
      if (this.cancelToken.abort !== undefined) {
        this.cancelToken.abort();
      } else {
        this.cancelToken.cancelled = true;
      }
    }
  }

  onColorModeChange(): void {
    const s: LauncherSettings = loadLauncherSettings();
    this.theme = resolveThemePalette(s.uiTheme, this.systemColorMode);
  }

  onPageShow(): void {
    this.refresh();
  }

  private refresh(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const s: LauncherSettings = loadLauncherSettings();
    this.theme = resolveThemePalette(s.uiTheme, this.systemColorMode);
    this.radius = getRadiusTokens(s.uiRadius);
    this.activeDefaultChannel = s.runtimeChannel.length > 0 ? s.runtimeChannel : CORECLR_CHANNEL;
    this.channels = detectAll(ctx);
  }

  private async checkUpdates(): Promise<void> {
    if (this.busy || this.checking || this.updating) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.checking = true;
    const res: UpdateCheckResult = await checkAllUpdates(ctx);
    this.checking = false;
    this.updateResult = res;
    this.refresh();
    this.getUIContext().getPromptAction().showToast({ message: res.message });
  }

  private async updateRuntime(): Promise<void> {
    if (this.busy || this.checking || this.updating || this.updateResult === undefined) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.cancelToken = { cancelled: false };
    this.updating = true;
    this.updateProgress = { phase: '准备下载运行时', detail: '正在连接…', percent: -1 };
    const res: RuntimeImportResult = await updateRuntimeFromCheck(
      ctx,
      this.updateResult.runtime,
      (p: ProgressInfo) => { this.updateProgress = p; },
      this.cancelToken
    );
    this.updating = false;
    if (res.ok) {
      const s: LauncherSettings = loadLauncherSettings();
      s.runtimeChannel = CORECLR_CHANNEL;
      saveLauncherSettings(s);
      this.detail = '安装路径：' + res.runtimeDir + '\nCoreCLR 运行时已更新，返回主界面即可直接启动游戏。';
      this.refresh();
      AppStorage.setOrCreate<number>('hslStorageTick', Date.now());
      const prev: UpdateCheckResult = this.updateResult;
      const latestLocalSha: string = this.channels.length > 0 ? this.channels[0].sha256 : '';
      const updatedRt: ComponentUpdateInfo = {
        status: 'up_to_date',
        localVersion: res.versionName,
        localCode: 0,
        localSha256: latestLocalSha,
        remoteVersion: prev.runtime.remoteVersion,
        remoteCode: 0,
        remoteSha256: prev.runtime.remoteSha256,
        downloadUrls: prev.runtime.downloadUrls,
        assetName: prev.runtime.assetName,
        assetSize: prev.runtime.assetSize,
        summary: '已更新至 ' + res.versionName
      };
      this.updateResult = {
        ok: prev.ok,
        checkedAt: prev.checkedAt,
        source: prev.source,
        releaseTag: prev.releaseTag,
        releaseName: prev.releaseName,
        releaseUrl: prev.releaseUrl,
        releaseNotes: prev.releaseNotes,
        publishedAt: prev.publishedAt,
        launcher: prev.launcher,
        runtime: updatedRt,
        message: prev.message
      };
    }
    this.status = res.message;
    this.getUIContext().getPromptAction().showToast({ message: res.message });
  }

  private cancelRuntimeUpdate(): void {
    if (this.cancelToken.abort !== undefined) {
      this.cancelToken.abort();
    } else {
      this.cancelToken.cancelled = true;
    }
  }

  private async copyReleasePage(): Promise<void> {
    const url: string = (this.updateResult !== undefined && this.updateResult.releaseUrl.length > 0)
      ? this.updateResult.releaseUrl
      : GITHUB_RELEASES_PAGE_URL;
    const ok: boolean = await copyTextToClipboard(url);
    this.getUIContext().getPromptAction().showToast({
      message: ok ? '已复制发布页链接' : '复制失败，请手动查看 GitHub Releases'
    });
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
      opt.fileSuffixFilters = ['.zip'];
      const uris: string[] = await p.select(opt);
      if (uris.length === 0) {
        return;
      }
      const fu = new fileUri.FileUri(uris[0]);
      uri = uris[0];
      name = fu.name;
    } catch (e) {
      hilog.error(0x3301, 'HSLRuntimePage', 'pick failed: %{public}s', JSON.stringify(e));
      this.status = '选择文件失败';
      return;
    }

    this.busy = true;
    this.status = '正在解压并部署运行时…';
    const res: RuntimeImportResult = await importRuntimePackage(uri, name, (msg: string) => {
      this.status = msg;
    }, ctx);
    this.busy = false;
    this.status = res.message;
    if (res.ok) {
      const s: LauncherSettings = loadLauncherSettings();
      s.runtimeChannel = res.channel;
      saveLauncherSettings(s);
      this.detail = '通道：' + res.channel + '\n安装路径：' + res.runtimeDir + '\n运行时已就绪，可在主界面为实例切换使用。';
    } else {
      this.detail = '';
    }
    AppStorage.setOrCreate<number>('hslStorageTick', Date.now());
    this.getUIContext().getPromptAction().showToast({ message: res.message });
    this.refresh();
  }

  private runtimeKindLabel(kind: RuntimeKind): string {
    if (kind === 'godot3') {
      return 'Godot 3';
    }
    if (kind === 'renpy') {
      return 'Ren\'Py';
    }
    if (kind === 'rpgmaker') {
      return 'RPG Maker';
    }
    if (kind === 'custom') {
      return '自定义';
    }
    return 'Godot 4.5';
  }

  private setAsDefaultChannel(c: RuntimeChannel): void {
    const s: LauncherSettings = loadLauncherSettings();
    s.runtimeChannel = c.channel;
    saveLauncherSettings(s);
    this.activeDefaultChannel = c.channel;
    AppStorage.setOrCreate<number>('hslStorageTick', Date.now());
    this.status = '已设默认运行时：' + channelShortLabel(c.channel, c);
    this.getUIContext().getPromptAction().showToast({ message: this.status });
    this.refresh();
  }

  private confirmDeleteChannel(c: RuntimeChannel): void {
    const label: string = channelLabel(c.channel, c);
    this.getUIContext().showAlertDialog({
      title: '删除运行时',
      message: '确定要删除「' + label + '」（' + c.channel + '）吗？\n\n已解压安装到沙盒的运行时文件将被移除，已下载的压缩包文件将默认保留。',
      autoCancel: true,
      primaryButton: {
        value: '取消',
        action: () => {
        }
      },
      secondaryButton: {
        value: '确认删除',
        fontColor: this.theme.err,
        action: () => {
          this.performDeleteChannel(c);
        }
      }
    });
  }

  private performDeleteChannel(c: RuntimeChannel): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    deleteRuntimeChannel(ctx, c.channel, false);
    const s: LauncherSettings = loadLauncherSettings();
    if (s.runtimeChannel === c.channel) {
      const remaining: string[] = listInstalledChannels(ctx);
      s.runtimeChannel = remaining.length > 0 ? remaining[0] : CORECLR_CHANNEL;
      saveLauncherSettings(s);
    }
    AppStorage.setOrCreate<number>('hslStorageTick', Date.now());
    this.status = '已删除运行时：' + channelLabel(c.channel, c);
    this.getUIContext().getPromptAction().showToast({ message: this.status });
    this.refresh();
  }

  private statusBadgeText(c: RuntimeChannel): string {
    if (!c.installed) {
      return '未安装';
    }
    const ver: string = c.version !== undefined && c.version.length > 0 ? c.version : c.versionName;
    if (ver.length > 0 && c.installedAt > 0) {
      return '已安装 · ' + ver + ' · ' + formatDateTime(c.installedAt);
    }
    if (ver.length > 0) {
      return '已安装 · ' + ver;
    }
    return '已安装';
  }

  private runtimeMetaLine(c: RuntimeChannel): string {
    const lib: string = c.entryLib.length > 0 ? c.entryLib : 'libs/libgodot.so';
    if (c.engineMd5 !== undefined && c.engineMd5.length > 0) {
      return '入口库：' + lib + ' · MD5 ' + c.engineMd5.substring(0, 12);
    }
    return '入口库：' + lib;
  }

  build() {
    Column() {
      Row() {
        Text('运行时管理')
          .fontSize(this.isShortViewport() ? 16 : 18)
          .fontColor(this.theme.fg)
          .fontWeight(FontWeight.Medium)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Button('返回', { type: ButtonType.Normal })
          .backgroundColor(this.theme.btnSec)
          .fontColor(this.theme.fg)
          .fontSize(this.isShortViewport() ? 11 : 12)
          .height(this.isShortViewport() ? 28 : 34)
          .borderRadius(this.radius.btn)
          .padding({ left: this.isShortViewport() ? 12 : 16, right: this.isShortViewport() ? 12 : 16 })
          .onClick(() => { router.back(); })
      }
      .width('100%')
      .height(this.isShortViewport() ? 42 : 58)
      .padding({ left: this.isShortViewport() ? 12 : 20, right: this.isShortViewport() ? 12 : 20 })
      .backgroundColor(this.theme.bgDock)
      .border({ width: { bottom: 1 }, color: this.theme.border })
      .alignItems(VerticalAlign.Center)

      Scroll() {
        Column({ space: this.isShortViewport() ? 10 : 14 }) {
          Column({ space: this.isShortViewport() ? 8 : 10 }) {
            Flex({
              wrap: FlexWrap.Wrap,
              justifyContent: FlexAlign.SpaceBetween,
              alignItems: ItemAlign.Center
            }) {
              Text('安装与导入运行时')
                .fontSize(this.isShortViewport() ? 14 : 15)
                .fontColor(this.theme.fg)
                .fontWeight(FontWeight.Medium)
                .margin({ right: 8, top: 2, bottom: 2 })
              Row({ space: this.isShortViewport() ? 6 : 8 }) {
                Button(this.checking ? '检查中…' : '检查更新', { type: ButtonType.Normal })
                  .backgroundColor(this.theme.btnSec)
                  .fontColor(this.theme.fg)
                  .fontSize(this.isShortViewport() ? 11 : 12)
                  .height(this.isShortViewport() ? 28 : 34)
                  .borderRadius(this.radius.btn)
                  .padding({ left: this.isShortViewport() ? 10 : 14, right: this.isShortViewport() ? 10 : 14 })
                  .enabled(!this.busy && !this.checking && !this.updating)
                  .onClick(() => { this.checkUpdates(); })
                Button('导入 (.zip)', { type: ButtonType.Normal })
                  .backgroundColor(this.theme.accent)
                  .fontColor(this.theme.accentText)
                  .fontWeight(FontWeight.Medium)
                  .fontSize(this.isShortViewport() ? 11 : 12)
                  .height(this.isShortViewport() ? 28 : 34)
                  .borderRadius(this.radius.btn)
                  .padding({ left: this.isShortViewport() ? 10 : 14, right: this.isShortViewport() ? 10 : 14 })
                  .enabled(!this.busy && !this.checking && !this.updating)
                  .onClick(() => { this.pick(); })
              }
              .margin({ top: 2, bottom: 2 })
            }
            .width('100%')

            Text('HSL 采用单包 + ZIP 运行时架构：导入任意运行时包（hsl-runtime-*.zip，含 runtime_manifest.json）后会自动解压至应用沙盒并立即生效，无需额外签名或安装独立运行时应用。也可点击「检查更新」或前往「导入与安装 / 一键安装」直接在线下载部署。')
              .fontSize(11).fontColor(this.theme.dim).width('100%')

            if (this.updateResult !== undefined) {
              Column({ space: 8 }) {
                Row({ space: 8 }) {
                  Text('CoreCLR 运行时更新')
                    .fontSize(12).fontColor(this.theme.fg).fontWeight(FontWeight.Medium).layoutWeight(1)
                  if (this.updateResult.ok) {
                    Text(this.updateResult.runtime.status === 'update_available'
                      ? '有新版本'
                      : (this.updateResult.runtime.status === 'not_installed'
                        ? '未安装'
                        : (this.updateResult.runtime.status === 'up_to_date' ? '已是最新' : '未获取')))
                      .fontSize(11)
                      .fontColor(this.updateResult.runtime.status === 'update_available'
                        ? this.theme.accent
                        : (this.updateResult.runtime.status === 'up_to_date' ? this.theme.ok : this.theme.warn))
                      .backgroundColor(this.updateResult.runtime.status === 'update_available'
                        ? this.theme.accentSoft
                        : (this.updateResult.runtime.status === 'up_to_date' ? this.theme.okSoft : this.theme.warnSoft))
                      .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                      .borderRadius(this.radius.chip)
                  }
                }.width('100%').alignItems(VerticalAlign.Center)

                Text(this.updateResult.ok ? this.updateResult.runtime.summary : this.updateResult.message)
                  .fontSize(11)
                  .fontColor(this.updateResult.ok ? this.theme.fgSub : this.theme.err)
                  .width('100%')

                if (this.updateResult.ok &&
                  (this.updateResult.runtime.status === 'update_available' ||
                    this.updateResult.runtime.status === 'not_installed')) {
                  Row({ space: 8 }) {
                    Button(
                      this.updating
                        ? '正在更新…'
                        : (this.updateResult.runtime.status === 'not_installed' ? '立即安装运行时' : '立即更新运行时'),
                      { type: ButtonType.Normal }
                    )
                      .height(this.isShortViewport() ? 28 : 30).borderRadius(this.radius.btn).fontSize(12)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.theme.accentText).backgroundColor(this.theme.accent)
                      .padding({ left: 12, right: 12 })
                      .enabled(!this.busy && !this.checking && !this.updating)
                      .onClick(() => { this.updateRuntime(); })

                    if (this.updateResult.runtime.assetSize > 0) {
                      Text(formatBytes(this.updateResult.runtime.assetSize))
                        .fontSize(11).fontColor(this.theme.dim)
                    }
                  }.width('100%').alignItems(VerticalAlign.Center)
                }

                if (this.updating) {
                  Column({ space: 6 }) {
                    Row({ space: 8 }) {
                      Text(this.updateProgress.phase.length > 0 ? this.updateProgress.phase : '处理中…')
                        .fontSize(11).fontColor(this.theme.accent).fontWeight(FontWeight.Medium).layoutWeight(1)
                      if (this.updateProgress.percent >= 0) {
                        Text(this.updateProgress.percent.toString() + '%')
                          .fontSize(11).fontColor(this.theme.fgSub)
                      }
                      Button('取消', { type: ButtonType.Normal })
                        .height(24).borderRadius(this.radius.btn).fontSize(10)
                        .fontColor(this.theme.err).backgroundColor(this.theme.errSoft)
                        .padding({ left: 8, right: 8 })
                        .onClick(() => { this.cancelRuntimeUpdate(); })
                    }.width('100%').alignItems(VerticalAlign.Center)

                    Progress({
                      value: this.updateProgress.percent >= 0 ? this.updateProgress.percent : 35,
                      total: 100,
                      type: ProgressType.Linear
                    })
                      .width('100%').height(5).color(this.theme.accent).backgroundColor(this.theme.bgTrack)
                      .style({ strokeWidth: 5, enableSmoothEffect: true })

                    if (this.updateProgress.detail.length > 0) {
                      Text(this.updateProgress.detail)
                        .fontSize(10).fontColor(this.theme.dim)
                        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
                    }
                  }
                  .width('100%')
                  .padding(10)
                  .borderRadius(this.radius.item)
                  .backgroundColor(this.theme.bgInput)
                }

                if (this.updateResult.ok && this.updateResult.launcher.status === 'update_available') {
                  Row({ space: 8 }) {
                    Text('启动器也有新版本 v' + this.updateResult.launcher.remoteVersion +
                      '（当前 v' + this.updateResult.launcher.localVersion + ' (' +
                      this.updateResult.launcher.localCode.toString() + ')）')
                      .fontSize(11).fontColor(this.theme.onAccentSoft).layoutWeight(1)
                    Button('复制发布页', { type: ButtonType.Normal })
                      .height(26).borderRadius(this.radius.btn).fontSize(11)
                      .fontColor(this.theme.fg).backgroundColor(this.theme.bgCard)
                      .padding({ left: 10, right: 10 })
                      .onClick(() => { this.copyReleasePage(); })
                  }
                  .width('100%')
                  .padding(10)
                  .borderRadius(this.radius.item)
                  .backgroundColor(this.theme.accentSoft)
                  .alignItems(VerticalAlign.Center)
                }
              }
              .width('100%')
              .padding(this.isShortViewport() ? 10 : 12)
              .borderRadius(this.radius.item)
              .backgroundColor(this.theme.bgCardAlt)
              .border({ width: 1, color: this.theme.borderSoft })
              .alignItems(HorizontalAlign.Start)
            }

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
          .width('100%').padding(this.isShortViewport() ? 11 : 16).borderRadius(this.radius.card).backgroundColor(this.theme.bgCard)
          .border({ width: 1, color: this.theme.border }).alignItems(HorizontalAlign.Start)

          Column({ space: this.isShortViewport() ? 8 : 10 }) {
            Text('已识别运行时')
              .fontSize(this.isShortViewport() ? 14 : 15)
              .fontColor(this.theme.fg)
              .fontWeight(FontWeight.Medium)
            ForEach(this.channels, (c: RuntimeChannel) => {
              Column({ space: this.isShortViewport() ? 6 : 8 }) {
                Row({ space: this.isShortViewport() ? 8 : 10 }) {
                  Circle({ width: 9, height: 9 })
                    .fill(c.installed ? this.theme.ok : this.theme.warn)
                    .flexShrink(0)

                  Column({ space: this.isShortViewport() ? 4 : 5 }) {
                    Flex({
                      wrap: FlexWrap.Wrap,
                      justifyContent: FlexAlign.SpaceBetween,
                      alignItems: ItemAlign.Center
                    }) {
                      Row({ space: 6 }) {
                        Text(channelLabel(c.channel, c))
                          .fontSize(this.isShortViewport() ? 13 : 14)
                          .fontColor(this.theme.fg)
                          .fontWeight(FontWeight.Medium)
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .constraintSize({ maxWidth: this.isNarrowWidth() ? 180 : 320 })

                        Text(this.runtimeKindLabel(c.runtimeKind))
                          .fontSize(10)
                          .fontFamily('monospace')
                          .fontColor(this.theme.info)
                          .backgroundColor(this.theme.infoSoft)
                          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                          .borderRadius(this.radius.chip)
                          .flexShrink(0)
                      }
                      .alignItems(VerticalAlign.Center)
                      .margin({ right: 6, top: 2, bottom: 2 })

                      Row({ space: 6 }) {
                        if (c.installed && this.activeDefaultChannel === c.channel) {
                          Text('默认')
                            .fontSize(10)
                            .fontColor(this.theme.accentText)
                            .backgroundColor(this.theme.accent)
                            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                            .borderRadius(this.radius.chip)
                        } else if (c.installed) {
                          Button('设为默认', { type: ButtonType.Normal })
                            .height(24)
                            .borderRadius(this.radius.btn)
                            .fontSize(11)
                            .fontColor(this.theme.onAccentSoft)
                            .backgroundColor(this.theme.accentSoft)
                            .padding({ left: 9, right: 9 })
                            .enabled(!this.busy && !this.checking && !this.updating)
                            .onClick(() => { this.setAsDefaultChannel(c); })
                        }

                        if (c.installed) {
                          Button('删除', { type: ButtonType.Normal })
                            .height(24)
                            .borderRadius(this.radius.btn)
                            .fontSize(11)
                            .fontColor(this.theme.err)
                            .backgroundColor(this.theme.errSoft)
                            .padding({ left: 10, right: 10 })
                            .enabled(!this.busy && !this.checking && !this.updating)
                            .onClick(() => { this.confirmDeleteChannel(c); })
                        }
                      }
                      .alignItems(VerticalAlign.Center)
                      .margin({ top: 2, bottom: 2 })
                    }
                    .width('100%')

                    Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
                      Text(this.statusBadgeText(c))
                        .fontSize(11)
                        .fontColor(c.installed ? this.theme.ok : this.theme.warn)
                        .backgroundColor(c.installed ? this.theme.okSoft : this.theme.warnSoft)
                        .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                        .borderRadius(this.radius.chip)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .margin({ right: 6, top: 2 })
                      Text('通道：' + c.channel)
                        .fontSize(10)
                        .fontFamily('monospace')
                        .fontColor(this.theme.dim)
                        .margin({ top: 2 })
                    }
                    .width('100%')

                    Flex({ wrap: FlexWrap.Wrap }) {
                      if (c.capabilities.dotnet) {
                        Text('CoreCLR / .NET')
                          .fontSize(10)
                          .fontColor(this.theme.ok)
                          .backgroundColor(this.theme.okSoft)
                          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                          .borderRadius(this.radius.chip)
                          .margin({ right: 5, top: 3 })
                      }
                      if (c.capabilities.gdscript) {
                        Text('GDScript')
                          .fontSize(10)
                          .fontColor(this.theme.info)
                          .backgroundColor(this.theme.infoSoft)
                          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                          .borderRadius(this.radius.chip)
                          .margin({ right: 5, top: 3 })
                      }
                      if (c.capabilities.fmod || c.capabilities.spine) {
                        Text('FMOD / Spine')
                          .fontSize(10)
                          .fontColor(this.theme.ok)
                          .backgroundColor(this.theme.okSoft)
                          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                          .borderRadius(this.radius.chip)
                          .margin({ right: 5, top: 3 })
                      }
                      if (c.capabilities.vulkan) {
                        Text('Vulkan')
                          .fontSize(10)
                          .fontColor(this.theme.fgSub)
                          .backgroundColor(this.theme.bgCard)
                          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                          .borderRadius(this.radius.chip)
                          .margin({ right: 5, top: 3 })
                      }
                      if (c.capabilities.opengl3) {
                        Text('OpenGL')
                          .fontSize(10)
                          .fontColor(this.theme.fgSub)
                          .backgroundColor(this.theme.bgCard)
                          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                          .borderRadius(this.radius.chip)
                          .margin({ right: 5, top: 3 })
                      }
                      if (c.capabilities.gles2 === true) {
                        Text('GLES2')
                          .fontSize(10)
                          .fontColor(this.theme.fgSub)
                          .backgroundColor(this.theme.bgCard)
                          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                          .borderRadius(this.radius.chip)
                          .margin({ right: 5, top: 3 })
                      }
                      if (c.capabilities.python === true) {
                        Text('Python')
                          .fontSize(10)
                          .fontColor(this.theme.info)
                          .backgroundColor(this.theme.infoSoft)
                          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                          .borderRadius(this.radius.chip)
                          .margin({ right: 5, top: 3 })
                      }
                      if (c.capabilities.webview === true) {
                        Text('WebView')
                          .fontSize(10)
                          .fontColor(this.theme.info)
                          .backgroundColor(this.theme.infoSoft)
                          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                          .borderRadius(this.radius.chip)
                          .margin({ right: 5, top: 3 })
                      }
                      if (c.excludedGames.indexOf('sts2') >= 0 || !c.capabilities.dotnet) {
                        Text('不支持 STS2')
                          .fontSize(10)
                          .fontColor(this.theme.warn)
                          .backgroundColor(this.theme.warnSoft)
                          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                          .borderRadius(this.radius.chip)
                          .margin({ right: 5, top: 3 })
                      }
                      if (c.supportedGames.indexOf('*') >= 0) {
                        Text('支持通用游戏')
                          .fontSize(10)
                          .fontColor(this.theme.ok)
                          .backgroundColor(this.theme.okSoft)
                          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                          .borderRadius(this.radius.chip)
                          .margin({ right: 5, top: 3 })
                      } else if (c.supportedGames.length > 0) {
                        Text('支持：' + c.supportedGames.join(', '))
                          .fontSize(10)
                          .fontColor(this.theme.info)
                          .backgroundColor(this.theme.infoSoft)
                          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                          .borderRadius(this.radius.chip)
                          .margin({ right: 5, top: 3 })
                      }
                    }
                    .width('100%')

                    Text(c.detail).fontSize(11).fontColor(this.theme.dim)
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                }
                .width('100%')

                if (c.installed) {
                  Text(this.runtimeMetaLine(c))
                    .fontSize(10)
                    .fontFamily('monospace')
                    .fontColor(this.theme.fgSub)
                    .wordBreak(WordBreak.BREAK_ALL)
                    .width('100%')
                }

                Text('沙盒目录：' + c.runtimeDir)
                  .fontSize(10)
                  .fontFamily('monospace')
                  .fontColor(this.theme.dim)
                  .wordBreak(WordBreak.BREAK_ALL)
                  .width('100%')
              }
              .width('100%')
              .padding(this.isShortViewport() ? 10 : 14)
              .borderRadius(this.radius.item)
              .backgroundColor(c.installed ? this.theme.bgCardAlt : this.theme.bgInput)
              .border({
                width: 1,
                color: (c.installed && this.activeDefaultChannel === c.channel) ? this.theme.accent : (c.installed ? this.theme.borderSoft : this.theme.border)
              })
            }, (c: RuntimeChannel) => c.channel + '_' + (c.installed ? '1' : '0') + '_' +
              c.installedAt.toString() + '_' + c.versionName + '_' + c.runtimeKind + '_' +
              c.entryLib + '_' + this.activeDefaultChannel)
          }
          .width('100%').padding(this.isShortViewport() ? 11 : 16).borderRadius(this.radius.card).backgroundColor(this.theme.bgCard)
          .border({ width: 1, color: this.theme.border }).alignItems(HorizontalAlign.Start)

          Column({ space: 6 }) {
            Text('可扩展多运行时说明')
              .fontSize(13)
              .fontColor(this.theme.fgSub)
              .fontWeight(FontWeight.Medium)
            Text('HSL 通过标准运行时包（hsl-runtime-*.zip + runtime_manifest.json）动态识别引擎类型、入口库（entryLib）与能力声明。当前已支持 CoreCLR STS2（.NET 9 + C# Mod）与通用 Godot 4.5（纯 GDScript），并预留对 Godot 3、Ren\'Py、RPG Maker 等后续运行时包的即插即用支持。')
              .fontSize(11)
              .fontColor(this.theme.dim)
              .lineHeight(16)
              .width('100%')
          }
          .width('100%')
          .padding(this.isShortViewport() ? 11 : 14)
          .borderRadius(this.radius.card)
          .backgroundColor(this.theme.bgCardAlt)
          .border({ width: 1, color: this.theme.border })
          .alignItems(HorizontalAlign.Start)
        }
        .padding(this.isShortViewport() ? 10 : 18)
        .width('100%')
      }
      .layoutWeight(1)
      .width('100%')
      .align(Alignment.Top)
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)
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
