import { common } from '@kit.AbilityKit';
import { picker, fileUri, fileIo as fs } from '@kit.CoreFileKit';
import { router } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { uniformTypeDescriptor } from '@kit.ArkData';
import {
  activeRuntimeId, findRuntimePack, listRuntimePacks, setActiveRuntime,
  installRuntimeZip, RuntimePack, InstallResult, DownloadCancelToken
} from '../common/Runtime';
import {
  InstanceMeta, VersionMeta, ModEntry, LauncherSettings,
  storeInit, listInstances, listVersions, findVersion, findInstance,
  saveInstance, createInstance, touchInstance, prepareLaunch,
  listInstanceMods, importModUri, importModFolderUri, deleteModFile,
  isVersionReady, isInstanceCacheSynced, resolveVersionPck, filesDir, inboxDir,
  resolveLogFile, loadLauncherSettings, saveLauncherSettings
} from '../common/Store';
import { ensureGameCacheFor } from '../common/GameStorage';
import { settingsFiles } from '../common/Console';
import { LanInbox } from '../common/LanInbox';
import { extractDropUris, importDropped } from '../common/DropImport';
import {
  StepStatus, OneClickProgress, OneClickResult, runOneClickInstall
} from '../common/OneClickInstall';
import {
  BG_ROOT, BG_DOCK, BG_CARD, BG_CARD_ALT, BG_INPUT, BG_TRACK, BG_OVERLAY,
  BORDER, BORDER_SOFT, BORDER_HI, FG, FG_SUB, DIM,
  ACCENT, ACCENT_SOFT, ACCENT_BORDER, ACCENT_TEXT, ON_ACCENT_SOFT,
  BTN_SEC, TERTIARY, TERTIARY_SOFT, ON_TERTIARY_SOFT,
  OK, OK_SOFT, WARN, WARN_SOFT, ERR, ERR_SOFT, INFO, INFO_SOFT,
  ProgressInfo, formatBytes
} from '../common/Theme';

const DOMAIN: number = 0x3300;
const TAG: string = 'HSLLauncher';
const SCALE_PRESETS: number[] = [0.5, 0.75, 1.0, 1.25];

interface SegmentedOption {
  id: string;
  label: string;
}

interface ResolutionPreset {
  id: string;
  label: string;
  width: number;
  height: number;
}

const WINDOW_MODES: SegmentedOption[] = [
  { id: 'fullscreen', label: '全屏' },
  { id: 'windowed', label: '窗口化' },
  { id: 'borderless', label: '无边框' }
];

const RES_PRESETS: ResolutionPreset[] = [
  { id: 'auto', label: '自动', width: 0, height: 0 },
  { id: '720p', label: '720p', width: 1280, height: 720 },
  { id: '900p', label: '900p', width: 1600, height: 900 },
  { id: '1080p', label: '1080p', width: 1920, height: 1080 },
  { id: '1440p', label: '2K', width: 2560, height: 1440 }
];

const SOURCE_OPTIONS: SegmentedOption[] = [
  { id: 'auto', label: '自动' },
  { id: 'cdn', label: 'CDN' },
  { id: 'github', label: 'GitHub' },
  { id: 'custom', label: '自定义' }
];

@Entry
@Component
struct Launcher {
  @StorageProp('hslStorageTick') @Watch('onExternalUpdate') storageTick: number = 0;
  @StorageProp('hslInboxTick') @Watch('onExternalUpdate') inboxTick: number = 0;

  @State versions: VersionMeta[] = [];
  @State runtimePacks: RuntimePack[] = [];
  @State activeRuntime: string = '';

  @State profileId: string = '';
  @State editVersionId: string = '';
  @State editScale: number = 0.75;
  @State editWindowMode: string = 'fullscreen';
  @State editResWidth: number = 0;
  @State editResHeight: number = 0;
  @State editResWText: string = '';
  @State editResHText: string = '';
  @State editKeepScreenOn: boolean = true;
  @State editMpHost: string = '';
  @State editConsole: boolean = false;
  @State modEntries: ModEntry[] = [];

  @State busy: boolean = false;
  @State progressPhase: string = '';
  @State progressDetail: string = '';
  @State progressPercent: number = -1;
  @State progressStepText: string = '';

  @State statusTip: string = '';
  @State consoleFileCount: number = 0;
  @State hasCrashLog: boolean = false;
  @State cacheSynced: boolean = false;
  @State isDraggingOver: boolean = false;
  @State launchPressed: boolean = false;
  @State settings: LauncherSettings = loadLauncherSettings();

  // One-click install dialog state
  @State showOneClick: boolean = false;
  @State ocInstallRuntime: boolean = true;
  @State ocInstallDiet: boolean = true;
  @State ocSourceMode: string = 'auto';
  @State ocCustomRuntimeUrl: string = '';
  @State ocCustomDietUrl: string = '';
  @State ocRunning: boolean = false;
  @State ocRuntimeStatus: StepStatus = 'idle';
  @State ocDietStatus: StepStatus = 'idle';
  @State ocRuntimeNote: string = 'runtime-sts2-dev.zip';
  @State ocDietNote: string = 'SlayTheSpire2.diet.zip';
  @State ocMessage: string = '';

  private ready: boolean = false;
  private cancelToken: DownloadCancelToken | undefined = undefined;

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir);
    this.ready = true;
    this.refresh();
  }

  onPageShow(): void {
    if (this.ready) {
      this.refresh();
    }
  }

  onExternalUpdate(): void {
    if (this.ready) {
      if (LanInbox.lastEvent.length > 0 && LanInbox.lastReceivedAt > 0) {
        this.statusTip = LanInbox.lastEvent;
      }
      this.refresh();
    }
  }

  private ensureProfile(): InstanceMeta {
    const savedId: string = this.settings.selectedInstanceId;
    let inst: InstanceMeta | undefined = savedId.length > 0 ? findInstance(savedId) : undefined;
    if (inst === undefined) {
      const all: InstanceMeta[] = listInstances();
      if (all.length > 0) {
        inst = all[0];
      } else {
        const firstVer: string = this.versions.length > 0 ? this.versions[0].id : '';
        inst = createInstance('默认配置', firstVer, this.settings.defaultRenderScale);
      }
      this.settings.selectedInstanceId = inst.id;
      saveLauncherSettings(this.settings);
    }
    if (inst.versionId.length === 0 && this.versions.length > 0) {
      inst.versionId = this.versions[0].id;
      saveInstance(inst);
    }
    return inst;
  }

  private refresh(): void {
    this.settings = loadLauncherSettings();
    this.versions = listVersions();
    this.runtimePacks = listRuntimePacks();
    this.activeRuntime = activeRuntimeId();
    this.consoleFileCount = settingsFiles().length;
    this.hasCrashLog = this.checkCrashLog();

    this.ocSourceMode = this.settings.installSource;
    this.ocCustomRuntimeUrl = this.settings.customRuntimeUrl;
    this.ocCustomDietUrl = this.settings.customDietUrl;

    const inst: InstanceMeta = this.ensureProfile();
    this.profileId = inst.id;
    this.editVersionId = inst.versionId;
    this.editScale = inst.renderScale;
    this.editWindowMode = inst.windowMode;
    this.editResWidth = inst.resWidth;
    this.editResHeight = inst.resHeight;
    this.editResWText = inst.resWidth > 0 ? inst.resWidth.toString() : '';
    this.editResHText = inst.resHeight > 0 ? inst.resHeight.toString() : '';
    this.editKeepScreenOn = inst.keepScreenOn;
    this.editMpHost = inst.mpHost;
    this.editConsole = inst.consoleUnlocked === true;
    this.modEntries = listInstanceMods(inst);
    this.cacheSynced = isInstanceCacheSynced(inst);
  }

  private checkCrashLog(): boolean {
    try {
      const p: string = resolveLogFile('crash.txt');
      return p.length > 0 && fs.statSync(p).size > 0;
    } catch (e) {
      return false;
    }
  }

  private activeProfile(): InstanceMeta | undefined {
    return this.profileId.length > 0 ? findInstance(this.profileId) : undefined;
  }

  private activeRuntimePack(): RuntimePack | undefined {
    return this.activeRuntime.length > 0 ? findRuntimePack(this.activeRuntime) : undefined;
  }

  private selectedVersionMeta(): VersionMeta | undefined {
    return this.editVersionId.length > 0 ? findVersion(this.editVersionId) : undefined;
  }

  private setProgress(info: ProgressInfo): void {
    this.progressPhase = info.phase;
    this.progressDetail = info.detail;
    this.progressPercent = info.percent;
    if (info.stepIndex !== undefined && info.stepTotal !== undefined && info.stepTotal > 1) {
      this.progressStepText = info.stepIndex.toString() + '/' + info.stepTotal.toString();
    } else {
      this.progressStepText = '';
    }
  }

  private startBusy(phase: string, detail: string): void {
    this.busy = true;
    this.progressPhase = phase;
    this.progressDetail = detail;
    this.progressPercent = -1;
    this.progressStepText = '';
  }

  private endBusy(): void {
    this.busy = false;
    this.progressPhase = '';
    this.progressDetail = '';
    this.progressPercent = -1;
    this.progressStepText = '';
  }

  private saveEdits(tip?: string): void {
    const inst: InstanceMeta | undefined = this.activeProfile();
    if (inst === undefined) {
      return;
    }
    inst.versionId = this.editVersionId;
    inst.renderScale = Math.round(this.editScale * 100) / 100;
    inst.windowMode = this.editWindowMode;
    inst.resWidth = this.editResWidth;
    inst.resHeight = this.editResHeight;
    inst.keepScreenOn = this.editKeepScreenOn;
    inst.mpHost = this.editMpHost.trim();
    inst.consoleUnlocked = this.editConsole;
    saveInstance(inst);
    this.cacheSynced = isInstanceCacheSynced(inst);
    if (tip !== undefined) {
      this.statusTip = tip;
    }
  }

  private applyResPreset(preset: ResolutionPreset): void {
    this.editResWidth = preset.width;
    this.editResHeight = preset.height;
    this.editResWText = preset.width > 0 ? preset.width.toString() : '';
    this.editResHText = preset.height > 0 ? preset.height.toString() : '';
    const desc: string = preset.width > 0
      ? (preset.width.toString() + '×' + preset.height.toString())
      : '跟随窗口';
    this.saveEdits('分辨率 ' + desc);
  }

  private applyCustomResolution(): void {
    const w: number = parseInt(this.editResWText.trim(), 10);
    const h: number = parseInt(this.editResHText.trim(), 10);
    if (!isNaN(w) && !isNaN(h) && w >= 640 && h >= 360) {
      this.editResWidth = w;
      this.editResHeight = h;
      this.saveEdits('分辨率 ' + w.toString() + '×' + h.toString());
    } else if (this.editResWText.trim().length === 0 && this.editResHText.trim().length === 0) {
      this.editResWidth = 0;
      this.editResHeight = 0;
      this.saveEdits('分辨率 跟随窗口');
    }
  }

  private currentResolutionSummary(): string {
    if (this.editResWidth > 0 && this.editResHeight > 0) {
      return this.editResWidth.toString() + '×' + this.editResHeight.toString();
    }
    return '跟随窗口';
  }

  private windowModeLabel(mode: string): string {
    if (mode === 'windowed') {
      return '窗口化';
    }
    if (mode === 'borderless') {
      return '无边框';
    }
    return '全屏';
  }

  private chooseRuntime(id: string): void {
    setActiveRuntime(id);
    this.activeRuntime = id;
    this.statusTip = '已切换运行时 ' + id;
  }

  private chooseVersion(versionId: string): void {
    this.editVersionId = versionId;
    const v: VersionMeta | undefined = findVersion(versionId);
    this.saveEdits('已选择 ' + (v !== undefined ? v.name : versionId));
  }

  private toggleMod(fileName: string, on: boolean): void {
    const inst: InstanceMeta | undefined = this.activeProfile();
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
    this.statusTip = (on ? '已启用 ' : '已禁用 ') + fileName;
  }

  private removeMod(fileName: string): void {
    const inst: InstanceMeta | undefined = this.activeProfile();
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
    this.statusTip = '已移除 ' + fileName;
  }

  private async pickAndAddMods(): Promise<void> {
    const inst: InstanceMeta | undefined = this.activeProfile();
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
      this.statusTip = '已添加 ' + added.toString() + ' 个 Mod 文件';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
    } catch (e) {
      this.statusTip = '添加 Mod 失败';
    }
  }

  private async pickAndAddModFolder(): Promise<void> {
    const inst: InstanceMeta | undefined = this.activeProfile();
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
      this.statusTip = '已导入 ' + names.length.toString() + ' 个 Mod 文件';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
    } catch (e) {
      this.statusTip = '导入 Mod 文件夹失败';
    }
  }

  private async quickImportRuntimeZip(): Promise<void> {
    if (this.busy) {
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
      this.startBusy('安装运行时', fu.name);
      const res: InstallResult = await installRuntimeZip(
        fu.path,
        'import:' + fu.name,
        (msg: string) => { this.progressDetail = msg; },
        (info: ProgressInfo) => { this.setProgress(info); }
      );
      this.endBusy();
      this.statusTip = res.message;
      this.getUIContext().getPromptAction().showToast({ message: res.message });
      this.refresh();
    } catch (e) {
      this.endBusy();
      this.statusTip = '导入运行时失败';
    }
  }

  private async scanDownload(): Promise<void> {
    if (this.busy) {
      return;
    }
    const scanDirs: string[] = [inboxDir(), filesDir()];
    const packs: string[] = [];
    for (let d = 0; d < scanDirs.length; d++) {
      let names: string[] = [];
      try {
        names = fs.listFileSync(scanDirs[d]);
      } catch (e) {
        continue;
      }
      for (let i = 0; i < names.length; i++) {
        const lower: string = names[i].toLowerCase();
        if (lower.endsWith('.zip') || lower.endsWith('.pck')) {
          packs.push(scanDirs[d] + '/' + names[i]);
        }
      }
    }
    if (packs.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: 'HSL/inbox 与 HSL/ 中没有 .zip 或 .pck' });
      return;
    }
    this.startBusy('扫描导入', '发现 ' + packs.length.toString() + ' 个文件');
    const res = await importDropped(
      packs,
      (msg: string) => { this.progressDetail = msg; },
      (info: ProgressInfo) => { this.setProgress(info); },
      this.profileId
    );
    this.endBusy();
    this.statusTip = res.message;
    this.getUIContext().getPromptAction().showToast({ message: res.message });
    this.refresh();
  }

  private async handleDrop(event: DragEvent): Promise<void> {
    this.isDraggingOver = false;
    try {
      event.setResult(DragResult.DRAG_SUCCESSFUL);
    } catch (e) {
    }
    if (this.busy) {
      this.getUIContext().getPromptAction().showToast({ message: '当前有任务正在进行，请稍候' });
      return;
    }
    const uris: string[] = extractDropUris(event);
    if (uris.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '未识别到有效文件' });
      return;
    }
    this.startBusy('导入拖入文件', '准备处理 ' + uris.length.toString() + ' 项…');
    const res = await importDropped(
      uris,
      (msg: string) => { this.progressDetail = msg; },
      (info: ProgressInfo) => { this.setProgress(info); },
      this.profileId
    );
    this.endBusy();
    this.statusTip = res.message;
    this.getUIContext().getPromptAction().showToast({ message: res.message });
    this.refresh();
  }

  private async syncCacheNow(): Promise<void> {
    if (this.busy) {
      return;
    }
    const inst: InstanceMeta | undefined = this.activeProfile();
    if (inst === undefined) {
      return;
    }
    const pck: string = resolveVersionPck(inst.versionId);
    if (pck.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '未找到可用的游戏包' });
      return;
    }
    this.startBusy('同步运行缓存', '准备复制…');
    const ok: boolean = await ensureGameCacheFor(
      pck,
      inst.versionId,
      (msg: string) => { this.progressDetail = msg; },
      (info: ProgressInfo) => { this.setProgress(info); }
    );
    this.endBusy();
    this.cacheSynced = isInstanceCacheSynced(inst);
    this.statusTip = ok ? '缓存已就绪' : '缓存同步失败';
    this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
  }

  private openOneClickModal(): void {
    this.ocMessage = '';
    this.ocRuntimeStatus = 'idle';
    this.ocDietStatus = 'idle';
    this.ocRuntimeNote = this.runtimePacks.length > 0 ? '已安装，可覆盖更新' : 'runtime-sts2-dev.zip';
    this.ocDietNote = this.versions.length > 0 ? '已有本体，可补充 Diet 包' : 'SlayTheSpire2.diet.zip';
    this.ocInstallRuntime = true;
    this.ocInstallDiet = true;
    this.showOneClick = true;
  }

  private saveOneClickPrefs(): void {
    this.settings.installSource = this.ocSourceMode;
    this.settings.customRuntimeUrl = this.ocCustomRuntimeUrl.trim();
    this.settings.customDietUrl = this.ocCustomDietUrl.trim();
    saveLauncherSettings(this.settings);
  }

  private async startOneClick(): Promise<void> {
    if (this.ocRunning || this.busy) {
      return;
    }
    this.saveOneClickPrefs();
    const token: DownloadCancelToken = { cancelled: false };
    this.cancelToken = token;
    this.ocRunning = true;
    this.ocMessage = '';
    this.startBusy('一键安装', '正在连接…');

    const res: OneClickResult = await runOneClickInstall(
      {
        installRuntime: this.ocInstallRuntime,
        installDiet: this.ocInstallDiet,
        sourceMode: this.ocSourceMode,
        customRuntimeUrl: this.ocCustomRuntimeUrl,
        customDietUrl: this.ocCustomDietUrl
      },
      (st: OneClickProgress) => {
        this.ocRuntimeStatus = st.runtimeStatus;
        this.ocDietStatus = st.dietStatus;
        this.ocRuntimeNote = st.runtimeNote;
        this.ocDietNote = st.dietNote;
        this.setProgress(st.progress);
      },
      token
    );

    this.ocRunning = false;
    this.cancelToken = undefined;
    this.endBusy();
    this.ocMessage = res.message;
    this.statusTip = res.message;

    if (res.versionId.length > 0) {
      const inst: InstanceMeta | undefined = this.activeProfile();
      if (inst !== undefined) {
        inst.versionId = res.versionId;
        saveInstance(inst);
      }
    }
    this.refresh();
    this.getUIContext().getPromptAction().showToast({ message: res.message });
  }

  private cancelActiveDownload(): void {
    if (this.cancelToken !== undefined && this.cancelToken.abort !== undefined) {
      this.cancelToken.abort();
    }
  }

  private async launchGame(): Promise<void> {
    if (this.busy) {
      return;
    }
    const inst: InstanceMeta | undefined = this.activeProfile();
    if (inst === undefined) {
      return;
    }
    this.saveEdits();
    this.startBusy('准备启动', '检查游戏环境…');
    const res = await prepareLaunch(
      inst,
      (msg: string) => { this.progressDetail = msg; },
      (info: ProgressInfo) => { this.setProgress(info); }
    );
    if (!res.ok) {
      this.endBusy();
      this.statusTip = res.message;
      this.getUIContext().getPromptAction().showToast({ message: res.message });
      return;
    }
    touchInstance(inst.id);
    this.cacheSynced = true;
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      this.setProgress({ phase: '启动游戏', detail: '正在拉起引擎进程…', percent: 100 });
      await ctx.startAbility({
        bundleName: ctx.abilityInfo.bundleName,
        abilityName: 'GameAbility',
        parameters: {
          instanceId: inst.id,
          windowMode: inst.windowMode,
          resWidth: inst.resWidth,
          resHeight: inst.resHeight,
          keepScreenOn: inst.keepScreenOn
        }
      });
      this.endBusy();
      this.statusTip = '已启动杀戮尖塔 2';
      this.refresh();
    } catch (e) {
      this.endBusy();
      hilog.error(DOMAIN, TAG, 'startAbility failed: %{public}s', JSON.stringify(e));
      this.statusTip = '启动失败';
      this.getUIContext().getPromptAction().showToast({ message: '启动失败，请检查日志' });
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
      return '流畅';
    }
    if (scale <= 0.85) {
      return '均衡';
    }
    if (scale <= 1.05) {
      return '原生';
    }
    return '超采';
  }

  private stepColor(st: StepStatus): string {
    if (st === 'done') {
      return OK;
    }
    if (st === 'error') {
      return ERR;
    }
    if (st === 'running') {
      return ACCENT;
    }
    return DIM;
  }

  private stepLabel(st: StepStatus): string {
    if (st === 'done') {
      return '完成';
    }
    if (st === 'error') {
      return '失败';
    }
    if (st === 'running') {
      return '进行中';
    }
    if (st === 'skipped') {
      return '跳过';
    }
    return '待安装';
  }

  @Builder
  m3Chip(label: string, fg: string, bg: string) {
    Text(label)
      .fontSize(11)
      .fontColor(fg)
      .fontWeight(FontWeight.Medium)
      .padding({ left: 8, right: 8, top: 3, bottom: 3 })
      .borderRadius(8)
      .backgroundColor(bg)
  }

  // Material Design 3 Top App Bar
  @Builder
  topAppBar() {
    Row() {
      Row({ space: 12 }) {
        Image($r('app.media.app_icon'))
          .width(34)
          .height(34)
          .borderRadius(10)
        Row({ space: 8 }) {
          Text('HSL')
            .fontSize(19)
            .fontColor(FG)
            .fontWeight(FontWeight.Bold)
          Text('杀戮尖塔 2')
            .fontSize(13)
            .fontColor(FG_SUB)
        }
        .alignItems(VerticalAlign.Center)
      }
      .layoutWeight(1)
      .alignItems(VerticalAlign.Center)

      Row({ space: 8 }) {
        // M3 Tonal Button: One-Click Install
        Button({ type: ButtonType.Capsule }) {
          Row({ space: 6 }) {
            Circle({ width: 7, height: 7 }).fill(TERTIARY)
            Text('一键安装')
              .fontSize(12)
              .fontColor(ON_TERTIARY_SOFT)
              .fontWeight(FontWeight.Medium)
          }
        }
        .height(36)
        .padding({ left: 16, right: 16 })
        .backgroundColor(TERTIARY_SOFT)
        .onClick(() => { this.openOneClickModal(); })

        // M3 Tonal Secondary Buttons
        Button({ type: ButtonType.Capsule }) {
          Row({ space: 6 }) {
            if (this.hasCrashLog) {
              Circle({ width: 6, height: 6 }).fill(ERR)
            }
            Text('日志').fontSize(12).fontColor(FG)
          }
        }
        .height(36)
        .padding({ left: 16, right: 16 })
        .backgroundColor(BTN_SEC)
        .onClick(() => { router.pushUrl({ url: 'pages/Logs' }); })

        Button('设置', { type: ButtonType.Capsule })
          .height(36)
          .padding({ left: 16, right: 16 })
          .fontSize(12)
          .fontColor(FG)
          .backgroundColor(BTN_SEC)
          .onClick(() => { router.pushUrl({ url: 'pages/Settings' }); })
      }
    }
    .width('100%')
    .height(60)
    .padding({ left: 20, right: 20 })
    .backgroundColor(BG_DOCK)
    .alignItems(VerticalAlign.Center)
  }

  // Left narrow column: Runtime + Game Package + One-Click card (M3 tonal surfaces)
  @Builder
  packagesColumn() {
    Column({ space: 14 }) {
      // Runtime M3 Card
      Column({ space: 10 }) {
        Row() {
          Text('运行时')
            .fontSize(15)
            .fontColor(FG)
            .fontWeight(FontWeight.Medium)
            .layoutWeight(1)

          Row({ space: 6 }) {
            Button('导入', { type: ButtonType.Capsule })
              .height(26)
              .fontSize(11)
              .fontColor(FG_SUB)
              .backgroundColor(BTN_SEC)
              .padding({ left: 10, right: 10 })
              .enabled(!this.busy)
              .onClick(() => { this.quickImportRuntimeZip(); })

            Button('管理', { type: ButtonType.Capsule })
              .height(26)
              .fontSize(11)
              .fontColor(ON_ACCENT_SOFT)
              .backgroundColor(ACCENT_SOFT)
              .padding({ left: 10, right: 10 })
              .onClick(() => { router.pushUrl({ url: 'pages/Runtime' }); })
          }
        }
        .width('100%')

        if (this.runtimePacks.length === 0) {
          Row({ space: 10 }) {
            Circle({ width: 8, height: 8 }).fill(ACCENT)
            Text('内置运行时')
              .fontSize(13)
              .fontColor(FG)
              .layoutWeight(1)
            this.m3Chip('默认', ON_ACCENT_SOFT, ACCENT_SOFT)
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 10, bottom: 10 })
          .borderRadius(14)
          .backgroundColor(BG_CARD_ALT)
        } else {
          Column({ space: 6 }) {
            ForEach(this.runtimePacks, (p: RuntimePack) => {
              Row({ space: 10 }) {
                Circle({ width: 8, height: 8 })
                  .fill(p.id === this.activeRuntime ? ACCENT : DIM)
                Column({ space: 2 }) {
                  Row({ space: 6 }) {
                    Text(p.id)
                      .fontSize(13)
                      .fontColor(p.id === this.activeRuntime ? ON_ACCENT_SOFT : FG)
                      .fontWeight(p.id === this.activeRuntime ? FontWeight.Medium : FontWeight.Normal)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                    Text('v' + p.version)
                      .fontSize(11)
                      .fontColor(p.id === this.activeRuntime ? ACCENT : DIM)
                  }
                  .width('100%')
                  Text(formatBytes(p.bytes))
                    .fontSize(11)
                    .fontColor(DIM)
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: 12, right: 12, top: 9, bottom: 9 })
              .borderRadius(14)
              .backgroundColor(p.id === this.activeRuntime ? ACCENT_SOFT : BG_CARD_ALT)
              .animation({ duration: 180, curve: Curve.FastOutSlowIn })
              .onClick(() => { this.chooseRuntime(p.id); })
            }, (p: RuntimePack) => p.id + '_' + p.installedAt.toString())
          }
          .width('100%')
        }
      }
      .width('100%')
      .padding(16)
      .borderRadius(20)
      .backgroundColor(BG_CARD)

      // Game Package M3 Card
      Column({ space: 10 }) {
        Row() {
          Text('游戏包')
            .fontSize(15)
            .fontColor(FG)
            .fontWeight(FontWeight.Medium)
            .layoutWeight(1)

          Row({ space: 6 }) {
            Button('导入', { type: ButtonType.Capsule })
              .height(26)
              .fontSize(11)
              .fontColor(ACCENT_TEXT)
              .fontWeight(FontWeight.Medium)
              .backgroundColor(ACCENT)
              .padding({ left: 10, right: 10 })
              .onClick(() => { router.pushUrl({ url: 'pages/Import' }); })

            Button('扫描', { type: ButtonType.Capsule })
              .height(26)
              .fontSize(11)
              .fontColor(FG_SUB)
              .backgroundColor(BTN_SEC)
              .padding({ left: 10, right: 10 })
              .enabled(!this.busy)
              .onClick(() => { this.scanDownload(); })
          }
        }
        .width('100%')

        if (this.versions.length === 0) {
          Column({ space: 4 }) {
            Text('未导入游戏包')
              .fontSize(13)
              .fontColor(WARN)
              .fontWeight(FontWeight.Medium)
            Text('拖入 .pck / .zip 或一键安装')
              .fontSize(11)
              .fontColor(FG_SUB)
          }
          .width('100%')
          .padding(12)
          .borderRadius(14)
          .backgroundColor(BG_CARD_ALT)
          .alignItems(HorizontalAlign.Start)
        } else {
          Scroll() {
            Column({ space: 6 }) {
              ForEach(this.versions, (v: VersionMeta) => {
                Row({ space: 10 }) {
                  Circle({ width: 8, height: 8 })
                    .fill(v.id === this.editVersionId ? ACCENT : DIM)
                  Column({ space: 2 }) {
                    Text(v.name)
                      .fontSize(13)
                      .fontColor(v.id === this.editVersionId ? ON_ACCENT_SOFT : FG)
                      .fontWeight(v.id === this.editVersionId ? FontWeight.Medium : FontWeight.Normal)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Row({ space: 6 }) {
                      Text(formatBytes(v.pckBytes))
                        .fontSize(11)
                        .fontColor(v.id === this.editVersionId ? FG_SUB : DIM)
                      if (!isVersionReady(v.id)) {
                        Text('缺失').fontSize(10).fontColor(ERR)
                      }
                    }
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                }
                .width('100%')
                .padding({ left: 12, right: 12, top: 9, bottom: 9 })
                .borderRadius(14)
                .backgroundColor(v.id === this.editVersionId ? ACCENT_SOFT : BG_CARD_ALT)
                .animation({ duration: 180, curve: Curve.FastOutSlowIn })
                .onClick(() => { this.chooseVersion(v.id); })
              }, (v: VersionMeta) => v.id + '_' + v.name + '_' + v.pckBytes.toString())
            }
            .width('100%')
          }
          .constraintSize({ maxHeight: 220 })
          .scrollBar(BarState.Off)
        }
      }
      .width('100%')
      .padding(16)
      .borderRadius(20)
      .backgroundColor(BG_CARD)

      // M3 Tertiary Container Quick Action Card
      Column({ space: 6 }) {
        Row() {
          Text('快速安装')
            .fontSize(13)
            .fontColor(ON_TERTIARY_SOFT)
            .fontWeight(FontWeight.Medium)
            .layoutWeight(1)
          Text('GitHub / CDN')
            .fontSize(11)
            .fontColor(TERTIARY)
        }
        .width('100%')
        Text('一键拉取最新运行时与 Diet 包，或直接拖拽文件到窗口。')
          .fontSize(11)
          .fontColor(FG_SUB)
          .lineHeight(17)
      }
      .width('100%')
      .padding(14)
      .borderRadius(20)
      .backgroundColor(TERTIARY_SOFT)
      .onClick(() => { this.openOneClickModal(); })
    }
    .width(268)
    .height('100%')
    .alignItems(HorizontalAlign.Start)
  }

  // Middle vertical column: Display, Resolution, Render Scale, Network, Console
  @Builder
  configColumn() {
    Column({ space: 14 }) {
      Text('启动配置')
        .fontSize(16)
        .fontColor(FG)
        .fontWeight(FontWeight.Medium)
        .width('100%')

      Scroll() {
        Column({ space: 12 }) {
          // 1. Window Mode & Resolution
          Column({ space: 12 }) {
            Row() {
              Text('显示模式')
                .fontSize(13)
                .fontColor(FG)
                .fontWeight(FontWeight.Medium)
                .layoutWeight(1)
              Text(this.windowModeLabel(this.editWindowMode))
                .fontSize(12)
                .fontColor(ACCENT)
            }
            .width('100%')

            // M3 Segmented Button
            Row({ space: 4 }) {
              ForEach(WINDOW_MODES, (opt: SegmentedOption) => {
                Button(opt.label, { type: ButtonType.Capsule })
                  .height(32)
                  .fontSize(12)
                  .fontWeight(this.editWindowMode === opt.id ? FontWeight.Medium : FontWeight.Normal)
                  .layoutWeight(1)
                  .backgroundColor(this.editWindowMode === opt.id ? ACCENT_SOFT : Color.Transparent)
                  .fontColor(this.editWindowMode === opt.id ? ON_ACCENT_SOFT : FG_SUB)
                  .animation({ duration: 160, curve: Curve.FastOutSlowIn })
                  .onClick(() => {
                    this.editWindowMode = opt.id;
                    this.saveEdits('显示模式 ' + opt.label);
                  })
              }, (opt: SegmentedOption) => opt.id)
            }
            .width('100%')
            .padding(3)
            .borderRadius(20)
            .backgroundColor(BG_INPUT)

            // Resolution presets
            Row() {
              Text('分辨率')
                .fontSize(13)
                .fontColor(FG)
                .fontWeight(FontWeight.Medium)
                .layoutWeight(1)
              Text(this.currentResolutionSummary())
                .fontSize(12)
                .fontColor(ACCENT)
            }
            .width('100%')

            Row({ space: 6 }) {
              ForEach(RES_PRESETS, (preset: ResolutionPreset) => {
                Button(preset.label, { type: ButtonType.Normal })
                  .height(30)
                  .fontSize(11)
                  .layoutWeight(1)
                  .borderRadius(10)
                  .backgroundColor(this.editResWidth === preset.width && this.editResHeight === preset.height
                    ? ACCENT_SOFT : BG_INPUT)
                  .fontColor(this.editResWidth === preset.width && this.editResHeight === preset.height
                    ? ON_ACCENT_SOFT : FG_SUB)
                  .animation({ duration: 160, curve: Curve.FastOutSlowIn })
                  .onClick(() => { this.applyResPreset(preset); })
              }, (preset: ResolutionPreset) => preset.id)
            }
            .width('100%')

            // Custom width x height inputs (useful in windowed / borderless mode)
            if (this.editWindowMode !== 'fullscreen') {
              Row({ space: 8 }) {
                TextInput({ text: this.editResWText, placeholder: '宽 (如 1600)' })
                  .layoutWeight(1)
                  .height(34)
                  .fontSize(12)
                  .fontColor(FG)
                  .placeholderColor(DIM)
                  .backgroundColor(BG_INPUT)
                  .borderRadius(10)
                  .type(InputType.Number)
                  .onChange((v: string) => {
                    this.editResWText = v;
                    this.applyCustomResolution();
                  })
                Text('×').fontSize(13).fontColor(DIM)
                TextInput({ text: this.editResHText, placeholder: '高 (如 900)' })
                  .layoutWeight(1)
                  .height(34)
                  .fontSize(12)
                  .fontColor(FG)
                  .placeholderColor(DIM)
                  .backgroundColor(BG_INPUT)
                  .borderRadius(10)
                  .type(InputType.Number)
                  .onChange((v: string) => {
                    this.editResHText = v;
                    this.applyCustomResolution();
                  })
              }
              .width('100%')
            }
          }
          .width('100%')
          .padding(14)
          .borderRadius(16)
          .backgroundColor(BG_CARD_ALT)

          // 2. Render Scale
          Column({ space: 10 }) {
            Row() {
              Text('渲染倍率')
                .fontSize(13)
                .fontColor(FG)
                .fontWeight(FontWeight.Medium)
                .layoutWeight(1)
              Row({ space: 6 }) {
                Text(this.editScale.toFixed(2) + 'x')
                  .fontSize(14)
                  .fontColor(ACCENT)
                  .fontWeight(FontWeight.Bold)
                this.m3Chip(this.scaleHint(this.editScale), ON_ACCENT_SOFT, ACCENT_SOFT)
              }
              .alignItems(VerticalAlign.Center)
            }
            .width('100%')

            Slider({ value: this.editScale, min: 0.25, max: 1.5, step: 0.05 })
              .width('100%')
              .selectedColor(ACCENT)
              .trackColor(BG_TRACK)
              .onChange((v: number) => {
                this.editScale = v;
                this.saveEdits();
              })

            Row({ space: 6 }) {
              ForEach(SCALE_PRESETS, (preset: number) => {
                Button(preset.toFixed(2) + 'x', { type: ButtonType.Normal })
                  .height(28)
                  .fontSize(11)
                  .layoutWeight(1)
                  .borderRadius(10)
                  .backgroundColor(Math.abs(this.editScale - preset) < 0.01 ? ACCENT_SOFT : BG_INPUT)
                  .fontColor(Math.abs(this.editScale - preset) < 0.01 ? ON_ACCENT_SOFT : FG_SUB)
                  .animation({ duration: 160, curve: Curve.FastOutSlowIn })
                  .onClick(() => {
                    this.editScale = preset;
                    this.saveEdits('渲染倍率 ' + preset.toFixed(2) + 'x');
                  })
              }, (preset: number) => preset.toString())
            }
            .width('100%')
          }
          .width('100%')
          .padding(14)
          .borderRadius(16)
          .backgroundColor(BG_CARD_ALT)

          // 3. Multiplayer Relay
          Column({ space: 8 }) {
            Row() {
              Text('联机中继')
                .fontSize(13)
                .fontColor(FG)
                .fontWeight(FontWeight.Medium)
                .layoutWeight(1)
              if (this.editMpHost.length > 0) {
                Text('清空')
                  .fontSize(11)
                  .fontColor(ACCENT)
                  .onClick(() => {
                    this.editMpHost = '';
                    this.saveEdits('已清空联机地址');
                  })
              }
            }
            .width('100%')

            TextInput({ text: this.editMpHost, placeholder: '可选，如 192.168.1.10:33772' })
              .height(38)
              .backgroundColor(BG_INPUT)
              .fontColor(FG)
              .placeholderColor(DIM)
              .fontSize(12)
              .borderRadius(12)
              .onChange((v: string) => {
                this.editMpHost = v;
                this.saveEdits();
              })
          }
          .width('100%')
          .padding(14)
          .borderRadius(16)
          .backgroundColor(BG_CARD_ALT)
          .alignItems(HorizontalAlign.Start)

          // 4. Toggles & Cache grouped cleanly
          Column({ space: 12 }) {
            Row() {
              Column({ space: 2 }) {
                Text('保持屏幕常亮')
                  .fontSize(13)
                  .fontColor(FG)
                  .fontWeight(FontWeight.Medium)
                Text('游戏运行时阻止息屏')
                  .fontSize(11)
                  .fontColor(DIM)
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Toggle({ type: ToggleType.Switch, isOn: this.editKeepScreenOn })
                .selectedColor(ACCENT)
                .onChange((on: boolean) => {
                  this.editKeepScreenOn = on;
                  this.saveEdits(on ? '已开启屏幕常亮' : '已关闭屏幕常亮');
                })
            }
            .width('100%')

            Divider().color(BORDER).strokeWidth(1)

            Row() {
              Column({ space: 2 }) {
                Text('开发者控制台')
                  .fontSize(13)
                  .fontColor(FG)
                  .fontWeight(FontWeight.Medium)
                Text(this.consoleFileCount > 0 ? '游戏内按 ~ 呼出' : '首次进入游戏后生效')
                  .fontSize(11)
                  .fontColor(DIM)
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Toggle({ type: ToggleType.Switch, isOn: this.editConsole })
                .selectedColor(ACCENT)
                .onChange((on: boolean) => {
                  this.editConsole = on;
                  this.saveEdits(on ? '已开启控制台' : '已关闭控制台');
                })
            }
            .width('100%')

            Divider().color(BORDER).strokeWidth(1)

            Row() {
              Column({ space: 2 }) {
                Text('运行缓存')
                  .fontSize(13)
                  .fontColor(FG)
                  .fontWeight(FontWeight.Medium)
                Text(this.cacheSynced
                  ? '已同步就绪'
                  : (isVersionReady(this.editVersionId) ? '启动时自动同步' : '等待游戏包'))
                  .fontSize(11)
                  .fontColor(this.cacheSynced ? OK : DIM)
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              if (isVersionReady(this.editVersionId) && !this.cacheSynced) {
                Button('预同步', { type: ButtonType.Capsule })
                  .height(28)
                  .fontSize(11)
                  .fontColor(ON_ACCENT_SOFT)
                  .backgroundColor(ACCENT_SOFT)
                  .padding({ left: 12, right: 12 })
                  .enabled(!this.busy)
                  .onClick(() => { this.syncCacheNow(); })
              } else {
                this.m3Chip(
                  this.cacheSynced ? '就绪' : '待定',
                  this.cacheSynced ? OK : DIM,
                  this.cacheSynced ? OK_SOFT : BG_INPUT
                )
              }
            }
            .width('100%')
          }
          .width('100%')
          .padding(14)
          .borderRadius(16)
          .backgroundColor(BG_CARD_ALT)
        }
        .width('100%')
        .padding({ bottom: 4 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
    }
    .width(336)
    .height('100%')
    .padding(16)
    .borderRadius(20)
    .backgroundColor(BG_CARD)
    .alignItems(HorizontalAlign.Start)
  }

  // Right dedicated column: Mods
  @Builder
  modsColumn() {
    Column({ space: 12 }) {
      Row() {
        Row({ space: 8 }) {
          Text('Mod')
            .fontSize(16)
            .fontColor(FG)
            .fontWeight(FontWeight.Medium)
          this.m3Chip(
            this.enabledModCount().toString() + ' / ' + this.modEntries.length.toString(),
            this.enabledModCount() > 0 ? ON_ACCENT_SOFT : DIM,
            this.enabledModCount() > 0 ? ACCENT_SOFT : BG_CARD_ALT
          )
        }
        .alignItems(VerticalAlign.Center)
        .layoutWeight(1)

        Row({ space: 6 }) {
          Button('+ 文件', { type: ButtonType.Capsule })
            .height(30)
            .fontSize(12)
            .fontColor(FG)
            .backgroundColor(BTN_SEC)
            .padding({ left: 12, right: 12 })
            .onClick(() => { this.pickAndAddMods(); })

          Button('+ 文件夹', { type: ButtonType.Capsule })
            .height(30)
            .fontSize(12)
            .fontColor(FG)
            .backgroundColor(BTN_SEC)
            .padding({ left: 12, right: 12 })
            .onClick(() => { this.pickAndAddModFolder(); })
        }
      }
      .width('100%')

      if (this.modEntries.length === 0) {
        Column({ space: 8 }) {
          Text('暂无 Mod')
            .fontSize(14)
            .fontColor(FG_SUB)
            .fontWeight(FontWeight.Medium)
          Text('拖入 .pck / 文件夹，或点击右上角添加')
            .fontSize(12)
            .fontColor(DIM)
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .borderRadius(16)
        .backgroundColor(BG_INPUT)
        .border({ width: 1, color: BORDER_SOFT, style: BorderStyle.Dashed })
      } else {
        Scroll() {
          Column({ space: 8 }) {
            ForEach(this.modEntries, (m: ModEntry) => {
              Row({ space: 10 }) {
                Column({ space: 4 }) {
                  Row({ space: 6 }) {
                    Text(m.displayName)
                      .fontSize(13)
                      .fontColor(m.enabled ? FG : FG_SUB)
                      .fontWeight(FontWeight.Medium)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .constraintSize({ maxWidth: 200 })

                    if (m.version.length > 0) {
                      this.m3Chip('v' + m.version, FG_SUB, BG_CARD)
                    }
                    if (m.kind === 'dll') {
                      this.m3Chip('DLL 不支持', ERR, ERR_SOFT)
                    } else if (m.kind === 'autoload') {
                      this.m3Chip('脚本', OK, OK_SOFT)
                    } else if (m.ext === 'pck') {
                      this.m3Chip(
                        m.hasManifest ? '资源' : '缺清单',
                        m.hasManifest ? INFO : WARN,
                        m.hasManifest ? INFO_SOFT : WARN_SOFT
                      )
                    }
                  }
                  .alignItems(VerticalAlign.Center)

                  Text(m.fileName + ' · ' + formatBytes(m.bytes))
                    .fontSize(11)
                    .fontColor(DIM)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)

                Row({ space: 8 }) {
                  Button('×', { type: ButtonType.Circle })
                    .width(28)
                    .height(28)
                    .fontSize(14)
                    .fontColor(ERR)
                    .backgroundColor(ERR_SOFT)
                    .onClick(() => { this.removeMod(m.fileName); })

                  Toggle({ type: ToggleType.Switch, isOn: m.enabled })
                    .selectedColor(ACCENT)
                    .onChange((on: boolean) => { this.toggleMod(m.fileName, on); })
                }
                .alignItems(VerticalAlign.Center)
              }
              .width('100%')
              .padding({ left: 14, right: 14, top: 11, bottom: 11 })
              .borderRadius(16)
              .backgroundColor(m.enabled ? BG_CARD_ALT : BG_INPUT)
              .animation({ duration: 180, curve: Curve.FastOutSlowIn })
            }, (m: ModEntry) => m.fileName + '_' + (m.enabled ? '1' : '0') + '_' + (m.hasManifest ? 'j' : 'n'))
          }
          .width('100%')
          .padding({ bottom: 4 })
        }
        .layoutWeight(1)
        .scrollBar(BarState.Auto)
      }
    }
    .layoutWeight(1)
    .height('100%')
    .padding(16)
    .borderRadius(20)
    .backgroundColor(BG_CARD)
    .alignItems(HorizontalAlign.Start)
  }

  // Material Design 3 Bottom Dock with Progress Preview + Extended FAB
  @Builder
  launchDock() {
    Row({ space: 16 }) {
      if (this.busy) {
        Column({ space: 6 }) {
          Row({ space: 8 }) {
            LoadingProgress()
              .width(16)
              .height(16)
              .color(ACCENT)
            Text(this.progressPhase.length > 0 ? this.progressPhase : '处理中')
              .fontSize(13)
              .fontColor(ACCENT)
              .fontWeight(FontWeight.Medium)
            if (this.progressStepText.length > 0) {
              this.m3Chip(this.progressStepText, ON_ACCENT_SOFT, ACCENT_SOFT)
            }
            Text(this.progressDetail)
              .fontSize(12)
              .fontColor(FG_SUB)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
            if (this.progressPercent >= 0) {
              Text(this.progressPercent.toString() + '%')
                .fontSize(12)
                .fontColor(ACCENT)
                .fontWeight(FontWeight.Medium)
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Progress({
            value: this.progressPercent >= 0 ? this.progressPercent : 35,
            total: 100,
            type: ProgressType.Linear
          })
            .width('100%')
            .height(5)
            .color(ACCENT)
            .backgroundColor(BG_TRACK)
            .style({ strokeWidth: 5, enableSmoothEffect: true })
        }
        .layoutWeight(1)
        .transition(
          TransitionEffect.OPACITY
            .combine(TransitionEffect.translate({ y: 6 }))
            .animation({ duration: 200, curve: Curve.FastOutSlowIn })
        )
      } else {
        Row({ space: 12 }) {
          Circle({ width: 9, height: 9 })
            .fill(isVersionReady(this.editVersionId) ? OK : WARN)

          Column({ space: 2 }) {
            Text(this.statusTip.length > 0
              ? this.statusTip
              : (isVersionReady(this.editVersionId) ? '准备就绪' : '请导入或一键安装游戏包'))
              .fontSize(13)
              .fontColor(FG)
              .fontWeight(FontWeight.Medium)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })

            Text((this.activeRuntimePack() !== undefined ? this.activeRuntimePack()!.id : '内置运行时') +
              ' · ' +
              (this.selectedVersionMeta() !== undefined ? this.selectedVersionMeta()!.name : '未选择游戏包') +
              ' · ' + this.windowModeLabel(this.editWindowMode) +
              (this.editResWidth > 0 ? (' ' + this.currentResolutionSummary()) : '') +
              ' · ' + this.editScale.toFixed(2) + 'x' +
              (this.enabledModCount() > 0 ? (' · ' + this.enabledModCount().toString() + ' Mod') : ''))
              .fontSize(11)
              .fontColor(DIM)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)
      }

      // M3 Extended FAB: Launch Game
      Button({ type: ButtonType.Normal }) {
        Row({ space: 8 }) {
          if (this.busy) {
            LoadingProgress()
              .width(18)
              .height(18)
              .color(DIM)
          }
          Text(this.busy ? '准备中…' : '启动游戏')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(isVersionReady(this.editVersionId) && !this.busy ? ACCENT_TEXT : DIM)
        }
      }
      .height(48)
      .borderRadius(16)
      .padding({ left: 28, right: 28 })
      .backgroundColor(isVersionReady(this.editVersionId) && !this.busy ? ACCENT : BG_TRACK)
      .shadow(isVersionReady(this.editVersionId) && !this.busy
        ? { radius: 14, color: '#38000000', offsetX: 0, offsetY: 4 }
        : { radius: 0, color: Color.Transparent })
      .scale({ x: this.launchPressed ? 0.96 : 1.0, y: this.launchPressed ? 0.96 : 1.0 })
      .animation({ duration: 140, curve: Curve.FastOutSlowIn })
      .enabled(isVersionReady(this.editVersionId) && !this.busy)
      .onTouch((e: TouchEvent) => {
        if (e.type === TouchType.Down) {
          this.launchPressed = true;
        } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
          this.launchPressed = false;
        }
      })
      .onClick(() => { this.launchGame(); })
    }
    .width('100%')
    .height(76)
    .padding({ left: 20, right: 20 })
    .backgroundColor(BG_DOCK)
    .alignItems(VerticalAlign.Center)
  }

  // Animated drag-and-drop overlay
  @Builder
  dropOverlay() {
    Column({ space: 10 }) {
      Column({ space: 8 }) {
        Text('松开以导入文件')
          .fontSize(20)
          .fontColor(ACCENT)
          .fontWeight(FontWeight.Medium)
        Text('支持游戏包 (.pck / .zip / 文件夹)、运行时包 (.zip) 及 Mod')
          .fontSize(13)
          .fontColor(FG_SUB)
      }
      .padding({ left: 42, right: 42, top: 32, bottom: 32 })
      .borderRadius(28)
      .backgroundColor(BG_CARD)
      .border({ width: 2, color: ACCENT, style: BorderStyle.Dashed })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(BG_OVERLAY)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .hitTestBehavior(HitTestMode.None)
    .transition(
      TransitionEffect.OPACITY
        .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }))
        .animation({ duration: 180, curve: Curve.FastOutSlowIn })
    )
  }

  // M3 Dialog: One-Click Install
  @Builder
  oneClickStepRow(title: string, note: string, checked: boolean, status: StepStatus, onToggle: (on: boolean) => void) {
    Row({ space: 12 }) {
      if (status === 'running') {
        LoadingProgress()
          .width(18)
          .height(18)
          .color(ACCENT)
      } else {
        Circle({ width: 10, height: 10 })
          .fill(this.stepColor(status))
      }

      Column({ space: 2 }) {
        Row({ space: 8 }) {
          Text(title)
            .fontSize(13)
            .fontColor(FG)
            .fontWeight(FontWeight.Medium)
          this.m3Chip(
            this.stepLabel(status),
            this.stepColor(status),
            status === 'done' ? OK_SOFT : (status === 'error' ? ERR_SOFT : BG_CARD)
          )
        }
        Text(note)
          .fontSize(11)
          .fontColor(DIM)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Toggle({ type: ToggleType.Switch, isOn: checked })
        .selectedColor(ACCENT)
        .enabled(!this.ocRunning)
        .onChange((on: boolean) => { onToggle(on); })
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(BG_CARD_ALT)
    .border({ width: status === 'running' ? 1 : 0, color: BORDER_HI })
    .animation({ duration: 180, curve: Curve.FastOutSlowIn })
  }

  @Builder
  oneClickModal() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(BG_OVERLAY)
        .onClick(() => {
          if (!this.ocRunning) {
            this.showOneClick = false;
          }
        })

      Column({ space: 16 }) {
        Row() {
          Column({ space: 3 }) {
            Text('一键安装')
              .fontSize(20)
              .fontColor(FG)
              .fontWeight(FontWeight.Medium)
            Text('从 GitHub 或 CDN 获取最新运行时与 Diet 精简包')
              .fontSize(12)
              .fontColor(FG_SUB)
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          if (!this.ocRunning) {
            Button('×', { type: ButtonType.Circle })
              .width(32)
              .height(32)
              .fontSize(16)
              .fontColor(FG_SUB)
              .backgroundColor(BTN_SEC)
              .onClick(() => { this.showOneClick = false; })
          }
        }
        .width('100%')

        // M3 Segmented Source Selector
        Row({ space: 4 }) {
          ForEach(SOURCE_OPTIONS, (opt: SegmentedOption) => {
            Button(opt.label, { type: ButtonType.Capsule })
              .height(32)
              .fontSize(12)
              .layoutWeight(1)
              .backgroundColor(this.ocSourceMode === opt.id ? ACCENT_SOFT : Color.Transparent)
              .fontColor(this.ocSourceMode === opt.id ? ON_ACCENT_SOFT : FG_SUB)
              .enabled(!this.ocRunning)
              .animation({ duration: 160, curve: Curve.FastOutSlowIn })
              .onClick(() => {
                this.ocSourceMode = opt.id;
                this.saveOneClickPrefs();
              })
          }, (opt: SegmentedOption) => opt.id)
        }
        .width('100%')
        .padding(3)
        .borderRadius(20)
        .backgroundColor(BG_INPUT)

        if (this.ocSourceMode === 'custom') {
          Column({ space: 8 }) {
            TextInput({ text: this.ocCustomRuntimeUrl, placeholder: '运行时 .zip 链接（https://…）' })
              .height(38)
              .fontSize(12)
              .fontColor(FG)
              .placeholderColor(DIM)
              .backgroundColor(BG_INPUT)
              .borderRadius(12)
              .enabled(!this.ocRunning)
              .onChange((v: string) => { this.ocCustomRuntimeUrl = v; })

            TextInput({ text: this.ocCustomDietUrl, placeholder: 'Diet 包 .zip 或 .pck 链接（https://…）' })
              .height(38)
              .fontSize(12)
              .fontColor(FG)
              .placeholderColor(DIM)
              .backgroundColor(BG_INPUT)
              .borderRadius(12)
              .enabled(!this.ocRunning)
              .onChange((v: string) => { this.ocCustomDietUrl = v; })
          }
          .width('100%')
        }

        Column({ space: 8 }) {
          this.oneClickStepRow(
            '最新运行时包',
            this.ocRuntimeNote,
            this.ocInstallRuntime,
            this.ocRuntimeStatus,
            (on: boolean) => { this.ocInstallRuntime = on; }
          )
          this.oneClickStepRow(
            'Diet 精简游戏包',
            this.ocDietNote,
            this.ocInstallDiet,
            this.ocDietStatus,
            (on: boolean) => { this.ocInstallDiet = on; }
          )
        }
        .width('100%')

        if (this.ocRunning) {
          Column({ space: 6 }) {
            Row() {
              Text(this.progressPhase)
                .fontSize(12)
                .fontColor(ACCENT)
                .fontWeight(FontWeight.Medium)
              Blank()
              Text(this.progressPercent >= 0 ? (this.progressPercent.toString() + '%') : '处理中…')
                .fontSize(12)
                .fontColor(FG_SUB)
            }
            .width('100%')

            Progress({
              value: this.progressPercent >= 0 ? this.progressPercent : 35,
              total: 100,
              type: ProgressType.Linear
            })
              .width('100%')
              .height(6)
              .color(ACCENT)
              .backgroundColor(BG_TRACK)
              .style({ strokeWidth: 6, enableSmoothEffect: true })

            Text(this.progressDetail)
              .fontSize(11)
              .fontColor(DIM)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%')
          .padding(14)
          .borderRadius(14)
          .backgroundColor(BG_INPUT)
        } else if (this.ocMessage.length > 0) {
          Text(this.ocMessage)
            .fontSize(12)
            .fontColor(this.ocRuntimeStatus === 'error' || this.ocDietStatus === 'error' ? ERR : OK)
            .width('100%')
            .padding(12)
            .borderRadius(12)
            .backgroundColor(BG_INPUT)
        }

        Row({ space: 10 }) {
          if (this.ocRunning) {
            Button('取消下载', { type: ButtonType.Capsule })
              .height(40)
              .fontSize(13)
              .fontColor(ERR)
              .backgroundColor(ERR_SOFT)
              .layoutWeight(1)
              .onClick(() => { this.cancelActiveDownload(); })
          } else {
            Button('关闭', { type: ButtonType.Capsule })
              .height(40)
              .fontSize(13)
              .fontColor(FG_SUB)
              .backgroundColor(BTN_SEC)
              .width(100)
              .onClick(() => { this.showOneClick = false; })

            Button('开始安装', { type: ButtonType.Capsule })
              .height(40)
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.ocInstallRuntime || this.ocInstallDiet ? ACCENT_TEXT : DIM)
              .backgroundColor(this.ocInstallRuntime || this.ocInstallDiet ? ACCENT : BG_TRACK)
              .layoutWeight(1)
              .enabled(this.ocInstallRuntime || this.ocInstallDiet)
              .onClick(() => { this.startOneClick(); })
          }
        }
        .width('100%')
      }
      .width(480)
      .padding(24)
      .borderRadius(28)
      .backgroundColor(BG_CARD)
      .shadow({ radius: 32, color: '#80000000', offsetX: 0, offsetY: 12 })
      .transition(
        TransitionEffect.OPACITY
          .combine(TransitionEffect.scale({ x: 0.94, y: 0.94 }))
          .animation({ duration: 200, curve: Curve.FastOutSlowIn })
      )
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.Center)
  }

  build() {
    Stack() {
      Column() {
        this.topAppBar()

        Row({ space: 14 }) {
          this.packagesColumn()
          this.configColumn()
          this.modsColumn()
        }
        .width('100%')
        .layoutWeight(1)
        .padding(16)
        .alignItems(VerticalAlign.Top)

        this.launchDock()
      }
      .width('100%')
      .height('100%')
      .backgroundColor(BG_ROOT)

      if (this.isDraggingOver) {
        this.dropOverlay()
      }

      if (this.showOneClick) {
        this.oneClickModal()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(BG_ROOT)
    .allowDrop([
      uniformTypeDescriptor.UniformDataType.FILE_URI,
      uniformTypeDescriptor.UniformDataType.FILE,
      uniformTypeDescriptor.UniformDataType.FOLDER,
      uniformTypeDescriptor.UniformDataType.ZIP_ARCHIVE,
      uniformTypeDescriptor.UniformDataType.PLAIN_TEXT
    ])
    .onDragEnter((event: DragEvent) => {
      this.isDraggingOver = true;
      try {
        event.setResult(DragResult.DRAG_SUCCESSFUL);
      } catch (e) {
      }
    })
    .onDragMove((event: DragEvent) => {
      if (!this.isDraggingOver) {
        this.isDraggingOver = true;
      }
      try {
        event.setResult(DragResult.DRAG_SUCCESSFUL);
      } catch (e) {
      }
    })
    .onDragLeave(() => {
      this.isDraggingOver = false;
    })
    .onDrop((event: DragEvent) => {
      this.handleDrop(event);
    })
  }
}
