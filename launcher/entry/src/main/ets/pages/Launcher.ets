import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { picker, fileUri, fileIo as fs } from '@kit.CoreFileKit';
import { router } from '@kit.ArkUI';
import {
  RuntimeChannel, RuntimeImportResult, LaunchTarget, RuntimeCompatibility, GameEngineKind,
  detectAll, importRuntimePackage, resolveLaunchTarget, checkRuntimeCompatibility,
  channelLabel, channelShortLabel, findBestCompatibleRuntime, CORECLR_CHANNEL
} from '../common/Runtimes';
import { importModsInto, ModImportResult, DetectedMod } from '../common/ModImport';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { uniformTypeDescriptor } from '@kit.ArkData';
import {
  activeRuntimeId, findRuntimePack, listRuntimePacks,
  RuntimePack, DownloadCancelToken
} from '../common/Runtime';
import {
  getDeviceBadgeLabel, isPublic, initStorage, storageRoot, checkWritableCodeMemoryPermission
} from '../common/GameStorage';
import {
  InstanceMeta, VersionMeta, ModEntry, LauncherSettings,
  storeInit, listInstances, listVersions, findVersion, findInstance,
  saveInstance, createInstance, touchInstance, prepareLaunch,
  listInstanceMods, setModEnabled, setAllModsEnabled, moveModOrder,
  deleteModEntry, ensureInstanceDirs,
  isDownloadPermissionGranted, ensureDownloadPermission,
  isVersionReady, isInstanceCacheSynced, filesDir,
  ensureVersionTextureFormat, textureFormatHint, globalUserDataDir,
  instanceDir, inboxDir, instanceModsDir, modsOffDirFor, publicPckSize,
  resolveLogFile, loadLauncherSettings, saveLauncherSettings, BUILTIN_MOD_KEYS,
  userFileMtime, writeUserFile, removeUserFile, clearWarmupCaches,
  resolveInstanceEngineKind, gameEngineLabel
} from '../common/Store';
import { settingsFiles } from '../common/Console';
import { LanInbox } from '../common/LanInbox';
import { extractDropUris, importDropped } from '../common/DropImport';
import {
  StepStatus, OneClickProgress, OneClickResult, runOneClickInstall,
  DEFAULT_RUNTIME_CORECLR_ASSET, DEFAULT_DIET_ASSET
} from '../common/OneClickInstall';
import {
  ThemePalette, RadiusTokens, resolveThemePalette, getRadiusTokens,
  ProgressInfo, formatBytes, formatDateTime
} from '../common/Theme';
import { QuarkBackupButton, QuarkBackupModal } from '../common/QuarkBackup';

const DOMAIN: number = 0x3300;
const TAG: string = 'HSLLauncher';
// One background tick per second. Every probe in pollExternalState() re-uses
// the helper refresh() already calls, and only published @State values that
// really changed, so an idle window does not re-render at all.
const POLL_INTERVAL_MS: number = 1000;
const SCALE_PRESETS: number[] = [0.5, 0.75, 1.0, 1.25];

interface SegmentedOption {
  id: string;
  label: string;
}

interface ResolutionOption {
  label: string;
  width: number;
  height: number;
  custom: boolean;
}

interface MascotMoodInfo {
  img: Resource;
  tag: string;
  line: string;
  tone: string; // 'normal' | 'accent' | 'ok' | 'warn' | 'err'
}

const MASCOT_IDLE_MS: number = 45000;

const WINDOW_MODES: SegmentedOption[] = [
  { id: 'fullscreen', label: '全屏' },
  { id: 'windowed', label: '窗口化' },
  { id: 'borderless', label: '无边框' }
];

// StS2 downgrades FastModeType.Instant to Fast at startup in a release build
// (NGame.Init, NGame.cs:461) and its settings UI only offers Normal/Fast, so
// "瞬间" is restored at runtime by the HslFastMode mod when the launcher writes
// user://hsl_fast_instant.on.
const FAST_MODES: SegmentedOption[] = [
  { id: 'normal', label: '正常' },
  { id: 'fast', label: '快速' },
  { id: 'instant', label: '瞬间' }
];

// Three presets only: "simple" is the union of the old light+minimal tuning,
// "none" also removes particles at the pipeline level (engine switch), so no
// particle shader is ever compiled.
const PARTICLE_MODES: SegmentedOption[] = [
  { id: 'full', label: '完全' },
  { id: 'simple', label: '精简' },
  { id: 'none', label: '无' }
];

const RES_OPTIONS: ResolutionOption[] = [
  { label: '跟随窗口', width: 0, height: 0, custom: false },
  { label: '1280 × 720 (HD)', width: 1280, height: 720, custom: false },
  { label: '1600 × 900', width: 1600, height: 900, custom: false },
  { label: '1920 × 1080 (FHD)', width: 1920, height: 1080, custom: false },
  { label: '2560 × 1440 (2K)', width: 2560, height: 1440, custom: false },
  { label: '自定义分辨率', width: -1, height: -1, custom: true }
];

const RES_SELECT_ITEMS: SelectOption[] = [
  { value: '跟随窗口' },
  { value: '1280 × 720 (HD)' },
  { value: '1600 × 900' },
  { value: '1920 × 1080 (FHD)' },
  { value: '2560 × 1440 (2K)' },
  { value: '自定义分辨率' }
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
  @StorageProp('hslDownloadPermGranted') @Watch('onStoragePermChanged') downloadPermGranted: boolean = false;
  @StorageProp('hslStorageTick') @Watch('onExternalUpdate') storageTick: number = 0;
  @StorageProp('hslInboxTick') @Watch('onExternalUpdate') inboxTick: number = 0;
  @StorageProp('hslThemeTick') @Watch('onExternalUpdate') themeTick: number = 0;
  @StorageProp('hslSystemColorMode') @Watch('onExternalUpdate') systemColorMode: number =
    ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;

  @State theme: ThemePalette = resolveThemePalette('crimson', ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
  @State radius: RadiusTokens = getRadiusTokens('sharp');
  @State animOn: boolean = true;

  @State versions: VersionMeta[] = [];
  @State runtimePacks: RuntimePack[] = [];
  @State channels: RuntimeChannel[] = [];
  @State activeRuntime: string = '';

  @State profileId: string = '';
  @State editVersionId: string = '';
  @State editScale: number = 0.75;
  @State editWindowMode: string = 'fullscreen';
  @State editParticleDensity: string = 'none';
  @State editPerfTuning: boolean = true;
  @State editProbe: boolean = false;
  @State editFastMode: string = 'normal';
  @State editResWidth: number = 0;
  @State editResHeight: number = 0;
  @State editResIndex: number = 0;
  @State editResCustom: boolean = false;
  @State editResWText: string = '';
  @State editResHText: string = '';
  @State editKeepScreenOn: boolean = true;
  @State editMpHost: string = '';
  @State editConsole: boolean = false;
  @State editRuntimeChannel: string = '';
  @State modEntries: ModEntry[] = [];
  @State modEnabledCount: number = 0;
  @State modTotalCount: number = 0;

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
  @State mascotTempMood: string = '';
  @State mascotSleepy: boolean = false;
  @State mascotTapCount: number = 0;
  @State mascotHovered: boolean = false;
  @State quickInstallHovered: boolean = false;
  @State compactLayout: boolean = deviceInfo.deviceType === 'phone';
  @State compactWidth: boolean = deviceInfo.deviceType === 'phone';
  @State winW: number = 0;
  @State winH: number = 0;
  @State compactTab: number = 0;
  @State jitPermOk: boolean = true;
  @State jitBannerDismissed: boolean = false;
  @State settings: LauncherSettings = loadLauncherSettings();

  // One-click install dialog state
  @State showOneClick: boolean = false;
  @State showQuarkBackup: boolean = false;
  @State ocInstallRuntime: boolean = true;
  @State ocInstallDiet: boolean = true;
  @State ocSourceMode: string = 'auto';
  @State ocMirrorUrl: string = '';
  @State ocCustomRuntimeUrl: string = '';
  @State ocCustomDietUrl: string = '';
  @State ocRunning: boolean = false;
  @State ocRuntimeStatus: StepStatus = 'idle';
  @State ocDietStatus: StepStatus = 'idle';
  @State ocRuntimeNote: string = DEFAULT_RUNTIME_CORECLR_ASSET;
  @State ocDietNote: string = DEFAULT_DIET_ASSET;
  @State ocMessage: string = '';

  private ready: boolean = false;
  private hostCtx: common.UIAbilityContext | undefined = undefined;
  private cancelToken: DownloadCancelToken | undefined = undefined;

  // Auto refresh bookkeeping. `refreshTimerId === -1` means "stopped".
  private refreshTimerId: number = -1;
  private pageVisible: boolean = false;
  private polling: boolean = false;
  // Last published snapshot per list. A tick that computes the same key writes
  // nothing, which is what keeps ForEach rows (and their scroll offset and
  // switch state) alive.
  private versionsKey: string = '';
  private channelsKey: string = '';
  private modsSig: string = '';
  // Instance values the edit* fields were last synchronised with, so a poll
  // never overwrites a half-typed resolution or mp host.
  private baseResW: number = -1;
  private baseResH: number = -1;
  private baseMpHost: string = '';
  private mascotTempTimerId: number = -1;
  private mascotIdleTimerId: number = -1;
  private mascotTapResetTimerId: number = -1;

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.hostCtx = ctx;
    if (storageRoot().length === 0) {
      initStorage(ctx);
    }
    storeInit(ctx.filesDir, ctx.resourceManager);
    const permNow: boolean = isDownloadPermissionGranted();
    if (permNow !== this.downloadPermGranted) {
      AppStorage.setOrCreate<boolean>('hslDownloadPermGranted', permNow);
    }
    this.ready = true;
    this.refresh();
    this.pageVisible = true;
    this.startAutoRefresh();
    this.touchMascotIdle();
  }

  onPageShow(): void {
    this.pageVisible = true;
    if (this.ready) {
      this.refresh();
    }
    this.startAutoRefresh();
    this.touchMascotIdle();
  }

  // Hidden page: stop the timer so a background launcher does not scan the
  // mods/versions tree every second. onPageShow restarts it and refreshes once
  // immediately.
  onPageHide(): void {
    this.pageVisible = false;
    this.stopAutoRefresh();
    this.clearMascotTimers();
  }

  aboutToDisappear(): void {
    this.pageVisible = false;
    this.stopAutoRefresh();
    this.clearMascotTimers();
  }

  private clearMascotTimers(): void {
    if (this.mascotTempTimerId !== -1) {
      clearTimeout(this.mascotTempTimerId);
      this.mascotTempTimerId = -1;
    }
    if (this.mascotIdleTimerId !== -1) {
      clearTimeout(this.mascotIdleTimerId);
      this.mascotIdleTimerId = -1;
    }
    if (this.mascotTapResetTimerId !== -1) {
      clearTimeout(this.mascotTapResetTimerId);
      this.mascotTapResetTimerId = -1;
    }
  }

  private touchMascotIdle(): void {
    this.mascotSleepy = false;
    if (this.mascotIdleTimerId !== -1) {
      clearTimeout(this.mascotIdleTimerId);
      this.mascotIdleTimerId = -1;
    }
    if (!this.pageVisible) {
      return;
    }
    this.mascotIdleTimerId = setTimeout((): void => {
      this.mascotIdleTimerId = -1;
      if (this.pageVisible && !this.busy && !this.ocRunning) {
        this.mascotSleepy = true;
      }
    }, MASCOT_IDLE_MS);
  }

  private triggerMascotAction(mood: string, durationMs: number = 2200): void {
    this.mascotTempMood = mood;
    this.touchMascotIdle();
    if (this.mascotTempTimerId !== -1) {
      clearTimeout(this.mascotTempTimerId);
      this.mascotTempTimerId = -1;
    }
    this.mascotTempTimerId = setTimeout((): void => {
      this.mascotTempTimerId = -1;
      this.mascotTempMood = '';
    }, durationMs);
  }

  private onMascotTap(): void {
    this.mascotTapCount++;
    if (this.mascotTapResetTimerId !== -1) {
      clearTimeout(this.mascotTapResetTimerId);
      this.mascotTapResetTimerId = -1;
    }
    this.mascotTapResetTimerId = setTimeout((): void => {
      this.mascotTapResetTimerId = -1;
      this.mascotTapCount = 0;
    }, 4000);
    if (this.mascotTapCount >= 3) {
      this.triggerMascotAction('pout', 2500);
    } else {
      this.triggerMascotAction('shy', 2500);
    }
  }

  private resolveMascotState(): MascotMoodInfo {
    if (this.mascotTempMood === 'shy') {
      return {
        img: $r('app.media.mascot_shy'),
        tag: 'SHY',
        line: this.mascotTapCount >= 2 ? '再戳就要害羞了…' : '别、别一直盯着我看啦…',
        tone: 'accent'
      };
    }
    if (this.mascotTempMood === 'pout') {
      return {
        img: $r('app.media.mascot_pout'),
        tag: 'POUT',
        line: '哼，不许一直戳我！',
        tone: 'accent'
      };
    }
    if (this.mascotTempMood === 'phone') {
      return {
        img: $r('app.media.mascot_phone'),
        tag: 'SYNC',
        line: 'Mod 加载配置已记好啦',
        tone: 'accent'
      };
    }
    if (this.busy || this.ocRunning) {
      return {
        img: $r('app.media.mascot_think'),
        tag: 'BUSY',
        line: this.progressPhase.length > 0 ? this.progressPhase : '正在处理任务…',
        tone: 'accent'
      };
    }
    if (!this.downloadPermGranted) {
      return {
        img: $r('app.media.mascot_panic'),
        tag: 'PERM',
        line: '需要下载目录权限，请先点击授予权限',
        tone: 'warn'
      };
    }
    if (this.hasCrashLog || !isVersionReady(this.editVersionId)) {
      return {
        img: $r('app.media.mascot_panic'),
        tag: 'ALERT',
        line: this.hasCrashLog ? '发现崩溃日志，点右上角查看' : '还没有可用游戏包哦',
        tone: 'err'
      };
    }
    const gameKind: GameEngineKind = this.activeGameEngineKind();
    const verMeta: VersionMeta | undefined = this.selectedVersionMeta();
    const desktopTex: boolean = gameKind === 'sts2' && verMeta !== undefined && verMeta.textureFormat === 'desktop';
    if (desktopTex) {
      return {
        img: $r('app.media.mascot_surprised'),
        tag: 'WARN',
        line: '原版纹理较重，建议 Diet ASTC',
        tone: 'warn'
      };
    }
    const compat: RuntimeCompatibility = this.activeRuntimeCompat();
    if (compat.level === 'error') {
      return {
        img: $r('app.media.mascot_panic'),
        tag: 'INCOMPAT',
        line: compat.reason,
        tone: 'err'
      };
    }
    if (compat.level === 'warn') {
      return {
        img: $r('app.media.mascot_surprised'),
        tag: 'WARN',
        line: compat.reason,
        tone: 'warn'
      };
    }
    const incompatMods: number = this.enabledIncompatibleModsCount();
    if (incompatMods > 0) {
      return {
        img: $r('app.media.mascot_surprised'),
        tag: 'MOD WARN',
        line: '有 ' + incompatMods.toString() + ' 个已启用 Mod 不适配当前游戏/运行时',
        tone: 'warn'
      };
    }
    if (!this.isActiveRuntimeInstalled()) {
      return {
        img: $r('app.media.mascot_think'),
        tag: 'SETUP',
        line: gameKind === 'sts2'
          ? '还差 CoreCLR 运行时，点「一键安装」获取'
          : '还差兼容运行时，点「管理」或拖入运行时 ZIP',
        tone: 'warn'
      };
    }
    if (this.modTotalCount > 0 && this.modEnabledCount === 0) {
      return {
        img: $r('app.media.mascot_pout'),
        tag: 'VANILLA',
        line: 'Mod 全关了？这次纯原版开局',
        tone: 'normal'
      };
    }
    if (this.mascotSleepy) {
      return {
        img: $r('app.media.mascot_sleepy'),
        tag: 'IDLE',
        line: gameKind === 'sts2' ? '好安静…随时准备爬塔吗？' : '好安静…随时准备启动游戏吗？',
        tone: 'normal'
      };
    }
    if (isVersionReady(this.editVersionId) && this.cacheSynced && this.isActiveRuntimeInstalled()) {
      return {
        img: $r('app.media.mascot_thumbsup'),
        tag: 'READY',
        line: gameKind === 'sts2' ? '环境全部就绪，祝登塔顺利！' : '环境全部就绪，祝游玩愉快！',
        tone: 'ok'
      };
    }
    return {
      img: $r('app.media.mascot_wave'),
      tag: 'HELLO',
      line: gameKind === 'sts2' ? '欢迎回来，今天玩哪套构筑？' : '欢迎回来，随时可以开始游戏',
      tone: 'normal'
    };
  }

  private startAutoRefresh(): void {
    if (this.refreshTimerId !== -1) {
      return;
    }
    this.refreshTimerId = setInterval((): void => {
      this.pollExternalState();
    }, POLL_INTERVAL_MS);
  }

  private stopAutoRefresh(): void {
    if (this.refreshTimerId === -1) {
      return;
    }
    clearInterval(this.refreshTimerId);
    this.refreshTimerId = -1;
  }

  // One tick. Cheap probes run every time; the mods/ tree walk is gated by a
  // directory-name signature so it only runs when a mod was added, removed or
  // toggled. A download/import/launch owns the UI while it runs and ends with
  // refresh(), so the poll stays out of its way.
  private pollExternalState(): void {
    if (!this.ready || !this.pageVisible || this.busy || this.polling) {
      return;
    }
    const permNow: boolean = isDownloadPermissionGranted();
    if (permNow !== this.downloadPermGranted) {
      AppStorage.setOrCreate<boolean>('hslDownloadPermGranted', permNow);
    }
    if (!permNow) {
      return;
    }
    this.polling = true;
    try {
      this.pollSettings();
      this.pollInstances();
      this.pollVersions();
      this.pollChannels();
    } catch (e) {
      // A probe failed (file removed mid-read, permission): retry next tick.
    } finally {
      this.polling = false;
    }
  }

  // config.json fields another page or the runtime app can change behind us.
  // Written one by one so untouched @State members stay silent.
  private pollSettings(): void {
    const disk: LauncherSettings = loadLauncherSettings();
    if (disk.activeSaveSlot !== this.settings.activeSaveSlot) {
      this.settings.activeSaveSlot = disk.activeSaveSlot;
    }
    if (disk.runtimeChannel !== this.settings.runtimeChannel) {
      this.settings.runtimeChannel = disk.runtimeChannel;
    }
    if (disk.modWarmupEnabled !== this.settings.modWarmupEnabled) {
      this.settings.modWarmupEnabled = disk.modWarmupEnabled;
    }
    if (disk.uiAnimations !== this.settings.uiAnimations) {
      this.settings.uiAnimations = disk.uiAnimations;
      this.animOn = disk.uiAnimations;
    }
    if (disk.uiTheme !== this.settings.uiTheme) {
      this.settings.uiTheme = disk.uiTheme;
      this.theme = resolveThemePalette(disk.uiTheme, this.systemColorMode);
    }
    if (disk.uiRadius !== this.settings.uiRadius) {
      this.settings.uiRadius = disk.uiRadius;
      this.radius = getRadiusTokens(disk.uiRadius);
    }
  }

  // Instance list + current instance. Adoption never creates anything: the
  // first profile stays ensureProfile()'s job (refresh()).
  private pollInstances(): void {
    if (!isDownloadPermissionGranted()) {
      return;
    }
    const all: InstanceMeta[] = listInstances();
    if (all.length === 0) {
      return;
    }
    let inst: InstanceMeta | undefined = undefined;
    const wanted: string = this.settings.selectedInstanceId;
    for (let i = 0; i < all.length; i++) {
      if (wanted.length > 0 && all[i].id === wanted) {
        inst = all[i];
        break;
      }
    }
    if (inst === undefined) {
      for (let i = 0; i < all.length; i++) {
        if (all[i].id === this.profileId) {
          inst = all[i];
          break;
        }
      }
    }
    if (inst === undefined) {
      inst = all[0];
    }
    if (inst.id !== this.profileId) {
      this.profileId = inst.id;
      this.cacheSynced = isInstanceCacheSynced(inst);
    }
    if (this.settings.selectedInstanceId !== inst.id) {
      this.settings.selectedInstanceId = inst.id;
      saveLauncherSettings(this.settings);
    }
    this.applyInstanceToEdits(inst, false);
    this.pollMods(inst);
  }

  // Game packs: existence and size. The size always comes from the native stat
  // (ArkTS fs cannot see a >= 1 GiB pack), so a pack dropped in or removed by
  // hand shows up here too.
  private pollVersions(): void {
    const metas: VersionMeta[] = listVersions();
    let key: string = '';
    for (let i = 0; i < metas.length; i++) {
      const v: VersionMeta = metas[i];
      const live: number = publicPckSize(v.id);
      if (live > 0) {
        v.pckBytes = live;
      }
      key = key + v.id + '|' + v.name + '|' + v.pckBytes.toString() + '|' +
        (isVersionReady(v.id) ? '1' : '0') + '|' + (v.hasData ? '1' : '0') + '|' +
        (v.textureFormat ?? '') + '|' + (v.engineKind ?? '') + ';';
    }
    if (key === this.versionsKey) {
      return;
    }
    this.versionsKey = key;
    this.versions = metas;
  }

  // Runtime state: manifest-driven ZIP runtimes.
  private pollChannels(): void {
    const next: RuntimeChannel[] = detectAll(this.hostCtx);
    let key: string = '';
    for (let i = 0; i < next.length; i++) {
      const c: RuntimeChannel = next[i];
      key = key + c.channel + '|' + (c.installed ? '1' : '0') + '|' +
        c.versionName + '|' + c.installedAt.toString() + '|' + c.runtimeDir + '|' +
        c.runtimeKind + '|' + c.entryLib + '|' + (c.displayName ?? '') + ';';
    }
    if (key === this.channelsKey) {
      return;
    }
    this.channelsKey = key;
    this.channels = next;
  }

  // Mods are the only probe that walks a tree (listInstanceMods() counts files
  // per mod directory). Gate it with a name-only signature: names in mods/ and
  // mods-disabled/ change exactly when a mod is added, removed or toggled, and
  // the import path publishes its own entries at the end of the copy.
  private modsSignature(inst: InstanceMeta): string {
    return this.dirNames(instanceModsDir(inst.id)).join(',') + '#' +
      this.dirNames(modsOffDirFor(inst.id)).join(',') + '#' +
      (inst.modOrder ?? []).join(',');
  }

  private dirNames(dir: string): string[] {
    try {
      return fs.listFileSync(dir).sort();
    } catch (e) {
      return [];
    }
  }

  private pollMods(inst: InstanceMeta): void {
    if (this.modsSignature(inst) === this.modsSig) {
      return;
    }
    this.applyModEntries(inst);
  }

  onStoragePermChanged(): void {
    if (this.ready && this.downloadPermGranted) {
      this.refresh();
    }
  }

  private async requestPermFromUi(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const ok: boolean = await ensureDownloadPermission(ctx);
    if (ok) {
      this.statusTip = '已授予下载目录权限';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
    } else {
      this.statusTip = '未获得下载目录权限，请在系统弹窗或设置中允许';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
    }
  }

  onExternalUpdate(): void {
    if (this.ready) {
      if (LanInbox.lastEvent.length > 0 && LanInbox.lastReceivedAt > 0) {
        this.statusTip = LanInbox.lastEvent;
      }
      this.refresh();
    } else {
      this.theme = resolveThemePalette(this.settings.uiTheme, this.systemColorMode);
    }
  }

  private ensureProfile(): InstanceMeta | undefined {
    if (!isDownloadPermissionGranted()) {
      return undefined;
    }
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
    if (this.versions.length > 0 &&
      (inst.versionId.length === 0 || findVersion(inst.versionId) === undefined)) {
      let pickedId: string = this.versions[0].id;
      for (let i = 0; i < this.versions.length; i++) {
        if (isVersionReady(this.versions[i].id)) {
          pickedId = this.versions[i].id;
          break;
        }
      }
      inst.versionId = pickedId;
      saveInstance(inst);
    }
    return inst;
  }

  private syncResSelectIndex(w: number, h: number): void {
    for (let i = 0; i < RES_OPTIONS.length; i++) {
      if (!RES_OPTIONS[i].custom && RES_OPTIONS[i].width === w && RES_OPTIONS[i].height === h) {
        this.editResIndex = i;
        this.editResCustom = false;
        return;
      }
    }
    this.editResIndex = RES_OPTIONS.length - 1;
    this.editResCustom = true;
  }

  private refresh(): void {
    const ctx: common.UIAbilityContext | undefined = this.hostCtx !== undefined
      ? this.hostCtx
      : (this.getUIContext().getHostContext() as common.UIAbilityContext);
    if (ctx !== undefined) {
      this.jitPermOk = checkWritableCodeMemoryPermission(ctx);
    }
    this.settings = loadLauncherSettings();
    this.editPerfTuning = this.settings.perfTuningEnabled !== false;
    this.editProbe = this.settings.probeEnabled === true;
    this.theme = resolveThemePalette(this.settings.uiTheme, this.systemColorMode);
    this.radius = getRadiusTokens(this.settings.uiRadius);
    this.animOn = this.settings.uiAnimations;

    // Republish through the poll helpers (keys cleared so they always write
    // once here); afterwards a tick only writes when something changed.
    this.versionsKey = '';
    this.pollVersions();
    hilog.info(DOMAIN, TAG, 'refresh versions=%{public}d', this.versions.length);
    // Plan D: packs imported by older builds have no textureFormat yet. The
    // native probe is a few milliseconds, so fill them in lazily and persist.
    let probed: boolean = false;
    for (let i = 0; i < this.versions.length; i++) {
      const v: VersionMeta = this.versions[i];
      hilog.info(DOMAIN, TAG, 'refresh version id=%{public}s fmt=%{public}s ready=%{public}s',
        v.id, String(v.textureFormat), isVersionReady(v.id) ? 'yes' : 'no');
      if (v.textureFormat === undefined || v.textureFormat.length === 0) {
        if (isVersionReady(v.id)) {
          ensureVersionTextureFormat(v.id);
          probed = true;
        }
      }
    }
    if (probed) {
      this.versionsKey = '';
      this.pollVersions();
    }
    this.runtimePacks = listRuntimePacks();
    this.activeRuntime = activeRuntimeId();
    this.channelsKey = '';
    this.pollChannels();
    this.consoleFileCount = settingsFiles().length;
    this.hasCrashLog = this.checkCrashLog();

    this.ocSourceMode = this.settings.installSource;
    this.ocMirrorUrl = this.settings.customMirrorUrl ?? '';
    this.ocCustomRuntimeUrl = this.settings.customRuntimeUrl;
    this.ocCustomDietUrl = this.settings.customDietUrl;

    if (!isDownloadPermissionGranted()) {
      this.profileId = '';
      this.modEntries = [];
      this.modEnabledCount = 0;
      this.modTotalCount = 0;
      this.cacheSynced = false;
      return;
    }

    const inst: InstanceMeta | undefined = this.ensureProfile();
    if (inst === undefined) {
      return;
    }
    this.profileId = inst.id;
    this.applyInstanceToEdits(inst, true);
    this.applyModEntries(inst);
    this.cacheSynced = isInstanceCacheSynced(inst);
  }

  private animMs(ms: number): number {
    return this.animOn ? ms : 0;
  }

  private checkCrashLog(): boolean {
    // Shell-side logs first, then the per-instance dir the runtime writes to.
    try {
      const p: string = resolveLogFile('crash.txt');
      if (p.length > 0 && fs.statSync(p).size > 0) {
        return true;
      }
    } catch (e) {
    }
    try {
      const all: InstanceMeta[] = listInstances();
      for (let i = 0; i < all.length; i++) {
        const c: string = instanceDir(all[i].id) + '/logs/crash.txt';
        if (fs.statSync(c).size > 0) {
          return true;
        }
      }
    } catch (e) {
      return false;
    }
    return false;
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
    const ver: VersionMeta | undefined = this.selectedVersionMeta();
    inst.engineKind = ver !== undefined ? resolveInstanceEngineKind(undefined, ver) : undefined;
    inst.renderScale = Math.round(this.editScale * 100) / 100;
    inst.windowMode = this.editWindowMode;
    inst.particleDensity = this.editParticleDensity;
    inst.fastMode = this.editFastMode;
    inst.resWidth = this.editResWidth;
    inst.resHeight = this.editResHeight;
    inst.keepScreenOn = this.editKeepScreenOn;
    inst.mpHost = this.editMpHost.trim();
    inst.consoleUnlocked = this.editConsole;
    inst.runtimeChannel = this.editRuntimeChannel;
    saveInstance(inst);
    this.cacheSynced = isInstanceCacheSynced(inst);
    if (tip !== undefined) {
      this.statusTip = tip;
    }
    this.touchMascotIdle();
  }

  private onSelectResolution(index: number): void {
    if (index < 0 || index >= RES_OPTIONS.length) {
      return;
    }
    this.editResIndex = index;
    const opt: ResolutionOption = RES_OPTIONS[index];
    if (opt.custom) {
      this.editResCustom = true;
      if (this.editResWidth <= 0 || this.editResHeight <= 0) {
        this.editResWidth = 1600;
        this.editResHeight = 900;
        this.editResWText = '1600';
        this.editResHText = '900';
      }
      this.saveEdits('自定义分辨率');
      return;
    }
    this.editResCustom = false;
    this.editResWidth = opt.width;
    this.editResHeight = opt.height;
    this.editResWText = opt.width > 0 ? opt.width.toString() : '';
    this.editResHText = opt.height > 0 ? opt.height.toString() : '';
    this.saveEdits('分辨率 ' + opt.label);
  }

  private applyCustomResolution(): void {
    const w: number = parseInt(this.editResWText.trim(), 10);
    const h: number = parseInt(this.editResHText.trim(), 10);
    if (!isNaN(w) && !isNaN(h) && w >= 640 && h >= 360) {
      this.editResWidth = w;
      this.editResHeight = h;
      this.saveEdits('分辨率 ' + w.toString() + '×' + h.toString());
    }
  }

  private currentResSelectLabel(): string {
    if (this.editResCustom && this.editResWidth > 0 && this.editResHeight > 0) {
      return this.editResWidth.toString() + ' × ' + this.editResHeight.toString() + ' (自定义)';
    }
    if (this.editResIndex >= 0 && this.editResIndex < RES_OPTIONS.length) {
      return RES_OPTIONS[this.editResIndex].label;
    }
    return '跟随窗口';
  }

  private currentResolutionSummary(): string {
    if (this.editResWidth > 0 && this.editResHeight > 0) {
      return this.editResWidth.toString() + '×' + this.editResHeight.toString();
    }
    return '跟随窗口';
  }

  private fastModeLabel(mode: string): string {
    if (mode === 'fast') {
      return '快速';
    }
    if (mode === 'instant') {
      return '瞬间';
    }
    return '正常';
  }

  private particleLabel(mode: string): string {
    if (mode === 'full') {
      return '完全';
    }
    if (mode === 'simple') {
      return '精简';
    }
    return '无';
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

  private findChannelById(chId: string): RuntimeChannel | undefined {
    for (let i = 0; i < this.channels.length; i++) {
      if (this.channels[i].channel === chId) {
        return this.channels[i];
      }
    }
    return undefined;
  }

  private activeGameEngineKind(): GameEngineKind {
    const inst: InstanceMeta | undefined = this.activeProfile();
    const ver: VersionMeta | undefined = this.selectedVersionMeta();
    return resolveInstanceEngineKind(inst, ver);
  }

  private effectiveChannelId(inst?: InstanceMeta): string {
    const chosen: string = this.editRuntimeChannel.trim();
    if (chosen.length > 0) {
      return chosen;
    }
    const targetInst: InstanceMeta | undefined = inst ?? this.activeProfile();
    const ver: VersionMeta | undefined = targetInst !== undefined
      ? findVersion(targetInst.versionId)
      : this.selectedVersionMeta();
    const gameKind: GameEngineKind = resolveInstanceEngineKind(targetInst, ver);
    const best: RuntimeChannel | null = findBestCompatibleRuntime(this.channels, gameKind);
    if (best !== null) {
      return best.channel;
    }
    return CORECLR_CHANNEL;
  }

  private activeRuntimeChannel(): RuntimeChannel | undefined {
    const id: string = this.effectiveChannelId();
    return this.findChannelById(id) ?? this.coreclrChannel();
  }

  private activeRuntimeCompat(): RuntimeCompatibility {
    return checkRuntimeCompatibility(this.activeRuntimeChannel(), this.activeGameEngineKind());
  }

  private bestCompatibleForActive(): RuntimeChannel | null {
    return findBestCompatibleRuntime(this.channels, this.activeGameEngineKind());
  }

  private switchToRuntimeChannel(ch: RuntimeChannel): void {
    this.editRuntimeChannel = ch.channel;
    this.saveEdits('已切换运行时：' + channelShortLabel(ch.channel, ch));
    this.settings.runtimeChannel = ch.channel;
    saveLauncherSettings(this.settings);
    this.refresh();
  }

  private modIncompatReason(m: ModEntry): string {
    const gameKind: GameEngineKind = this.activeGameEngineKind();
    const ch: RuntimeChannel | undefined = this.activeRuntimeChannel();
    if (gameKind === 'renpy' || gameKind === 'rpgmaker' ||
      (ch !== undefined && (ch.runtimeKind === 'renpy' || ch.runtimeKind === 'rpgmaker'))) {
      if (m.hasPck || m.hasDll || m.kind === 'autoload' || m.kind === 'content' || m.kind === 'loader') {
        return '不适配（非 Godot 运行时）';
      }
    }
    if (m.hasDll || m.kind === 'dll' || m.kind === 'pck+dll' || m.kind === 'loader') {
      if (ch !== undefined && !ch.capabilities.dotnet) {
        return '不适配（需 .NET 运行时）';
      }
      if (gameKind !== 'sts2') {
        return '不适配（C# Mod 仅限 STS2）';
      }
    }
    if ((m.hasPck || m.kind === 'autoload' || m.kind === 'content') && !m.hasDll) {
      if (ch !== undefined && !ch.capabilities.gdscript) {
        return '不适配（不支持 GDScript）';
      }
    }
    return '';
  }

  private enabledIncompatibleModsCount(): number {
    let n: number = 0;
    for (let i = 0; i < this.modEntries.length; i++) {
      if (this.modEntries[i].enabled && this.modIncompatReason(this.modEntries[i]).length > 0) {
        n++;
      }
    }
    return n;
  }

  private coreclrChannel(): RuntimeChannel | undefined {
    return this.channels.length > 0 ? this.channels[0] : undefined;
  }

  private isCoreclrInstalled(): boolean {
    const ch: RuntimeChannel | undefined = this.coreclrChannel();
    return ch !== undefined && ch.installed;
  }

  private isActiveRuntimeInstalled(): boolean {
    const ch: RuntimeChannel | undefined = this.activeRuntimeChannel();
    return ch !== undefined && ch.installed;
  }

  private chooseVersion(versionId: string): void {
    this.editVersionId = versionId;
    const v: VersionMeta | undefined = findVersion(versionId);
    this.saveEdits('已选择 ' + (v !== undefined ? v.name : versionId));
  }

  // Enabling/disabling physically moves the mod between <instance>/mods and
  // <instance>/mods-disabled, because the runtime scans only the former.
  private toggleMod(fileName: string, on: boolean): void {
    const inst: InstanceMeta | undefined = this.activeProfile();
    if (inst === undefined) {
      return;
    }
    const res = setModEnabled(inst.id, fileName, on);
    const updated: InstanceMeta | undefined = this.activeProfile();
    if (updated !== undefined) {
      this.applyModEntries(updated);
    }
    this.statusTip = res.message;
    this.triggerMascotAction('phone', 2000);
  }

  private toggleAllMods(on: boolean): void {
    const inst: InstanceMeta | undefined = this.activeProfile();
    if (inst === undefined) {
      return;
    }
    const res = setAllModsEnabled(inst.id, on);
    const updated: InstanceMeta | undefined = this.activeProfile();
    if (updated !== undefined) {
      this.applyModEntries(updated);
    }
    this.statusTip = res.message;
    this.triggerMascotAction('phone', 2000);
  }

  private moveMod(fileName: string, delta: -1 | 1): void {
    const inst: InstanceMeta | undefined = this.activeProfile();
    if (inst === undefined) {
      return;
    }
    if (moveModOrder(inst.id, fileName, delta)) {
      const updated: InstanceMeta | undefined = this.activeProfile();
      if (updated !== undefined) {
        this.applyModEntries(updated);
      }
      this.statusTip = '已调整 Mod 加载顺序';
      this.triggerMascotAction('phone', 2000);
    }
  }

  private removeMod(fileName: string): void {
    const inst: InstanceMeta | undefined = this.activeProfile();
    if (inst === undefined) {
      return;
    }
    deleteModEntry(inst.id, fileName);
    const updated: InstanceMeta | undefined = this.activeProfile();
    if (updated !== undefined) {
      this.applyModEntries(updated);
    }
    this.statusTip = '已移除 ' + fileName;
    this.touchMascotIdle();
  }

  private async pickAndAddMods(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const permOk: boolean = await ensureDownloadPermission(ctx);
    if (!permOk) {
      this.statusTip = '未授予下载目录读写权限，请先允许访问「下载目录」后再导入 Mod';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
      return;
    }
    let inst: InstanceMeta | undefined = this.activeProfile();
    if (inst === undefined) {
      this.refresh();
      inst = this.activeProfile();
    }
    if (inst === undefined) {
      this.statusTip = '未找到当前配置，请稍后重试';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
      return;
    }
    try {
      const p = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 12;
      opt.selectMode = picker.DocumentSelectMode.FILE;
      opt.fileSuffixFilters = ['.zip', '.pck', '.dll', '.json'];
      const uris: string[] = await p.select(opt);
      if (uris.length === 0) {
        return;
      }
      await this.runModImport(inst, uris);
    } catch (e) {
      // Picker/import errors used to vanish: always log AND surface them.
      hilog.error(DOMAIN, TAG, 'pick mods failed: %{public}s', JSON.stringify(e));
      this.statusTip = '选择或导入 Mod 失败';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
    }
  }

  private async pickAndAddModFolder(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const permOk: boolean = await ensureDownloadPermission(ctx);
    if (!permOk) {
      this.statusTip = '未授予下载目录读写权限，请先允许访问「下载目录」后再导入 Mod';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
      return;
    }
    let inst: InstanceMeta | undefined = this.activeProfile();
    if (inst === undefined) {
      this.refresh();
      inst = this.activeProfile();
    }
    if (inst === undefined) {
      this.statusTip = '未找到当前配置，请稍后重试';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
      return;
    }
    try {
      const p = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.selectMode = picker.DocumentSelectMode.FOLDER;
      const uris: string[] = await p.select(opt);
      if (uris.length === 0) {
        return;
      }
      await this.runModImport(inst, uris);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'pick mod folder failed: %{public}s', JSON.stringify(e));
      this.statusTip = '选择或导入 Mod 文件夹失败';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
    }
  }

  // One path for zips, folders and loose files: ModImport unwraps the nesting,
  // splits multi-mod bundles and repairs incomplete manifests.
  private async runModImport(inst: InstanceMeta, uris: string[]): Promise<void> {
    if (!isDownloadPermissionGranted()) {
      this.statusTip = '未授予下载目录读写权限，无法导入 Mod';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
      return;
    }
    this.startBusy('导入 Mod', uris.length > 1 ? (uris.length.toString() + ' 项') : '正在识别…');
    let res: ModImportResult = { ok: false, message: '', mods: [], notes: [] };
    try {
      res = await importModsInto(uris, inst.id, (msg: string) => {
        this.progressDetail = msg;
        this.statusTip = msg;
      });
    } catch (e) {
      this.endBusy();
      hilog.error(DOMAIN, TAG, 'mod import failed: %{public}s', JSON.stringify(e));
      this.statusTip = '导入 Mod 失败（' + (e instanceof Error ? e.message : '未知错误') + '）';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
      return;
    }
    this.endBusy();
    ensureInstanceDirs(inst.id);
    this.applyModEntries(inst);
    let msg: string = res.message;
    const repaired: string[] = [];
    for (let i = 0; i < res.mods.length; i++) {
      const m: DetectedMod = res.mods[i];
      if (m.repairs.length > 0) {
        repaired.push(m.name + '（' + m.repairs.join('、') + '）');
      }
    }
    if (repaired.length > 0) {
      msg += ' · 自动修复: ' + repaired.join('；');
    }
    if (res.notes.length > 0 && !res.ok) {
      msg = res.notes.join('；');
    }
    this.statusTip = msg;
    this.getUIContext().getPromptAction().showToast({ message: msg });
    if (res.ok) {
      this.triggerMascotAction('phone', 2400);
    }
  }

  // Direct 3.0 CoreCLR ZIP import from the RUNTIME card's 导入 button.
  private async quickImportRuntimeZip(): Promise<void> {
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
      hilog.error(DOMAIN, TAG, 'pick runtime zip failed: %{public}s', JSON.stringify(e));
      this.statusTip = '选择运行时压缩包失败';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
      return;
    }
    this.startBusy('导入运行时', name);
    const res: RuntimeImportResult = await importRuntimePackage(uri, name, (msg: string) => {
      this.progressDetail = msg;
      this.statusTip = msg;
    }, ctx);
    this.endBusy();
    this.statusTip = res.message;
    this.getUIContext().getPromptAction().showToast({ message: res.message });
    this.refresh();
  }

  private async scanDownload(): Promise<void> {
    if (this.busy) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const permOk: boolean = await ensureDownloadPermission(ctx);
    if (!permOk) {
      this.statusTip = '未授予下载目录读写权限，请先授予权限';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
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
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const permOk: boolean = await ensureDownloadPermission(ctx);
    if (!permOk) {
      this.statusTip = '未授予下载目录读写权限，请先授予权限后再拖入导入';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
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
    // No sandbox cache any more: this runs the same one-time migration that a
    // launch performs (private profiles/<id> pack -> Download/HSL/games/<id>),
    // then reports the exact path the runtime will open.
    this.startBusy('准备游戏本体', '检查共享目录…');
    const res = await prepareLaunch(
      inst,
      (msg: string) => { this.progressDetail = msg; },
      (info: ProgressInfo) => { this.setProgress(info); }
    );
    this.endBusy();
    this.cacheSynced = isInstanceCacheSynced(inst);
    this.statusTip = res.ok ? ('游戏本体就绪：' + res.pckPath) : res.message;
    this.getUIContext().getPromptAction().showToast({ message: res.ok ? '游戏本体已就绪' : res.message });
  }

  private openOneClickModal(): void {
    this.ocMessage = '';
    this.ocRuntimeStatus = 'idle';
    this.ocDietStatus = 'idle';
    this.ocRuntimeNote = this.isCoreclrInstalled()
      ? '已安装（可更新覆盖）'
      : DEFAULT_RUNTIME_CORECLR_ASSET;
    this.ocDietNote = this.versions.length > 0 ? '已有本体，可补充 Diet 包' : DEFAULT_DIET_ASSET;
    this.ocInstallRuntime = true;
    this.ocInstallDiet = true;
    this.showOneClick = true;
  }

  private saveOneClickPrefs(): void {
    this.settings.installSource = this.ocSourceMode;
    this.settings.customMirrorUrl = this.ocMirrorUrl.trim();
    this.settings.customRuntimeUrl = this.ocCustomRuntimeUrl.trim();
    this.settings.customDietUrl = this.ocCustomDietUrl.trim();
    saveLauncherSettings(this.settings);
  }

  private async startOneClick(): Promise<void> {
    if (this.ocRunning || this.busy) {
      return;
    }
    this.saveOneClickPrefs();
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const permOk: boolean = await ensureDownloadPermission(ctx);
    if (!permOk) {
      if (this.ocInstallDiet) {
        this.ocDietStatus = 'error';
        this.ocDietNote = '缺少下载目录权限';
      } else {
        this.ocRuntimeStatus = 'error';
      }
      this.ocMessage = '未授予下载目录读写权限，请先允许访问「下载目录」后再安装';
      this.statusTip = this.ocMessage;
      this.getUIContext().getPromptAction().showToast({ message: this.ocMessage });
      return;
    }
    const token: DownloadCancelToken = { cancelled: false };
    this.cancelToken = token;
    this.ocRunning = true;
    this.ocMessage = '';
    this.startBusy('一键安装', '正在连接…');

    const res: OneClickResult = await runOneClickInstall(
      {
        ctx: ctx,
        installRuntime: this.ocInstallRuntime,
        installDiet: this.ocInstallDiet,
        sourceMode: this.ocSourceMode,
        customMirrorUrl: this.ocMirrorUrl,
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
    this.channels = detectAll(ctx);
    this.refresh();
    this.getUIContext().getPromptAction().showToast({ message: res.message });
  }

  private cancelActiveDownload(): void {
    if (this.cancelToken !== undefined && this.cancelToken.abort !== undefined) {
      this.cancelToken.abort();
    }
  }

  /**
   * Rebuilds the shader/pipeline caches on demand.
   *
   * This is deliberately manual. Compiling before the game starts keeps the
   * first minutes clean, but doing it automatically meant the plan's mtime was
   * rewritten on every launch, so every launch looked stale and re-ran the whole
   * 2100-item pass. A warm cache needs no maintenance: the PSO cache on disk is
   * reused until the engine, the plan or the mods change.
   */
  private async rewarmShaders(): Promise<void> {
    if (this.busy) {
      return;
    }
    const inst: InstanceMeta | undefined = this.activeProfile();
    if (inst === undefined) {
      return;
    }
    this.saveEdits();
    this.startBusy('预热着色器', '检查游戏环境…');
    const res = await prepareLaunch(
      inst,
      (msg: string) => { this.progressDetail = msg; },
      (info: ProgressInfo) => { this.setProgress(info); }
    );
    if (!res.ok || res.pckPath.length === 0) {
      this.endBusy();
      this.statusTip = '游戏本体不可用，无法预热';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const gameKind: GameEngineKind = resolveInstanceEngineKind(inst, this.selectedVersionMeta());
    const preferredCh: string = this.effectiveChannelId(inst);
    const target: LaunchTarget = resolveLaunchTarget(ctx, preferredCh);
    if (!target.ok) {
      this.endBusy();
      this.statusTip = target.message;
      this.getUIContext().getPromptAction().showToast({ message: target.message });
      return;
    }
    const compat: RuntimeCompatibility = checkRuntimeCompatibility(this.findChannelById(target.channel), gameKind);
    if (compat.level === 'error') {
      this.endBusy();
      this.statusTip = compat.reason;
      this.getUIContext().getPromptAction().showToast({ message: compat.reason });
      return;
    }
    const instanceRoot: string = instanceDir(inst.id);
    clearWarmupCaches();
    const stampBefore: number = userFileMtime('vulkan/hsl_warmup.stamp');
    writeUserFile('hsl_warmup_only.on', '1');
    try {
      this.setProgress({ phase: '预热着色器', detail: '正在编译并缓存着色器…', percent: 8 });
      await ctx.startAbility({
        bundleName: target.bundleName,
        abilityName: target.abilityName,
        parameters: {
          instanceId: inst.id,
          pckPath: res.pckPath,
          modsDir: instanceRoot + '/mods',
          saveDir: globalUserDataDir(),
          logDir: instanceRoot + '/logs',
          channel: target.channel,
          runtimeDir: target.runtimeDir,
          runtimeZipPath: '',
          clArgs: [],
          mpHost: inst.mpHost.trim(),
          windowMode: inst.windowMode,
          resWidth: inst.resWidth,
          resHeight: inst.resHeight,
          renderScale: inst.renderScale,
          keepScreenOn: inst.keepScreenOn
        }
      });
      const deadline: number = Date.now() + 10 * 60 * 1000;
      let done: boolean = false;
      while (Date.now() < deadline) {
        await new Promise<void>((resolve) => setTimeout(() => resolve(), 2000));
        if (userFileMtime('vulkan/hsl_warmup.stamp') > stampBefore) {
          done = true;
          break;
        }
      }
      // The pass flushes the pipeline cache and then kills its own process. The
      // stamp now appears only AFTER that save landed (hsl_warmup.gd polls the
      // cache file instead of sleeping a blind ~25 s), so the 32 s wait that used
      // to follow is gone: the settle below only covers the quit itself.
      if (done) {
        await new Promise<void>((resolve) => setTimeout(() => resolve(), 3000));
      }
      this.statusTip = done ? '着色器缓存已重建' : '预热超时，请重试';
      this.getUIContext().getPromptAction().showToast({ message: this.statusTip });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 're-warm failed: %{public}s', JSON.stringify(e));
      this.statusTip = '预热失败';
    } finally {
      removeUserFile('hsl_warmup_only.on');
      this.endBusy();
      this.refresh();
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
    if (!res.ok || res.pckPath.length === 0) {
      // Never hand the runtime an empty/guessed pack path: it would show a
      // black screen with only a hilog line about the missing resource pack.
      this.endBusy();
      const msg: string = res.message.length > 0 ? res.message : '游戏本体不可用，请重新导入';
      this.statusTip = msg;
      this.getUIContext().getPromptAction().showToast({ message: msg });
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const gameKind: GameEngineKind = resolveInstanceEngineKind(inst, this.selectedVersionMeta());
    const preferredCh: string = this.effectiveChannelId(inst);
    const target: LaunchTarget = resolveLaunchTarget(ctx, preferredCh);
    if (!target.ok) {
      this.endBusy();
      this.statusTip = target.message;
      this.getUIContext().getPromptAction().showToast({ message: target.message });
      return;
    }
    const compat: RuntimeCompatibility = checkRuntimeCompatibility(this.findChannelById(target.channel), gameKind);
    if (compat.level === 'error') {
      this.endBusy();
      this.statusTip = compat.reason;
      this.getUIContext().getPromptAction().showToast({ message: compat.reason });
      return;
    }
    const sts2Game: boolean = gameKind === 'sts2';
    const userExtra: string = (inst.extraArgs ?? '').trim();
    const engineTokens: string = 'generic-godot engine=' + gameKind;
    const effectiveExtraArgs: string = sts2Game
      ? userExtra
      : (userExtra.length > 0 ? (engineTokens + ' ' + userExtra) : engineTokens);
    touchInstance(inst.id);
    this.cacheSynced = true;
    try {
      this.setProgress({ phase: '启动游戏', detail: '正在拉起引擎进程…', percent: 100 });
      const instanceRoot: string = instanceDir(inst.id);
      await ctx.startAbility({
        bundleName: target.bundleName,
        abilityName: target.abilityName,
        parameters: {
          instanceId: inst.id,
          pckPath: res.pckPath,
          modsDir: instanceRoot + '/mods',
          saveDir: globalUserDataDir(),
          logDir: instanceRoot + '/logs',
          channel: target.channel,
          runtimeDir: target.runtimeDir,
          runtimeZipPath: '',
          clArgs: [],
          extraArgs: effectiveExtraArgs,
          mpHost: inst.mpHost.trim(),
          windowMode: inst.windowMode,
          resWidth: inst.resWidth,
          resHeight: inst.resHeight,
          renderScale: inst.renderScale,
          keepScreenOn: inst.keepScreenOn
        }
      });
      this.endBusy();
      this.statusTip = sts2Game ? '已启动杀戮尖塔 2' : ('已启动 ' + inst.name);
      this.refresh();
    } catch (e) {
      this.endBusy();
      hilog.error(DOMAIN, TAG, 'startAbility failed: %{public}s', JSON.stringify(e));
      this.statusTip = '启动失败';
      this.getUIContext().getPromptAction().showToast({ message: '启动失败，请检查日志' });
    }
  }

  // "v0.2.0" and "0.2.0" both have to render as "v0.2.0".
  private versionLabel(version: string): string {
    const raw: string = version.trim();
    if (raw.length === 0) {
      return '';
    }
    const head: string = raw.charAt(0);
    const body: string = (head === 'v' || head === 'V') ? raw.substring(1) : raw;
    return body.length > 0 ? ('v' + body) : '';
  }

  // Copies an instance onto the edit* fields. `force` is used by refresh()
  // (page (re)entry keeps the old behaviour: mirror what is on disk). A poll
  // passes false, and then the two free-text fields are only touched when the
  // stored value changed, so half-typed input is never swallowed.
  private applyInstanceToEdits(inst: InstanceMeta, force: boolean): void {
    this.editVersionId = inst.versionId;
    this.editScale = inst.renderScale;
    this.editWindowMode = inst.windowMode;
    this.editParticleDensity = inst.particleDensity ?? 'none';
    this.editFastMode = inst.fastMode ?? 'normal';
    if (force || inst.resWidth !== this.baseResW || inst.resHeight !== this.baseResH) {
      this.editResWidth = inst.resWidth;
      this.editResHeight = inst.resHeight;
      this.editResWText = inst.resWidth > 0 ? inst.resWidth.toString() : '';
      this.editResHText = inst.resHeight > 0 ? inst.resHeight.toString() : '';
      this.syncResSelectIndex(inst.resWidth, inst.resHeight);
      this.baseResW = inst.resWidth;
      this.baseResH = inst.resHeight;
    }
    this.editKeepScreenOn = inst.keepScreenOn;
    if (force || inst.mpHost !== this.baseMpHost) {
      this.editMpHost = inst.mpHost;
      this.baseMpHost = inst.mpHost;
    }
    this.editConsole = inst.consoleUnlocked === true;
    this.editRuntimeChannel = inst.runtimeChannel ?? '';
  }

  // Assigning the array and the two counters in one place keeps the "Mod n / m"
  // chip, the dock summary and the per-row toggles on the same snapshot.
  // Called only on an actual change (poll signature gate), from refresh(), and
  // from the explicit import/toggle/remove actions.
  private applyModEntries(inst: InstanceMeta): void {
    const entries: ModEntry[] = listInstanceMods(inst);
    // The launcher's own helpers (GcTune / VfxPrewarm / PerfProbe) are exposed as
    // toggles in 启动配置, so they must not also appear as user mods.
    const visible: ModEntry[] = entries.filter((m: ModEntry) =>
      BUILTIN_MOD_KEYS.indexOf(m.fileName) < 0);
    let enabled: number = 0;
    for (let i = 0; i < visible.length; i++) {
      if (visible[i].enabled) {
        enabled++;
      }
    }
    this.modEnabledCount = enabled;
    this.modTotalCount = visible.length;
    this.modEntries = visible;
    this.modsSig = this.modsSignature(inst);
  }

  /** Persist one launcher-level flag (built-in helper switches live here). */
  private saveSettingsFlag(key: string, value: boolean, note: string): void {
    const next: LauncherSettings = loadLauncherSettings();
    if (key === 'perfTuningEnabled') {
      next.perfTuningEnabled = value;
    } else if (key === 'probeEnabled') {
      next.probeEnabled = value;
    }
    saveLauncherSettings(next);
    this.settings = next;
    this.statusTip = note;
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
      return this.theme.ok;
    }
    if (st === 'error') {
      return this.theme.err;
    }
    if (st === 'running') {
      return this.theme.accent;
    }
    return this.theme.dim;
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

  private runtimeCapLabels(c: RuntimeChannel): string[] {
    const tags: string[] = [];
    if (c.capabilities.dotnet) {
      tags.push('.NET');
    }
    if (c.runtimeKind === 'godot3') {
      tags.push('Godot 3');
    }
    if (c.capabilities.gdscript) {
      tags.push('GDScript');
    }
    if (c.capabilities.fmod) {
      tags.push('FMOD');
    }
    if (c.capabilities.spine) {
      tags.push('Spine');
    }
    if (c.capabilities.vulkan) {
      tags.push('Vulkan');
    } else if (c.capabilities.opengl3) {
      tags.push('OpenGL');
    }
    if (c.capabilities.gles2 === true) {
      tags.push('GLES2');
    }
    if (c.capabilities.python === true) {
      tags.push('Python');
    }
    if (c.capabilities.webview === true) {
      tags.push('WebView');
    }
    return tags;
  }

  private runtimeRowCompatError(c: RuntimeChannel): boolean {
    if (!c.installed) {
      return false;
    }
    return checkRuntimeCompatibility(c, this.activeGameEngineKind()).level === 'error';
  }

  private isShortViewport(): boolean {
    if (this.winH > 0) {
      return this.winH < 520;
    }
    return deviceInfo.deviceType === 'phone';
  }

  private isNarrowWidth(): boolean {
    return this.winW > 0 && this.winW < 700;
  }

  private leftColWidth(): number {
    if (this.isShortViewport() && this.compactWidth) {
      return this.winW > 0 && this.winW < 840 ? 216 : 232;
    }
    return this.compactWidth ? 248 : 268;
  }

  private middleColWidth(): number {
    if (this.isShortViewport() && this.compactWidth) {
      return this.winW > 0 && this.winW < 840 ? 252 : 272;
    }
    return this.compactWidth ? 296 : 328;
  }

  // Top App Bar
  @Builder
  topAppBar() {
    Row() {
      Row({ space: this.isShortViewport() ? 7 : 10 }) {
        Image($r('app.media.app_icon'))
          .width(this.isShortViewport() ? 22 : 28)
          .height(this.isShortViewport() ? 22 : 28)
          .borderRadius(this.radius.btn)
          .border({ width: 1, color: this.theme.border })
        Row({ space: this.isShortViewport() ? 5 : 7 }) {
          Row()
            .width(3)
            .height(this.isShortViewport() ? 12 : 14)
            .borderRadius(1.5)
            .backgroundColor(this.theme.accent)
          Text('HSL')
            .fontSize(this.isShortViewport() ? 14 : 16)
            .fontColor(this.theme.fg)
            .fontWeight(FontWeight.Bold)
          Text(this.activeGameEngineKind() === 'sts2'
            ? '杀戮尖塔 2'
            : (this.selectedVersionMeta() !== undefined && this.selectedVersionMeta()!.name.trim().length > 0
              ? this.selectedVersionMeta()!.name
              : '通用游戏启动器'))
            .fontSize(this.isShortViewport() ? 11 : 12)
            .fontColor(this.theme.fgSub)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .constraintSize({ maxWidth: this.isShortViewport() ? 110 : 180 })
          if (!this.isNarrowWidth()) {
            Text(gameEngineLabel(this.activeGameEngineKind()))
              .fontSize(this.isShortViewport() ? 9 : 10)
              .fontColor(this.activeGameEngineKind() === 'sts2' ? this.theme.onAccentSoft : this.theme.info)
              .fontWeight(FontWeight.Medium)
              .padding({
                left: this.isShortViewport() ? 5 : 6,
                right: this.isShortViewport() ? 5 : 6,
                top: this.isShortViewport() ? 1 : 2,
                bottom: this.isShortViewport() ? 1 : 2
              })
              .borderRadius(this.radius.chip)
              .backgroundColor(this.activeGameEngineKind() === 'sts2' ? this.theme.accentSoft : this.theme.infoSoft)
            Text(getDeviceBadgeLabel())
              .fontSize(9)
              .fontFamily('monospace')
              .fontColor(this.theme.onAccentSoft)
              .backgroundColor(this.theme.accentSoft)
              .padding({
                left: this.isShortViewport() ? 4 : 5,
                right: this.isShortViewport() ? 4 : 5,
                top: this.isShortViewport() ? 1 : 2,
                bottom: this.isShortViewport() ? 1 : 2
              })
              .borderRadius(this.radius.chip)
          }
        }
        .alignItems(VerticalAlign.Center)
      }
      .layoutWeight(1)
      .alignItems(VerticalAlign.Center)

      Row({ space: this.isShortViewport() ? 5 : 6 }) {
        Button({ type: ButtonType.Normal }) {
          Row({ space: 4 }) {
            Circle({ width: this.isShortViewport() ? 5 : 6, height: this.isShortViewport() ? 5 : 6 })
              .fill(this.theme.tertiary)
            Text('一键安装')
              .fontSize(this.isShortViewport() ? 10 : 11)
              .fontColor(this.theme.onTertiarySoft)
              .fontWeight(FontWeight.Medium)
          }
        }
        .height(this.isShortViewport() ? 26 : 30)
        .borderRadius(this.radius.btn)
        .padding({ left: this.isShortViewport() ? 8 : 12, right: this.isShortViewport() ? 8 : 12 })
        .backgroundColor(this.theme.tertiarySoft)
        .border({ width: 1, color: this.theme.border })
        .onClick(() => { this.openOneClickModal(); })

        Button({ type: ButtonType.Normal }) {
          Row({ space: 4 }) {
            if (this.hasCrashLog) {
              Circle({ width: this.isShortViewport() ? 5 : 6, height: this.isShortViewport() ? 5 : 6 })
                .fill(this.theme.err)
            }
            Text('日志')
              .fontSize(this.isShortViewport() ? 10 : 11)
              .fontColor(this.theme.fg)
          }
        }
        .height(this.isShortViewport() ? 26 : 30)
        .borderRadius(this.radius.btn)
        .padding({ left: this.isShortViewport() ? 8 : 12, right: this.isShortViewport() ? 8 : 12 })
        .backgroundColor(this.theme.btnSec)
        .border({ width: 1, color: this.hasCrashLog ? this.theme.err : this.theme.border })
        .onClick(() => { router.pushUrl({ url: 'pages/Logs' }); })

        Button('设置', { type: ButtonType.Normal })
          .height(this.isShortViewport() ? 26 : 30)
          .borderRadius(this.radius.btn)
          .padding({ left: this.isShortViewport() ? 8 : 12, right: this.isShortViewport() ? 8 : 12 })
          .fontSize(this.isShortViewport() ? 10 : 11)
          .fontColor(this.theme.fg)
          .backgroundColor(this.theme.btnSec)
          .border({ width: 1, color: this.theme.border })
          .onClick(() => { router.pushUrl({ url: 'pages/Settings' }); })
      }
    }
    .width('100%')
    .height(this.isShortViewport() ? 36 : 48)
    .padding({
      left: this.isShortViewport() ? 10 : 16,
      right: this.isShortViewport() ? 10 : 16,
      top: this.isShortViewport() ? 4 : 0,
      bottom: this.isShortViewport() ? 4 : 0
    })
    .backgroundColor(this.theme.bgDock)
    .border({ width: { bottom: 1 }, color: this.theme.border })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  mascotCard() {
    if (this.isShortViewport()) {
      Row({ space: 7 }) {
        Stack() {
          Image(this.resolveMascotState().img)
            .width(26)
            .height(26)
            .objectFit(ImageFit.Contain)
        }
        .width(30)
        .height(30)
        .borderRadius(this.radius.item)
        .backgroundColor(this.theme.bgCardAlt)
        .border({
          width: 1,
          color: this.mascotHovered ? this.theme.borderHi : this.theme.borderSoft
        })
        .flexShrink(0)

        Row()
          .width(2.5)
          .height(10)
          .borderRadius(1.5)
          .backgroundColor(this.theme.accent)
          .flexShrink(0)

        Text(this.resolveMascotState().tag)
          .fontSize(9)
          .fontFamily('monospace')
          .fontWeight(FontWeight.Medium)
          .fontColor(
            this.resolveMascotState().tone === 'err' ? this.theme.err :
            (this.resolveMascotState().tone === 'warn' ? this.theme.warn :
            (this.resolveMascotState().tone === 'ok' ? this.theme.ok :
            (this.resolveMascotState().tone === 'accent' ? this.theme.onAccentSoft : this.theme.fgSub)))
          )
          .backgroundColor(
            this.resolveMascotState().tone === 'err' ? this.theme.errSoft :
            (this.resolveMascotState().tone === 'warn' ? this.theme.warnSoft :
            (this.resolveMascotState().tone === 'ok' ? this.theme.okSoft :
            (this.resolveMascotState().tone === 'accent' ? this.theme.accentSoft : this.theme.bgCardAlt)))
          )
          .padding({ left: 4, right: 4, top: 1, bottom: 1 })
          .borderRadius(this.radius.chip)
          .flexShrink(0)

        Text(this.resolveMascotState().line)
          .fontSize(10)
          .fontColor(this.theme.fgSub)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .width('100%')
      .height(40)
      .padding({ left: 7, right: 8, top: 4, bottom: 4 })
      .borderRadius(this.radius.card)
      .backgroundColor(this.theme.bgCard)
      .border({
        width: 1,
        color: this.mascotHovered ? this.theme.borderHi : this.theme.border
      })
      .alignItems(VerticalAlign.Center)
      .animation({ duration: this.animMs(140), curve: Curve.FastOutSlowIn })
      .onHover((hover: boolean) => { this.mascotHovered = hover; })
      .onClick(() => { this.onMascotTap(); })
    } else {
      Row({ space: 10 }) {
        Stack() {
          Image(this.resolveMascotState().img)
            .width(50)
            .height(50)
            .objectFit(ImageFit.Contain)
        }
        .width(56)
        .height(56)
        .borderRadius(this.radius.item)
        .backgroundColor(this.theme.bgCardAlt)
        .border({
          width: 1,
          color: this.mascotHovered ? this.theme.borderHi : this.theme.borderSoft
        })
        .flexShrink(0)

        Column({ space: 3 }) {
          Row({ space: 5 }) {
            Row()
              .width(3)
              .height(10)
              .borderRadius(1.5)
              .backgroundColor(this.theme.accent)
            Text('COMPANION')
              .fontSize(9)
              .fontFamily('monospace')
              .fontColor(this.theme.dim)
              .letterSpacing(0.6)
              .layoutWeight(1)
            Text(this.resolveMascotState().tag)
              .fontSize(9)
              .fontFamily('monospace')
              .fontWeight(FontWeight.Medium)
              .fontColor(
                this.resolveMascotState().tone === 'err' ? this.theme.err :
                (this.resolveMascotState().tone === 'warn' ? this.theme.warn :
                (this.resolveMascotState().tone === 'ok' ? this.theme.ok :
                (this.resolveMascotState().tone === 'accent' ? this.theme.onAccentSoft : this.theme.fgSub)))
              )
              .backgroundColor(
                this.resolveMascotState().tone === 'err' ? this.theme.errSoft :
                (this.resolveMascotState().tone === 'warn' ? this.theme.warnSoft :
                (this.resolveMascotState().tone === 'ok' ? this.theme.okSoft :
                (this.resolveMascotState().tone === 'accent' ? this.theme.accentSoft : this.theme.bgCardAlt)))
              )
              .padding({ left: 5, right: 5, top: 1, bottom: 1 })
              .borderRadius(this.radius.chip)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Text(this.resolveMascotState().line)
            .fontSize(11)
            .fontColor(this.theme.fgSub)
            .lineHeight(15)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .height(74)
      .padding({ left: 9, right: 10, top: 8, bottom: 8 })
      .borderRadius(this.radius.card)
      .backgroundColor(this.theme.bgCard)
      .border({
        width: 1,
        color: this.mascotHovered ? this.theme.borderHi : this.theme.border
      })
      .alignItems(VerticalAlign.Center)
      .animation({ duration: this.animMs(140), curve: Curve.FastOutSlowIn })
      .onHover((hover: boolean) => { this.mascotHovered = hover; })
      .onClick(() => { this.onMascotTap(); })
    }
  }

  // Left narrow column: Runtime + Game Package + Quick One-Click + Mascot Companion
  @Builder
  runtimeCard() {
    Column({ space: this.isShortViewport() ? 4 : 7 }) {
      Row() {
        Row() {
          Row({ space: 6 }) {
            Row()
              .width(3)
              .height(this.isShortViewport() ? 12 : 14)
              .borderRadius(1.5)
              .backgroundColor(this.theme.accent)
              .flexShrink(0)
            Text('运行时')
              .fontSize(this.isShortViewport() ? 12 : 13)
              .fontColor(this.theme.fg)
              .fontWeight(FontWeight.Bold)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(0)
            Text('RUNTIME')
              .fontSize(9)
              .fontFamily('monospace')
              .fontColor(this.theme.dim)
              .letterSpacing(0.6)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(1)
          }
          .alignItems(VerticalAlign.Center)
        }.layoutWeight(1)

        Row({ space: this.isShortViewport() ? 4 : 5 }) {
          Button('导入', { type: ButtonType.Normal })
            .height(this.isShortViewport() ? 22 : 24)
            .borderRadius(this.radius.btn)
            .fontSize(10)
            .fontColor(this.theme.fgSub)
            .backgroundColor(this.theme.btnSec)
            .border({ width: 1, color: this.theme.border })
            .padding({ left: this.isShortViewport() ? 7 : 8, right: this.isShortViewport() ? 7 : 8 })
            .enabled(!this.busy)
            .onClick(() => { this.quickImportRuntimeZip(); })

          Button('管理', { type: ButtonType.Normal })
            .height(this.isShortViewport() ? 22 : 24)
            .borderRadius(this.radius.btn)
            .fontSize(10)
            .fontColor(this.theme.onAccentSoft)
            .backgroundColor(this.theme.accentSoft)
            .border({ width: 1, color: this.theme.borderSoft })
            .padding({ left: this.isShortViewport() ? 7 : 8, right: this.isShortViewport() ? 7 : 8 })
            .onClick(() => { router.pushUrl({ url: 'pages/Runtime' }); })
        }
      }
      .width('100%')

      // All available ELF runtimes (click any card to switch active runtime for this instance)
      Column({ space: this.isShortViewport() ? 4 : 6 }) {
        ForEach(this.channels, (c: RuntimeChannel) => {
          Row({ space: this.isShortViewport() ? 6 : 8 }) {
            Circle({ width: this.isShortViewport() ? 6 : 7, height: this.isShortViewport() ? 6 : 7 })
              .fill(!c.installed
                ? this.theme.warn
                : (this.runtimeRowCompatError(c) ? this.theme.err : this.theme.ok))

            Column({ space: this.isShortViewport() ? 2 : 3 }) {
              Row({ space: 5 }) {
                Text(channelShortLabel(c.channel, c))
                  .fontSize(this.isShortViewport() ? 11 : 12)
                  .fontColor(this.theme.fg)
                  .fontWeight(FontWeight.Medium)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                if (this.effectiveChannelId() === c.channel) {
                  Text(this.runtimeRowCompatError(c) ? '当前·不兼容' : '当前')
                    .fontSize(this.isShortViewport() ? 9 : 10)
                    .fontColor(this.theme.accentText)
                    .backgroundColor(this.runtimeRowCompatError(c) ? this.theme.err : this.theme.accent)
                    .padding({ left: this.isShortViewport() ? 5 : 6, right: this.isShortViewport() ? 5 : 6, top: 1, bottom: 1 })
                    .borderRadius(this.radius.chip)
                } else if (!c.installed) {
                  Text('未装')
                    .fontSize(this.isShortViewport() ? 9 : 10)
                    .fontColor(this.theme.warn)
                    .backgroundColor(this.theme.warnSoft)
                    .padding({ left: this.isShortViewport() ? 5 : 6, right: this.isShortViewport() ? 5 : 6, top: 1, bottom: 1 })
                    .borderRadius(this.radius.chip)
                } else if (this.runtimeRowCompatError(c)) {
                  Text('不兼容')
                    .fontSize(this.isShortViewport() ? 9 : 10)
                    .fontColor(this.theme.err)
                    .backgroundColor(this.theme.errSoft)
                    .padding({ left: this.isShortViewport() ? 5 : 6, right: this.isShortViewport() ? 5 : 6, top: 1, bottom: 1 })
                    .borderRadius(this.radius.chip)
                } else {
                  Text('兼容')
                    .fontSize(this.isShortViewport() ? 9 : 10)
                    .fontColor(this.theme.ok)
                    .backgroundColor(this.theme.okSoft)
                    .padding({ left: this.isShortViewport() ? 5 : 6, right: this.isShortViewport() ? 5 : 6, top: 1, bottom: 1 })
                    .borderRadius(this.radius.chip)
                }
              }
              .width('100%')

              Text(channelLabel(c.channel, c) + (c.versionName.length > 0 ? (' · ' + c.versionName) : ''))
                .fontSize(this.isShortViewport() ? 9.5 : 10)
                .fontColor(this.theme.dim)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })

              Flex({ wrap: FlexWrap.Wrap }) {
                ForEach(this.runtimeCapLabels(c), (tag: string) => {
                  Text(tag)
                    .fontSize(this.isShortViewport() ? 8.5 : 9)
                    .fontColor(tag === '.NET' || tag === 'FMOD' || tag === 'Spine'
                      ? this.theme.ok
                      : (tag === 'GDScript' || tag === 'Godot 3' || tag === 'Python' || tag === 'WebView'
                        ? this.theme.info
                        : this.theme.fgSub))
                    .backgroundColor(tag === '.NET' || tag === 'FMOD' || tag === 'Spine'
                      ? this.theme.okSoft
                      : (tag === 'GDScript' || tag === 'Godot 3' || tag === 'Python' || tag === 'WebView'
                        ? this.theme.infoSoft
                        : this.theme.bgCardAlt))
                    .padding({
                      left: this.isShortViewport() ? 4 : 5,
                      right: this.isShortViewport() ? 4 : 5,
                      top: 1,
                      bottom: 1
                    })
                    .borderRadius(this.radius.chip)
                    .margin({ right: this.isShortViewport() ? 3 : 4, top: this.isShortViewport() ? 1 : 2 })
                }, (tag: string) => tag)
              }
              .width('100%')
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
          }
          .width('100%')
          .padding({
            left: this.isShortViewport() ? 8 : 10,
            right: this.isShortViewport() ? 8 : 10,
            top: this.isShortViewport() ? 5 : 7,
            bottom: this.isShortViewport() ? 5 : 7
          })
          .borderRadius(this.radius.item)
          .backgroundColor(this.effectiveChannelId() === c.channel ? this.theme.accentSoft : this.theme.bgInput)
          .border({
            width: 1,
            color: this.effectiveChannelId() === c.channel
              ? (this.runtimeRowCompatError(c) ? this.theme.err : this.theme.accent)
              : this.theme.border
          })
          .onClick(() => {
            this.editRuntimeChannel = c.channel;
            this.saveEdits('已切换运行时：' + channelShortLabel(c.channel, c));
          })
        }, (c: RuntimeChannel) => c.channel + '_' + (c.installed ? '1' : '0') + '_' +
          c.versionName + '_' + c.runtimeKind + '_' + this.effectiveChannelId() + '_' + this.activeGameEngineKind())

        if (this.activeRuntimeCompat().level === 'error') {
          Column({ space: this.isShortViewport() ? 4 : 6 }) {
            Text(this.activeRuntimeCompat().reason)
              .fontSize(10)
              .fontColor(this.theme.err)
              .lineHeight(14)
              .width('100%')

            if (this.bestCompatibleForActive() !== null) {
              Button('切换到 ' + channelShortLabel(
                this.bestCompatibleForActive()!.channel,
                this.bestCompatibleForActive()!
              ), { type: ButtonType.Normal })
                .height(this.isShortViewport() ? 24 : 26)
                .width('100%')
                .borderRadius(this.radius.btn)
                .fontSize(this.isShortViewport() ? 10 : 11)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.theme.accentText)
                .backgroundColor(this.theme.accent)
                .onClick(() => {
                  const best: RuntimeChannel | null = this.bestCompatibleForActive();
                  if (best !== null) {
                    this.switchToRuntimeChannel(best);
                  }
                })
            } else {
              Button('前往导入运行时', { type: ButtonType.Normal })
                .height(this.isShortViewport() ? 24 : 26)
                .width('100%')
                .borderRadius(this.radius.btn)
                .fontSize(this.isShortViewport() ? 10 : 11)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.theme.err)
                .backgroundColor(this.theme.bgCard)
                .border({ width: 1, color: this.theme.err })
                .onClick(() => { router.pushUrl({ url: 'pages/Runtime' }); })
            }
          }
          .width('100%')
          .padding(this.isShortViewport() ? 6 : 8)
          .borderRadius(this.radius.item)
          .backgroundColor(this.theme.errSoft)
          .border({ width: 1, color: this.theme.err })
          .alignItems(HorizontalAlign.Start)
        }
      }
      .width('100%')
    }
    .width('100%')
    .padding(this.isShortViewport() ? 7 : 10)
    .borderRadius(this.radius.card)
    .backgroundColor(this.theme.bgCard)
    .border({ width: 1, color: this.theme.border })
  }

  @Builder
  gamePackHeaderAndHint() {
    Row() {
      Row() {
        Row({ space: 6 }) {
          Row()
            .width(3)
            .height(this.isShortViewport() ? 12 : 14)
            .borderRadius(1.5)
            .backgroundColor(this.theme.accent)
            .flexShrink(0)
          Text('游戏包')
            .fontSize(this.isShortViewport() ? 12 : 13)
            .fontColor(this.theme.fg)
            .fontWeight(FontWeight.Bold)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(0)
          Text('GAME PACK')
            .fontSize(9)
            .fontFamily('monospace')
            .fontColor(this.theme.dim)
            .letterSpacing(0.6)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(1)
        }
        .alignItems(VerticalAlign.Center)
      }.layoutWeight(1)

      Row({ space: this.isShortViewport() ? 4 : 5 }) {
        Button('导入', { type: ButtonType.Normal })
          .height(this.isShortViewport() ? 22 : 24)
          .borderRadius(this.radius.btn)
          .fontSize(10)
          .fontColor(this.theme.accentText)
          .fontWeight(FontWeight.Medium)
          .backgroundColor(this.theme.accent)
          .padding({ left: this.isShortViewport() ? 7 : 8, right: this.isShortViewport() ? 7 : 8 })
          .onClick(() => { router.pushUrl({ url: 'pages/Import' }); })

        Button('扫描', { type: ButtonType.Normal })
          .height(this.isShortViewport() ? 22 : 24)
          .borderRadius(this.radius.btn)
          .fontSize(10)
          .fontColor(this.theme.fgSub)
          .backgroundColor(this.theme.btnSec)
          .border({ width: 1, color: this.theme.border })
          .padding({ left: this.isShortViewport() ? 7 : 8, right: this.isShortViewport() ? 7 : 8 })
          .enabled(!this.busy)
          .onClick(() => { this.scanDownload(); })
      }
    }
    .width('100%')

    // Plan D guidance: the selected STS2 pack ships desktop BC7/PNG textures, so
    // the GPU would transcode them on the CPU at first draw.
    if (this.activeGameEngineKind() === 'sts2' &&
      this.selectedVersionMeta() !== undefined &&
      this.selectedVersionMeta()!.textureFormat === 'desktop') {
      Row({ space: 6 }) {
        Text(textureFormatHint('desktop'))
          .fontSize(10)
          .fontColor(this.theme.warn)
          .layoutWeight(1)
          .maxLines(this.isShortViewport() ? 2 : 3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .padding({
        left: this.isShortViewport() ? 7 : 8,
        right: this.isShortViewport() ? 7 : 8,
        top: this.isShortViewport() ? 4 : 6,
        bottom: this.isShortViewport() ? 4 : 6
      })
      .borderRadius(this.radius.item)
      .backgroundColor(this.theme.warnSoft)
      .border({ width: 1, color: this.theme.warn })
    }
  }

  @Builder
  gamePackEmptyState() {
    Column({ space: 3 }) {
      Text('未导入游戏包')
        .fontSize(this.isShortViewport() ? 11 : 12)
        .fontColor(this.theme.warn)
        .fontWeight(FontWeight.Medium)
      Text(isPublic() ? '拖入 .pck / .zip 或一键安装' : '点「导入」选择文件，或「一键安装」')
        .fontSize(10)
        .fontColor(this.theme.fgSub)
    }
    .width('100%')
    .padding(this.isShortViewport() ? 8 : 10)
    .borderRadius(this.radius.item)
    .backgroundColor(this.theme.bgCardAlt)
    .border({ width: 1, color: this.theme.border })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  gamePackList() {
    Column({ space: this.isShortViewport() ? 4 : 5 }) {
      ForEach(this.versions, (v: VersionMeta) => {
        Row({ space: this.isShortViewport() ? 6 : 8 }) {
          Circle({ width: this.isShortViewport() ? 6 : 7, height: this.isShortViewport() ? 6 : 7 })
            .fill(v.id === this.editVersionId ? this.theme.accent : this.theme.dim)
          Column({ space: 2 }) {
            Text(v.name)
              .fontSize(this.isShortViewport() ? 11 : 12)
              .fontColor(v.id === this.editVersionId ? this.theme.onAccentSoft : this.theme.fg)
              .fontWeight(v.id === this.editVersionId ? FontWeight.Medium : FontWeight.Normal)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Row({ space: 4 }) {
              Text(formatBytes(v.pckBytes))
                .fontSize(this.isShortViewport() ? 9.5 : 10)
                .fontFamily('monospace')
                .fontColor(v.id === this.editVersionId ? this.theme.fgSub : this.theme.dim)
              if (!isVersionReady(v.id)) {
                Text('缺失').fontSize(this.isShortViewport() ? 9.5 : 10).fontColor(this.theme.err)
              }
              Text(gameEngineLabel(resolveInstanceEngineKind(undefined, v)))
                .fontSize(this.isShortViewport() ? 9 : 10)
                .fontColor(this.theme.info)
                .fontWeight(FontWeight.Medium)
                .padding({
                  left: this.isShortViewport() ? 4 : 6,
                  right: this.isShortViewport() ? 4 : 6,
                  top: this.isShortViewport() ? 1 : 2,
                  bottom: this.isShortViewport() ? 1 : 2
                })
                .borderRadius(this.radius.chip)
                .backgroundColor(this.theme.infoSoft)
              // Plan D badge: GPU-native ASTC vs raw desktop textures (STS2).
              if (v.textureFormat === 'astc') {
                Text('ASTC 优化')
                  .fontSize(this.isShortViewport() ? 9 : 10)
                  .fontColor(this.theme.ok)
                  .fontWeight(FontWeight.Medium)
                  .padding({
                    left: this.isShortViewport() ? 4 : 6,
                    right: this.isShortViewport() ? 4 : 6,
                    top: this.isShortViewport() ? 1 : 2,
                    bottom: this.isShortViewport() ? 1 : 2
                  })
                  .borderRadius(this.radius.chip)
                  .backgroundColor(this.theme.okSoft)
              } else if (v.textureFormat === 'desktop' &&
                resolveInstanceEngineKind(undefined, v) === 'sts2') {
                Text('原版纹理')
                  .fontSize(this.isShortViewport() ? 9 : 10)
                  .fontColor(this.theme.warn)
                  .fontWeight(FontWeight.Medium)
                  .padding({
                    left: this.isShortViewport() ? 4 : 6,
                    right: this.isShortViewport() ? 4 : 6,
                    top: this.isShortViewport() ? 1 : 2,
                    bottom: this.isShortViewport() ? 1 : 2
                  })
                  .borderRadius(this.radius.chip)
                  .backgroundColor(this.theme.warnSoft)
              }
            }
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
        }
        .width('100%')
        .padding({
          left: this.isShortViewport() ? 8 : 10,
          right: this.isShortViewport() ? 8 : 10,
          top: this.isShortViewport() ? 5 : 7,
          bottom: this.isShortViewport() ? 5 : 7
        })
        .borderRadius(this.radius.item)
        .backgroundColor(v.id === this.editVersionId ? this.theme.accentSoft : this.theme.bgCardAlt)
        .border({
          width: 1,
          color: v.id === this.editVersionId ? this.theme.borderHi : this.theme.border
        })
        .animation({ duration: this.animMs(150), curve: Curve.FastOutSlowIn })
        .onClick(() => {
          this.touchMascotIdle();
          this.chooseVersion(v.id);
        })
      }, (v: VersionMeta) => v.id + '_' + v.name + '_' + v.pckBytes.toString() + '_' +
        (isVersionReady(v.id) ? '1' : '0') + '_' +
        (v.id === this.editVersionId ? '1' : '0') + '_' +
        (v.textureFormat !== undefined ? v.textureFormat : '') + '_' +
        (v.engineKind !== undefined ? v.engineKind : ''))
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  quickInstallCard() {
    Column({ space: this.isShortViewport() ? 2 : 3 }) {
      Row() {
        Text('快速安装')
          .fontSize(this.isShortViewport() ? 11 : 12)
          .fontColor(this.theme.onTertiarySoft)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
        Text('GitHub / CDN')
          .fontSize(10)
          .fontFamily('monospace')
          .fontColor(this.theme.tertiary)
      }
      .width('100%')
      Text(isPublic() ? '一键拉取运行时与 Diet 包，或拖拽文件导入' : '一键拉取运行时与 Diet 包（存储于应用沙箱）')
        .fontSize(this.isShortViewport() ? 9.5 : 10)
        .fontColor(this.theme.fgSub)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .padding({
      left: this.isShortViewport() ? 8 : 10,
      right: this.isShortViewport() ? 8 : 10,
      top: this.isShortViewport() ? 5 : 8,
      bottom: this.isShortViewport() ? 5 : 8
    })
    .borderRadius(this.radius.card)
    .backgroundColor(this.theme.tertiarySoft)
    .border({
      width: 1,
      color: this.quickInstallHovered ? this.theme.borderHi : this.theme.border
    })
    .animation({ duration: this.animMs(140), curve: Curve.FastOutSlowIn })
    .onHover((hover: boolean) => { this.quickInstallHovered = hover; })
    .onClick(() => {
      this.touchMascotIdle();
      this.openOneClickModal();
    })
  }

  @Builder
  packagesColumn() {
    if (this.compactLayout || this.isShortViewport() || this.isNarrowWidth()) {
      Column() {
        Scroll() {
          Column({ space: this.isShortViewport() ? 5 : 8 }) {
            this.runtimeCard()

            Column({ space: this.isShortViewport() ? 4 : 7 }) {
              this.gamePackHeaderAndHint()
              if (this.versions.length === 0) {
                this.gamePackEmptyState()
              } else {
                this.gamePackList()
              }
            }
            .width('100%')
            .padding(this.isShortViewport() ? 7 : 10)
            .borderRadius(this.radius.card)
            .backgroundColor(this.theme.bgCard)
            .border({ width: 1, color: this.theme.border })
            .alignItems(HorizontalAlign.Start)

            this.quickInstallCard()
            this.mascotCard()
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding({ bottom: 2 })
        }
        .layoutWeight(1)
        .width('100%')
        .align(Alignment.TopStart)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
      }
      .width(this.isNarrowWidth() ? '100%' : this.leftColWidth())
      .height('100%')
      .alignItems(HorizontalAlign.Start)
    } else {
      Column({ space: 8 }) {
        this.runtimeCard()

        Column({ space: 7 }) {
          this.gamePackHeaderAndHint()
          if (this.versions.length === 0) {
            this.gamePackEmptyState()
          } else {
            Scroll() {
              this.gamePackList()
            }
            .layoutWeight(1)
            .width('100%')
            .align(Alignment.TopStart)
            .scrollBar(BarState.Off)
            .edgeEffect(EdgeEffect.Spring)
          }
        }
        .width('100%')
        .layoutWeight(1)
        .padding(10)
        .borderRadius(this.radius.card)
        .backgroundColor(this.theme.bgCard)
        .border({ width: 1, color: this.theme.border })
        .alignItems(HorizontalAlign.Start)

        this.quickInstallCard()
        this.mascotCard()
      }
      .width(this.leftColWidth())
      .height('100%')
      .alignItems(HorizontalAlign.Start)
    }
  }

  // Middle vertical column: Display, Resolution Select, Render Scale, Network, Console
  @Builder
  configColumn() {
    Column({ space: this.isShortViewport() ? 4 : 6 }) {
      Row() {
        Row() {
          Row({ space: 6 }) {
            Row()
              .width(3)
              .height(this.isShortViewport() ? 12 : 14)
              .borderRadius(1.5)
              .backgroundColor(this.theme.accent)
              .flexShrink(0)
            Text('启动配置')
              .fontSize(this.isShortViewport() ? 12 : 13)
              .fontColor(this.theme.fg)
              .fontWeight(FontWeight.Bold)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(0)
            Text('LAUNCH CONFIG')
              .fontSize(9)
              .fontFamily('monospace')
              .fontColor(this.theme.dim)
              .letterSpacing(0.6)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(1)
          }
          .alignItems(VerticalAlign.Center)
        }.layoutWeight(1)
        Text(gameEngineLabel(this.activeGameEngineKind()))
          .fontSize(this.isShortViewport() ? 9 : 10)
          .fontColor(this.activeGameEngineKind() === 'sts2' ? this.theme.onAccentSoft : this.theme.info)
          .fontWeight(FontWeight.Medium)
          .padding({
            left: this.isShortViewport() ? 5 : 6,
            right: this.isShortViewport() ? 5 : 6,
            top: this.isShortViewport() ? 1 : 2,
            bottom: this.isShortViewport() ? 1 : 2
          })
          .borderRadius(this.radius.chip)
          .backgroundColor(this.activeGameEngineKind() === 'sts2' ? this.theme.accentSoft : this.theme.infoSoft)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Scroll() {
        Column({ space: this.isShortViewport() ? 4 : 6 }) {
          // 1. Window Mode, Animation Speed (STS2), Particle Density (STS2) & Resolution Select
          Column({ space: this.isShortViewport() ? 4 : 5 }) {
            Row({ space: 6 }) {
              Text('显示模式')
                .fontSize(this.isShortViewport() ? 10.5 : 11)
                .fontColor(this.theme.fg)
                .fontWeight(FontWeight.Medium)
                .width(this.isShortViewport() ? 48 : 52)

              Row({ space: 3 }) {
                ForEach(WINDOW_MODES, (opt: SegmentedOption) => {
                  Button(opt.label, { type: ButtonType.Normal })
                    .height(this.isShortViewport() ? 22 : 24)
                    .padding({ left: 4, right: 4 })
                    .borderRadius(this.radius.btn)
                    .fontSize(this.isShortViewport() ? 10 : 11)
                    .fontWeight(this.editWindowMode === opt.id ? FontWeight.Medium : FontWeight.Normal)
                    .layoutWeight(1)
                    .backgroundColor(this.editWindowMode === opt.id ? this.theme.accent : Color.Transparent)
                    .fontColor(this.editWindowMode === opt.id ? this.theme.accentText : this.theme.fgSub)
                    .animation({ duration: this.animMs(150), curve: Curve.FastOutSlowIn })
                    .onClick(() => {
                      this.editWindowMode = opt.id;
                      this.saveEdits('显示模式 ' + opt.label);
                    })
                }, (opt: SegmentedOption) => opt.id)
              }
              .layoutWeight(1)
              .padding(2)
              .borderRadius(this.radius.item)
              .backgroundColor(this.theme.bgInput)
              .border({ width: 1, color: this.theme.border })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)

            if (this.activeGameEngineKind() === 'sts2') {
              Row({ space: 6 }) {
                Text('动画速度')
                  .fontSize(this.isShortViewport() ? 10.5 : 11)
                  .fontColor(this.theme.fg)
                  .fontWeight(FontWeight.Medium)
                  .width(this.isShortViewport() ? 48 : 52)

                Row({ space: 3 }) {
                  ForEach(FAST_MODES, (opt: SegmentedOption) => {
                    Button(opt.label, { type: ButtonType.Normal })
                      .height(this.isShortViewport() ? 22 : 24)
                      .padding({ left: 4, right: 4 })
                      .borderRadius(this.radius.btn)
                      .fontSize(this.isShortViewport() ? 10 : 11)
                      .fontWeight(this.editFastMode === opt.id ? FontWeight.Medium : FontWeight.Normal)
                      .layoutWeight(1)
                      .backgroundColor(this.editFastMode === opt.id ? this.theme.accent : Color.Transparent)
                      .fontColor(this.editFastMode === opt.id ? this.theme.accentText : this.theme.fgSub)
                      .animation({ duration: this.animMs(150), curve: Curve.FastOutSlowIn })
                      .onClick(() => {
                        this.editFastMode = opt.id;
                        this.saveEdits('动画速度 ' + opt.label);
                      })
                  }, (opt: SegmentedOption) => opt.id)
                }
                .layoutWeight(1)
                .padding(2)
                .borderRadius(this.radius.item)
                .backgroundColor(this.theme.bgInput)
                .border({ width: 1, color: this.theme.border })
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              Row({ space: 6 }) {
                Text('粒子效果')
                  .fontSize(this.isShortViewport() ? 10.5 : 11)
                  .fontColor(this.theme.fg)
                  .fontWeight(FontWeight.Medium)
                  .width(this.isShortViewport() ? 48 : 52)

                Row({ space: 3 }) {
                  ForEach(PARTICLE_MODES, (opt: SegmentedOption) => {
                    Button(opt.label, { type: ButtonType.Normal })
                      .height(this.isShortViewport() ? 22 : 24)
                      .padding({ left: 4, right: 4 })
                      .borderRadius(this.radius.btn)
                      .fontSize(this.isShortViewport() ? 10 : 11)
                      .fontWeight(this.editParticleDensity === opt.id ? FontWeight.Medium : FontWeight.Normal)
                      .layoutWeight(1)
                      .backgroundColor(this.editParticleDensity === opt.id ? this.theme.accent : Color.Transparent)
                      .fontColor(this.editParticleDensity === opt.id ? this.theme.accentText : this.theme.fgSub)
                      .animation({ duration: this.animMs(150), curve: Curve.FastOutSlowIn })
                      .onClick(() => {
                        this.editParticleDensity = opt.id;
                        this.saveEdits('粒子效果 ' + opt.label);
                      })
                  }, (opt: SegmentedOption) => opt.id)
                }
                .layoutWeight(1)
                .padding(2)
                .borderRadius(this.radius.item)
                .backgroundColor(this.theme.bgInput)
                .border({ width: 1, color: this.theme.border })
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)
            }

            // In-game style Resolution Select dropdown
            Row({ space: 6 }) {
              Text('分辨率')
                .fontSize(this.isShortViewport() ? 10.5 : 11)
                .fontColor(this.theme.fg)
                .fontWeight(FontWeight.Medium)
                .width(this.isShortViewport() ? 48 : 52)
              Select(RES_SELECT_ITEMS)
                .selected(this.editResIndex)
                .value(this.currentResSelectLabel())
                .font({ size: this.isShortViewport() ? 10.5 : 11, weight: FontWeight.Medium })
                .fontColor(this.theme.fg)
                .selectedOptionBgColor(this.theme.accentSoft)
                .selectedOptionFontColor(this.theme.onAccentSoft)
                .optionBgColor(this.theme.bgCard)
                .optionFontColor(this.theme.fg)
                .menuBackgroundColor(this.theme.bgCard)
                .backgroundColor(this.theme.bgInput)
                .borderRadius(this.radius.input)
                .height(this.isShortViewport() ? 26 : 28)
                .layoutWeight(1)
                .onSelect((index: number) => {
                  this.onSelectResolution(index);
                })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)

            if (this.editResCustom) {
              Row({ space: 6 }) {
                TextInput({ text: this.editResWText, placeholder: '宽 (如 1600)' })
                  .layoutWeight(1)
                  .height(this.isShortViewport() ? 26 : 28)
                  .fontSize(11)
                  .fontFamily('monospace')
                  .fontColor(this.theme.fg)
                  .placeholderColor(this.theme.dim)
                  .backgroundColor(this.theme.bgInput)
                  .borderRadius(this.radius.input)
                  .type(InputType.Number)
                  .onChange((v: string) => {
                    this.editResWText = v;
                    this.applyCustomResolution();
                  })
                Text('×').fontSize(12).fontColor(this.theme.dim)
                TextInput({ text: this.editResHText, placeholder: '高 (如 900)' })
                  .layoutWeight(1)
                  .height(this.isShortViewport() ? 26 : 28)
                  .fontSize(11)
                  .fontFamily('monospace')
                  .fontColor(this.theme.fg)
                  .placeholderColor(this.theme.dim)
                  .backgroundColor(this.theme.bgInput)
                  .borderRadius(this.radius.input)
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
          .padding(this.isShortViewport() ? 6 : 8)
          .borderRadius(this.radius.item)
          .backgroundColor(this.theme.bgCardAlt)
          .border({ width: 1, color: this.theme.border })

          // 2. Render Scale (Godot 4 / STS2)
          if (this.activeGameEngineKind() === 'sts2' ||
            this.activeGameEngineKind() === 'godot4' ||
            this.activeGameEngineKind() === 'unknown') {
            Column({ space: this.isShortViewport() ? 3 : 4 }) {
              Row() {
                Text('渲染倍率')
                  .fontSize(this.isShortViewport() ? 10.5 : 11)
                  .fontColor(this.theme.fg)
                  .fontWeight(FontWeight.Medium)
                  .layoutWeight(1)
                Row({ space: 6 }) {
                  Text(this.editScale.toFixed(2) + 'x')
                    .fontSize(this.isShortViewport() ? 11 : 12)
                    .fontFamily('monospace')
                    .fontColor(this.theme.accent)
                    .fontWeight(FontWeight.Bold)
                  Text(this.scaleHint(this.editScale))
                    .fontSize(this.isShortViewport() ? 9.5 : 10)
                    .fontColor(this.theme.onAccentSoft)
                    .fontWeight(FontWeight.Medium)
                    .padding({ left: 6, right: 6, top: this.isShortViewport() ? 1 : 2, bottom: this.isShortViewport() ? 1 : 2 })
                    .borderRadius(this.radius.chip)
                    .backgroundColor(this.theme.accentSoft)
                }
                .alignItems(VerticalAlign.Center)
              }
              .width('100%')

              Slider({ value: this.editScale, min: 0.25, max: 1.5, step: 0.05 })
                .width('100%')
                .height(this.isShortViewport() ? 22 : 26)
                .selectedColor(this.theme.accent)
                .trackColor(this.theme.bgTrack)
                .onChange((v: number) => {
                  this.editScale = v;
                  this.saveEdits();
                })

              Row({ space: 4 }) {
                ForEach(SCALE_PRESETS, (preset: number) => {
                  Button(preset.toFixed(2) + 'x', { type: ButtonType.Normal })
                    .height(this.isShortViewport() ? 20 : 22)
                    .padding({ left: 2, right: 2 })
                    .fontSize(this.isShortViewport() ? 9.5 : 10)
                    .fontFamily('monospace')
                    .fontWeight(Math.abs(this.editScale - preset) < 0.01 ? FontWeight.Medium : FontWeight.Normal)
                    .layoutWeight(1)
                    .borderRadius(this.radius.btn)
                    .backgroundColor(Math.abs(this.editScale - preset) < 0.01 ? this.theme.accent : this.theme.bgInput)
                    .fontColor(Math.abs(this.editScale - preset) < 0.01 ? this.theme.accentText : this.theme.fgSub)
                    .border({
                      width: 1,
                      color: Math.abs(this.editScale - preset) < 0.01 ? this.theme.borderHi : this.theme.border
                    })
                    .animation({ duration: this.animMs(150), curve: Curve.FastOutSlowIn })
                    .onClick(() => {
                      this.editScale = preset;
                      this.saveEdits('渲染倍率 ' + preset.toFixed(2) + 'x');
                    })
                }, (preset: number) => preset.toString())
              }
              .width('100%')
            }
            .width('100%')
            .padding(this.isShortViewport() ? 6 : 8)
            .borderRadius(this.radius.item)
            .backgroundColor(this.theme.bgCardAlt)
            .border({ width: 1, color: this.theme.border })
          }

          // 3. Multiplayer Relay (STS2 only)
          if (this.activeGameEngineKind() === 'sts2') {
            Column({ space: 3 }) {
              Row() {
                Text('联机中继')
                  .fontSize(this.isShortViewport() ? 10.5 : 11)
                  .fontColor(this.theme.fg)
                  .fontWeight(FontWeight.Medium)
                  .layoutWeight(1)
                if (this.editMpHost.length > 0) {
                  Text('清空')
                    .fontSize(10)
                    .fontColor(this.theme.accent)
                    .onClick(() => {
                      this.editMpHost = '';
                      this.saveEdits('已清空联机地址');
                    })
                }
              }
              .width('100%')

              TextInput({ text: this.editMpHost, placeholder: '可选，如 192.168.1.10:33772' })
                .height(this.isShortViewport() ? 26 : 30)
                .padding({ left: 8, right: 8, top: 0, bottom: 0 })
                .backgroundColor(this.theme.bgInput)
                .fontColor(this.theme.fg)
                .placeholderColor(this.theme.dim)
                .fontSize(11)
                .fontFamily('monospace')
                .borderRadius(this.radius.input)
                .onChange((v: string) => {
                  this.editMpHost = v;
                  this.saveEdits();
                })
            }
            .width('100%')
            .padding(this.isShortViewport() ? 6 : 8)
            .borderRadius(this.radius.item)
            .backgroundColor(this.theme.bgCardAlt)
            .border({ width: 1, color: this.theme.border })
            .alignItems(HorizontalAlign.Start)
          }

          // 4. Toggles & Cache
          Column({ space: this.isShortViewport() ? 4 : 6 }) {
            Row({ space: this.isShortViewport() ? 4 : 6 }) {
              Row({ space: 2 }) {
                Column({ space: 1 }) {
                  Text('保持屏幕常亮')
                    .fontSize(this.isShortViewport() ? 10.5 : 11)
                    .fontColor(this.theme.fg)
                    .fontWeight(FontWeight.Medium)
                    .maxLines(1)
                  Text('游戏时阻止息屏')
                    .fontSize(9)
                    .fontColor(this.theme.dim)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)

                Toggle({ type: ToggleType.Switch, isOn: this.editKeepScreenOn })
                  .selectedColor(this.theme.accent)
                  .scale({ x: this.isShortViewport() ? 0.72 : 0.78, y: this.isShortViewport() ? 0.72 : 0.78 })
                  .onChange((on: boolean) => {
                    this.editKeepScreenOn = on;
                    this.saveEdits(on ? '已开启屏幕常亮' : '已关闭屏幕常亮');
                  })
              }
              .layoutWeight(1)
              .padding({
                left: this.isShortViewport() ? 6 : 7,
                right: this.isShortViewport() ? 2 : 3,
                top: this.isShortViewport() ? 3 : 5,
                bottom: this.isShortViewport() ? 3 : 5
              })
              .borderRadius(this.radius.btn)
              .backgroundColor(this.theme.bgInput)
              .border({ width: 1, color: this.editKeepScreenOn ? this.theme.borderSoft : this.theme.border })
              .alignItems(VerticalAlign.Center)

              if (this.activeGameEngineKind() === 'sts2') {
                Row({ space: 2 }) {
                  Column({ space: 1 }) {
                    Text('性能优化')
                      .fontSize(this.isShortViewport() ? 10.5 : 11)
                      .fontColor(this.theme.fg)
                      .fontWeight(FontWeight.Medium)
                      .maxLines(1)
                    Text('跳过强GC · 预热VFX')
                      .fontSize(9)
                      .fontColor(this.theme.dim)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)

                  Toggle({ type: ToggleType.Switch, isOn: this.editPerfTuning })
                    .selectedColor(this.theme.accent)
                    .scale({ x: this.isShortViewport() ? 0.72 : 0.78, y: this.isShortViewport() ? 0.72 : 0.78 })
                    .onChange((on: boolean) => {
                      this.editPerfTuning = on;
                      this.saveSettingsFlag('perfTuningEnabled', on,
                        on ? '已开启性能优化' : '已关闭性能优化');
                      this.touchMascotIdle();
                    })
                }
                .layoutWeight(1)
                .padding({
                  left: this.isShortViewport() ? 6 : 7,
                  right: this.isShortViewport() ? 2 : 3,
                  top: this.isShortViewport() ? 3 : 5,
                  bottom: this.isShortViewport() ? 3 : 5
                })
                .borderRadius(this.radius.btn)
                .backgroundColor(this.theme.bgInput)
                .border({ width: 1, color: this.editPerfTuning ? this.theme.borderSoft : this.theme.border })
                .alignItems(VerticalAlign.Center)
              }
            }
            .width('100%')

            if (this.activeGameEngineKind() === 'sts2') {
              Row({ space: this.isShortViewport() ? 4 : 6 }) {
                Row({ space: 2 }) {
                  Column({ space: 1 }) {
                    Text('诊断探针')
                      .fontSize(this.isShortViewport() ? 10.5 : 11)
                      .fontColor(this.theme.fg)
                      .fontWeight(FontWeight.Medium)
                      .maxLines(1)
                    Text('逐帧帧时/GC日志')
                      .fontSize(9)
                      .fontColor(this.theme.dim)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)

                  Toggle({ type: ToggleType.Switch, isOn: this.editProbe })
                    .selectedColor(this.theme.accent)
                    .scale({ x: this.isShortViewport() ? 0.72 : 0.78, y: this.isShortViewport() ? 0.72 : 0.78 })
                    .onChange((on: boolean) => {
                      this.editProbe = on;
                      this.saveSettingsFlag('probeEnabled', on,
                        on ? '已开启诊断探针' : '已关闭诊断探针');
                      this.touchMascotIdle();
                    })
                }
                .layoutWeight(1)
                .padding({
                  left: this.isShortViewport() ? 6 : 7,
                  right: this.isShortViewport() ? 2 : 3,
                  top: this.isShortViewport() ? 3 : 5,
                  bottom: this.isShortViewport() ? 3 : 5
                })
                .borderRadius(this.radius.btn)
                .backgroundColor(this.theme.bgInput)
                .border({ width: 1, color: this.editProbe ? this.theme.borderSoft : this.theme.border })
                .alignItems(VerticalAlign.Center)

                Row({ space: 2 }) {
                  Column({ space: 1 }) {
                    Text('开发者控制台')
                      .fontSize(this.isShortViewport() ? 10.5 : 11)
                      .fontColor(this.theme.fg)
                      .fontWeight(FontWeight.Medium)
                      .maxLines(1)
                    Text(this.consoleFileCount > 0 ? '按 ~ 呼出' : '进游戏后生效')
                      .fontSize(9)
                      .fontColor(this.theme.dim)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)

                  Toggle({ type: ToggleType.Switch, isOn: this.editConsole })
                    .selectedColor(this.theme.accent)
                    .scale({ x: this.isShortViewport() ? 0.72 : 0.78, y: this.isShortViewport() ? 0.72 : 0.78 })
                    .onChange((on: boolean) => {
                      this.editConsole = on;
                      this.saveEdits(on ? '已开启控制台' : '已关闭控制台');
                    })
                }
                .layoutWeight(1)
                .padding({
                  left: this.isShortViewport() ? 6 : 7,
                  right: this.isShortViewport() ? 2 : 3,
                  top: this.isShortViewport() ? 3 : 5,
                  bottom: this.isShortViewport() ? 3 : 5
                })
                .borderRadius(this.radius.btn)
                .backgroundColor(this.theme.bgInput)
                .border({ width: 1, color: this.editConsole ? this.theme.borderSoft : this.theme.border })
                .alignItems(VerticalAlign.Center)
              }
              .width('100%')
            }

            Divider().color(this.theme.border).strokeWidth(1)

            Row() {
              Column({ space: 1 }) {
                Text('运行缓存')
                  .fontSize(this.isShortViewport() ? 10.5 : 11)
                  .fontColor(this.theme.fg)
                  .fontWeight(FontWeight.Medium)
                Text(this.cacheSynced
                  ? '已同步就绪'
                  : (isVersionReady(this.editVersionId) ? '启动时自动同步' : '等待游戏包'))
                  .fontSize(9.5)
                  .fontColor(this.cacheSynced ? this.theme.ok : this.theme.dim)
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              if (isVersionReady(this.editVersionId) && !this.cacheSynced) {
                Button('预同步', { type: ButtonType.Normal })
                  .height(this.isShortViewport() ? 21 : 23)
                  .borderRadius(this.radius.btn)
                  .fontSize(10)
                  .fontColor(this.theme.onAccentSoft)
                  .backgroundColor(this.theme.accentSoft)
                  .padding({ left: 8, right: 8 })
                  .enabled(!this.busy)
                  .onClick(() => { this.syncCacheNow(); })
              } else {
                Text(this.cacheSynced ? '就绪' : '待定')
                  .fontSize(10)
                  .fontColor(this.cacheSynced ? this.theme.ok : this.theme.dim)
                  .fontWeight(FontWeight.Medium)
                  .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                  .borderRadius(this.radius.chip)
                  .backgroundColor(this.cacheSynced ? this.theme.okSoft : this.theme.bgInput)
              }
              if (this.activeGameEngineKind() === 'sts2') {
                Button('重置着色器', { type: ButtonType.Normal })
                  .height(this.isShortViewport() ? 21 : 23)
                  .borderRadius(this.radius.btn)
                  .fontSize(10)
                  .fontColor(this.theme.onAccentSoft)
                  .backgroundColor(this.theme.accentSoft)
                  .border({ width: 1, color: this.theme.borderSoft })
                  .padding({ left: this.isShortViewport() ? 6 : 8, right: this.isShortViewport() ? 6 : 8 })
                  .margin({ left: 5 })
                  .enabled(!this.busy)
                  .onClick(() => { this.rewarmShaders(); })
              }
            }
            .width('100%')
          }
          .width('100%')
          .padding(this.isShortViewport() ? 6 : 8)
          .borderRadius(this.radius.item)
          .backgroundColor(this.theme.bgCardAlt)
          .border({ width: 1, color: this.theme.border })
        }
        .width('100%')
        .justifyContent(FlexAlign.Start)
        .alignItems(HorizontalAlign.Start)
        .padding({ bottom: 2 })
      }
      .layoutWeight(1)
      .width('100%')
      .align(Alignment.TopStart)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width(this.isNarrowWidth() ? '100%' : this.middleColWidth())
    .height('100%')
    .padding(this.isShortViewport() ? 7 : 9)
    .borderRadius(this.radius.card)
    .backgroundColor(this.theme.bgCard)
    .border({ width: 1, color: this.theme.border })
    .alignItems(HorizontalAlign.Start)
  }

  // Right dedicated column: Mods
  @Builder
  modsColumn() {
    Column({ space: this.isShortViewport() ? 5 : 8 }) {
      Row({ space: this.isShortViewport() ? 4 : 6 }) {
        Row({ space: this.isShortViewport() ? 4 : 6 }) {
          Row({ space: this.isShortViewport() ? 4 : 6 }) {
            Row()
              .width(3)
              .height(this.isShortViewport() ? 12 : 14)
              .borderRadius(1.5)
              .backgroundColor(this.theme.accent)
              .flexShrink(0)
            Text('Mod')
              .fontSize(this.isShortViewport() ? 12 : 13)
              .fontColor(this.theme.fg)
              .fontWeight(FontWeight.Bold)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .flexShrink(0)
            if (!this.compactWidth) {
              Text('MOD LOADOUT')
                .fontSize(9)
                .fontFamily('monospace')
                .fontColor(this.theme.dim)
                .letterSpacing(0.6)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .flexShrink(1)
            }
          }
          .alignItems(VerticalAlign.Center)
          Text(this.modEnabledCount.toString() + ' / ' + this.modTotalCount.toString())
            .fontSize(this.isShortViewport() ? 9.5 : 10)
            .fontFamily('monospace')
            .fontWeight(FontWeight.Medium)
            .fontColor(this.modEnabledCount > 0 ? this.theme.onAccentSoft : this.theme.dim)
            .backgroundColor(this.modEnabledCount > 0 ? this.theme.accentSoft : this.theme.bgCardAlt)
            .padding({
              left: this.isShortViewport() ? 5 : 6,
              right: this.isShortViewport() ? 5 : 6,
              top: this.isShortViewport() ? 1 : 2,
              bottom: this.isShortViewport() ? 1 : 2
            })
            .borderRadius(this.radius.chip)
        }
        .alignItems(VerticalAlign.Center)
        .layoutWeight(1)

        Row({ space: this.isShortViewport() ? 4 : 5 }) {
          if (this.modTotalCount > 0) {
            Button(
              this.isShortViewport() && this.compactWidth
                ? (this.modEnabledCount === this.modTotalCount ? '全禁' : '全启')
                : (this.modEnabledCount === this.modTotalCount ? '全部禁用' : '全部启用'),
              { type: ButtonType.Normal }
            )
              .height(this.isShortViewport() ? 23 : 26)
              .borderRadius(this.radius.btn)
              .fontSize(this.compactWidth ? 10 : 11)
              .fontColor(this.modEnabledCount === this.modTotalCount ? this.theme.fgSub : this.theme.onAccentSoft)
              .backgroundColor(this.modEnabledCount === this.modTotalCount ? this.theme.btnSec : this.theme.accentSoft)
              .border({
                width: 1,
                color: this.modEnabledCount === this.modTotalCount ? this.theme.border : this.theme.borderSoft
              })
              .padding({ left: this.compactWidth ? 6 : 9, right: this.compactWidth ? 6 : 9 })
              .onClick(() => {
                this.toggleAllMods(this.modEnabledCount !== this.modTotalCount);
              })
          }

          Button(this.isShortViewport() && this.compactWidth ? '+ ZIP' : '+ 导入 zip', { type: ButtonType.Normal })
            .height(this.isShortViewport() ? 23 : 26)
            .borderRadius(this.radius.btn)
            .fontSize(this.compactWidth ? 10 : 11)
            .fontColor(this.theme.fg)
            .backgroundColor(this.theme.btnSec)
            .border({ width: 1, color: this.theme.border })
            .padding({ left: this.compactWidth ? 6 : 9, right: this.compactWidth ? 6 : 9 })
            .onClick(() => { this.pickAndAddMods(); })

          Button(this.isShortViewport() && this.compactWidth ? '+ 目录' : '+ 文件夹', { type: ButtonType.Normal })
            .height(this.isShortViewport() ? 23 : 26)
            .borderRadius(this.radius.btn)
            .fontSize(this.compactWidth ? 10 : 11)
            .fontColor(this.theme.fg)
            .backgroundColor(this.theme.btnSec)
            .border({ width: 1, color: this.theme.border })
            .padding({ left: this.compactWidth ? 6 : 9, right: this.compactWidth ? 6 : 9 })
            .onClick(() => { this.pickAndAddModFolder(); })
        }
      }
      .width('100%')

      if (this.modEntries.length === 0) {
        Column({ space: this.isShortViewport() ? 4 : 6 }) {
          Text('暂无 Mod')
            .fontSize(this.isShortViewport() ? 12 : 13)
            .fontColor(this.theme.fgSub)
            .fontWeight(FontWeight.Medium)
          Text(isPublic()
            ? '拖入 .zip / 文件夹 / .pck / .dll，会自动识别并整理'
            : '点右上角「+ 导入 zip」或「+ 文件夹」导入 Mod')
            .fontSize(this.isShortViewport() ? 10 : 11)
            .fontColor(this.theme.dim)
            .textAlign(TextAlign.Center)
          Text('多层压缩包、一个包含多个 Mod、清单缺字段都能处理')
            .fontSize(this.isShortViewport() ? 9.5 : 10)
            .fontColor(this.theme.dim)
            .textAlign(TextAlign.Center)
        }
        .width('100%')
        .padding({ left: 10, right: 10 })
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .borderRadius(this.radius.item)
        .backgroundColor(this.theme.bgInput)
        .border({ width: 1, color: this.theme.borderSoft, style: BorderStyle.Dashed })
      } else {
        Scroll() {
          Column({ space: this.isShortViewport() ? 4 : 6 }) {
            ForEach(this.modEntries, (m: ModEntry, idx: number) => {
              Row({ space: this.isShortViewport() ? 5 : 8 }) {
                // Monospace order badge (#01, #02, ...)
                Text('#' + (idx + 1).toString().padStart(2, '0'))
                  .fontSize(this.isShortViewport() ? 9 : 10)
                  .fontFamily('monospace')
                  .fontWeight(FontWeight.Bold)
                  .fontColor(m.enabled ? this.theme.onAccentSoft : this.theme.dim)
                  .backgroundColor(m.enabled ? this.theme.accentSoft : this.theme.bgCard)
                  .padding({
                    left: this.isShortViewport() ? 4 : 5,
                    right: this.isShortViewport() ? 4 : 5,
                    top: this.isShortViewport() ? 2 : 3,
                    bottom: this.isShortViewport() ? 2 : 3
                  })
                  .borderRadius(this.radius.chip)
                  .flexShrink(0)

                // Bounded info column: every row width('100%') + the flexible
                // text gets layoutWeight(1), so long names/chips ellipsize
                // instead of pushing into the action buttons.
                Column({ space: this.isShortViewport() ? 2 : 3 }) {
                  Row({ space: 4 }) {
                    Text(m.displayName)
                      .fontSize(this.isShortViewport() ? 11 : 12)
                      .fontColor(m.enabled ? this.theme.fg : this.theme.fgSub)
                      .fontWeight(FontWeight.Medium)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)

                    if (this.versionLabel(m.version).length > 0) {
                      Text(this.versionLabel(m.version))
                        .fontSize(this.isShortViewport() ? 9 : 10)
                        .fontColor(this.theme.fgSub)
                        .fontWeight(FontWeight.Medium)
                        .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                        .borderRadius(this.radius.chip)
                        .backgroundColor(this.theme.bgCard)
                    }
                    if (m.hasDll) {
                      Text('DLL')
                        .fontSize(this.isShortViewport() ? 9 : 10)
                        .fontColor(this.theme.ok)
                        .fontWeight(FontWeight.Medium)
                        .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                        .borderRadius(this.radius.chip)
                        .backgroundColor(this.theme.okSoft)
                    }
                    if (this.modIncompatReason(m).length > 0) {
                      Text(this.modIncompatReason(m))
                        .fontSize(this.isShortViewport() ? 9 : 10)
                        .fontColor(this.theme.err)
                        .fontWeight(FontWeight.Medium)
                        .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                        .borderRadius(this.radius.chip)
                        .backgroundColor(this.theme.errSoft)
                    }
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)

                  Row({ space: 4 }) {
                    if (m.kind === 'autoload') {
                      Text('脚本')
                        .fontSize(this.isShortViewport() ? 9 : 10)
                        .fontColor(this.theme.info)
                        .fontWeight(FontWeight.Medium)
                        .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                        .borderRadius(this.radius.chip)
                        .backgroundColor(this.theme.infoSoft)
                    }
                    if (m.isDirEntry) {
                      Text('目录')
                        .fontSize(this.isShortViewport() ? 9 : 10)
                        .fontColor(this.theme.fgSub)
                        .fontWeight(FontWeight.Medium)
                        .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                        .borderRadius(this.radius.chip)
                        .backgroundColor(this.theme.bgCard)
                    } else if (m.kind === 'content') {
                      Text(m.hasManifest ? '资源' : '缺清单')
                        .fontSize(this.isShortViewport() ? 9 : 10)
                        .fontColor(m.hasManifest ? this.theme.info : this.theme.warn)
                        .fontWeight(FontWeight.Medium)
                        .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                        .borderRadius(this.radius.chip)
                        .backgroundColor(m.hasManifest ? this.theme.infoSoft : this.theme.warnSoft)
                    }
                    Text(m.fileName + ' · ' + (m.isDirEntry
                      ? (m.files.toString() + ' 文件 · ' + formatBytes(m.bytes))
                      : formatBytes(m.bytes)))
                      .fontSize(this.isShortViewport() ? 9.5 : 10)
                      .fontFamily('monospace')
                      .fontColor(this.theme.dim)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center)
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                .constraintSize({ minWidth: 0 })

                Row({ space: this.isShortViewport() ? 3 : 4 }) {
                  Stack({ alignContent: Alignment.Center }) {
                    Text('↑')
                      .fontSize(this.isShortViewport() ? 11 : 12)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.theme.fg)
                  }
                  .width(this.isShortViewport() ? 22 : 24)
                  .height(this.isShortViewport() ? 22 : 24)
                  .borderRadius(this.radius.btn)
                  .backgroundColor(this.theme.bgCard)
                  .border({ width: 1, color: this.theme.borderSoft })
                  .opacity(idx > 0 ? 1.0 : 0.32)
                  .enabled(idx > 0)
                  .onClick(() => {
                    if (idx > 0) {
                      this.moveMod(m.fileName, -1);
                    }
                  })

                  Stack({ alignContent: Alignment.Center }) {
                    Text('↓')
                      .fontSize(this.isShortViewport() ? 11 : 12)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.theme.fg)
                  }
                  .width(this.isShortViewport() ? 22 : 24)
                  .height(this.isShortViewport() ? 22 : 24)
                  .borderRadius(this.radius.btn)
                  .backgroundColor(this.theme.bgCard)
                  .border({ width: 1, color: this.theme.borderSoft })
                  .opacity(idx < this.modEntries.length - 1 ? 1.0 : 0.32)
                  .enabled(idx < this.modEntries.length - 1)
                  .onClick(() => {
                    if (idx < this.modEntries.length - 1) {
                      this.moveMod(m.fileName, 1);
                    }
                  })

                  Stack({ alignContent: Alignment.Center }) {
                    Text('×')
                      .fontSize(this.isShortViewport() ? 12 : 13)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.theme.err)
                  }
                  .width(this.isShortViewport() ? 22 : 24)
                  .height(this.isShortViewport() ? 22 : 24)
                  .borderRadius(this.radius.btn)
                  .backgroundColor(this.theme.errSoft)
                  .border({ width: 1, color: this.theme.border })
                  .onClick(() => { this.removeMod(m.fileName); })

                  Toggle({ type: ToggleType.Switch, isOn: m.enabled })
                    .selectedColor(this.theme.accent)
                    .scale({ x: this.isShortViewport() ? 0.78 : 0.86, y: this.isShortViewport() ? 0.78 : 0.86 })
                    .onChange((on: boolean) => { this.toggleMod(m.fileName, on); })
                }
                .alignItems(VerticalAlign.Center)
                .flexShrink(0)
              }
              .width('100%')
              .padding({
                left: this.isShortViewport() ? 7 : 10,
                right: this.isShortViewport() ? 5 : 8,
                top: this.isShortViewport() ? 5 : 7,
                bottom: this.isShortViewport() ? 5 : 7
              })
              .borderRadius(this.radius.item)
              .backgroundColor(m.enabled ? this.theme.bgCardAlt : this.theme.bgInput)
              .border({
                width: 1,
                color: m.enabled ? this.theme.borderSoft : this.theme.border
              })
              .animation({ duration: this.animMs(150), curve: Curve.FastOutSlowIn })
            }, (m: ModEntry, idx: number) => idx.toString() + '_' + m.fileName + '_' +
              (m.enabled ? '1' : '0') + '_' + (m.hasManifest ? 'j' : 'n') + '_' +
              m.version + '_' + m.bytes.toString() + '_' + this.modEntries.length.toString() + '_' +
              this.effectiveChannelId() + '_' + this.editVersionId)
          }
          .width('100%')
          .justifyContent(FlexAlign.Start)
          .alignItems(HorizontalAlign.Start)
          .padding({ bottom: 4 })
        }
        .layoutWeight(1)
        .width('100%')
        .align(Alignment.TopStart)
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring)
      }
    }
    .layoutWeight(1)
    .height('100%')
    .padding(this.isShortViewport() ? 7 : 11)
    .borderRadius(this.radius.card)
    .backgroundColor(this.theme.bgCard)
    .border({ width: 1, color: this.theme.border })
    .alignItems(HorizontalAlign.Start)
  }

  // Bottom Dock
  @Builder
  launchDock() {
    Row({ space: 14 }) {
      if (this.busy) {
        Column({ space: 5 }) {
          Row({ space: 8 }) {
            LoadingProgress()
              .width(15)
              .height(15)
              .color(this.theme.accent)
            Text(this.progressPhase.length > 0 ? this.progressPhase : '处理中')
              .fontSize(12)
              .fontColor(this.theme.accent)
              .fontWeight(FontWeight.Medium)
            if (this.progressStepText.length > 0) {
              Text(this.progressStepText)
                .fontSize(10)
                .fontColor(this.theme.onAccentSoft)
                .fontWeight(FontWeight.Medium)
                .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                .borderRadius(this.radius.chip)
                .backgroundColor(this.theme.accentSoft)
            }
            Text(this.progressDetail)
              .fontSize(11)
              .fontColor(this.theme.fgSub)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
            if (this.progressPercent >= 0) {
              Text(this.progressPercent.toString() + '%')
                .fontSize(11)
                .fontFamily('monospace')
                .fontColor(this.theme.accent)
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
            .height(4)
            .color(this.theme.accent)
            .backgroundColor(this.theme.bgTrack)
            .style({ strokeWidth: 4, enableSmoothEffect: this.animOn })
        }
        .layoutWeight(1)
        .transition(
          TransitionEffect.OPACITY
            .combine(TransitionEffect.translate({ y: 6 }))
            .animation({ duration: this.animMs(180), curve: Curve.FastOutSlowIn })
        )
      } else {
        Row({ space: 10 }) {
          Circle({ width: 8, height: 8 })
            .fill(this.activeRuntimeCompat().level === 'error'
              ? this.theme.err
              : ((this.activeRuntimeCompat().level === 'warn' || this.enabledIncompatibleModsCount() > 0 || !isVersionReady(this.editVersionId))
                ? this.theme.warn
                : this.theme.ok))

          Column({ space: 2 }) {
            Text(this.activeRuntimeCompat().level !== 'ok'
              ? ('⚠ ' + this.activeRuntimeCompat().reason)
              : (this.enabledIncompatibleModsCount() > 0
                ? ('⚠ 有 ' + this.enabledIncompatibleModsCount().toString() + ' 个已启用 Mod 不适配当前游戏/运行时')
                : (this.statusTip.length > 0
                  ? this.statusTip
                  : (!this.downloadPermGranted
                    ? '需要授予下载目录权限'
                    : (isVersionReady(this.editVersionId) ? '准备就绪' : '请导入或一键安装游戏包')))))
              .fontSize(12)
              .fontColor(this.activeRuntimeCompat().level === 'error'
                ? this.theme.err
                : ((this.activeRuntimeCompat().level === 'warn' || this.enabledIncompatibleModsCount() > 0)
                  ? this.theme.warn
                  : this.theme.fg))
              .fontWeight(FontWeight.Medium)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })

            Text((this.activeRuntimeChannel()?.installed
              ? channelShortLabel(this.activeRuntimeChannel()!.channel, this.activeRuntimeChannel()!)
              : (this.effectiveChannelId() + '（未安装）')) +
              ' · ' +
              gameEngineLabel(this.activeGameEngineKind()) +
              ' · ' +
              (this.selectedVersionMeta() !== undefined ? this.selectedVersionMeta()!.name : '未选择游戏包') +
              ' · ' + this.windowModeLabel(this.editWindowMode) +
              (this.editResWidth > 0 ? (' ' + this.currentResolutionSummary()) : '') +
              ' · ' + this.editScale.toFixed(2) + 'x' +
              (' · Mod ' + this.modEnabledCount.toString() + '/' + this.modTotalCount.toString()) +
              (this.activeGameEngineKind() === 'sts2'
                ? (' · 槽位 ' + this.settings.activeSaveSlot.toString())
                : ''))
              .fontSize(10)
              .fontFamily('monospace')
              .fontColor(this.theme.dim)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)
      }

      Button({ type: ButtonType.Normal }) {
        Row({ space: this.isShortViewport() ? 5 : 7 }) {
          if (this.busy) {
            LoadingProgress()
              .width(this.isShortViewport() ? 13 : 15)
              .height(this.isShortViewport() ? 13 : 15)
              .color(this.theme.dim)
          }
          Text(this.busy ? '准备中…' : '启动游戏')
            .fontSize(this.isShortViewport() ? 12 : 13)
            .fontWeight(FontWeight.Bold)
            .fontColor(isVersionReady(this.editVersionId) && !this.busy ? this.theme.accentText : this.theme.dim)
        }
      }
      .height(this.isShortViewport() ? 33 : 40)
      .borderRadius(this.radius.btn)
      .padding({ left: this.isShortViewport() ? 18 : 26, right: this.isShortViewport() ? 18 : 26 })
      .backgroundColor(isVersionReady(this.editVersionId) && !this.busy ? this.theme.accent : this.theme.bgTrack)
      .scale({ x: this.launchPressed ? 0.97 : 1.0, y: this.launchPressed ? 0.97 : 1.0 })
      .animation({ duration: this.animMs(120), curve: Curve.FastOutSlowIn })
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
    .height(this.isShortViewport() ? 44 : 60)
    .padding({
      left: this.isShortViewport() ? 12 : 16,
      right: this.isShortViewport() ? 12 : 16,
      top: this.isShortViewport() ? 5 : 0,
      bottom: this.isShortViewport() ? 5 : 0
    })
    .backgroundColor(this.theme.bgDock)
    .border({ width: { top: 1 }, color: this.theme.border })
    .alignItems(VerticalAlign.Center)
  }

  // Animated drag-and-drop overlay
  @Builder
  dropOverlay() {
    Column({ space: 10 }) {
      Column({ space: 8 }) {
        Text('松开以导入文件')
          .fontSize(20)
          .fontColor(this.theme.accent)
          .fontWeight(FontWeight.Medium)
        Text('支持游戏包 (.pck / .zip / 文件夹)、运行时包 (.zip) 及 Mod')
          .fontSize(13)
          .fontColor(this.theme.fgSub)
      }
      .padding({ left: 42, right: 42, top: 32, bottom: 32 })
      .borderRadius(this.radius.modal)
      .backgroundColor(this.theme.bgCard)
      .border({ width: 2, color: this.theme.accent, style: BorderStyle.Dashed })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgOverlay)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .hitTestBehavior(HitTestMode.None)
    .transition(
      TransitionEffect.OPACITY
        .combine(TransitionEffect.scale({ x: 0.97, y: 0.97 }))
        .animation({ duration: this.animMs(160), curve: Curve.FastOutSlowIn })
    )
  }

  // One-Click Install Modal
  @Builder
  oneClickModal() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(this.theme.bgOverlay)
        .onClick(() => {
          if (!this.ocRunning) {
            this.showOneClick = false;
          }
        })

      Scroll() {
        Column({ space: this.isShortViewport() ? 8 : 14 }) {
          Row() {
            Column({ space: 3 }) {
              Text('一键安装')
                .fontSize(this.isShortViewport() ? 16 : 18)
                .fontColor(this.theme.fg)
                .fontWeight(FontWeight.Medium)
              Text('下载并自动部署 3.0 CoreCLR ZIP 运行时与 Diet 精简游戏包')
                .fontSize(this.isShortViewport() ? 11 : 12)
                .fontColor(this.theme.fgSub)
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Row({ space: 8 }) {
              QuarkBackupButton({
                theme: this.theme,
                radius: this.radius,
                btnHeight: this.isShortViewport() ? 26 : 30,
                onOpen: () => { this.showQuarkBackup = true; }
              })

              if (!this.ocRunning) {
                Button('×', { type: ButtonType.Normal })
                  .width(this.isShortViewport() ? 26 : 30)
                  .height(this.isShortViewport() ? 26 : 30)
                  .borderRadius(this.radius.btn)
                  .fontSize(this.isShortViewport() ? 14 : 16)
                  .fontColor(this.theme.fgSub)
                  .backgroundColor(this.theme.btnSec)
                  .onClick(() => { this.showOneClick = false; })
              }
            }
            .alignItems(VerticalAlign.Center)
          }
          .width('100%')

          Row({ space: 4 }) {
            ForEach(SOURCE_OPTIONS, (opt: SegmentedOption) => {
              Button(opt.label, { type: ButtonType.Normal })
                .height(this.isShortViewport() ? 26 : 30)
                .borderRadius(this.radius.btn)
                .fontSize(this.isShortViewport() ? 11 : 12)
                .layoutWeight(1)
                .backgroundColor(this.ocSourceMode === opt.id ? this.theme.accentSoft : Color.Transparent)
                .fontColor(this.ocSourceMode === opt.id ? this.theme.onAccentSoft : this.theme.fgSub)
                .enabled(!this.ocRunning)
                .animation({ duration: this.animMs(150), curve: Curve.FastOutSlowIn })
                .onClick(() => {
                  this.ocSourceMode = opt.id;
                  this.saveOneClickPrefs();
                })
            }, (opt: SegmentedOption) => opt.id)
          }
          .width('100%')
          .padding(3)
          .borderRadius(this.radius.item)
          .backgroundColor(this.theme.bgInput)

          Column({ space: 4 }) {
            Row() {
              Text('下载源 / 自定义镜像 URL')
                .fontSize(11)
                .fontColor(this.theme.dim)
                .layoutWeight(1)
              if (this.ocMirrorUrl.length > 0 && !this.ocRunning) {
                Text('清空')
                  .fontSize(11)
                  .fontColor(this.theme.accent)
                  .onClick(() => {
                    this.ocMirrorUrl = '';
                    this.saveOneClickPrefs();
                  })
              }
            }.width('100%')

            TextInput({
              text: this.ocMirrorUrl,
              placeholder: '可选镜像基址或 release.json（如 http://192.168.31.10:8765/）'
            })
              .height(this.isShortViewport() ? 32 : 36)
              .padding({ left: 10, right: 10, top: 0, bottom: 0 })
              .fontSize(12)
              .fontColor(this.theme.fg)
              .placeholderColor(this.theme.dim)
              .backgroundColor(this.theme.bgInput)
              .borderRadius(this.radius.input)
              .enabled(!this.ocRunning)
              .onChange((v: string) => {
                this.ocMirrorUrl = v;
                if (v.trim().length > 0 && this.ocSourceMode !== 'custom') {
                  this.ocSourceMode = 'custom';
                }
                this.saveOneClickPrefs();
              })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: this.isShortViewport() ? 6 : 8 }) {
            Row({ space: 12 }) {
              if (this.ocRuntimeStatus === 'running') {
                LoadingProgress()
                  .width(18)
                  .height(18)
                  .color(this.theme.accent)
              } else {
                Circle({ width: 9, height: 9 })
                  .fill(this.stepColor(this.ocRuntimeStatus))
              }

              Column({ space: 2 }) {
                Row({ space: 8 }) {
                  Text('CoreCLR 运行时（ZIP）')
                    .fontSize(this.isShortViewport() ? 12 : 13)
                    .fontColor(this.theme.fg)
                    .fontWeight(FontWeight.Medium)
                  Text(this.stepLabel(this.ocRuntimeStatus))
                    .fontSize(10)
                    .fontColor(this.stepColor(this.ocRuntimeStatus))
                    .fontWeight(FontWeight.Medium)
                    .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                    .borderRadius(this.radius.chip)
                    .backgroundColor(this.ocRuntimeStatus === 'done'
                      ? this.theme.okSoft
                      : (this.ocRuntimeStatus === 'error' ? this.theme.errSoft : this.theme.bgCard))
                }
                Text(this.ocRuntimeNote)
                  .fontSize(11)
                  .fontColor(this.theme.dim)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Toggle({ type: ToggleType.Switch, isOn: this.ocInstallRuntime })
                .selectedColor(this.theme.accent)
                .enabled(!this.ocRunning)
                .onChange((on: boolean) => { this.ocInstallRuntime = on; })
            }
            .width('100%')
            .padding(this.isShortViewport() ? 8 : 12)
            .borderRadius(this.radius.item)
            .backgroundColor(this.theme.bgCardAlt)
            .border({ width: this.ocRuntimeStatus === 'running' ? 1 : 0, color: this.theme.borderHi })
            .animation({ duration: this.animMs(160), curve: Curve.FastOutSlowIn })

            Row({ space: 12 }) {
              if (this.ocDietStatus === 'running') {
                LoadingProgress()
                  .width(18)
                  .height(18)
                  .color(this.theme.accent)
              } else {
                Circle({ width: 9, height: 9 })
                  .fill(this.stepColor(this.ocDietStatus))
              }

              Column({ space: 2 }) {
                Row({ space: 8 }) {
                  Text('Diet 精简游戏包')
                    .fontSize(this.isShortViewport() ? 12 : 13)
                    .fontColor(this.theme.fg)
                    .fontWeight(FontWeight.Medium)
                  Text(this.stepLabel(this.ocDietStatus))
                    .fontSize(10)
                    .fontColor(this.stepColor(this.ocDietStatus))
                    .fontWeight(FontWeight.Medium)
                    .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                    .borderRadius(this.radius.chip)
                    .backgroundColor(this.ocDietStatus === 'done'
                      ? this.theme.okSoft
                      : (this.ocDietStatus === 'error' ? this.theme.errSoft : this.theme.bgCard))
                }
                Text(this.ocDietNote)
                  .fontSize(11)
                  .fontColor(this.theme.dim)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Toggle({ type: ToggleType.Switch, isOn: this.ocInstallDiet })
                .selectedColor(this.theme.accent)
                .enabled(!this.ocRunning)
                .onChange((on: boolean) => { this.ocInstallDiet = on; })
            }
            .width('100%')
            .padding(this.isShortViewport() ? 8 : 12)
            .borderRadius(this.radius.item)
            .backgroundColor(this.theme.bgCardAlt)
            .border({ width: this.ocDietStatus === 'running' ? 1 : 0, color: this.theme.borderHi })
            .animation({ duration: this.animMs(160), curve: Curve.FastOutSlowIn })
          }
          .width('100%')

          if (this.ocRunning) {
            Column({ space: 6 }) {
              Row() {
                Text(this.progressPhase)
                  .fontSize(12)
                  .fontColor(this.theme.accent)
                  .fontWeight(FontWeight.Medium)
                Blank()
                Text(this.progressPercent >= 0 ? (this.progressPercent.toString() + '%') : '处理中…')
                  .fontSize(12)
                  .fontColor(this.theme.fgSub)
              }
              .width('100%')

              Progress({
                value: this.progressPercent >= 0 ? this.progressPercent : 35,
                total: 100,
                type: ProgressType.Linear
              })
                .width('100%')
                .height(5)
                .color(this.theme.accent)
                .backgroundColor(this.theme.bgTrack)
                .style({ strokeWidth: 5, enableSmoothEffect: this.animOn })

              Text(this.progressDetail)
                .fontSize(11)
                .fontColor(this.theme.dim)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .width('100%')
            .padding(this.isShortViewport() ? 8 : 12)
            .borderRadius(this.radius.item)
            .backgroundColor(this.theme.bgInput)
          } else if (this.ocMessage.length > 0) {
            Text(this.ocMessage)
              .fontSize(12)
              .fontColor(this.ocRuntimeStatus === 'error' || this.ocDietStatus === 'error' ? this.theme.err : this.theme.ok)
              .width('100%')
              .padding(this.isShortViewport() ? 8 : 10)
              .borderRadius(this.radius.item)
              .backgroundColor(this.theme.bgInput)
          }

          Row({ space: 10 }) {
            if (this.ocRunning) {
              Button('取消下载', { type: ButtonType.Normal })
                .height(this.isShortViewport() ? 34 : 38)
                .borderRadius(this.radius.btn)
                .fontSize(this.isShortViewport() ? 12 : 13)
                .fontColor(this.theme.err)
                .backgroundColor(this.theme.errSoft)
                .layoutWeight(1)
                .onClick(() => { this.cancelActiveDownload(); })
            } else {
              Button('关闭', { type: ButtonType.Normal })
                .height(this.isShortViewport() ? 34 : 38)
                .borderRadius(this.radius.btn)
                .fontSize(this.isShortViewport() ? 12 : 13)
                .fontColor(this.theme.fgSub)
                .backgroundColor(this.theme.btnSec)
                .width(this.isShortViewport() ? 88 : 100)
                .onClick(() => { this.showOneClick = false; })

              Button('开始安装', { type: ButtonType.Normal })
                .height(this.isShortViewport() ? 34 : 38)
                .borderRadius(this.radius.btn)
                .fontSize(this.isShortViewport() ? 12 : 13)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.ocInstallRuntime || this.ocInstallDiet ? this.theme.accentText : this.theme.dim)
                .backgroundColor(this.ocInstallRuntime || this.ocInstallDiet ? this.theme.accent : this.theme.bgTrack)
                .layoutWeight(1)
                .enabled(this.ocInstallRuntime || this.ocInstallDiet)
                .onClick(() => { this.startOneClick(); })
            }
          }
          .width('100%')
        }
        .width('100%')
      }
      .width(this.isShortViewport() ? '94%' : '92%')
      .constraintSize({ maxWidth: 480, maxHeight: '90%' })
      .align(Alignment.TopStart)
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)
      .padding(this.isShortViewport() ? 12 : 20)
      .borderRadius(this.radius.modal)
      .backgroundColor(this.theme.bgCard)
      .border({ width: 1, color: this.theme.border })
      .shadow({ radius: 24, color: this.theme.isDark ? '#60000000' : '#28000000', offsetX: 0, offsetY: 8 })
      .transition(
        TransitionEffect.OPACITY
          .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }))
          .animation({ duration: this.animMs(180), curve: Curve.FastOutSlowIn })
      )
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.Center)
  }

  @Builder
  permissionBanner() {
    Row({ space: this.isShortViewport() ? 8 : 10 }) {
      Column({ space: 2 }) {
        Text('需要下载目录权限')
          .fontSize(this.isShortViewport() ? 11 : 12)
          .fontColor(this.theme.warn)
          .fontWeight(FontWeight.Medium)
        Text('授予 Download/HSL 读写权限后即可初始化配置、下载游戏包与导入 Mod')
          .fontSize(10)
          .fontColor(this.theme.fgSub)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Button('授予权限', { type: ButtonType.Normal })
        .height(this.isShortViewport() ? 24 : 28)
        .borderRadius(this.radius.btn)
        .padding({ left: this.isShortViewport() ? 10 : 12, right: this.isShortViewport() ? 10 : 12 })
        .fontSize(this.isShortViewport() ? 10 : 11)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.theme.accentText)
        .backgroundColor(this.theme.accent)
        .onClick(() => { this.requestPermFromUi(); })
    }
    .width('100%')
    .padding({
      left: this.isShortViewport() ? 10 : 14,
      right: this.isShortViewport() ? 10 : 14,
      top: this.isShortViewport() ? 4 : 8,
      bottom: this.isShortViewport() ? 4 : 8
    })
    .backgroundColor(this.theme.warnSoft)
    .border({ width: { bottom: 1 }, color: this.theme.warn })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  jitAclBanner() {
    Row({ space: 8 }) {
      Text('当前签名未授予 ALLOW_WRITABLE_CODE_MEMORY (JIT ACL)，启动游戏将被系统拦截；真机请使用 HoKit / DevEco 带 ACL 签名')
        .fontSize(this.isShortViewport() ? 10 : 11)
        .fontColor(this.theme.err)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      Text('×')
        .fontSize(13)
        .fontColor(this.theme.err)
        .padding({ left: 6, right: 2 })
        .onClick(() => { this.jitBannerDismissed = true; })
    }
    .width('100%')
    .padding({
      left: this.isShortViewport() ? 10 : 14,
      right: this.isShortViewport() ? 10 : 14,
      top: this.isShortViewport() ? 3 : 5,
      bottom: this.isShortViewport() ? 3 : 5
    })
    .backgroundColor(this.theme.errSoft)
    .border({ width: { bottom: 1 }, color: this.theme.err })
    .alignItems(VerticalAlign.Center)
  }

  build() {
    Stack() {
      Column() {
        this.topAppBar()

        if (!this.downloadPermGranted) {
          this.permissionBanner()
        }

        if (!this.jitPermOk && !this.jitBannerDismissed) {
          this.jitAclBanner()
        }

        if (this.isNarrowWidth()) {
          Column({ space: 6 }) {
            Row({ space: 4 }) {
              Button('运行时与游戏包', { type: ButtonType.Normal })
                .height(28)
                .layoutWeight(1)
                .borderRadius(this.radius.btn)
                .fontSize(11)
                .fontWeight(this.compactTab === 0 ? FontWeight.Medium : FontWeight.Normal)
                .backgroundColor(this.compactTab === 0 ? this.theme.accent : Color.Transparent)
                .fontColor(this.compactTab === 0 ? this.theme.accentText : this.theme.fgSub)
                .onClick(() => { this.compactTab = 0; })

              Button('启动配置', { type: ButtonType.Normal })
                .height(28)
                .layoutWeight(1)
                .borderRadius(this.radius.btn)
                .fontSize(11)
                .fontWeight(this.compactTab === 1 ? FontWeight.Medium : FontWeight.Normal)
                .backgroundColor(this.compactTab === 1 ? this.theme.accent : Color.Transparent)
                .fontColor(this.compactTab === 1 ? this.theme.accentText : this.theme.fgSub)
                .onClick(() => { this.compactTab = 1; })

              Button('Mod (' + this.modEnabledCount.toString() + '/' + this.modTotalCount.toString() + ')',
                { type: ButtonType.Normal })
                .height(28)
                .layoutWeight(1)
                .borderRadius(this.radius.btn)
                .fontSize(11)
                .fontWeight(this.compactTab === 2 ? FontWeight.Medium : FontWeight.Normal)
                .backgroundColor(this.compactTab === 2 ? this.theme.accent : Color.Transparent)
                .fontColor(this.compactTab === 2 ? this.theme.accentText : this.theme.fgSub)
                .onClick(() => { this.compactTab = 2; })
            }
            .width('100%')
            .padding(2)
            .borderRadius(this.radius.item)
            .backgroundColor(this.theme.bgCard)
            .border({ width: 1, color: this.theme.border })

            Row() {
              if (this.compactTab === 0) {
                this.packagesColumn()
              } else if (this.compactTab === 1) {
                this.configColumn()
              } else {
                this.modsColumn()
              }
            }
            .width('100%')
            .layoutWeight(1)
          }
          .width('100%')
          .layoutWeight(1)
          .padding(this.isShortViewport() ? 6 : 8)
        } else {
          Row({ space: this.isShortViewport() ? 6 : 10 }) {
            this.packagesColumn()
            this.configColumn()
            this.modsColumn()
          }
          .width('100%')
          .layoutWeight(1)
          .padding(this.isShortViewport() ? 6 : 10)
          .alignItems(VerticalAlign.Top)
        }

        this.launchDock()
      }
      .width('100%')
      .height('100%')
      .backgroundColor(this.theme.bgRoot)

      if (this.isDraggingOver) {
        this.dropOverlay()
      }

      if (this.showOneClick) {
        this.oneClickModal()
      }

      if (this.showQuarkBackup) {
        QuarkBackupModal({
          theme: this.theme,
          radius: this.radius,
          animMs: this.animMs(180),
          onClose: () => { this.showQuarkBackup = false; }
        })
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
      const nextCompactH: boolean = h > 0 && h < 520;
      const nextCompactW: boolean = w > 0 && w < 960;
      if (nextCompactH !== this.compactLayout) {
        this.compactLayout = nextCompactH;
      }
      if (nextCompactW !== this.compactWidth) {
        this.compactWidth = nextCompactW;
      }
    })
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
