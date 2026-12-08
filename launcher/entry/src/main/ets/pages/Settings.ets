import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { router } from '@kit.ArkUI';
import { picker } from '@kit.CoreFileKit';
import {
  VersionMeta, LauncherSettings,
  storeInit, listVersions, deleteVersion,
  loadLauncherSettings, saveLauncherSettings,
  getVulkanCacheInfo, clearVulkanShaderCache, VulkanCacheInfo,
  writeWarmupConfig, globalUserDataDir, ensureDownloadPermission
} from '../common/Store';
import {
  SaveSlotInfo, SaveSlotOpResult, listSaveSlots, switchSaveSlot,
  exportSaveSlotZip, importSaveSlotZip, clearSaveSlot, importLegacyInstanceSaves
} from '../common/SaveSlots';
import {
  storageRoot, isPublic, hasDownloadPermission, checkDownloadPermission,
  checkWritableCodeMemoryPermission,
  getDeviceBadgeLabel, getCacheStatus, clearGameCache,
  ensureGameCache, CacheStatus
} from '../common/GameStorage';
import { LanInbox } from '../common/LanInbox';
import { DownloadCancelToken } from '../common/Runtime';
import {
  RuntimeChannel, RuntimeImportResult, detectCoreclrRuntime, CORECLR_CHANNEL
} from '../common/Runtimes';
import {
  UpdateCheckResult, UpdateStatus, ComponentUpdateInfo, LauncherDownloadResult,
  LocalLauncherInfo, checkAllUpdates, updateRuntimeFromCheck, downloadLauncherHap,
  getLocalLauncherInfo, copyTextToClipboard, GITHUB_RELEASES_PAGE_URL
} from '../common/UpdateCheck';
import {
  ThemePalette, RadiusTokens, THEME_PRESETS, RADIUS_PRESETS,
  resolveThemePalette, getRadiusTokens, formatBytes, formatDateTime, ProgressInfo
} from '../common/Theme';

@Entry
@Component
struct SettingsPage {
  @StorageProp('hslSystemColorMode') @Watch('onColorModeChange') systemColorMode: number =
    ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
  @State theme: ThemePalette = resolveThemePalette('crimson', ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
  @State radius: RadiusTokens = getRadiusTokens('sharp');
  @State rootPath: string = '';
  @State publicMode: boolean = false;
  @State permOk: boolean = false;
  @State jitPermOk: boolean = true;
  @State cache: CacheStatus = { exists: false, size: 0, path: '', versionId: '' };
  @State versions: VersionMeta[] = [];
  @State settings: LauncherSettings = loadLauncherSettings();
  @State confirmDeleteVersionId: string = '';
  @State busy: boolean = false;
  @State tip: string = '';
  @State slots: SaveSlotInfo[] = [];
  @State vkCache: VulkanCacheInfo =
    { psoBytes: 0, shaderBytes: 0, shaderFiles: 0, bytes: 0, hasStamp: false, coldOnly: false };
  @State confirmClearSlot: number = 0;
  @State slotBusy: number = 0;
  // Shown in the Version & Updates card so a freshly installed HAP is identifiable
  // without guessing. Normalized semver + versionCode from the bundle itself.
  @State versionText: string = '';
  @State localRuntime: RuntimeChannel = detectCoreclrRuntime();
  @State updateResult: UpdateCheckResult | undefined = undefined;
  @State checkingUpdates: boolean = false;
  @State updatingRuntime: boolean = false;
  @State downloadingHap: boolean = false;
  @State updateProgress: ProgressInfo = { phase: '', detail: '', percent: -1 };
  @State hapSavedPath: string = '';
  @State winW: number = 0;
  @State winH: number = 0;
  private updateCancelToken: DownloadCancelToken = { cancelled: false };

  private isShortViewport(): boolean {
    if (this.winH > 0) {
      return this.winH < 520;
    }
    return deviceInfo.deviceType === 'phone';
  }

  private isNarrowWidth(): boolean {
    return this.winW > 0 && this.winW < 640;
  }

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir, ctx.resourceManager);
    checkDownloadPermission(ctx);
    this.resolveVersion();
    this.refresh();
  }

  aboutToDisappear(): void {
    if (this.updatingRuntime || this.downloadingHap) {
      if (this.updateCancelToken.abort !== undefined) {
        this.updateCancelToken.abort();
      } else {
        this.updateCancelToken.cancelled = true;
      }
    }
  }

  /** Normalized friendly semver + versionCode of the running HAP. */
  private resolveVersion(): void {
    const info: LocalLauncherInfo = getLocalLauncherInfo();
    this.versionText = info.displayText;
  }

  onColorModeChange(): void {
    this.theme = resolveThemePalette(this.settings.uiTheme, this.systemColorMode);
  }

  private refresh(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.settings = loadLauncherSettings();
    this.theme = resolveThemePalette(this.settings.uiTheme, this.systemColorMode);
    this.radius = getRadiusTokens(this.settings.uiRadius);
    this.rootPath = storageRoot();
    this.publicMode = isPublic();
    this.permOk = hasDownloadPermission();
    this.jitPermOk = checkWritableCodeMemoryPermission(ctx);
    this.cache = getCacheStatus();
    this.versions = listVersions();
    this.slots = listSaveSlots();
    this.vkCache = getVulkanCacheInfo();
    this.localRuntime = detectCoreclrRuntime(ctx);
  }

  private isUpdateTransferBusy(): boolean {
    return this.checkingUpdates || this.updatingRuntime || this.downloadingHap;
  }

  private async checkUpdates(): Promise<void> {
    if (this.isUpdateTransferBusy()) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.checkingUpdates = true;
    const res: UpdateCheckResult = await checkAllUpdates(ctx);
    this.checkingUpdates = false;
    this.updateResult = res;
    this.refresh();
    this.toast(res.message);
  }

  private async installOrUpdateRuntime(): Promise<void> {
    if (this.isUpdateTransferBusy()) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const info: ComponentUpdateInfo = this.updateResult !== undefined
      ? this.updateResult.runtime
      : {
          status: this.localRuntime.installed ? 'unknown' : 'not_installed',
          localVersion: this.localRuntime.versionName,
          localCode: 0,
          localSha256: this.localRuntime.sha256,
          remoteVersion: '',
          remoteCode: 0,
          remoteSha256: '',
          downloadUrls: [],
          assetName: 'hsl-runtime-coreclr.zip',
          assetSize: 0,
          summary: ''
        };
    this.updateCancelToken = { cancelled: false };
    this.updatingRuntime = true;
    this.updateProgress = { phase: '准备下载运行时', detail: '正在连接…', percent: -1 };
    const res: RuntimeImportResult = await updateRuntimeFromCheck(
      ctx,
      info,
      (p: ProgressInfo) => { this.updateProgress = p; },
      this.updateCancelToken
    );
    this.updatingRuntime = false;
    if (res.ok) {
      this.settings.runtimeChannel = CORECLR_CHANNEL;
      saveLauncherSettings(this.settings);
      AppStorage.setOrCreate<number>('hslStorageTick', Date.now());
      this.refresh();
      if (this.updateResult !== undefined) {
        const prev: UpdateCheckResult = this.updateResult;
        const updatedRt: ComponentUpdateInfo = {
          status: 'up_to_date',
          localVersion: res.versionName,
          localCode: 0,
          localSha256: this.localRuntime.sha256,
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
    }
    this.toast(res.message);
  }

  private async downloadHap(): Promise<void> {
    if (this.isUpdateTransferBusy() || this.updateResult === undefined) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.updateCancelToken = { cancelled: false };
    this.downloadingHap = true;
    this.updateProgress = { phase: '准备下载安装包', detail: '正在连接…', percent: -1 };
    const res: LauncherDownloadResult = await downloadLauncherHap(
      ctx,
      this.updateResult.launcher,
      (p: ProgressInfo) => { this.updateProgress = p; },
      this.updateCancelToken
    );
    this.downloadingHap = false;
    if (res.ok) {
      this.hapSavedPath = res.path;
    }
    this.toast(res.message);
  }

  private cancelUpdateTransfer(): void {
    if (this.updateCancelToken.abort !== undefined) {
      this.updateCancelToken.abort();
    } else {
      this.updateCancelToken.cancelled = true;
    }
  }

  private async copyReleasePage(): Promise<void> {
    const url: string = (this.updateResult !== undefined && this.updateResult.releaseUrl.length > 0)
      ? this.updateResult.releaseUrl
      : GITHUB_RELEASES_PAGE_URL;
    const ok: boolean = await copyTextToClipboard(url);
    this.toast(ok ? '已复制发布页链接' : '复制失败，请手动查看 GitHub Releases');
  }

  private launcherStatusLabel(): string {
    if (this.updateResult === undefined || !this.updateResult.ok) {
      return '未检查';
    }
    const st: UpdateStatus = this.updateResult.launcher.status;
    if (st === 'update_available') {
      const rv: string = this.updateResult.launcher.remoteVersion;
      return rv.length > 0 ? ('有新版本 v' + rv) : '有新版本';
    }
    if (st === 'up_to_date') {
      return '已是最新';
    }
    return '未获取';
  }

  private runtimeStatusLabel(): string {
    if (this.updateResult === undefined || !this.updateResult.ok) {
      return this.localRuntime.installed ? '未检查' : '未安装';
    }
    const st: UpdateStatus = this.updateResult.runtime.status;
    if (st === 'update_available') {
      const rv: string = this.updateResult.runtime.remoteVersion;
      return rv.length > 0 ? ('有新版本 v' + rv) : '有新版本';
    }
    if (st === 'not_installed') {
      return '未安装';
    }
    if (st === 'up_to_date') {
      return '已是最新';
    }
    return '未获取';
  }

  private statusPillFg(checkedOk: boolean, status: UpdateStatus, installed: boolean): string {
    if (!checkedOk) {
      return installed ? this.theme.dim : this.theme.warn;
    }
    if (status === 'up_to_date') {
      return this.theme.ok;
    }
    if (status === 'update_available') {
      return this.theme.accent;
    }
    if (status === 'not_installed') {
      return this.theme.warn;
    }
    return this.theme.dim;
  }

  private statusPillBg(checkedOk: boolean, status: UpdateStatus, installed: boolean): string {
    if (!checkedOk) {
      return installed ? this.theme.bgInput : this.theme.warnSoft;
    }
    if (status === 'up_to_date') {
      return this.theme.okSoft;
    }
    if (status === 'update_available') {
      return this.theme.accentSoft;
    }
    if (status === 'not_installed') {
      return this.theme.warnSoft;
    }
    return this.theme.bgInput;
  }

  // --- global save slots ------------------------------------------------

  private toast(msg: string): void {
    this.tip = msg;
    this.getUIContext().getPromptAction().showToast({ message: msg });
  }

  private useSlot(slot: number): void {
    if (this.slotBusy !== 0) {
      return;
    }
    const res: SaveSlotOpResult = switchSaveSlot(slot);
    this.refresh();
    this.toast(res.message);
  }

  private async exportSlot(slot: number): Promise<void> {
    if (this.slotBusy !== 0) {
      return;
    }
    this.slotBusy = slot;
    const res: SaveSlotOpResult = await exportSaveSlotZip(slot);
    this.slotBusy = 0;
    this.refresh();
    this.toast(res.message);
  }

  private async importSlot(slot: number): Promise<void> {
    if (this.slotBusy !== 0) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    let uri: string = '';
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
      uri = uris[0];
    } catch (e) {
      this.toast('选择存档失败');
      return;
    }
    this.slotBusy = slot;
    const res: SaveSlotOpResult = await importSaveSlotZip(slot, uri);
    this.slotBusy = 0;
    this.refresh();
    this.toast(res.message);
  }

  private clearSlot(slot: number): void {
    if (this.slotBusy !== 0) {
      return;
    }
    if (this.confirmClearSlot !== slot) {
      this.confirmClearSlot = slot;
      return;
    }
    this.confirmClearSlot = 0;
    const res: SaveSlotOpResult = clearSaveSlot(slot);
    this.refresh();
    this.toast(res.message);
  }

  private importLegacy(): void {
    if (this.slotBusy !== 0) {
      return;
    }
    const res: SaveSlotOpResult = importLegacyInstanceSaves(this.settings.activeSaveSlot);
    this.refresh();
    this.toast(res.message);
  }

  /**
   * "PSO 7.2 MB / 着色器 10.7 MB（358 项）/ 已预热" - both halves of the cache, so a
   * reset can never look like it emptied everything.
   */
  private vkText(): string {
    const c: VulkanCacheInfo = this.vkCache;
    if (c.bytes <= 0) {
      return c.coldOnly ? '已清空，下次从零编译' : '未生成';
    }
    const pso: string = c.psoBytes > 0 ? ('PSO ' + formatBytes(c.psoBytes)) : 'PSO 未生成';
    const shader: string = c.shaderBytes > 0
      ? ('着色器 ' + formatBytes(c.shaderBytes) + ' (' + c.shaderFiles.toString() + ')')
      : '着色器未生成';
    const tail: string = c.hasStamp ? '已预热' : '待预热';
    return pso + ' / ' + shader + ' / ' + tail;
  }

  private recompileShaders(): void {
    const ok: boolean = clearVulkanShaderCache();
    this.refresh();
    this.toast(ok
      ? '已清空 PSO 与着色器缓存，下次启动将从零重新编译（不再注入旧种子）'
      : '没有可重置的着色器缓存');
  }

  private applyUiSettings(msg: string): void {
    saveLauncherSettings(this.settings);
    this.theme = resolveThemePalette(this.settings.uiTheme, this.systemColorMode);
    this.radius = getRadiusTokens(this.settings.uiRadius);
    AppStorage.setOrCreate<number>('hslThemeTick', Date.now());
    this.tip = msg;
  }

  private async recheckPermission(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await ensureDownloadPermission(ctx, true);
    this.refresh();
    this.tip = !isPublic()
      ? '当前设备使用应用沙箱 (files/HSL)，无需额外权限'
      : (ok ? '已授权 Download 目录' : '未获得目录权限，使用沙盒路径');
    this.getUIContext().getPromptAction().showToast({ message: this.tip });
  }

  private async warmCache(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.tip = '同步缓存中…';
    const ok: boolean = await ensureGameCache();
    this.busy = false;
    this.refresh();
    this.tip = ok ? '缓存已就绪' : '未找到可用游戏包';
    this.getUIContext().getPromptAction().showToast({ message: this.tip });
  }

  private dropCache(): void {
    const ok: boolean = clearGameCache();
    this.refresh();
    this.tip = ok ? '已清理缓存' : '缓存为空';
    this.getUIContext().getPromptAction().showToast({ message: this.tip });
  }

  private removeVersion(v: VersionMeta): void {
    if (this.settings.confirmBeforeDelete && this.confirmDeleteVersionId !== v.id) {
      this.confirmDeleteVersionId = v.id;
      return;
    }
    deleteVersion(v.id);
    this.confirmDeleteVersionId = '';
    this.refresh();
    this.tip = '已删除 ' + v.name;
  }

  @Builder
  pill(label: string, fg: string, bg: string) {
    Text(label)
      .fontSize(11)
      .fontColor(fg)
      .padding({ left: 7, right: 7, top: 2, bottom: 2 })
      .borderRadius(this.radius.chip)
      .backgroundColor(bg)
  }

  @Builder
  slotRow(info: SaveSlotInfo) {
    Column({ space: 6 }) {
      Row({ space: 6 }) {
        Circle({ width: 7, height: 7 })
          .fill(info.active ? this.theme.accent : (info.hasProgress ? this.theme.ok : this.theme.dim))
        Text(info.name)
          .fontSize(12)
          .fontColor(info.active ? this.theme.onAccentSoft : this.theme.fg)
          .fontWeight(FontWeight.Medium)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        if (info.active) {
          this.pill('使用中', this.theme.accent, this.theme.accentSoft)
        }
        if (info.hasCurrentRun) {
          this.pill('对局中', this.theme.info, this.theme.infoSoft)
        } else if (info.hasProgress) {
          this.pill('有进度', this.theme.ok, this.theme.okSoft)
        } else {
          this.pill('空槽位', this.theme.dim, this.theme.bgInput)
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .onClick(() => { this.useSlot(info.slot); })

      Row({ space: 6 }) {
        if (info.fileCount > 0) {
          Row({ space: 8 }) {
            Text(formatBytes(info.totalBytes))
              .fontSize(10)
              .fontFamily('monospace')
              .fontColor(this.theme.dim)
            Text(formatDateTime(info.updatedAt))
              .fontSize(10)
              .fontColor(this.theme.dim)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .layoutWeight(1)
          .alignItems(VerticalAlign.Center)
        } else {
          Text('暂无存档')
            .fontSize(10)
            .fontColor(this.theme.dim)
            .layoutWeight(1)
        }

        Button('导出', { type: ButtonType.Normal })
          .height(24).borderRadius(this.radius.btn).fontSize(10)
          .fontColor(this.theme.fg).backgroundColor(this.theme.btnSec)
          .padding({ left: 8, right: 8 })
          .enabled(info.hasProgress && this.slotBusy === 0)
          .onClick(() => { this.exportSlot(info.slot); })

        Button('导入', { type: ButtonType.Normal })
          .height(24).borderRadius(this.radius.btn).fontSize(10)
          .fontColor(this.theme.fg).backgroundColor(this.theme.btnSec)
          .padding({ left: 8, right: 8 })
          .enabled(this.slotBusy === 0)
          .onClick(() => { this.importSlot(info.slot); })

        Button(this.confirmClearSlot === info.slot ? '确认' : '清空', { type: ButtonType.Normal })
          .height(24).borderRadius(this.radius.btn).fontSize(10)
          .fontColor(this.theme.err).backgroundColor(this.theme.errSoft)
          .padding({ left: 8, right: 8 })
          .enabled(info.hasProgress && this.slotBusy === 0)
          .onClick(() => { this.clearSlot(info.slot); })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding({ left: 10, right: 10, top: 8, bottom: 8 })
    .borderRadius(this.radius.item)
    .backgroundColor(info.active ? this.theme.accentSoft : this.theme.bgCardAlt)
  }

  @Builder
  leftColumnCards() {
    // Theme & UI Card
    Column({ space: this.isShortViewport() ? 10 : 14 }) {
      Text('主题与界面')
        .fontSize(this.isShortViewport() ? 14 : 15)
        .fontColor(this.theme.fg)
        .fontWeight(FontWeight.Medium)

      // System Light/Dark Mode (read-only status)
      Row() {
        Column({ space: 2 }) {
          Text('外观模式').fontSize(13).fontColor(this.theme.fg)
          Text('跟随系统明暗').fontSize(11).fontColor(this.theme.dim)
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        this.pill(
          this.systemColorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK
            ? '跟随系统 深色'
            : '跟随系统 浅色',
          this.theme.onAccentSoft,
          this.theme.accentSoft
        )
      }
      .width('100%')
      .padding(this.isShortViewport() ? 9 : 12)
      .borderRadius(this.radius.item)
      .backgroundColor(this.theme.bgCardAlt)

      // Accent Palette Selector
      Column({ space: 8 }) {
        Text('主题配色').fontSize(12).fontColor(this.theme.fgSub)
        Row({ space: 6 }) {
          ForEach(THEME_PRESETS, (tp: ThemePalette) => {
            Column({ space: this.isShortViewport() ? 4 : 6 }) {
              Circle({ width: 18, height: 18 })
                .fill(resolveThemePalette(tp.id, this.systemColorMode).swatch)
                .border({
                  width: this.settings.uiTheme === tp.id ? 2 : 0,
                  color: this.theme.fg
                })
              Text(tp.label)
                .fontSize(11)
                .fontColor(this.settings.uiTheme === tp.id ? this.theme.onAccentSoft : this.theme.fgSub)
                .fontWeight(this.settings.uiTheme === tp.id ? FontWeight.Medium : FontWeight.Normal)
            }
            .layoutWeight(1)
            .padding({ top: this.isShortViewport() ? 7 : 10, bottom: this.isShortViewport() ? 7 : 10 })
            .borderRadius(this.radius.item)
            .backgroundColor(this.settings.uiTheme === tp.id ? this.theme.accentSoft : this.theme.bgCardAlt)
            .border({
              width: 1,
              color: this.settings.uiTheme === tp.id ? this.theme.borderHi : this.theme.border
            })
            .onClick(() => {
              this.settings.uiTheme = tp.id;
              this.applyUiSettings('主题已切换为 ' + tp.label);
            })
          }, (tp: ThemePalette) => tp.id + '_' + this.systemColorMode.toString())
        }
        .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      // Corner Radius Selector
      Column({ space: 8 }) {
        Text('圆角风格').fontSize(12).fontColor(this.theme.fgSub)
        Row({ space: 6 }) {
          ForEach(RADIUS_PRESETS, (rp: RadiusTokens) => {
            Button(rp.label, { type: ButtonType.Normal })
              .height(this.isShortViewport() ? 30 : 34)
              .fontSize(12)
              .layoutWeight(1)
              .borderRadius(this.radius.btn)
              .backgroundColor(this.settings.uiRadius === rp.id ? this.theme.accentSoft : this.theme.bgCardAlt)
              .fontColor(this.settings.uiRadius === rp.id ? this.theme.onAccentSoft : this.theme.fgSub)
              .border({
                width: 1,
                color: this.settings.uiRadius === rp.id ? this.theme.borderHi : this.theme.border
              })
              .onClick(() => {
                this.settings.uiRadius = rp.id;
                this.applyUiSettings('圆角已设为 ' + rp.label);
              })
          }, (rp: RadiusTokens) => rp.id)
        }
        .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      // UI Animations Toggle
      Row() {
        Column({ space: 2 }) {
          Text('过渡动画').fontSize(13).fontColor(this.theme.fg)
          Text('界面切换与微交互动效').fontSize(11).fontColor(this.theme.dim)
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.settings.uiAnimations })
          .selectedColor(this.theme.accent)
          .onChange((on: boolean) => {
            this.settings.uiAnimations = on;
            this.applyUiSettings(on ? '已开启界面动画' : '已关闭界面动画');
          })
      }
      .width('100%')
      .padding(this.isShortViewport() ? 9 : 12)
      .borderRadius(this.radius.item)
      .backgroundColor(this.theme.bgCardAlt)
    }
    .width('100%')
    .padding(this.isShortViewport() ? 11 : 16)
    .borderRadius(this.radius.card)
    .backgroundColor(this.theme.bgCard)
    .border({ width: 1, color: this.theme.border })
    .alignItems(HorizontalAlign.Start)

    // Storage & Permission
    Column({ space: this.isShortViewport() ? 8 : 10 }) {
      Row() {
        Text('存储目录')
          .fontSize(this.isShortViewport() ? 14 : 15)
          .fontColor(this.theme.fg)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        this.pill(
          this.publicMode ? (this.permOk ? '已授权' : '待授权') : '应用沙箱模式 (files/HSL)',
          !this.publicMode || this.permOk ? this.theme.ok : this.theme.warn,
          !this.publicMode || this.permOk ? this.theme.okSoft : this.theme.warnSoft
        )
      }.width('100%')

      Text(this.rootPath.length > 0 ? this.rootPath : '-')
        .fontSize(12).fontColor(this.theme.fgSub).wordBreak(WordBreak.BREAK_ALL)
        .width('100%').padding(this.isShortViewport() ? 8 : 10)
        .borderRadius(this.radius.item).backgroundColor(this.theme.bgCardAlt)

      if (this.publicMode) {
        Button('检查 / 申请权限', { type: ButtonType.Normal })
          .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg)
          .fontSize(12).height(this.isShortViewport() ? 30 : 34)
          .borderRadius(this.radius.btn).padding({ left: 14, right: 14 })
          .onClick(() => { this.recheckPermission(); })
      } else {
        Text('当前设备使用应用沙箱存储，无需申请下载目录权限')
          .fontSize(11).fontColor(this.theme.dim).width('100%')
      }

      Column({ space: 6 }) {
        Flex({
          wrap: FlexWrap.Wrap,
          justifyContent: FlexAlign.SpaceBetween,
          alignItems: ItemAlign.Center
        }) {
          Text('JIT / ELF 内存权限')
            .fontSize(12)
            .fontColor(this.theme.fg)
            .fontWeight(FontWeight.Medium)
            .margin({ right: 8, top: 2, bottom: 2 })
          this.pill(
            this.jitPermOk ? 'JIT 内存权限 (ACL) 已就绪' : '缺少 JIT 内存权限 (ACL)',
            this.jitPermOk ? this.theme.ok : this.theme.err,
            this.jitPermOk ? this.theme.okSoft : this.theme.errSoft
          )
        }.width('100%')

        if (!this.jitPermOk) {
          Text('当前签名未授予 ALLOW_WRITABLE_CODE_MEMORY，无法加载 CoreCLR 运行时（华为云调试默认签名不含此 ACL，需使用 DevEco/HoKit 带 ACL 签名安装到真机）')
            .fontSize(11)
            .fontColor(this.theme.err)
            .width('100%')
        } else {
          Text('查询为已授权并不等于系统放行：实测 release 签名的包在手机上仍会被内核拒绝匿名可执行内存（RW→RX 返回 EINVAL），同一份代码用 debug 签名则可通过。')
            .fontSize(11)
            .fontColor(this.theme.warn)
            .width('100%')
        }
      }
      .width('100%')
      .padding(this.isShortViewport() ? 8 : 10)
      .borderRadius(this.radius.item)
      .backgroundColor(this.theme.bgCardAlt)
    }
    .width('100%')
    .padding(this.isShortViewport() ? 11 : 16)
    .borderRadius(this.radius.card)
    .backgroundColor(this.theme.bgCard)
    .border({ width: 1, color: this.theme.border })
    .alignItems(HorizontalAlign.Start)

    // Global 3-slot saves (shared by every version / runtime / mod set)
    Column({ space: this.isShortViewport() ? 8 : 10 }) {
      Row({ space: 8 }) {
        Text('全局存档管理')
          .fontSize(this.isShortViewport() ? 14 : 15)
          .fontColor(this.theme.fg)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        Button('导入旧存档', { type: ButtonType.Normal })
          .height(26).borderRadius(this.radius.btn).fontSize(10)
          .fontColor(this.theme.fgSub).backgroundColor(this.theme.btnSec)
          .padding({ left: 10, right: 10 })
          .enabled(this.slotBusy === 0)
          .onClick(() => { this.importLegacy(); })
      }.width('100%')

      Text('跨版本与联机共用')
        .fontSize(10).fontColor(this.theme.dim).width('100%')

      Column({ space: 6 }) {
        ForEach(this.slots, (info: SaveSlotInfo) => {
          this.slotRow(info)
        }, (info: SaveSlotInfo) => info.slot + '_' + (info.active ? '1' : '0') + '_' +
          (info.hasCurrentRun ? 'r' : 'n') + '_' + info.fileCount.toString())
      }.width('100%')
    }
    .width('100%')
    .padding(this.isShortViewport() ? 11 : 16)
    .borderRadius(this.radius.card)
    .backgroundColor(this.theme.bgCard)
    .border({ width: 1, color: this.theme.border })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  rightColumnCards() {
    // Cache Management
    Column({ space: this.isShortViewport() ? 8 : 10 }) {
      Row() {
        Text('运行缓存')
          .fontSize(this.isShortViewport() ? 14 : 15)
          .fontColor(this.theme.fg)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        this.pill(
          this.cache.exists ? formatBytes(this.cache.size) : '未缓存',
          this.cache.exists ? this.theme.info : this.theme.dim,
          this.cache.exists ? this.theme.infoSoft : this.theme.bgCardAlt
        )
      }.width('100%')

      Row({ space: 10 }) {
        Button(this.busy ? '同步中…' : '校验缓存', { type: ButtonType.Normal })
          .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg).fontSize(12)
          .height(this.isShortViewport() ? 30 : 34).borderRadius(this.radius.btn).layoutWeight(1)
          .enabled(!this.busy)
          .onClick(() => { this.warmCache(); })

        Button('清理缓存', { type: ButtonType.Normal })
          .backgroundColor(this.theme.errSoft).fontColor(this.theme.err).fontSize(12)
          .height(this.isShortViewport() ? 30 : 34).borderRadius(this.radius.btn).layoutWeight(1)
          .enabled(this.cache.exists && !this.busy)
          .onClick(() => { this.dropCache(); })
      }.width('100%')

      Row({ space: 8 }) {
        Column({ space: 2 }) {
          Text('Vulkan 管线缓存').fontSize(12).fontColor(this.theme.fg)
          Text(this.vkText())
            .fontSize(10).fontColor(this.theme.dim)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Button('重新编译着色器', { type: ButtonType.Normal })
          .height(28).borderRadius(this.radius.btn).fontSize(11)
          .fontColor(this.theme.fg).backgroundColor(this.theme.btnSec)
          .padding({ left: 10, right: 10 })
          .onClick(() => { this.recompileShaders(); })
      }
      .width('100%')
      .padding({ top: 4 })
      .alignItems(VerticalAlign.Center)

      // Experimental: also warm MOD shaders (CoreCLR + enabled mods only).
      Row({ space: 10 }) {
        Column({ space: 2 }) {
          Text('预编译与预载 Mod 特效')
            .fontSize(12).fontColor(this.theme.fg).width('100%')
          Text('CoreCLR 启用 Mod 时同步预编译着色器')
            .fontSize(10).fontColor(this.theme.dim).width('100%')
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Toggle({ type: ToggleType.Switch, isOn: this.settings.modWarmupEnabled })
          .selectedColor(this.theme.accent)
          .onChange((on: boolean) => {
            this.settings.modWarmupEnabled = on;
            saveLauncherSettings(this.settings);
            writeWarmupConfig(globalUserDataDir(), on);
            this.toast(on
              ? '已开启实验性 Mod 预编译（下次启动 CoreCLR 生效）'
              : '已关闭实验性 Mod 预编译');
          })
      }
      .width('100%')
      .padding({ top: 4 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(this.isShortViewport() ? 11 : 16)
    .borderRadius(this.radius.card)
    .backgroundColor(this.theme.bgCard)
    .border({ width: 1, color: this.theme.border })
    .alignItems(HorizontalAlign.Start)

    // General Preferences & LAN
    Column({ space: this.isShortViewport() ? 8 : 10 }) {
      Text('常规')
        .fontSize(this.isShortViewport() ? 14 : 15)
        .fontColor(this.theme.fg)
        .fontWeight(FontWeight.Medium)

      Row() {
        Text('删除二次确认').fontSize(13).fontColor(this.theme.fg).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.settings.confirmBeforeDelete })
          .selectedColor(this.theme.accent)
          .onChange((on: boolean) => {
            this.settings.confirmBeforeDelete = on;
            saveLauncherSettings(this.settings);
            this.tip = '已保存';
          })
      }
      .width('100%').padding(this.isShortViewport() ? 9 : 12)
      .borderRadius(this.radius.item).backgroundColor(this.theme.bgCardAlt)

      Row() {
        Column({ space: 2 }) {
          Text('局域网推送').fontSize(13).fontColor(this.theme.fg)
          Text(LanInbox.lastEvent.length > 0
            ? ('最近: ' + LanInbox.lastEvent)
            : ('TCP ' + LanInbox.getPort().toString()))
            .fontSize(11).fontColor(this.theme.dim)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        this.pill(
          LanInbox.isListening() ? '监听中' : '未监听',
          LanInbox.isListening() ? this.theme.ok : this.theme.dim,
          LanInbox.isListening() ? this.theme.okSoft : this.theme.bgInput
        )
      }
      .width('100%').padding(this.isShortViewport() ? 9 : 12)
      .borderRadius(this.radius.item).backgroundColor(this.theme.bgCardAlt)
    }
    .width('100%')
    .padding(this.isShortViewport() ? 11 : 16)
    .borderRadius(this.radius.card)
    .backgroundColor(this.theme.bgCard)
    .border({ width: 1, color: this.theme.border })
    .alignItems(HorizontalAlign.Start)

    // Game Packages Management
    Column({ space: this.isShortViewport() ? 8 : 10 }) {
      Row() {
        Text('已导入游戏包')
          .fontSize(this.isShortViewport() ? 14 : 15)
          .fontColor(this.theme.fg)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        Button('+ 导入', { type: ButtonType.Normal })
          .height(26).borderRadius(this.radius.btn).fontSize(11)
          .backgroundColor(this.theme.accentSoft).fontColor(this.theme.onAccentSoft)
          .padding({ left: 10, right: 10 })
          .onClick(() => { router.pushUrl({ url: 'pages/Import' }); })
      }.width('100%')

      if (this.versions.length === 0) {
        Text('暂无游戏包').fontSize(12).fontColor(this.theme.dim).padding(8)
      } else {
        ForEach(this.versions, (v: VersionMeta) => {
          Row({ space: 8 }) {
            Column({ space: 3 }) {
              Row({ space: 6 }) {
                Text(v.name)
                  .fontSize(13)
                  .fontColor(this.theme.fg)
                  .fontWeight(FontWeight.Medium)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .flexShrink(1)
                this.pill(formatBytes(v.pckBytes), this.theme.fgSub, this.theme.bgInput)
              }
              .width('100%')
              Text('导入于 ' + formatDateTime(v.importedAt))
                .fontSize(11).fontColor(this.theme.dim)
            }.alignItems(HorizontalAlign.Start).layoutWeight(1)

            Button(this.confirmDeleteVersionId === v.id ? '确认删除' : '删除', { type: ButtonType.Normal })
              .height(28).borderRadius(this.radius.btn).fontSize(11)
              .backgroundColor(this.confirmDeleteVersionId === v.id ? this.theme.err : this.theme.errSoft)
              .fontColor(this.confirmDeleteVersionId === v.id ? this.theme.accentText : this.theme.err)
              .padding({ left: 10, right: 10 })
              .flexShrink(0)
              .onClick(() => { this.removeVersion(v); })
          }
          .width('100%').padding(this.isShortViewport() ? 9 : 12)
          .borderRadius(this.radius.item).backgroundColor(this.theme.bgCardAlt)
        }, (v: VersionMeta) => v.id + '_' + v.importedAt.toString())
      }
    }
    .width('100%')
    .padding(this.isShortViewport() ? 11 : 16)
    .borderRadius(this.radius.card)
    .backgroundColor(this.theme.bgCard)
    .border({ width: 1, color: this.theme.border })
    .alignItems(HorizontalAlign.Start)

    // Version & Updates
    Column({ space: this.isShortViewport() ? 8 : 10 }) {
      Row({ space: 8 }) {
        Text('版本与更新')
          .fontSize(this.isShortViewport() ? 14 : 15)
          .fontColor(this.theme.fg)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        Button(this.checkingUpdates ? '检查中…' : '检查更新', { type: ButtonType.Normal })
          .height(28).borderRadius(this.radius.btn).fontSize(11)
          .fontColor(this.theme.onAccentSoft).backgroundColor(this.theme.accentSoft)
          .padding({ left: 12, right: 12 })
          .enabled(!this.isUpdateTransferBusy())
          .onClick(() => { this.checkUpdates(); })
      }.width('100%')

      // Row 1: Launcher
      Column({ space: 6 }) {
        Row({ space: 8 }) {
          Column({ space: 2 }) {
            Text('启动器').fontSize(13).fontColor(this.theme.fg).fontWeight(FontWeight.Medium)
            Text(this.versionText.length > 0 ? this.versionText : '读取版本…')
              .fontSize(11).fontColor(this.theme.dim)
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)

          this.pill(
            this.launcherStatusLabel(),
            this.statusPillFg(
              this.updateResult !== undefined && this.updateResult.ok,
              this.updateResult !== undefined ? this.updateResult.launcher.status : 'unknown',
              true
            ),
            this.statusPillBg(
              this.updateResult !== undefined && this.updateResult.ok,
              this.updateResult !== undefined ? this.updateResult.launcher.status : 'unknown',
              true
            )
          )
        }.width('100%').alignItems(VerticalAlign.Center)

        if (this.updateResult !== undefined && this.updateResult.launcher.status === 'update_available') {
          Row({ space: 8 }) {
            if (this.updateResult.launcher.downloadUrls.length > 0) {
              Button(this.downloadingHap ? '下载中…' : '下载新版 HAP', { type: ButtonType.Normal })
                .height(26).borderRadius(this.radius.btn).fontSize(11)
                .fontColor(this.theme.accentText).backgroundColor(this.theme.accent)
                .padding({ left: 10, right: 10 })
                .enabled(!this.isUpdateTransferBusy())
                .onClick(() => { this.downloadHap(); })
            }
            Button('复制发布页', { type: ButtonType.Normal })
              .height(26).borderRadius(this.radius.btn).fontSize(11)
              .fontColor(this.theme.fg).backgroundColor(this.theme.btnSec)
              .padding({ left: 10, right: 10 })
              .onClick(() => { this.copyReleasePage(); })
          }.width('100%')
        }

        if (this.hapSavedPath.length > 0) {
          Text('已下载至：' + this.hapSavedPath)
            .fontSize(10).fontColor(this.theme.ok).wordBreak(WordBreak.BREAK_ALL).width('100%')
        }
      }
      .width('100%')
      .padding(10)
      .borderRadius(this.radius.item)
      .backgroundColor(this.theme.bgCardAlt)

      // Row 2: CoreCLR Runtime
      Column({ space: 6 }) {
        Row({ space: 8 }) {
          Column({ space: 2 }) {
            Text('CoreCLR 运行时').fontSize(13).fontColor(this.theme.fg).fontWeight(FontWeight.Medium)
            Text(this.localRuntime.installed
              ? ('已安装 ' + this.localRuntime.versionName)
              : '未安装')
              .fontSize(11).fontColor(this.theme.dim)
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)

          this.pill(
            this.runtimeStatusLabel(),
            this.statusPillFg(
              this.updateResult !== undefined && this.updateResult.ok,
              this.updateResult !== undefined ? this.updateResult.runtime.status : 'not_installed',
              this.localRuntime.installed
            ),
            this.statusPillBg(
              this.updateResult !== undefined && this.updateResult.ok,
              this.updateResult !== undefined ? this.updateResult.runtime.status : 'not_installed',
              this.localRuntime.installed
            )
          )
        }.width('100%').alignItems(VerticalAlign.Center)

        if ((this.updateResult !== undefined &&
          (this.updateResult.runtime.status === 'update_available' ||
            this.updateResult.runtime.status === 'not_installed')) ||
          (this.updateResult === undefined && !this.localRuntime.installed)) {
          Row({ space: 8 }) {
            Button(
              this.updatingRuntime
                ? '正在更新…'
                : (this.localRuntime.installed ? '立即更新运行时' : '立即安装运行时'),
              { type: ButtonType.Normal }
            )
              .height(28).borderRadius(this.radius.btn).fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.theme.accentText).backgroundColor(this.theme.accent)
              .padding({ left: 12, right: 12 })
              .enabled(!this.isUpdateTransferBusy())
              .onClick(() => { this.installOrUpdateRuntime(); })

            if (this.updateResult !== undefined && this.updateResult.runtime.assetSize > 0) {
              Text(formatBytes(this.updateResult.runtime.assetSize))
                .fontSize(10).fontColor(this.theme.dim)
            }
          }.width('100%').alignItems(VerticalAlign.Center)
        }
      }
      .width('100%')
      .padding(10)
      .borderRadius(this.radius.item)
      .backgroundColor(this.theme.bgCardAlt)

      if (this.updatingRuntime || this.downloadingHap) {
        Column({ space: 6 }) {
          Row({ space: 8 }) {
            Text(this.updateProgress.phase.length > 0 ? this.updateProgress.phase : '处理中…')
              .fontSize(11).fontColor(this.theme.accent).fontWeight(FontWeight.Medium).layoutWeight(1)
            if (this.updateProgress.percent >= 0) {
              Text(this.updateProgress.percent.toString() + '%')
                .fontSize(11).fontColor(this.theme.fgSub)
            }
            Button('取消', { type: ButtonType.Normal })
              .height(22).borderRadius(this.radius.btn).fontSize(10)
              .fontColor(this.theme.err).backgroundColor(this.theme.errSoft)
              .padding({ left: 8, right: 8 })
              .onClick(() => { this.cancelUpdateTransfer(); })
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

      if (this.updateResult !== undefined && !this.updateResult.ok) {
        Text(this.updateResult.message)
          .fontSize(11).fontColor(this.theme.err)
          .width('100%').padding(8).borderRadius(this.radius.item).backgroundColor(this.theme.errSoft)
      }

      if (this.updateResult !== undefined && this.updateResult.ok &&
        this.updateResult.releaseNotes.length > 0 &&
        (this.updateResult.launcher.status === 'update_available' ||
          this.updateResult.runtime.status === 'update_available')) {
        Column({ space: 4 }) {
          Text(this.updateResult.releaseName.length > 0
            ? ('更新说明 ' + this.updateResult.releaseName)
            : '更新说明')
            .fontSize(11).fontColor(this.theme.fgSub).fontWeight(FontWeight.Medium)
          Scroll() {
            Text(this.updateResult.releaseNotes)
              .fontSize(10).fontColor(this.theme.dim).width('100%')
          }
          .constraintSize({ maxHeight: 84 })
          .scrollBar(BarState.Auto)
          .width('100%')
        }
        .width('100%')
        .padding(10)
        .borderRadius(this.radius.item)
        .backgroundColor(this.theme.bgInput)
        .alignItems(HorizontalAlign.Start)
      }

      Row({ space: 8 }) {
        Text('arm64-v8a')
          .fontSize(10).fontFamily('monospace').fontColor(this.theme.dim)
        Text(getDeviceBadgeLabel())
          .fontSize(10).fontColor(this.theme.dim)
        Text('单包 3.0 架构')
          .fontSize(10).fontColor(this.theme.dim)
        if (this.updateResult !== undefined && this.updateResult.checkedAt > 0) {
          Text('检查于 ' + formatDateTime(this.updateResult.checkedAt) +
            (this.updateResult.source.length > 0 ? (' (' + this.updateResult.source + ')') : ''))
            .fontSize(10).fontColor(this.theme.dim)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(this.isShortViewport() ? 11 : 16)
    .borderRadius(this.radius.card)
    .backgroundColor(this.theme.bgCard)
    .border({ width: 1, color: this.theme.border })
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Column() {
      Row() {
        Text('设置')
          .fontSize(this.isShortViewport() ? 16 : 18)
          .fontColor(this.theme.fg)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        if (this.tip.length > 0) {
          Text(this.tip)
            .fontSize(this.isShortViewport() ? 11 : 12)
            .fontColor(this.theme.accent)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .constraintSize({ maxWidth: '45%' })
            .margin({ right: 10 })
        }
        Button('返回', { type: ButtonType.Normal })
          .backgroundColor(this.theme.btnSec)
          .fontColor(this.theme.fg)
          .fontSize(this.isShortViewport() ? 11 : 12)
          .height(this.isShortViewport() ? 28 : 34)
          .borderRadius(this.radius.btn)
          .padding({ left: this.isShortViewport() ? 12 : 16, right: this.isShortViewport() ? 12 : 16 })
          .onClick(() => router.back())
      }
      .width('100%')
      .height(this.isShortViewport() ? 42 : 58)
      .padding({ left: this.isShortViewport() ? 12 : 20, right: this.isShortViewport() ? 12 : 20 })
      .backgroundColor(this.theme.bgDock)
      .border({ width: { bottom: 1 }, color: this.theme.border })
      .alignItems(VerticalAlign.Center)

      Scroll() {
        if (this.isNarrowWidth()) {
          Column({ space: 10 }) {
            this.leftColumnCards()
            this.rightColumnCards()
          }
          .padding(10)
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        } else {
          Row({ space: this.isShortViewport() ? 10 : 14 }) {
            Column({ space: this.isShortViewport() ? 10 : 14 }) {
              this.leftColumnCards()
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Column({ space: this.isShortViewport() ? 10 : 14 }) {
              this.rightColumnCards()
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
          }
          .padding(this.isShortViewport() ? 10 : 18)
          .width('100%')
          .alignItems(VerticalAlign.Top)
        }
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
