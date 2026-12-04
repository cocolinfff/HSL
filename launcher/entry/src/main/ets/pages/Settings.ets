import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { router } from '@kit.ArkUI';
import { picker } from '@kit.CoreFileKit';
import {
  VersionMeta, LauncherSettings,
  storeInit, listVersions, deleteVersion,
  loadLauncherSettings, saveLauncherSettings,
  getVulkanCacheInfo, clearVulkanShaderCache, VulkanCacheInfo
} from '../common/Store';
import {
  storageRoot, isPublic, hasDownloadPermission, checkDownloadPermission,
  requestDownloadPermission, initStorage, getCacheStatus, clearGameCache,
  ensureGameCache, CacheStatus
} from '../common/GameStorage';
import { LanInbox } from '../common/LanInbox';
import {
  ThemePalette, RadiusTokens, THEME_PRESETS, RADIUS_PRESETS,
  getThemePalette, getRadiusTokens, formatBytes, formatDateTime
} from '../common/Theme';

@Entry
@Component
struct SettingsPage {
  @State theme: ThemePalette = getThemePalette('blue');
  @State radius: RadiusTokens = getRadiusTokens('sharp');
  @State rootPath: string = '';
  @State publicMode: boolean = false;
  @State permOk: boolean = false;
  @State cache: CacheStatus = { exists: false, size: 0, path: '', versionId: '' };
  @State versions: VersionMeta[] = [];
  @State settings: LauncherSettings = loadLauncherSettings();
  @State confirmDeleteVersionId: string = '';
  @State busy: boolean = false;
  @State tip: string = '';
  @State vkCache: VulkanCacheInfo = { bytes: 0, hasStamp: false };

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir, ctx.resourceManager);
    checkDownloadPermission(ctx);
    this.refresh();
  }

  private refresh(): void {
    this.settings = loadLauncherSettings();
    this.theme = getThemePalette(this.settings.uiTheme);
    this.radius = getRadiusTokens(this.settings.uiRadius);
    this.rootPath = storageRoot();
    this.publicMode = isPublic();
    this.permOk = hasDownloadPermission();
    this.cache = getCacheStatus();
    this.versions = listVersions();
    this.vkCache = getVulkanCacheInfo();
  }

  private toast(msg: string): void {
    this.tip = msg;
    this.getUIContext().getPromptAction().showToast({ message: msg });
  }

  private recompileShaders(): void {
    const ok: boolean = clearVulkanShaderCache();
    this.refresh();
    this.toast(ok
      ? '已重置着色器缓存，下次启动将自动重新编译'
      : '没有可重置的着色器缓存');
  }

  private applyUiSettings(msg: string): void {
    saveLauncherSettings(this.settings);
    this.theme = getThemePalette(this.settings.uiTheme);
    this.radius = getRadiusTokens(this.settings.uiRadius);
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      ctx.getApplicationContext().setColorMode(
        this.theme.isDark
          ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
          : ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT
      );
    } catch (e) {
    }
    AppStorage.setOrCreate<number>('hslThemeTick', Date.now());
    this.tip = msg;
  }

  private async recheckPermission(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await requestDownloadPermission(ctx);
    initStorage(ctx);
    storeInit(ctx.filesDir, ctx.resourceManager);
    AppStorage.setOrCreate<number>('hslStorageTick', Date.now());
    this.refresh();
    this.tip = ok ? '已授权 Download 目录' : '未获得目录权限，使用沙盒路径';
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

  build() {
    Column() {
      Row() {
        Text('设置').fontSize(18).fontColor(this.theme.fg).fontWeight(FontWeight.Medium).layoutWeight(1)
        if (this.tip.length > 0) {
          Text(this.tip).fontSize(12).fontColor(this.theme.accent).margin({ right: 14 })
        }
        Button('返回', { type: ButtonType.Normal })
          .backgroundColor(this.theme.btnSec)
          .fontColor(this.theme.fg)
          .fontSize(12)
          .height(34)
          .borderRadius(this.radius.btn)
          .padding({ left: 16, right: 16 })
          .onClick(() => router.back())
      }
      .width('100%')
      .height(58)
      .padding({ left: 20, right: 20 })
      .backgroundColor(this.theme.bgDock)
      .border({ width: { bottom: 1 }, color: this.theme.border })

      Scroll() {
        Row({ space: 14 }) {
          // Left Column: Theme & UI + Preferences
          Column({ space: 14 }) {
            // Theme & UI Card
            Column({ space: 14 }) {
              Text('主题与界面').fontSize(15).fontColor(this.theme.fg).fontWeight(FontWeight.Medium)

              // Color Theme Selector
              Column({ space: 8 }) {
                Text('主题配色').fontSize(12).fontColor(this.theme.fgSub)
                Row({ space: 6 }) {
                  ForEach(THEME_PRESETS, (tp: ThemePalette) => {
                    Column({ space: 6 }) {
                      Circle({ width: 18, height: 18 })
                        .fill(tp.swatch)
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
                    .padding({ top: 10, bottom: 10 })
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
                  }, (tp: ThemePalette) => tp.id)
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
                      .height(34)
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
                  Text('界面过渡动画').fontSize(13).fontColor(this.theme.fg)
                  Text('关闭后切换更干脆，适合低功耗模式').fontSize(11).fontColor(this.theme.dim)
                }.alignItems(HorizontalAlign.Start).layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.settings.uiAnimations })
                  .selectedColor(this.theme.accent)
                  .onChange((on: boolean) => {
                    this.settings.uiAnimations = on;
                    this.applyUiSettings(on ? '已开启界面动画' : '已关闭界面动画');
                  })
              }
              .width('100%').padding(12).borderRadius(this.radius.item).backgroundColor(this.theme.bgCardAlt)
            }
            .width('100%').padding(16).borderRadius(this.radius.card).backgroundColor(this.theme.bgCard)
            .border({ width: 1, color: this.theme.border }).alignItems(HorizontalAlign.Start)

            // Storage & Permission
            Column({ space: 10 }) {
              Row() {
                Text('存储目录').fontSize(15).fontColor(this.theme.fg).fontWeight(FontWeight.Medium).layoutWeight(1)
                this.pill(
                  this.publicMode ? (this.permOk ? '已授权' : '待授权') : '沙盒模式',
                  this.publicMode && this.permOk ? this.theme.ok : this.theme.warn,
                  this.publicMode && this.permOk ? this.theme.okSoft : this.theme.warnSoft
                )
              }.width('100%')

              Text(this.rootPath.length > 0 ? this.rootPath : '-')
                .fontSize(12).fontColor(this.theme.fgSub).wordBreak(WordBreak.BREAK_ALL)
                .width('100%').padding(10).borderRadius(this.radius.item).backgroundColor(this.theme.bgCardAlt)

              Button('检查 / 申请权限', { type: ButtonType.Normal })
                .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg).fontSize(12).height(34)
                .borderRadius(this.radius.btn).padding({ left: 14, right: 14 })
                .onClick(() => { this.recheckPermission(); })
            }
            .width('100%').padding(16).borderRadius(this.radius.card).backgroundColor(this.theme.bgCard)
            .border({ width: 1, color: this.theme.border }).alignItems(HorizontalAlign.Start)

          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          // Right Column: Cache, LAN, Preferences, Packages
          Column({ space: 14 }) {
            // Cache Management
            Column({ space: 10 }) {
              Row() {
                Text('运行缓存').fontSize(15).fontColor(this.theme.fg).fontWeight(FontWeight.Medium).layoutWeight(1)
                this.pill(
                  this.cache.exists ? formatBytes(this.cache.size) : '未缓存',
                  this.cache.exists ? this.theme.info : this.theme.dim,
                  this.cache.exists ? this.theme.infoSoft : this.theme.bgCardAlt
                )
              }.width('100%')

              Row({ space: 10 }) {
                Button(this.busy ? '同步中…' : '校验缓存', { type: ButtonType.Normal })
                  .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg).fontSize(12)
                  .height(34).borderRadius(this.radius.btn).layoutWeight(1)
                  .enabled(!this.busy)
                  .onClick(() => { this.warmCache(); })

                Button('清理缓存', { type: ButtonType.Normal })
                  .backgroundColor(this.theme.errSoft).fontColor(this.theme.err).fontSize(12)
                  .height(34).borderRadius(this.radius.btn).layoutWeight(1)
                  .enabled(this.cache.exists && !this.busy)
                  .onClick(() => { this.dropCache(); })
              }.width('100%')

              Row({ space: 8 }) {
                Column({ space: 2 }) {
                  Text('Vulkan 管线缓存').fontSize(12).fontColor(this.theme.fg)
                  Text(this.vkCache.bytes > 0
                    ? (formatBytes(this.vkCache.bytes) + (this.vkCache.hasStamp ? ' · 已预热' : ''))
                    : '未生成')
                    .fontSize(10).fontColor(this.theme.dim)
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)

                Button('重新编译着色器', { type: ButtonType.Normal })
                  .height(30).borderRadius(this.radius.btn).fontSize(11)
                  .fontColor(this.theme.fg).backgroundColor(this.theme.btnSec)
                  .padding({ left: 10, right: 10 })
                  .onClick(() => { this.recompileShaders(); })
              }
              .width('100%')
              .padding({ top: 6 })
              .alignItems(VerticalAlign.Center)
            }
            .width('100%').padding(16).borderRadius(this.radius.card).backgroundColor(this.theme.bgCard)
            .border({ width: 1, color: this.theme.border }).alignItems(HorizontalAlign.Start)

            // General Preferences & LAN
            Column({ space: 10 }) {
              Text('常规').fontSize(15).fontColor(this.theme.fg).fontWeight(FontWeight.Medium)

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
              .width('100%').padding(12).borderRadius(this.radius.item).backgroundColor(this.theme.bgCardAlt)

              Row() {
                Column({ space: 2 }) {
                  Text('局域网推送').fontSize(13).fontColor(this.theme.fg)
                  Text(LanInbox.lastEvent.length > 0
                    ? ('最近: ' + LanInbox.lastEvent)
                    : ('TCP ' + LanInbox.getPort().toString()))
                    .fontSize(11).fontColor(this.theme.dim)
                }.alignItems(HorizontalAlign.Start).layoutWeight(1)
                this.pill(
                  LanInbox.isListening() ? '监听中' : '未监听',
                  LanInbox.isListening() ? this.theme.ok : this.theme.dim,
                  LanInbox.isListening() ? this.theme.okSoft : this.theme.bgInput
                )
              }
              .width('100%').padding(12).borderRadius(this.radius.item).backgroundColor(this.theme.bgCardAlt)
            }
            .width('100%').padding(16).borderRadius(this.radius.card).backgroundColor(this.theme.bgCard)
            .border({ width: 1, color: this.theme.border }).alignItems(HorizontalAlign.Start)

            // Game Packages Management
            Column({ space: 10 }) {
              Row() {
                Text('已导入游戏包').fontSize(15).fontColor(this.theme.fg).fontWeight(FontWeight.Medium).layoutWeight(1)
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
                  Row() {
                    Column({ space: 3 }) {
                      Row({ space: 6 }) {
                        Text(v.name).fontSize(13).fontColor(this.theme.fg).fontWeight(FontWeight.Medium)
                        this.pill(formatBytes(v.pckBytes), this.theme.fgSub, this.theme.bgInput)
                      }
                      Text('导入于 ' + formatDateTime(v.importedAt))
                        .fontSize(11).fontColor(this.theme.dim)
                    }.alignItems(HorizontalAlign.Start).layoutWeight(1)

                    Button(this.confirmDeleteVersionId === v.id ? '确认删除' : '删除', { type: ButtonType.Normal })
                      .height(28).borderRadius(this.radius.btn).fontSize(11)
                      .backgroundColor(this.confirmDeleteVersionId === v.id ? this.theme.err : this.theme.errSoft)
                      .fontColor(this.confirmDeleteVersionId === v.id ? '#3B0808' : this.theme.err)
                      .padding({ left: 10, right: 10 })
                      .onClick(() => { this.removeVersion(v); })
                  }
                  .width('100%').padding(12).borderRadius(this.radius.item).backgroundColor(this.theme.bgCardAlt)
                }, (v: VersionMeta) => v.id + '_' + v.importedAt.toString())
              }
            }
            .width('100%').padding(16).borderRadius(this.radius.card).backgroundColor(this.theme.bgCard)
            .border({ width: 1, color: this.theme.border }).alignItems(HorizontalAlign.Start)

            // About
            Row() {
              Text('HSL 启动器').fontSize(13).fontColor(this.theme.fgSub).fontWeight(FontWeight.Medium).layoutWeight(1)
              Text('arm64-v8a · HarmonyOS PC').fontSize(11).fontColor(this.theme.dim)
            }
            .width('100%').padding(14).borderRadius(this.radius.card).backgroundColor(this.theme.bgCard)
            .border({ width: 1, color: this.theme.border })
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
        }
        .padding(18)
        .width('100%')
        .alignItems(VerticalAlign.Top)
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgRoot)
  }
}
