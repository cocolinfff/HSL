import { common } from '@kit.AbilityKit';
import { router } from '@kit.ArkUI';
import {
  VersionMeta, LauncherSettings,
  storeInit, listVersions, deleteVersion,
  loadLauncherSettings, saveLauncherSettings
} from '../common/Store';
import {
  storageRoot, isPublic, hasDownloadPermission, checkDownloadPermission,
  requestDownloadPermission, initStorage, getCacheStatus, clearGameCache,
  ensureGameCache, CacheStatus
} from '../common/GameStorage';
import { LanInbox } from '../common/LanInbox';
import {
  BG_ROOT, BG_TOP_GLOW, BG_DOCK, BG_CARD, BG_INPUT, BORDER, BORDER_SOFT,
  FG, FG_SUB, DIM, ACCENT, ACCENT_SOFT, BTN_SEC,
  OK, OK_SOFT, WARN, WARN_SOFT, ERR, ERR_SOFT, INFO, INFO_SOFT,
  formatBytes, formatDateTime
} from '../common/Theme';

@Entry
@Component
struct SettingsPage {
  @State rootPath: string = '';
  @State publicMode: boolean = false;
  @State permOk: boolean = false;
  @State cache: CacheStatus = { exists: false, size: 0, path: '', versionId: '' };
  @State versions: VersionMeta[] = [];
  @State settings: LauncherSettings = loadLauncherSettings();
  @State confirmDeleteVersionId: string = '';
  @State busy: boolean = false;
  @State tip: string = '';

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir);
    checkDownloadPermission(ctx);
    this.refresh();
  }

  private refresh(): void {
    this.rootPath = storageRoot();
    this.publicMode = isPublic();
    this.permOk = hasDownloadPermission();
    this.cache = getCacheStatus();
    this.versions = listVersions();
    this.settings = loadLauncherSettings();
  }

  private async recheckPermission(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await requestDownloadPermission(ctx);
    initStorage(ctx);
    storeInit(ctx.filesDir);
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
      .fontSize(10)
      .fontColor(fg)
      .padding({ left: 7, right: 7, top: 2, bottom: 2 })
      .borderRadius(5)
      .backgroundColor(bg)
  }

  build() {
    Column() {
      Row() {
        Text('设置').fontSize(18).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
        if (this.tip.length > 0) {
          Text(this.tip).fontSize(12).fontColor(ACCENT).margin({ right: 14 })
        }
        Button('返回', { type: ButtonType.Normal })
          .backgroundColor(BTN_SEC)
          .fontColor(FG_SUB)
          .fontSize(12)
          .height(32)
          .borderRadius(9)
          .border({ width: 1, color: BORDER })
          .padding({ left: 14, right: 14 })
          .onClick(() => router.back())
      }
      .width('100%')
      .height(56)
      .padding({ left: 20, right: 20 })
      .backgroundColor(BG_DOCK)
      .border({ width: { bottom: 1 }, color: BORDER })

      Scroll() {
        Row({ space: 16 }) {
          // Left Column
          Column({ space: 14 }) {
            // Storage & Permission
            Column({ space: 10 }) {
              Row() {
                Text('存储目录').fontSize(14).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
                this.pill(
                  this.publicMode ? (this.permOk ? '已授权' : '待授权') : '沙盒模式',
                  this.publicMode && this.permOk ? OK : WARN,
                  this.publicMode && this.permOk ? OK_SOFT : WARN_SOFT
                )
              }.width('100%')

              Text(this.rootPath.length > 0 ? this.rootPath : '-')
                .fontSize(12).fontColor(FG_SUB).wordBreak(WordBreak.BREAK_ALL)
                .width('100%').padding(10).borderRadius(9).backgroundColor(BG_INPUT)
                .border({ width: 1, color: BORDER })

              Button('检查 / 申请权限', { type: ButtonType.Normal })
                .backgroundColor(BTN_SEC).fontColor(FG).fontSize(12).height(34)
                .borderRadius(8).border({ width: 1, color: BORDER_SOFT })
                .onClick(() => { this.recheckPermission(); })
            }
            .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
            .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)

            // Cache Management
            Column({ space: 10 }) {
              Row() {
                Text('运行缓存').fontSize(14).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
                this.pill(
                  this.cache.exists ? formatBytes(this.cache.size) : '未缓存',
                  this.cache.exists ? INFO : DIM,
                  this.cache.exists ? INFO_SOFT : BG_INPUT
                )
              }.width('100%')

              Row({ space: 10 }) {
                Button(this.busy ? '同步中…' : '校验缓存', { type: ButtonType.Normal })
                  .backgroundColor(BTN_SEC).fontColor(FG).fontSize(12).height(34)
                  .borderRadius(8).border({ width: 1, color: BORDER_SOFT }).layoutWeight(1)
                  .enabled(!this.busy)
                  .onClick(() => { this.warmCache(); })

                Button('清理缓存', { type: ButtonType.Normal })
                  .backgroundColor(ERR_SOFT).fontColor(ERR).fontSize(12).height(34)
                  .borderRadius(8).layoutWeight(1)
                  .enabled(this.cache.exists && !this.busy)
                  .onClick(() => { this.dropCache(); })
              }.width('100%')
            }
            .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
            .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)

            // LAN Debug Inbox
            Column({ space: 8 }) {
              Row() {
                Text('局域网推送').fontSize(14).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
                this.pill(
                  LanInbox.isListening() ? ('TCP ' + LanInbox.getPort().toString()) : '未监听',
                  LanInbox.isListening() ? OK : DIM,
                  LanInbox.isListening() ? OK_SOFT : BG_INPUT
                )
              }.width('100%')

              if (LanInbox.lastEvent.length > 0) {
                Text('最近: ' + LanInbox.lastEvent + ' (' + formatDateTime(LanInbox.lastReceivedAt) + ')')
                  .fontSize(11).fontColor(ACCENT)
              } else {
                Text('端口 ' + LanInbox.getPort().toString() + ' 可直接接收运行时与 PCK 推送')
                  .fontSize(11).fontColor(DIM)
              }
            }
            .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
            .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          // Right Column
          Column({ space: 14 }) {
            // Preferences
            Column({ space: 10 }) {
              Text('偏好').fontSize(14).fontColor(FG).fontWeight(FontWeight.Bold)

              Row() {
                Text('删除二次确认').fontSize(13).fontColor(FG).layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.settings.confirmBeforeDelete })
                  .selectedColor(ACCENT)
                  .onChange((on: boolean) => {
                    this.settings.confirmBeforeDelete = on;
                    saveLauncherSettings(this.settings);
                    this.tip = '已保存';
                  })
              }
              .width('100%').padding(12).borderRadius(10).backgroundColor(BG_INPUT)
              .border({ width: 1, color: BORDER })
            }
            .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
            .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)

            // Game Packages Management
            Column({ space: 10 }) {
              Row() {
                Text('已导入游戏包').fontSize(14).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
                Button('+ 导入', { type: ButtonType.Normal })
                  .height(26).fontSize(11).backgroundColor(ACCENT_SOFT).fontColor(ACCENT)
                  .borderRadius(7).padding({ left: 10, right: 10 })
                  .onClick(() => { router.pushUrl({ url: 'pages/Import' }); })
              }.width('100%')

              if (this.versions.length === 0) {
                Text('暂无游戏包').fontSize(12).fontColor(DIM).padding(8)
              } else {
                ForEach(this.versions, (v: VersionMeta) => {
                  Row() {
                    Column({ space: 3 }) {
                      Row({ space: 6 }) {
                        Text(v.name).fontSize(13).fontColor(FG).fontWeight(FontWeight.Medium)
                        this.pill(formatBytes(v.pckBytes), FG_SUB, BG_CARD)
                      }
                      Text('导入于 ' + formatDateTime(v.importedAt))
                        .fontSize(11).fontColor(DIM)
                    }.alignItems(HorizontalAlign.Start).layoutWeight(1)

                    Button(this.confirmDeleteVersionId === v.id ? '确认删除' : '删除', { type: ButtonType.Normal })
                      .height(28).fontSize(11)
                      .backgroundColor(this.confirmDeleteVersionId === v.id ? ERR : ERR_SOFT)
                      .fontColor(this.confirmDeleteVersionId === v.id ? '#1A0708' : ERR)
                      .borderRadius(7).padding({ left: 10, right: 10 })
                      .onClick(() => { this.removeVersion(v); })
                  }
                  .width('100%').padding(11).borderRadius(10).backgroundColor(BG_INPUT)
                  .border({ width: 1, color: BORDER })
                }, (v: VersionMeta) => v.id + '_' + v.importedAt.toString())
              }
            }
            .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
            .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)

            // About
            Row() {
              Text('HSL 启动器').fontSize(13).fontColor(FG_SUB).fontWeight(FontWeight.Medium).layoutWeight(1)
              Text('arm64-v8a · HarmonyOS PC').fontSize(11).fontColor(DIM)
            }
            .width('100%').padding(14).borderRadius(14).backgroundColor(BG_CARD)
            .border({ width: 1, color: BORDER })
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
        }
        .padding(20)
        .width('100%')
        .alignItems(VerticalAlign.Top)
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
    }
    .width('100%')
    .height('100%')
    .linearGradient({
      angle: 180,
      colors: [[BG_TOP_GLOW, 0.0], [BG_ROOT, 0.35], [BG_ROOT, 1.0]]
    })
  }
}
