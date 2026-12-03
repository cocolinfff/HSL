import { common } from '@kit.AbilityKit';
import { picker, fileUri } from '@kit.CoreFileKit';
import { router } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  activeRuntimeId, findRuntimePack, listRuntimePacks, setActiveRuntime,
  installRuntimeZip, RuntimePack, InstallResult
} from '../common/Runtime';
import {
  InstanceMeta, VersionMeta, ModEntry, LauncherSettings,
  storeInit, listInstances, listVersions, findVersion, findInstance,
  saveInstance, createInstance, deleteInstance, duplicateInstance,
  touchInstance, prepareLaunch, listInstanceMods, importModUri, importModFolderUri, deleteModFile,
  isVersionReady, isInstanceCacheSynced, resolveVersionPck, filesDir,
  loadLauncherSettings, saveLauncherSettings
} from '../common/Store';
import { isPublic, hasDownloadPermission, ensureGameCacheFor } from '../common/GameStorage';
import { settingsFiles } from '../common/Console';
import { LanInbox } from '../common/LanInbox';
import { importDropped } from '../common/DropImport';
import { uniformTypeDescriptor } from '@kit.ArkData';
import {
  BG_ROOT, BG_RAIL, BG_DOCK, BG_CARD, BG_CARD_ALT, BG_INPUT,
  BORDER, BORDER_HI, FG, FG_SUB, DIM, ACCENT, ACCENT_SOFT, ACCENT_TEXT,
  BTN_SEC, BTN_SEC_HI, OK, OK_SOFT, WARN, WARN_SOFT, ERR, ERR_SOFT, INFO, INFO_SOFT,
  formatBytes, formatRelativeTime
} from '../common/Theme';

const DOMAIN: number = 0x3300;
const TAG: string = 'HSLLauncher';
const SCALE_PRESETS: number[] = [0.5, 0.75, 1.0, 1.25];

@Entry
@Component
struct Launcher {
  @StorageProp('hslStorageTick') @Watch('onExternalUpdate') storageTick: number = 0;
  @StorageProp('hslInboxTick') @Watch('onExternalUpdate') inboxTick: number = 0;

  @State instances: InstanceMeta[] = [];
  @State versions: VersionMeta[] = [];
  @State runtimePacks: RuntimePack[] = [];
  @State activeRuntime: string = '';

  @State selectedId: string = '';
  @State editName: string = '';
  @State editVersionId: string = '';
  @State editScale: number = 0.75;
  @State editMpHost: string = '';
  @State editConsole: boolean = false;
  @State modEntries: ModEntry[] = [];

  @State renaming: boolean = false;
  @State confirmDeleteId: string = '';
  @State busy: string = '';
  @State statusTip: string = '';
  @State consoleFileCount: number = 0;
  @State hasCrashLog: boolean = false;
  @State cacheSynced: boolean = false;
  @State publicStorage: boolean = false;
  @State storagePermOk: boolean = false;
  @State lanListening: boolean = false;
  @State settings: LauncherSettings = loadLauncherSettings();

  private ready: boolean = false;

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir);
    this.ready = true;
    this.refresh(true);
  }

  onPageShow(): void {
    if (this.ready) {
      this.refresh(false);
    }
  }

  onExternalUpdate(): void {
    if (this.ready) {
      if (LanInbox.lastEvent.length > 0 && LanInbox.lastReceivedAt > 0) {
        this.statusTip = LanInbox.lastEvent;
      }
      this.refresh(false);
    }
  }

  private refresh(useSavedSelection: boolean): void {
    this.settings = loadLauncherSettings();
    this.instances = listInstances();
    this.versions = listVersions();
    this.runtimePacks = listRuntimePacks();
    this.activeRuntime = activeRuntimeId();
    this.publicStorage = isPublic();
    this.storagePermOk = hasDownloadPermission();
    this.lanListening = LanInbox.isListening();
    this.consoleFileCount = settingsFiles().length;
    this.hasCrashLog = this.checkCrashLog();

    let nextId: string = this.selectedId;
    if (useSavedSelection && this.settings.selectedInstanceId.length > 0) {
      nextId = this.settings.selectedInstanceId;
    }
    if (nextId.length === 0 || findInstance(nextId) === undefined) {
      nextId = this.instances.length > 0 ? this.instances[0].id : '';
    }
    this.selectInstance(nextId, false);
  }

  private checkCrashLog(): boolean {
    try {
      const p: string = filesDir() + '/crash.txt';
      return fs.statSync(p).size > 0;
    } catch (e) {
      return false;
    }
  }

  private selectInstance(id: string, persistSelection: boolean): void {
    this.selectedId = id;
    this.renaming = false;
    this.confirmDeleteId = '';
    const inst: InstanceMeta | undefined = id.length > 0 ? findInstance(id) : undefined;
    if (inst === undefined) {
      this.editName = '';
      this.editVersionId = '';
      this.editScale = this.settings.defaultRenderScale;
      this.editMpHost = '';
      this.editConsole = false;
      this.modEntries = [];
      this.cacheSynced = false;
      return;
    }
    this.editName = inst.name;
    this.editVersionId = inst.versionId;
    this.editScale = inst.renderScale;
    this.editMpHost = inst.mpHost;
    this.editConsole = inst.consoleUnlocked === true;
    this.modEntries = listInstanceMods(inst);
    this.cacheSynced = isInstanceCacheSynced(inst);
    if (persistSelection && this.settings.selectedInstanceId !== id) {
      this.settings.selectedInstanceId = id;
      saveLauncherSettings(this.settings);
    }
  }

  private selectedInstance(): InstanceMeta | undefined {
    if (this.selectedId.length === 0) {
      return undefined;
    }
    return findInstance(this.selectedId);
  }

  private activeRuntimePack(): RuntimePack | undefined {
    if (this.activeRuntime.length === 0) {
      return undefined;
    }
    return findRuntimePack(this.activeRuntime);
  }

  private selectedVersionMeta(): VersionMeta | undefined {
    if (this.editVersionId.length === 0) {
      return undefined;
    }
    return findVersion(this.editVersionId);
  }

  private versionLabel(id: string): string {
    const v: VersionMeta | undefined = findVersion(id);
    return v === undefined ? '本体缺失' : v.name;
  }

  private saveCurrentEdits(tip?: string): void {
    const inst: InstanceMeta | undefined = this.selectedInstance();
    if (inst === undefined) {
      return;
    }
    const cleanName: string = this.editName.trim();
    inst.name = cleanName.length > 0 ? cleanName : inst.name;
    inst.versionId = this.editVersionId;
    inst.renderScale = Math.round(this.editScale * 100) / 100;
    inst.mpHost = this.editMpHost.trim();
    inst.consoleUnlocked = this.editConsole;
    saveInstance(inst);
    this.instances = listInstances();
    this.cacheSynced = isInstanceCacheSynced(inst);
    if (tip !== undefined) {
      this.statusTip = tip;
    }
  }

  private createNewInstance(): void {
    if (this.versions.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '请先导入至少一个游戏本体版本' });
      router.pushUrl({ url: 'pages/Import' });
      return;
    }
    const inst: InstanceMeta = createInstance(
      '配置 ' + (this.instances.length + 1),
      this.versions[0].id,
      this.settings.defaultRenderScale
    );
    this.instances = listInstances();
    this.selectInstance(inst.id, true);
    this.renaming = true;
    this.statusTip = '已创建新实例：' + inst.name;
  }

  private cloneCurrentInstance(): void {
    if (this.selectedId.length === 0) {
      return;
    }
    const clone: InstanceMeta | undefined = duplicateInstance(this.selectedId);
    if (clone === undefined) {
      return;
    }
    this.instances = listInstances();
    this.selectInstance(clone.id, true);
    this.statusTip = '已复制实例：' + clone.name;
  }

  private handleDeleteInstance(): void {
    if (this.selectedId.length === 0) {
      return;
    }
    if (this.settings.confirmBeforeDelete && this.confirmDeleteId !== this.selectedId) {
      this.confirmDeleteId = this.selectedId;
      return;
    }
    const id: string = this.selectedId;
    deleteInstance(id);
    this.confirmDeleteId = '';
    this.statusTip = '已删除实例';
    this.refresh(false);
  }

  private chooseRuntime(id: string): void {
    setActiveRuntime(id);
    this.activeRuntime = id;
    this.statusTip = '已切换运行时：' + id;
  }

  private chooseVersion(versionId: string): void {
    this.editVersionId = versionId;
    this.saveCurrentEdits('已切换游戏本体：' + this.versionLabel(versionId));
  }

  private toggleMod(fileName: string, on: boolean): void {
    const inst: InstanceMeta | undefined = this.selectedInstance();
    if (inst === undefined) {
      return;
    }
    const idx: number = inst.mods.indexOf(fileName);
    if (on && idx < 0) {
      inst.mods.push(fileName);
    } else if (!on && idx >= 0) {
      inst.mods.splice(idx, 1);
    }
    saveInstance(inst);
    this.modEntries = listInstanceMods(inst);
    this.instances = listInstances();
    this.statusTip = (on ? '已启用 Mod：' : '已禁用 Mod：') + fileName;
  }

  private removeMod(fileName: string): void {
    const inst: InstanceMeta | undefined = this.selectedInstance();
    if (inst === undefined) {
      return;
    }
    const idx: number = inst.mods.indexOf(fileName);
    if (idx >= 0) {
      inst.mods.splice(idx, 1);
      saveInstance(inst);
    }
    deleteModFile(inst.id, fileName);
    this.modEntries = listInstanceMods(inst);
    this.instances = listInstances();
    this.statusTip = '已移除 Mod：' + fileName;
  }

  private async pickAndAddMods(): Promise<void> {
    const inst: InstanceMeta | undefined = this.selectedInstance();
    if (inst === undefined) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const p = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 12;
      opt.selectMode = picker.DocumentSelectMode.FILE;
      opt.fileSuffixFilters = ['.pck', '.json', '.dll'];
      const uris: string[] = await p.select(opt);
      if (uris.length === 0) {
        return;
      }
      let added: number = 0;
      for (let i = 0; i < uris.length; i++) {
        const name: string = await importModUri(inst.id, uris[i]);
        if ((name.endsWith('.pck') || name.endsWith('.dll')) && !inst.mods.includes(name)) {
          inst.mods.push(name);
        }
        added++;
      }
      saveInstance(inst);
      this.modEntries = listInstanceMods(inst);
      this.instances = listInstances();
      this.statusTip = '已导入 ' + added.toString() + ' 个 Mod 文件';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
    } catch (e) {
      this.statusTip = '导入 Mod 失败';
    }
  }

  private async pickAndAddModFolder(): Promise<void> {
    const inst: InstanceMeta | undefined = this.selectedInstance();
    if (inst === undefined) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const p = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.selectMode = picker.DocumentSelectMode.FOLDER;
      const uris: string[] = await p.select(opt);
      if (uris.length === 0) {
        return;
      }
      const names: string[] = await importModFolderUri(inst.id, uris[0]);
      for (let i = 0; i < names.length; i++) {
        if (names[i].endsWith('.pck') && !inst.mods.includes(names[i])) {
          inst.mods.push(names[i]);
        }
      }
      saveInstance(inst);
      this.modEntries = listInstanceMods(inst);
      this.statusTip = '已从文件夹导入 ' + names.length.toString() + ' 个文件';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
    } catch (e) {
      this.statusTip = '导入 Mod 文件夹失败';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
    }
  }

  private async quickImportRuntimeZip(): Promise<void> {
    if (this.busy.length > 0) {
      return;
    }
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
      this.busy = '正在校验并安装运行时…';
      const res: InstallResult = await installRuntimeZip(fu.path, 'import:' + fu.name, (msg: string) => {
        this.busy = msg;
      });
      this.busy = '';
      this.statusTip = res.message;
      this.getUIContext().getPromptAction().showToast({ message: res.message });
      this.refresh(false);
    } catch (e) {
      this.busy = '';
      this.statusTip = '选择运行时包失败';
    }
  }

  private async syncCacheNow(): Promise<void> {
    if (this.busy.length > 0) {
      return;
    }
    const inst: InstanceMeta | undefined = this.selectedInstance();
    if (inst === undefined) {
      return;
    }
    const pck: string = resolveVersionPck(inst.versionId);
    if (pck.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '未找到可用的游戏 PCK' });
      return;
    }
    this.busy = '正在同步游戏缓存…';
    const ok: boolean = await ensureGameCacheFor(pck, inst.versionId, (msg: string) => {
      this.busy = msg;
    });
    this.busy = '';
    this.cacheSynced = isInstanceCacheSynced(inst);
    this.statusTip = ok ? '运行缓存同步完成' : '缓存同步失败';
    this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
  }

  private async launchSelected(): Promise<void> {
    if (this.busy.length > 0) {
      return;
    }
    const inst: InstanceMeta | undefined = this.selectedInstance();
    if (inst === undefined) {
      this.getUIContext().getPromptAction().showToast({ message: '请先创建或选择实例' });
      return;
    }
    this.saveCurrentEdits();
    this.busy = '正在准备启动环境…';
    const res = await prepareLaunch(inst, (msg: string) => {
      this.busy = msg;
    });
    if (!res.ok) {
      this.busy = '';
      this.statusTip = res.message;
      this.getUIContext().getPromptAction().showToast({ message: res.message });
      return;
    }
    touchInstance(inst.id);
    this.cacheSynced = true;
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      this.busy = '正在拉起游戏进程…';
      await ctx.startAbility({
        bundleName: ctx.abilityInfo.bundleName,
        abilityName: 'GameAbility',
        parameters: { instanceId: inst.id }
      });
      this.busy = '';
      this.statusTip = '已启动：' + inst.name;
      this.refresh(false);
    } catch (e) {
      this.busy = '';
      hilog.error(DOMAIN, TAG, 'startAbility failed: %{public}s', JSON.stringify(e));
      this.statusTip = '启动失败: ' + JSON.stringify(e);
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
    }
  }

  private enabledModCount(): number {
    let n: number = 0;
    for (let i = 0; i < this.modEntries.length; i++) {
      if (this.modEntries[i].enabled) {
        n++;
      }
    }
    return n;
  }

  private scaleHint(scale: number): string {
    if (scale <= 0.55) {
      return '极致流畅';
    }
    if (scale <= 0.85) {
      return '均衡推荐';
    }
    if (scale <= 1.05) {
      return '原生锐利';
    }
    return '超采样';
  }

  @Builder
  pillBadge(label: string, fg: string, bg: string) {
    Text(label)
      .fontSize(11)
      .fontColor(fg)
      .fontWeight(FontWeight.Medium)
      .padding({ left: 8, right: 8, top: 3, bottom: 3 })
      .borderRadius(6)
      .backgroundColor(bg)
  }

  @Builder
  readinessChip(title: string, value: string, ok: boolean, warn: boolean) {
    Row() {
      Circle({ width: 7, height: 7 })
        .fill(ok ? OK : (warn ? WARN : ERR))
        .margin({ right: 7 })
      Column() {
        Text(title).fontSize(10).fontColor(DIM)
        Text(value).fontSize(12).fontColor(FG).fontWeight(FontWeight.Medium)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .padding({ left: 10, right: 10, top: 7, bottom: 7 })
    .borderRadius(9)
    .backgroundColor(BG_INPUT)
    .border({ width: 1, color: ok ? '#1E3A2A' : (warn ? '#3E3118' : '#452025') })
    .layoutWeight(1)
  }

  @Builder
  topCommandBar() {
    Row() {
      Row() {
        Image($r('app.media.app_icon'))
          .width(34)
          .height(34)
          .borderRadius(9)
          .border({ width: 1, color: '#3C321A' })
        Column() {
          Row() {
            Text('HSL').fontSize(18).fontColor(FG).fontWeight(FontWeight.Bold)
            Text(' · 杀戮尖塔 2 启动器').fontSize(13).fontColor(FG_SUB).margin({ left: 2 })
            Text('HarmonyOS PC')
              .fontSize(10)
              .fontColor(ACCENT)
              .backgroundColor(ACCENT_SOFT)
              .padding({ left: 7, right: 7, top: 2, bottom: 2 })
              .borderRadius(5)
              .margin({ left: 8 })
          }
          .alignItems(VerticalAlign.Center)

          Row() {
            Text(this.publicStorage
              ? (this.storagePermOk ? '存储: Download/HSL' : '存储: Download/HSL (待授权)')
              : '存储: 应用沙盒')
              .fontSize(11)
              .fontColor(this.publicStorage && !this.storagePermOk ? WARN : DIM)
            Text('   ·   ')
              .fontSize(11)
              .fontColor('#434A5E')
            Circle({ width: 6, height: 6 })
              .fill(this.lanListening ? OK : DIM)
              .margin({ right: 5 })
            Text('LAN :' + LanInbox.getPort().toString())
              .fontSize(11)
              .fontColor(this.lanListening ? FG_SUB : DIM)
          }
          .margin({ top: 2 })
          .alignItems(VerticalAlign.Center)
        }
        .alignItems(HorizontalAlign.Start)
        .margin({ left: 11 })
      }
      .layoutWeight(1)
      .alignItems(VerticalAlign.Center)

      Row({ space: 8 }) {
        Button({ type: ButtonType.Normal }) {
          Row({ space: 6 }) {
            if (this.hasCrashLog) {
              Circle({ width: 6, height: 6 }).fill(ERR)
            }
            Text('运行日志').fontSize(12).fontColor(FG)
          }
        }
        .backgroundColor(BTN_SEC)
        .borderRadius(9)
        .height(34)
        .padding({ left: 12, right: 12 })
        .border({ width: 1, color: BORDER })
        .onClick(() => { router.pushUrl({ url: 'pages/Logs' }); })

        Button('设置', { type: ButtonType.Normal })
          .backgroundColor(BTN_SEC)
          .fontColor(FG)
          .fontSize(12)
          .borderRadius(9)
          .height(34)
          .padding({ left: 14, right: 14 })
          .border({ width: 1, color: BORDER })
          .onClick(() => { router.pushUrl({ url: 'pages/Settings' }); })
      }
    }
    .width('100%')
    .height(62)
    .padding({ left: 18, right: 18 })
    .backgroundColor(BG_DOCK)
    .border({ width: { bottom: 1 }, color: BORDER })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  instanceSidebar() {
    Column() {
      Row() {
        Text('启动实例').fontSize(13).fontColor(FG_SUB).fontWeight(FontWeight.Medium)
        Text(' (' + this.instances.length.toString() + ')').fontSize(12).fontColor(DIM).layoutWeight(1)
        Button('+ 新建', { type: ButtonType.Normal })
          .backgroundColor(ACCENT_SOFT)
          .fontColor(ACCENT)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .height(28)
          .padding({ left: 10, right: 10 })
          .borderRadius(7)
          .border({ width: 1, color: '#4B3C18' })
          .onClick(() => { this.createNewInstance(); })
      }
      .width('100%')
      .padding({ left: 14, right: 14, top: 14, bottom: 10 })
      .alignItems(VerticalAlign.Center)

      if (this.instances.length === 0) {
        Column() {
          Text('暂无实例').fontSize(13).fontColor(FG_SUB).margin({ bottom: 4 })
          Text(this.versions.length > 0 ? '点击上方「+ 新建」创建启动配置' : '请先在右侧导入游戏本体')
            .fontSize(11).fontColor(DIM).textAlign(TextAlign.Center)
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .padding(16)
      } else {
        Scroll() {
          Column({ space: 6 }) {
            ForEach(this.instances, (item: InstanceMeta) => {
              this.sidebarInstanceItem(item)
            }, (item: InstanceMeta) => item.id + '_' + item.name + '_' + item.versionId + '_' + item.mods.length.toString())
          }
          .padding({ left: 10, right: 10, top: 2, bottom: 12 })
          .width('100%')
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }

      Column({ space: 6 }) {
        Divider().color(BORDER).strokeWidth(1)
        Row() {
          Text('游戏本体库').fontSize(11).fontColor(DIM).layoutWeight(1)
          Text(this.versions.length.toString() + ' 个版本').fontSize(11).fontColor(FG_SUB)
        }.width('100%').padding({ top: 6 })

        Row() {
          Text('运行时包').fontSize(11).fontColor(DIM).layoutWeight(1)
          Text(this.runtimePacks.length > 0
            ? (this.runtimePacks.length.toString() + ' 个可用')
            : '内置宿主模式')
            .fontSize(11)
            .fontColor(this.runtimePacks.length > 0 ? OK : FG_SUB)
        }.width('100%')
      }
      .width('100%')
      .padding({ left: 14, right: 14, bottom: 12 })
    }
    .width(256)
    .height('100%')
    .backgroundColor(BG_RAIL)
    .border({ width: { right: 1 }, color: BORDER })
  }

  @Builder
  sidebarInstanceItem(item: InstanceMeta) {
    Row() {
      Column()
        .width(3)
        .height(38)
        .borderRadius(2)
        .backgroundColor(item.id === this.selectedId ? ACCENT : Color.Transparent)
        .margin({ right: 10 })

      Column() {
        Row() {
          Text(item.name)
            .fontSize(14)
            .fontColor(item.id === this.selectedId ? FG : FG_SUB)
            .fontWeight(item.id === this.selectedId ? FontWeight.Bold : FontWeight.Medium)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }.width('100%')

        Text(this.versionLabel(item.versionId))
          .fontSize(11)
          .fontColor(isVersionReady(item.versionId) ? DIM : ERR)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 3 })

        Row({ space: 6 }) {
          Text(item.mods.length.toString() + ' Mod')
            .fontSize(10)
            .fontColor(item.mods.length > 0 ? ACCENT : DIM)
            .backgroundColor(item.mods.length > 0 ? ACCENT_SOFT : BG_INPUT)
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(4)
          Text(item.renderScale.toFixed(2) + 'x')
            .fontSize(10)
            .fontColor(DIM)
            .backgroundColor(BG_INPUT)
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(4)
          Blank()
          Text(formatRelativeTime(item.lastPlayed))
            .fontSize(10)
            .fontColor(DIM)
        }
        .width('100%')
        .margin({ top: 6 })
        .alignItems(VerticalAlign.Center)
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: 8, right: 10, top: 10, bottom: 10 })
    .borderRadius(10)
    .backgroundColor(item.id === this.selectedId ? BG_CARD_ALT : Color.Transparent)
    .border({ width: 1, color: item.id === this.selectedId ? BORDER_HI : Color.Transparent })
    .onClick(() => {
      this.selectInstance(item.id, true);
    })
  }

  @Builder
  heroCard(inst: InstanceMeta) {
    Column() {
      Row() {
        Column() {
          if (this.renaming) {
            Row({ space: 8 }) {
              TextInput({ text: this.editName, placeholder: '输入实例名称' })
                .height(36)
                .width(260)
                .backgroundColor(BG_INPUT)
                .fontColor(FG)
                .fontSize(15)
                .borderRadius(8)
                .border({ width: 1, color: ACCENT })
                .onChange((v: string) => { this.editName = v; })
              Button('完成', { type: ButtonType.Normal })
                .height(34)
                .fontSize(12)
                .backgroundColor(ACCENT)
                .fontColor(ACCENT_TEXT)
                .borderRadius(8)
                .onClick(() => {
                  this.renaming = false;
                  this.saveCurrentEdits('已重命名实例');
                })
            }
          } else {
            Row({ space: 8 }) {
              Text(this.editName)
                .fontSize(20)
                .fontColor(FG)
                .fontWeight(FontWeight.Bold)
              Button('重命名', { type: ButtonType.Normal })
                .height(24)
                .fontSize(11)
                .backgroundColor(BTN_SEC)
                .fontColor(FG_SUB)
                .borderRadius(6)
                .padding({ left: 8, right: 8 })
                .onClick(() => { this.renaming = true; })
            }.alignItems(VerticalAlign.Center)
          }

          Text('实例 ID: ' + inst.id + '  ·  上次启动: ' + formatRelativeTime(inst.lastPlayed))
            .fontSize(11)
            .fontColor(DIM)
            .margin({ top: 5 })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Row({ space: 8 }) {
          Button('复制实例', { type: ButtonType.Normal })
            .height(32)
            .fontSize(12)
            .backgroundColor(BTN_SEC)
            .fontColor(FG)
            .borderRadius(8)
            .border({ width: 1, color: BORDER })
            .onClick(() => { this.cloneCurrentInstance(); })

          Button(this.confirmDeleteId === inst.id ? '确认删除?' : '删除', { type: ButtonType.Normal })
            .height(32)
            .fontSize(12)
            .backgroundColor(this.confirmDeleteId === inst.id ? ERR : ERR_SOFT)
            .fontColor(this.confirmDeleteId === inst.id ? '#1A0708' : ERR)
            .borderRadius(8)
            .onClick(() => { this.handleDeleteInstance(); })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Row({ space: 10 }) {
        this.readinessChip(
          '运行时',
          this.activeRuntimePack() !== undefined
            ? (this.activeRuntimePack()!.id + ' v' + this.activeRuntimePack()!.version)
            : '内置 devhost',
          true,
          false
        )
        this.readinessChip(
          '游戏本体',
          this.selectedVersionMeta() !== undefined
            ? (this.selectedVersionMeta()!.name + ' · ' + formatBytes(this.selectedVersionMeta()!.pckBytes))
            : '未选择本体',
          isVersionReady(this.editVersionId),
          false
        )
        this.readinessChip(
          'Mod 管线',
          this.modEntries.length === 0
            ? '纯净原版'
            : ('启用 ' + this.enabledModCount().toString() + ' / ' + this.modEntries.length.toString()),
          true,
          false
        )
        this.readinessChip(
          '运行缓存',
          this.cacheSynced ? '已同步就绪' : (isVersionReady(this.editVersionId) ? '启动时同步' : '等待本体'),
          this.cacheSynced,
          isVersionReady(this.editVersionId)
        )
      }
      .width('100%')
      .margin({ top: 14 })
    }
    .width('100%')
    .padding(16)
    .borderRadius(14)
    .backgroundColor(BG_CARD)
    .border({ width: 1, color: BORDER })
  }

  @Builder
  runtimeCard() {
    Column() {
      Row() {
        Column() {
          Text('运行时环境').fontSize(15).fontColor(FG).fontWeight(FontWeight.Bold)
          Text('引擎 / CoreCLR / 原生库包（一级直选）').fontSize(11).fontColor(DIM).margin({ top: 2 })
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)

        Row({ space: 6 }) {
          Button('导入 .zip', { type: ButtonType.Normal })
            .height(28)
            .fontSize(11)
            .backgroundColor(BTN_SEC)
            .fontColor(FG)
            .borderRadius(7)
            .padding({ left: 10, right: 10 })
            .enabled(this.busy.length === 0)
            .onClick(() => { this.quickImportRuntimeZip(); })

          Button('管理 / 下载', { type: ButtonType.Normal })
            .height(28)
            .fontSize(11)
            .backgroundColor(ACCENT_SOFT)
            .fontColor(ACCENT)
            .borderRadius(7)
            .padding({ left: 10, right: 10 })
            .onClick(() => { router.pushUrl({ url: 'pages/Runtime' }); })
        }
      }
      .width('100%')
      .margin({ bottom: 12 })

      if (this.runtimePacks.length === 0) {
        Column({ space: 6 }) {
          Row({ space: 8 }) {
            this.pillBadge('内置宿主', INFO, INFO_SOFT)
            Text('当前未安装外部 Runtime Pack').fontSize(13).fontColor(FG).fontWeight(FontWeight.Medium)
          }
          Text('若安装含 Godot/AOT 的 devhost 调试包可直接启动游戏；如需切换独立运行时，请导入 .zip、URL 下载或通过 TCP 48700 推送。')
            .fontSize(11)
            .fontColor(DIM)
            .lineHeight(17)
        }
        .width('100%')
        .padding(12)
        .borderRadius(10)
        .backgroundColor(BG_INPUT)
        .border({ width: 1, color: BORDER })
        .alignItems(HorizontalAlign.Start)
      } else {
        Column({ space: 6 }) {
          ForEach(this.runtimePacks, (p: RuntimePack) => {
            Row() {
              Circle({ width: 9, height: 9 })
                .fill(p.id === this.activeRuntime ? ACCENT : '#363E52')
                .margin({ right: 10 })
              Column() {
                Row({ space: 6 }) {
                  Text(p.id)
                    .fontSize(13)
                    .fontColor(p.id === this.activeRuntime ? FG : FG_SUB)
                    .fontWeight(p.id === this.activeRuntime ? FontWeight.Bold : FontWeight.Medium)
                  this.pillBadge('v' + p.version, p.id === this.activeRuntime ? ACCENT : DIM,
                    p.id === this.activeRuntime ? ACCENT_SOFT : BG_CARD)
                  if (p.id === this.activeRuntime) {
                    this.pillBadge('使用中', OK, OK_SOFT)
                  }
                }.alignItems(VerticalAlign.Center)
                Text(formatBytes(p.bytes) + '  ·  来源: ' + p.source)
                  .fontSize(11)
                  .fontColor(DIM)
                  .margin({ top: 3 })
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }.alignItems(HorizontalAlign.Start).layoutWeight(1)
            }
            .width('100%')
            .padding({ left: 12, right: 12, top: 9, bottom: 9 })
            .borderRadius(9)
            .backgroundColor(p.id === this.activeRuntime ? BG_CARD_ALT : BG_INPUT)
            .border({ width: 1, color: p.id === this.activeRuntime ? BORDER_HI : BORDER })
            .onClick(() => { this.chooseRuntime(p.id); })
          }, (p: RuntimePack) => p.id + '_' + p.installedAt.toString())
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding(16)
    .borderRadius(14)
    .backgroundColor(BG_CARD)
    .border({ width: 1, color: BORDER })
    .alignItems(HorizontalAlign.Start)
    .constraintSize({ minHeight: 210 })
    .layoutWeight(1)
  }

  @Builder
  gameBodyCard() {
    Column() {
      Row() {
        Column() {
          Text('游戏本体选择').fontSize(15).fontColor(FG).fontWeight(FontWeight.Bold)
          Text('绑定实例使用的 SlayTheSpire2.pck 版本').fontSize(11).fontColor(DIM).margin({ top: 2 })
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)

        Button('+ 导入本体', { type: ButtonType.Normal })
          .height(28)
          .fontSize(11)
          .backgroundColor(ACCENT)
          .fontColor(ACCENT_TEXT)
          .fontWeight(FontWeight.Medium)
          .borderRadius(7)
          .padding({ left: 10, right: 10 })
          .onClick(() => { router.pushUrl({ url: 'pages/Import' }); })

        Button('扫描 Download', { type: ButtonType.Normal })
          .height(28)
          .fontSize(11)
          .backgroundColor(BG_CARD)
          .fontColor(FG)
          .borderRadius(7)
          .border({ width: 1, color: BORDER })
          .padding({ left: 10, right: 10 })
          .margin({ left: 6 })
          .onClick(() => { this.scanDownload(); })
      }
      .width('100%')
      .margin({ bottom: 12 })

      if (this.versions.length === 0) {
        Column({ space: 8 }) {
          Text('尚未导入游戏本体').fontSize(13).fontColor(WARN).fontWeight(FontWeight.Medium)
          Text('从本机目录或 zip 包导入 Steam 版 SlayTheSpire2.pck（约 2.16 GB），导入一次可被多个实例共享。')
            .fontSize(11)
            .fontColor(DIM)
            .lineHeight(17)
        }
        .width('100%')
        .padding(12)
        .borderRadius(10)
        .backgroundColor(BG_INPUT)
        .border({ width: 1, color: '#3E3118' })
        .alignItems(HorizontalAlign.Start)
      } else {
        Column({ space: 6 }) {
          ForEach(this.versions, (v: VersionMeta) => {
            Row() {
              Circle({ width: 9, height: 9 })
                .fill(v.id === this.editVersionId ? ACCENT : '#363E52')
                .margin({ right: 10 })
              Column() {
                Row({ space: 6 }) {
                  Text(v.name)
                    .fontSize(13)
                    .fontColor(v.id === this.editVersionId ? FG : FG_SUB)
                    .fontWeight(v.id === this.editVersionId ? FontWeight.Bold : FontWeight.Medium)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  if (v.hasData) {
                    this.pillBadge('含 sts2.dll', INFO, INFO_SOFT)
                  }
                  this.pillBadge(
                    isVersionReady(v.id) ? '完整' : '缺失',
                    isVersionReady(v.id) ? OK : ERR,
                    isVersionReady(v.id) ? OK_SOFT : ERR_SOFT
                  )
                }.alignItems(VerticalAlign.Center)
                Text(formatBytes(v.pckBytes) + '  ·  ID: ' + v.id + '  ·  ' + formatRelativeTime(v.importedAt))
                  .fontSize(11)
                  .fontColor(DIM)
                  .margin({ top: 3 })
              }.alignItems(HorizontalAlign.Start).layoutWeight(1)
            }
            .width('100%')
            .padding({ left: 12, right: 12, top: 9, bottom: 9 })
            .borderRadius(9)
            .backgroundColor(v.id === this.editVersionId ? BG_CARD_ALT : BG_INPUT)
            .border({ width: 1, color: v.id === this.editVersionId ? BORDER_HI : BORDER })
            .onClick(() => { this.chooseVersion(v.id); })
          }, (v: VersionMeta) => v.id + '_' + v.name + '_' + v.pckBytes.toString())
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding(16)
    .borderRadius(14)
    .backgroundColor(BG_CARD)
    .border({ width: 1, color: BORDER })
    .alignItems(HorizontalAlign.Start)
    .constraintSize({ minHeight: 210 })
    .layoutWeight(1)
  }

  @Builder
  configCard() {
    Column() {
      Row() {
        Column() {
          Text('实例配置与画面').fontSize(15).fontColor(FG).fontWeight(FontWeight.Bold)
          Text('更改实时生效并写入当前实例').fontSize(11).fontColor(DIM).margin({ top: 2 })
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)

        this.pillBadge('自动保存', OK, OK_SOFT)
      }
      .width('100%')
      .margin({ bottom: 12 })

      // Render Scale
      Column() {
        Row() {
          Text('渲染缩放 (Render Scale)').fontSize(13).fontColor(FG).fontWeight(FontWeight.Medium).layoutWeight(1)
          Text(this.editScale.toFixed(2) + 'x · ' + this.scaleHint(this.editScale))
            .fontSize(12)
            .fontColor(ACCENT)
            .fontWeight(FontWeight.Medium)
        }.width('100%')

        Slider({ value: this.editScale, min: 0.25, max: 1.5, step: 0.05 })
          .width('100%')
          .selectedColor(ACCENT)
          .trackColor('#2B3142')
          .onChange((v: number) => {
            this.editScale = v;
            this.saveCurrentEdits();
          })

        Row({ space: 6 }) {
          ForEach(SCALE_PRESETS, (preset: number) => {
            Button(preset.toFixed(2) + 'x', { type: ButtonType.Normal })
              .height(26)
              .fontSize(11)
              .layoutWeight(1)
              .borderRadius(6)
              .backgroundColor(Math.abs(this.editScale - preset) < 0.01 ? ACCENT_SOFT : BG_CARD)
              .fontColor(Math.abs(this.editScale - preset) < 0.01 ? ACCENT : FG_SUB)
              .border({ width: 1, color: Math.abs(this.editScale - preset) < 0.01 ? BORDER_HI : BORDER })
              .onClick(() => {
                this.editScale = preset;
                this.saveCurrentEdits('渲染缩放已设为 ' + preset.toFixed(2) + 'x');
              })
          }, (preset: number) => preset.toString())
        }.width('100%').margin({ top: 2 })
      }
      .width('100%')
      .padding(12)
      .borderRadius(10)
      .backgroundColor(BG_INPUT)
      .border({ width: 1, color: BORDER })

      // MP Host
      Column() {
        Row() {
          Text('联机中继主机 (HSTS_MP_HOST)').fontSize(13).fontColor(FG).fontWeight(FontWeight.Medium).layoutWeight(1)
          if (this.editMpHost.length > 0) {
            Text('清空')
              .fontSize(11)
              .fontColor(ACCENT)
              .onClick(() => {
                this.editMpHost = '';
                this.saveCurrentEdits('已清空联机地址');
              })
          }
        }.width('100%').margin({ bottom: 6 })

        TextInput({ text: this.editMpHost, placeholder: '可选，如 192.168.31.100:33772（HstsRelay）' })
          .height(38)
          .backgroundColor(BG_CARD)
          .fontColor(FG)
          .placeholderColor(DIM)
          .fontSize(12)
          .borderRadius(8)
          .border({ width: 1, color: BORDER })
          .onChange((v: string) => {
            this.editMpHost = v;
            this.saveCurrentEdits();
          })

        Text('启动前自动写入 mp_host.txt，留空则使用默认本机回环。')
          .fontSize(10)
          .fontColor(DIM)
          .margin({ top: 5 })
      }
      .width('100%')
      .padding(12)
      .borderRadius(10)
      .backgroundColor(BG_INPUT)
      .border({ width: 1, color: BORDER })
      .margin({ top: 10 })
      .alignItems(HorizontalAlign.Start)

      // Dev Console
      Row() {
        Column() {
          Text('解锁开发者控制台').fontSize(13).fontColor(FG).fontWeight(FontWeight.Medium)
          Text(this.consoleFileCount > 0
            ? ('已探测到 ' + this.consoleFileCount.toString() + ' 份 settings.save，游戏内按 ~ 呼出')
            : '启动前注入 full_console；首次进游戏后会生成存档文件')
            .fontSize(11)
            .fontColor(DIM)
            .margin({ top: 2 })
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)

        Toggle({ type: ToggleType.Switch, isOn: this.editConsole })
          .selectedColor(ACCENT)
          .onChange((on: boolean) => {
            this.editConsole = on;
            this.saveCurrentEdits(on ? '已开启控制台解锁' : '已关闭控制台解锁');
          })
      }
      .width('100%')
      .padding(12)
      .borderRadius(10)
      .backgroundColor(BG_INPUT)
      .border({ width: 1, color: BORDER })
      .margin({ top: 10 })
    }
    .width('100%')
    .padding(16)
    .borderRadius(14)
    .backgroundColor(BG_CARD)
    .border({ width: 1, color: BORDER })
    .alignItems(HorizontalAlign.Start)
    .constraintSize({ minHeight: 290 })
    .layoutWeight(1)
  }

  @Builder
  modsCard() {
    Column() {
      Row() {
        Column() {
          Row({ space: 8 }) {
            Text('Mod 选择与管理').fontSize(15).fontColor(FG).fontWeight(FontWeight.Bold)
            this.pillBadge(
              this.enabledModCount().toString() + ' / ' + this.modEntries.length.toString() + ' 启用',
              this.enabledModCount() > 0 ? ACCENT : DIM,
              this.enabledModCount() > 0 ? ACCENT_SOFT : BG_INPUT
            )
          }.alignItems(VerticalAlign.Center)
          Text('PCK 资源替换可用；DLL/新增内容需游戏 ModManager（AOT 暂不支持）')
            .fontSize(11).fontColor(DIM).margin({ top: 2 })
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)

        Row({ space: 6 }) {
          Button('+ 添加文件', { type: ButtonType.Normal })
            .height(28)
            .fontSize(11)
            .backgroundColor(BTN_SEC)
            .fontColor(FG)
            .borderRadius(7)
            .border({ width: 1, color: BORDER })
            .padding({ left: 10, right: 10 })
            .onClick(() => { this.pickAndAddMods(); })

          Button('+ 添加文件夹', { type: ButtonType.Normal })
            .height(28)
            .fontSize(11)
            .backgroundColor(BTN_SEC)
            .fontColor(FG)
            .borderRadius(7)
            .border({ width: 1, color: BORDER })
            .padding({ left: 10, right: 10 })
            .onClick(() => { this.pickAndAddModFolder(); })
        }
      }
      .width('100%')
      .margin({ bottom: 12 })

      if (this.modEntries.length === 0) {
        Column({ space: 6 }) {
          Text('当前实例未导入 Mod').fontSize(13).fontColor(FG_SUB).fontWeight(FontWeight.Medium)
          Text('点击右上角「+ 添加 Mod」选择 .pck / .json / .dll 文件，或将 Mod 放入 Download/HSL/instances/<实例>/mods/ 目录。')
            .fontSize(11)
            .fontColor(DIM)
            .lineHeight(17)
        }
        .width('100%')
        .padding(14)
        .borderRadius(10)
        .backgroundColor(BG_INPUT)
        .border({ width: 1, color: BORDER })
        .alignItems(HorizontalAlign.Start)
      } else {
        Column({ space: 8 }) {
          ForEach(this.modEntries, (m: ModEntry) => {
            Row() {
              Column() {
                Row({ space: 6 }) {
                  Text(m.displayName)
                    .fontSize(13)
                    .fontColor(m.enabled ? FG : FG_SUB)
                    .fontWeight(FontWeight.Medium)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  this.pillBadge(m.ext.toUpperCase(), INFO, INFO_SOFT)
                  if (m.version.length > 0) {
                    this.pillBadge('v' + m.version, FG_SUB, BG_CARD)
                  }
                  if (m.ext === 'pck') {
                    if (m.kind === 'autoload') {
                      this.pillBadge('autoload', OK, OK_SOFT)
                    } else {
                      this.pillBadge(
                        m.hasManifest ? '资源替换' : '缺 .json',
                        m.hasManifest ? INFO : WARN,
                        m.hasManifest ? INFO_SOFT : WARN_SOFT
                      )
                    }
                  }
                  if (m.kind === 'dll') {
                    this.pillBadge('DLL 不支持', ERR, ERR_SOFT)
                  }
                }.alignItems(VerticalAlign.Center)

                Text(m.fileName + '  ·  ' + formatBytes(m.bytes) +
                  (m.autoload.length > 0 ? ('  ·  Autoload: ' + m.autoload) : ''))
                  .fontSize(11)
                  .fontColor(DIM)
                  .margin({ top: 3 })
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }.alignItems(HorizontalAlign.Start).layoutWeight(1)

              Row({ space: 8 }) {
                Button('移除', { type: ButtonType.Normal })
                  .height(26)
                  .fontSize(11)
                  .backgroundColor(ERR_SOFT)
                  .fontColor(ERR)
                  .borderRadius(6)
                  .padding({ left: 8, right: 8 })
                  .onClick(() => { this.removeMod(m.fileName); })

                Toggle({ type: ToggleType.Switch, isOn: m.enabled })
                  .selectedColor(ACCENT)
                  .onChange((on: boolean) => { this.toggleMod(m.fileName, on); })
              }.alignItems(VerticalAlign.Center)
            }
            .width('100%')
            .padding({ left: 12, right: 12, top: 10, bottom: 10 })
            .borderRadius(10)
            .backgroundColor(m.enabled ? BG_CARD_ALT : BG_INPUT)
            .border({ width: 1, color: m.enabled ? BORDER_HI : BORDER })
          }, (m: ModEntry) => m.fileName + '_' + (m.enabled ? '1' : '0') + '_' + (m.hasManifest ? 'j' : 'n'))
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding(16)
    .borderRadius(14)
    .backgroundColor(BG_CARD)
    .border({ width: 1, color: BORDER })
    .alignItems(HorizontalAlign.Start)
    .constraintSize({ minHeight: 290 })
    .layoutWeight(1)
  }

  @Builder
  onboardingWorkbench() {
    Column({ space: 14 }) {
      Column({ space: 10 }) {
        Text('欢迎使用 HSL · 杀戮尖塔 2 鸿蒙启动器')
          .fontSize(22).fontColor(FG).fontWeight(FontWeight.Bold)
        Text('开始前只需准备两件事：导入 Steam 原版游戏本体（SlayTheSpire2.pck），并确认运行时环境就绪。导入后可在左侧管理多个独立 Mod 与画面配置实例。')
          .fontSize(13).fontColor(FG_SUB).lineHeight(20)
        Row({ space: 10 }) {
          Button('导入游戏本体', { type: ButtonType.Capsule })
            .backgroundColor(ACCENT).fontColor(ACCENT_TEXT).fontWeight(FontWeight.Bold)
            .height(42).padding({ left: 22, right: 22 })
            .onClick(() => { router.pushUrl({ url: 'pages/Import' }); })
          if (this.versions.length > 0) {
            Button('创建首个实例', { type: ButtonType.Capsule })
              .backgroundColor(BTN_SEC).fontColor(FG)
              .height(42).padding({ left: 20, right: 20 })
              .border({ width: 1, color: BORDER })
              .onClick(() => { this.createNewInstance(); })
          }
        }.margin({ top: 6 })
      }
      .width('100%')
      .padding(22)
      .borderRadius(14)
      .backgroundColor(BG_CARD)
      .border({ width: 1, color: BORDER_HI })
      .alignItems(HorizontalAlign.Start)

      Row({ space: 14 }) {
        this.runtimeCard()
        this.gameBodyCard()
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)
    }
    .width('100%')
  }

  @Builder
  launchDock() {
    Row() {
      Row({ space: 10 }) {
        Circle({ width: 8, height: 8 })
          .fill(this.busy.length > 0 ? ACCENT : (isVersionReady(this.editVersionId) ? OK : WARN))
        Column() {
          Text(this.busy.length > 0
            ? this.busy
            : (this.statusTip.length > 0
              ? this.statusTip
              : (this.selectedInstance() !== undefined
                ? ('就绪 · 实例「' + this.editName + '」· ' + this.enabledModCount().toString() + ' Mod · ' + this.editScale.toFixed(2) + 'x')
                : '请先导入游戏本体并创建实例')))
            .fontSize(13)
            .fontColor(this.busy.length > 0 ? ACCENT : FG)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.selectedVersionMeta() !== undefined) {
            Text('本体: ' + this.selectedVersionMeta()!.name + '  ·  ' +
              (this.cacheSynced ? '运行缓存已对齐' : '首次启动或切换版本时自动缓存 PCK'))
              .fontSize(11)
              .fontColor(DIM)
              .margin({ top: 2 })
          }
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      }
      .layoutWeight(1)
      .alignItems(VerticalAlign.Center)

      Row({ space: 10 }) {
        if (this.selectedInstance() !== undefined && isVersionReady(this.editVersionId) && !this.cacheSynced) {
          Button('预同步缓存', { type: ButtonType.Capsule })
            .height(40)
            .fontSize(12)
            .backgroundColor(BTN_SEC)
            .fontColor(FG)
            .border({ width: 1, color: BORDER })
            .padding({ left: 16, right: 16 })
            .enabled(this.busy.length === 0)
            .onClick(() => { this.syncCacheNow(); })
        }

        Button(this.busy.length > 0 ? '准备中…' : '启动杀戮尖塔 2', { type: ButtonType.Capsule })
          .height(42)
          .fontSize(14)
          .fontWeight(FontWeight.Bold)
          .backgroundColor(this.selectedInstance() !== undefined && isVersionReady(this.editVersionId) && this.busy.length === 0
            ? ACCENT : '#323746')
          .fontColor(this.selectedInstance() !== undefined && isVersionReady(this.editVersionId) && this.busy.length === 0
            ? ACCENT_TEXT : DIM)
          .padding({ left: 26, right: 26 })
          .enabled(this.selectedInstance() !== undefined && isVersionReady(this.editVersionId) && this.busy.length === 0)
          .onClick(() => { this.launchSelected(); })
      }
    }
    .width('100%')
    .height(68)
    .padding({ left: 20, right: 20 })
    .backgroundColor(BG_DOCK)
    .border({ width: { top: 1 }, color: BORDER })
    .alignItems(VerticalAlign.Center)
  }

  private async scanDownload(): Promise<void> {
    if (this.busy.length > 0) {
      return;
    }
    let names: string[] = [];
    try {
      names = fs.listFileSync(filesDir());
    } catch (e) {
      this.getUIContext().getPromptAction().showToast({ message: '无法读取 ' + filesDir() });
      return;
    }
    const packs: string[] = [];
    for (let i = 0; i < names.length; i++) {
      const lower: string = names[i].toLowerCase();
      if (lower.endsWith('.zip') || lower.endsWith('.pck')) {
        packs.push(filesDir() + '/' + names[i]);
      }
    }
    if (packs.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: 'Download/HSL 下没有 .zip 或 .pck' });
      return;
    }
    this.busy = '正在导入 ' + packs.length + ' 个文件…';
    const res = await importDropped(packs, (msg: string) => {
      this.busy = msg;
    });
    this.busy = '';
    this.statusTip = res.message;
    this.getUIContext().getPromptAction().showToast({ message: res.message });
    this.refresh(false);
  }

  private async handleDrop(event: DragEvent): Promise<void> {
    if (this.busy.length > 0) {
      return;
    }
    const paths: string[] = [];
    const records = event.getData().getRecords();
    for (let i = 0; i < records.length; i++) {
      const v = records[i].getValue();
      if (typeof v === 'string' && v.length > 0) {
        paths.push(v);
      }
    }
    if (paths.length === 0) {
      return;
    }
    this.busy = '正在导入拖入的文件…';
    const res = await importDropped(paths, (msg: string) => {
      this.busy = msg;
    });
    this.busy = '';
    this.statusTip = res.message;
    this.getUIContext().getPromptAction().showToast({ message: res.message });
    this.refresh(false);
  }

  build() {
    Column() {
      this.topCommandBar()

      Row() {
        this.instanceSidebar()

        Column() {
          Scroll() {
            Column({ space: 14 }) {
              if (this.selectedInstance() === undefined) {
                this.onboardingWorkbench()
              } else {
                this.heroCard(this.selectedInstance()!)

                Row({ space: 14 }) {
                  this.runtimeCard()
                  this.gameBodyCard()
                }
                .width('100%')
                .alignItems(VerticalAlign.Top)

                Row({ space: 14 }) {
                  this.configCard()
                  this.modsCard()
                }
                .width('100%')
                .alignItems(VerticalAlign.Top)
              }
            }
            .padding(18)
            .width('100%')
          }
          .layoutWeight(1)
          .scrollBar(BarState.Auto)

          this.launchDock()
        }
        .layoutWeight(1)
        .height('100%')
        .backgroundColor(BG_ROOT)
      }
      .layoutWeight(1)
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .backgroundColor(BG_ROOT)
    .allowDrop([uniformTypeDescriptor.UniformDataType.FILE_URI])
    .onDrop((event: DragEvent) => {
      this.handleDrop(event);
    })
  }
}
