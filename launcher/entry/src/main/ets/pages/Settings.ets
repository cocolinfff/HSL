import { common } from '@kit.AbilityKit';
import { router } from '@kit.ArkUI';
import {
  VersionMeta, InstanceMeta, LauncherSettings,
  storeInit, listVersions, listInstances, deleteVersion,
  loadLauncherSettings, saveLauncherSettings
} from '../common/Store';
import {
  storageRoot, isPublic, hasDownloadPermission, checkDownloadPermission,
  requestDownloadPermission, initStorage, getCacheStatus, clearGameCache,
  ensureGameCache, CacheStatus
} from '../common/GameStorage';
import { LanInbox } from '../common/LanInbox';
import {
  BG_ROOT, BG_DOCK, BG_CARD, BG_CARD_ALT, BG_INPUT, BORDER, BORDER_HI,
  FG, FG_SUB, DIM, ACCENT, ACCENT_SOFT, ACCENT_TEXT, BTN_SEC,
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
  @State instances: InstanceMeta[] = [];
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
    this.instances = listInstances();
    this.settings = loadLauncherSettings();
  }

  private usageCount(versionId: string): number {
    let n: number = 0;
    for (let i = 0; i < this.instances.length; i++) {
      if (this.instances[i].versionId === versionId) {
        n++;
      }
    }
    return n;
  }

  private async recheckPermission(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await requestDownloadPermission(ctx);
    initStorage(ctx);
    storeInit(ctx.filesDir);
    AppStorage.setOrCreate<number>('hslStorageTick', Date.now());
    this.refresh();
    this.tip = ok ? '已获得 Download 目录读写权限' : '未获得公有目录权限，继续使用沙盒路径';
    this.getUIContext().getPromptAction().showToast({ message: this.tip });
  }

  private async warmCache(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.tip = '正在校验并同步 PCK 缓存…';
    const ok: boolean = await ensureGameCache();
    this.busy = false;
    this.refresh();
    this.tip = ok ? '缓存已就绪' : '未找到可预热的 PCK（请先导入游戏）';
    this.getUIContext().getPromptAction().showToast({ message: this.tip });
  }

  private dropCache(): void {
    const ok: boolean = clearGameCache();
    this.refresh();
    this.tip = ok ? '已清理游戏运行缓存' : '运行缓存本就为空';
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
    this.tip = '已删除版本：' + v.name;
  }

  @Builder
  pill(label: string, fg: string, bg: string) {
    Text(label)
      .fontSize(11)
      .fontColor(fg)
      .padding({ left: 8, right: 8, top: 3, bottom: 3 })
      .borderRadius(6)
      .backgroundColor(bg)
  }

  build() {
    Column() {
      // Header
      Row() {
        Column() {
          Text('设置与系统管理').fontSize(20).fontColor(FG).fontWeight(FontWeight.Bold)
          Text('存储权限 · 运行缓存 · 版本库清理 · 启动器偏好').fontSize(12).fontColor(DIM).margin({ top: 2 })
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)

        if (this.tip.length > 0) {
          Text(this.tip).fontSize(12).fontColor(ACCENT).margin({ right: 14 })
        }

        Button('返回启动器', { type: ButtonType.Normal })
          .backgroundColor(BTN_SEC)
          .fontColor(FG)
          .fontSize(12)
          .height(34)
          .borderRadius(9)
          .border({ width: 1, color: BORDER })
          .padding({ left: 14, right: 14 })
          .onClick(() => router.back())
      }
      .width('100%')
      .height(62)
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
                Text('存储目录与权限').fontSize(15).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
                this.pill(
                  this.publicMode ? (this.permOk ? '公有目录已授权' : '待授权') : '应用沙盒回退',
                  this.publicMode && this.permOk ? OK : WARN,
                  this.publicMode && this.permOk ? OK_SOFT : WARN_SOFT
                )
              }.width('100%')

              Column({ space: 4 }) {
                Text('当前数据根目录').fontSize(11).fontColor(DIM)
                Text(this.rootPath.length > 0 ? this.rootPath : '-')
                  .fontSize(12).fontColor(FG_SUB).wordBreak(WordBreak.BREAK_ALL)
              }
              .width('100%').padding(12).borderRadius(10).backgroundColor(BG_INPUT)
              .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)

              Text('用户导入的游戏本体、运行时包、实例配置和 Mod 均保存在此目录，卸载或升级启动器壳不会丢失数据。')
                .fontSize(11).fontColor(DIM).lineHeight(17)

              Button('重新检查 / 申请目录权限', { type: ButtonType.Normal })
                .backgroundColor(BTN_SEC).fontColor(FG).fontSize(12).height(36)
                .borderRadius(8).border({ width: 1, color: BORDER })
                .onClick(() => { this.recheckPermission(); })
            }
            .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
            .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)

            // Cache Management
            Column({ space: 10 }) {
              Row() {
                Text(':game 进程运行缓存').fontSize(15).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
                this.pill(
                  this.cache.exists ? formatBytes(this.cache.size) : '未缓存',
                  this.cache.exists ? INFO : DIM,
                  this.cache.exists ? INFO_SOFT : BG_INPUT
                )
              }.width('100%')

              Column({ space: 4 }) {
                Text('沙盒镜像路径').fontSize(11).fontColor(DIM)
                Text(this.cache.path).fontSize(12).fontColor(FG_SUB).wordBreak(WordBreak.BREAK_ALL)
                if (this.cache.versionId.length > 0) {
                  Text('当前已缓存版本 ID: ' + this.cache.versionId)
                    .fontSize(11).fontColor(OK).margin({ top: 4 })
                }
              }
              .width('100%').padding(12).borderRadius(10).backgroundColor(BG_INPUT)
              .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)

              Text('由于游戏渲染进程无法直接读取 Download 公有目录，启动器会在运行前按大小与版本比对将 game.pck 镜像到此缓存。')
                .fontSize(11).fontColor(DIM).lineHeight(17)

              Row({ space: 10 }) {
                Button(this.busy ? '同步中…' : '预热 / 校验缓存', { type: ButtonType.Normal })
                  .backgroundColor(BTN_SEC).fontColor(FG).fontSize(12).height(36)
                  .borderRadius(8).border({ width: 1, color: BORDER }).layoutWeight(1)
                  .enabled(!this.busy)
                  .onClick(() => { this.warmCache(); })

                Button('清理 PCK 缓存', { type: ButtonType.Normal })
                  .backgroundColor(ERR_SOFT).fontColor(ERR).fontSize(12).height(36)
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
                Text('局域网热推送通道').fontSize(15).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
                this.pill(
                  LanInbox.isListening() ? ('TCP ' + LanInbox.getPort().toString() + ' 监听中') : '未监听',
                  LanInbox.isListening() ? OK : DIM,
                  LanInbox.isListening() ? OK_SOFT : BG_INPUT
                )
              }.width('100%')

              Text('开发机可直接通过 LAN 推送 runtime pack 或游戏 PCK 到本机，无需重装 HAP：')
                .fontSize(11).fontColor(DIM)
              Text('python scripts/push_runtime.py --host <设备IP> --file runtime.zip')
                .fontSize(11).fontColor(FG_SUB)
                .padding(10).width('100%').borderRadius(8).backgroundColor(BG_INPUT)
              if (LanInbox.lastEvent.length > 0) {
                Text('最近接收: ' + LanInbox.lastEvent + ' (' + formatDateTime(LanInbox.lastReceivedAt) + ')')
                  .fontSize(11).fontColor(ACCENT)
              }
            }
            .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
            .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          // Right Column
          Column({ space: 14 }) {
            // Launcher Preferences
            Column({ space: 12 }) {
              Text('启动器行为偏好').fontSize(15).fontColor(FG).fontWeight(FontWeight.Bold)

              Row() {
                Column() {
                  Text('删除操作二次确认').fontSize(13).fontColor(FG).fontWeight(FontWeight.Medium)
                  Text('删除实例或游戏本体版本时需点击两次确认').fontSize(11).fontColor(DIM).margin({ top: 2 })
                }.alignItems(HorizontalAlign.Start).layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.settings.confirmBeforeDelete })
                  .selectedColor(ACCENT)
                  .onChange((on: boolean) => {
                    this.settings.confirmBeforeDelete = on;
                    saveLauncherSettings(this.settings);
                    this.tip = '已更新偏好设置';
                  })
              }
              .width('100%').padding(12).borderRadius(10).backgroundColor(BG_INPUT)
              .border({ width: 1, color: BORDER })

              Column() {
                Row() {
                  Text('新建实例默认渲染倍率').fontSize(13).fontColor(FG).fontWeight(FontWeight.Medium).layoutWeight(1)
                  Text(this.settings.defaultRenderScale.toFixed(2) + 'x').fontSize(12).fontColor(ACCENT)
                }.width('100%')
                Slider({ value: this.settings.defaultRenderScale, min: 0.25, max: 1.5, step: 0.05 })
                  .width('100%').selectedColor(ACCENT).trackColor('#2B3142')
                  .onChange((v: number) => {
                    this.settings.defaultRenderScale = Math.round(v * 100) / 100;
                    saveLauncherSettings(this.settings);
                  })
              }
              .width('100%').padding(12).borderRadius(10).backgroundColor(BG_INPUT)
              .border({ width: 1, color: BORDER })
            }
            .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
            .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)

            // Versions Library Cleanup
            Column({ space: 10 }) {
              Row() {
                Text('游戏本体版本库管理').fontSize(15).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
                Button('+ 导入新版本', { type: ButtonType.Normal })
                  .height(28).fontSize(11).backgroundColor(ACCENT_SOFT).fontColor(ACCENT)
                  .borderRadius(7).padding({ left: 10, right: 10 })
                  .onClick(() => { router.pushUrl({ url: 'pages/Import' }); })
              }.width('100%')

              if (this.versions.length === 0) {
                Text('尚未导入任何游戏本体。').fontSize(12).fontColor(DIM).padding(10)
              } else {
                ForEach(this.versions, (v: VersionMeta) => {
                  Row() {
                    Column() {
                      Row({ space: 6 }) {
                        Text(v.name).fontSize(13).fontColor(FG).fontWeight(FontWeight.Medium)
                        this.pill(formatBytes(v.pckBytes), FG_SUB, BG_CARD)
                        if (v.hasData) {
                          this.pill('含 sts2.dll', INFO, INFO_SOFT)
                        }
                      }
                      Text('ID: ' + v.id + '  ·  导入于 ' + formatDateTime(v.importedAt) +
                        '  ·  被 ' + this.usageCount(v.id).toString() + ' 个实例引用')
                        .fontSize(11).fontColor(DIM).margin({ top: 3 })
                    }.alignItems(HorizontalAlign.Start).layoutWeight(1)

                    Button(this.confirmDeleteVersionId === v.id ? '确认删除?' : '删除', { type: ButtonType.Normal })
                      .height(30).fontSize(11)
                      .backgroundColor(this.confirmDeleteVersionId === v.id ? ERR : ERR_SOFT)
                      .fontColor(this.confirmDeleteVersionId === v.id ? '#1A0708' : ERR)
                      .borderRadius(7).padding({ left: 10, right: 10 })
                      .onClick(() => { this.removeVersion(v); })
                  }
                  .width('100%').padding(12).borderRadius(10).backgroundColor(BG_INPUT)
                  .border({ width: 1, color: BORDER })
                }, (v: VersionMeta) => v.id + '_' + v.importedAt.toString())
              }
            }
            .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
            .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)

            // About
            Column({ space: 6 }) {
              Text('关于 HSL 启动器').fontSize(15).fontColor(FG).fontWeight(FontWeight.Bold)
              Text('HarmonyOS PC 《杀戮尖塔 2》独立启动器。采用纯 ArkTS 壳进程（EntryAbility）与独立引擎进程（:game / GameAbility）分离架构：原版 Steam PCK 保持零修改，Mod 通过附加 PCK + autoload 挂载，联机地址通过 HSTS_MP_HOST 导出。')
                .fontSize(12).fontColor(FG_SUB).lineHeight(18)
              Text('Bundle: com.sts2ohos.hsl  ·  ABI: arm64-v8a')
                .fontSize(11).fontColor(DIM).margin({ top: 4 })
            }
            .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
            .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)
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
    .backgroundColor(BG_ROOT)
  }
}
