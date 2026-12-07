import { abilityAccessCtrl, bundleManager, common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { resourceManager } from '@kit.LocalizationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import {
  storageRoot, isPublic, DOWNLOAD_PERM, initStorage, fallbackToSandboxStorage,
  hasDownloadPermission, checkDownloadPermission, setDownloadPermissionState,
  isCacheSyncedFor, copyFileWithProgress, formatIoError, GAME_CACHE
} from './GameStorage';
import { applyConsole, applyDisplay, applyFastMode } from './Console';
import {
  ensureInitialSaveMigration, reconcileActiveSlotFromUserData, mirrorActiveSlotToUserData
} from './SaveSlots';
import { GameEngineKind } from './Runtimes';
import entry from 'libentry.so';
import { ProgressCallback, formatBytes } from './Theme';

// One JSON file per version / instance. No database: the state is tiny, the
// payload is huge, and a readable tree beats an opaque store when debugging
// imports on a device.

export interface VersionMeta {
  id: string;
  name: string;
  importedAt: number;
  pckBytes: number;
  hasData: boolean;
  // Plan D: 'astc' (diet, GPU-native) | 'desktop' (raw Steam BC7/PNG) | 'unknown'.
  // Optional so meta.json files written by older builds keep parsing.
  textureFormat?: string;
  engineKind?: GameEngineKind;
}

export interface InstanceMeta {
  id: string;
  name: string;
  versionId: string;
  mods: string[];
  modOrder?: string[];
  renderScale: number;
  windowMode: string; // 'fullscreen' | 'windowed' | 'borderless'
  resWidth: number;   // 0 = auto (follow window)
  resHeight: number;  // 0 = auto (follow window)
  particleDensity?: string; // 'full' | 'simple' | 'none' (cosmetic; default 'none')
  fastMode?: string;       // 'normal' | 'fast' | 'instant' (game's own animation speed)
  keepScreenOn: boolean;
  mpHost: string;
  consoleUnlocked: boolean;
  runtimeChannel?: string;
  engineKind?: GameEngineKind;
  extraArgs?: string;
  createdAt: number;
  lastPlayed: number;
}

export interface ModEntry {
  fileName: string;   // key inside mods/: a directory name or a flat file name
  stem: string;
  ext: string;        // 'dir' for directory mods, else pck/dll
  bytes: number;
  enabled: boolean;
  hasManifest: boolean;
  displayName: string;
  version: string;
  autoload: string;
  hasDll: boolean;
  hasPck: boolean;
  isDirEntry: boolean;
  files: number;
  // loader: directory mod (RitsuLib/RandomForeseer style, keeps its own tree);
  // autoload: Godot script entry; content: resources only;
  // pck+dll / dll: needs the CoreCLR runtime.
  kind: string;
}

interface ModManifestJson {
  id?: string;
  name?: string;
  version?: string;
  autoload?: string;
  script?: string;
  has_pck?: boolean;
  has_dll?: boolean;
  affects_gameplay?: boolean;
}

export interface LauncherSettings {
  selectedInstanceId: string;
  defaultRenderScale: number;
  confirmBeforeDelete: boolean;
  showTechnicalPaths: boolean;
  installSource: string; // 'auto' | 'cdn' | 'github' | 'custom'
  customMirrorUrl?: string;
  customRuntimeUrl: string;
  customDietUrl: string;
  uiTheme: string;       // 'crimson' | 'blue' | 'teal' | 'violet' | 'slate'
  uiRadius: string;      // 'sharp' | 'compact' | 'rounded'
  uiAnimations: boolean;
  runtimeChannel: string; // 'coreclr' (HSL 3.0 single-HAP ZIP runtime)
  activeSaveSlot: number; // global 1..3 (see SaveSlots.ets)
  // Experimental: also warm MOD shaders by mounting mods during the overlay.
  // Honoured only on CoreCLR with at least one enabled mod (see prepareLaunch).
  modWarmupEnabled: boolean;
  // Built-in helpers are not user mods: they are launcher options.
  // Performance tuning (GcTune + VfxPrewarm) is on by default; the diagnostic
  // probe writes a log every frame, so it is off unless asked for.
  perfTuningEnabled: boolean;
  probeEnabled: boolean;
  // Incremented when default theme migrations run (v2: 'blue'/'light' -> 'crimson').
  themeVersion?: number;
  // Incremented when default runtime channel migrations run (v3: 'coreclr' ZIP default).
  channelVersion?: number;
}

const TAG: string = 'HSLStore';
const DOMAIN: number = 0x3307;

let FILES: string = '';
let SANDBOX: string = '/data/storage/el2/base/files';
let APP_FILES: string = '/data/storage/el2/base/files';
// Provided by EntryAbility: only the ability can read packaged rawfiles, and the
// super-warm Maleoon 935 PSO cache ships as one.
let RES_MGR: resourceManager.ResourceManager | undefined = undefined;

let CACHED_TOKEN_ID: number = -1;
let pendingPermissionRequest: Promise<boolean> | undefined = undefined;

function resolveSelfTokenId(): number {
  if (CACHED_TOKEN_ID > 0) {
    return CACHED_TOKEN_ID;
  }
  try {
    const info = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
    if (info.appInfo !== undefined && info.appInfo !== null && info.appInfo.accessTokenId > 0) {
      CACHED_TOKEN_ID = info.appInfo.accessTokenId;
      return CACHED_TOKEN_ID;
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'getBundleInfoForSelfSync failed: %{public}s', formatIoError(e as Object));
  }
  return -1;
}

/**
 * Checks whether `ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY` is currently
 * granted, using `checkAccessTokenSync` with a safe fallback. Never throws.
 */
export function isDownloadPermissionGranted(): boolean {
  if (storageRoot().length > 0 && !isPublic()) {
    setDownloadPermissionState(true);
    return true;
  }
  try {
    const tokenId: number = resolveSelfTokenId();
    if (tokenId > 0) {
      const at = abilityAccessCtrl.createAtManager();
      const status = at.checkAccessTokenSync(tokenId, DOWNLOAD_PERM);
      const granted: boolean = status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
      setDownloadPermissionState(granted);
      return granted;
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'isDownloadPermissionGranted failed: %{public}s', formatIoError(e as Object));
  }
  return hasDownloadPermission();
}

function isPublicStoragePath(path: string): boolean {
  if (FILES.length === 0 || !isPublic()) {
    return false;
  }
  return path === FILES || path.startsWith(FILES + '/');
}

function isPublicStorageWritable(): boolean {
  if (FILES.length === 0) {
    return false;
  }
  if (isPublic() && !isDownloadPermissionGranted()) {
    return false;
  }
  return true;
}

function publicStorageBlockReason(): string {
  if (FILES.length === 0) {
    return '存储目录尚未初始化，请重新进入应用或授予下载目录权限';
  }
  if (isPublic() && !isDownloadPermissionGranted()) {
    return '未授予下载目录读写权限，请先允许访问「下载目录」后再试';
  }
  return '公共存储目录不可写';
}

/**
 * Checks download directory permission and, if missing, prompts the user once
 * (falling back to per-app settings only when the system dialog was suppressed).
 * In sandbox mode (`!isPublic()`), initializes core directories and returns true
 * immediately without requesting any system permission.
 * Syncs `hslDownloadPermGranted` and bumps `hslStorageTick`.
 */
export async function ensureDownloadPermission(
  ctx: common.UIAbilityContext,
  allowSettingsFallback: boolean = true
): Promise<boolean> {
  try {
    if (ctx.applicationInfo.accessTokenId > 0) {
      CACHED_TOKEN_ID = ctx.applicationInfo.accessTokenId;
    }
  } catch (e) {
  }
  if (storageRoot().length === 0) {
    initStorage(ctx);
  }
  if (!isPublic()) {
    if (FILES.length === 0 || !exists(versionsDir()) || !exists(instancesDir()) ||
      !exists(modsDir()) || !exists(inboxDir())) {
      storeInit(ctx.filesDir, ctx.resourceManager);
    }
    setDownloadPermissionState(true);
    AppStorage.setOrCreate<boolean>('hslDownloadPermGranted', true);
    AppStorage.setOrCreate<number>('hslStorageTick', Date.now());
    return true;
  }
  if (isDownloadPermissionGranted()) {
    checkDownloadPermission(ctx);
    if (FILES.length === 0 || !exists(versionsDir()) || !exists(instancesDir())) {
      initStorage(ctx);
      storeInit(ctx.filesDir, ctx.resourceManager);
    }
    AppStorage.setOrCreate<boolean>('hslDownloadPermGranted', true);
    return true;
  }
  if (pendingPermissionRequest !== undefined) {
    return await pendingPermissionRequest;
  }
  pendingPermissionRequest = (async (): Promise<boolean> => {
    let granted: boolean = false;
    let fellBackToSandbox: boolean = false;
    try {
      const at = abilityAccessCtrl.createAtManager();
      hilog.info(DOMAIN, TAG, 'requesting READ_WRITE_DOWNLOAD_DIRECTORY');
      const res = await at.requestPermissionsFromUser(ctx, [DOWNLOAD_PERM]);
      granted = res.authResults.length > 0 && res.authResults[0] === 0;
      if (!granted && allowSettingsFallback) {
        const dialogShown: boolean = res.dialogShownResults !== undefined &&
          res.dialogShownResults.length > 0 && res.dialogShownResults[0];
        if (!dialogShown) {
          try {
            const setting = await at.requestPermissionOnSetting(ctx, [DOWNLOAD_PERM]);
            granted = setting.length > 0 && setting[0] === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
          } catch (se) {
            const sErr = se as BusinessError;
            hilog.warn(DOMAIN, TAG, 'requestPermissionOnSetting failed: %{public}s', JSON.stringify(se));
            if (sErr.code === 12100001 || sErr.code === 801) {
              fallbackToSandboxStorage(ctx, 'requestPermissionOnSetting code=' + sErr.code.toString());
              storeInit(ctx.filesDir, ctx.resourceManager);
              setDownloadPermissionState(true);
              granted = true;
              fellBackToSandbox = true;
            }
          }
        }
      }
    } catch (e) {
      const be = e as BusinessError;
      hilog.error(DOMAIN, TAG, 'ensureDownloadPermission failed: %{public}s', JSON.stringify(e));
      if (be.code === 12100001 || be.code === 801) {
        fallbackToSandboxStorage(ctx, 'requestPermissionsFromUser code=' + be.code.toString());
        storeInit(ctx.filesDir, ctx.resourceManager);
        setDownloadPermissionState(true);
        granted = true;
        fellBackToSandbox = true;
      } else {
        granted = false;
      }
    }
    if (granted && !fellBackToSandbox) {
      initStorage(ctx);
      storeInit(ctx.filesDir, ctx.resourceManager);
    }
    checkDownloadPermission(ctx);
    AppStorage.setOrCreate<boolean>('hslDownloadPermGranted', granted);
    AppStorage.setOrCreate<number>('hslStorageTick', Date.now());
    return granted;
  })();
  try {
    return await pendingPermissionRequest;
  } finally {
    pendingPermissionRequest = undefined;
  }
}

export function sharedRoot(): string {
  return storageRoot();
}

export function storeInit(sandboxFilesDir: string,
  resMgr?: resourceManager.ResourceManager,
  appFiles?: string): void {
  if (sandboxFilesDir.length > 0) {
    SANDBOX = sandboxFilesDir;
  }
  if (appFiles !== undefined && appFiles.length > 0) {
    APP_FILES = appFiles;
  }
  if (resMgr !== undefined) {
    RES_MGR = resMgr;
  }
  const root: string = storageRoot();
  FILES = root.length > 0 ? root : SANDBOX + '/HSL';
  mkdirp(SANDBOX + '/games');
  if (isPublicStorageWritable()) {
    mkdirp(FILES);
    mkdirp(versionsDir());
    mkdirp(instancesDir());
    mkdirp(modsDir());
    mkdirp(inboxDir());
    migrateInstanceTrees();
    migrateLegacyLayout();
    adoptLegacyMods();
  }
  // Drop stale extraction dirs from interrupted imports (both sandbox and public staging).
  const tmp: string = SANDBOX + '/import-tmp';
  try {
    const names: string[] = fs.listFileSync(tmp);
    for (let i = 0; i < names.length; i++) {
      removeTree(tmp + '/' + names[i]);
    }
  } catch (e) {
  }
  if (isPublicStorageWritable()) {
    try {
      const pubNames: string[] = fs.listFileSync(versionsDir());
      for (let i = 0; i < pubNames.length; i++) {
        if (pubNames[i].startsWith('.unpack_')) {
          removeTree(versionsDir() + '/' + pubNames[i]);
        }
      }
    } catch (e) {
    }
  }
  console.info(TAG, 'layout public=' + FILES + ' sandbox=' + SANDBOX);
}

// Old builds kept instances under the app sandbox (<files>/profiles/<id>),
// which the runtime bundle cannot reach. Move every instance tree into the
// shared Download/HSL/instances/<id>/ once, keeping mods, saves and logs.
function migrateInstanceTrees(): void {
  const legacy: string = SANDBOX + '/profiles';
  if (!exists(legacy)) {
    return;
  }
  const dirs: string[] = listDirs(legacy);
  for (let i = 0; i < dirs.length; i++) {
    const src: string = legacy + '/' + dirs[i];
    const dst: string = instancesDir() + '/' + dirs[i];
    if (!exists(dst)) {
      mkdirp(dst);
      copyTreeInto(src, dst);
      removeTree(src);
      console.info(TAG, 'instance migrated ' + dirs[i]);
      continue;
    }
    // Both exist: merge missing files, do not overwrite newer public state.
    copyTreeInto(src, dst);
  }
  try {
    fs.rmdirSync(legacy);
  } catch (e) {
  }
}

function copyTreeInto(src: string, dst: string): void {
  mkdirp(dst);
  let names: string[] = [];
  try {
    names = fs.listFileSync(src);
  } catch (e) {
    return;
  }
  for (let i = 0; i < names.length; i++) {
    const from: string = src + '/' + names[i];
    const to: string = dst + '/' + names[i];
    let isDir: boolean = false;
    try {
      isDir = fs.statSync(from).isDirectory();
    } catch (e) {
      continue;
    }
    if (isDir) {
      copyTreeInto(from, to);
      continue;
    }
    if (exists(to)) {
      continue;
    }
    try {
      fs.copyFileSync(from, to);
    } catch (e) {
    }
  }
}

// Pre-per-instance builds kept one flat Download/HSL/mods/ library shared by
// every instance. Adopt it into the first instance so nothing is lost, then
// leave the (now empty) folder behind for older builds.
function adoptLegacyMods(): void {
  const flat: string = modsDir();
  let names: string[] = [];
  try {
    names = fs.listFileSync(flat);
  } catch (e) {
    return;
  }
  if (names.length === 0) {
    return;
  }
  const all: InstanceMeta[] = listInstances();
  if (all.length === 0) {
    return;
  }
  const dst: string = instanceModsDir(all[0].id);
  mkdirp(dst);
  let moved: number = 0;
  for (let i = 0; i < names.length; i++) {
    const src: string = flat + '/' + names[i];
    const to: string = dst + '/' + names[i];
    if (exists(to)) {
      continue;
    }
    try {
      fs.renameSync(src, to);
      moved++;
    } catch (e) {
      try {
        if (fs.statSync(src).isDirectory()) {
          copyTreeInto(src, to);
        } else {
          fs.copyFileSync(src, to);
        }
        moved++;
      } catch (ce) {
      }
    }
  }
  if (moved > 0) {
    console.info(TAG, 'adopted ' + moved.toString() + ' legacy mod(s) into ' + all[0].id);
  }
}

// Removes empty obsolete folders (such as the zip-pack era active/) safely.
function migrateLegacyLayout(): void {
  const legacyActive: string = FILES + '/active';
  if (exists(legacyActive)) {
    try {
      const items: string[] = fs.listFileSync(legacyActive);
      if (items.length === 0) {
        fs.rmdirSync(legacyActive);
      }
    } catch (e) {
    }
  }
  const sandboxActive: string = SANDBOX + '/active';
  if (exists(sandboxActive)) {
    try {
      if (fs.listFileSync(sandboxActive).length === 0) {
        fs.rmdirSync(sandboxActive);
      }
    } catch (e) {
    }
  }
}

export function removeTree(path: string): void {
  try {
    if (!fs.statSync(path).isDirectory()) {
      fs.unlinkSync(path);
      return;
    }
    const names: string[] = fs.listFileSync(path);
    for (let i = 0; i < names.length; i++) {
      removeTree(path + '/' + names[i]);
    }
    try {
      fs.rmdirSync(path);
    } catch (re) {
      // ArkTS listFileSync hides >= 1 GiB files in public Download; unlink known
      // pack filenames before retrying rmdirSync so aborted imports leave no orphans.
      const largeNames: string[] = ['game.pck', 'SlayTheSpire2.pck', 'SlayTheSpire2.diet.pck'];
      for (let i = 0; i < largeNames.length; i++) {
        try { fs.unlinkSync(path + '/' + largeNames[i]); } catch (ue) { }
      }
      fs.rmdirSync(path);
    }
  } catch (e) {
  }
}

export function filesDir(): string {
  return FILES;
}

export function versionsDir(): string {
  return FILES + '/games';
}

// Public Download hides files >= 1 GiB from media-library clients, so game
// data always lives in the app sandbox; only metadata stays in Download.
export function sandboxRoot(): string {
  return SANDBOX;
}

export function appFilesDir(): string {
  return APP_FILES;
}

export function sandboxVersionDir(id: string): string {
  return SANDBOX + '/games/' + id;
}

export function sandboxPck(id: string): string {
  return sandboxVersionDir(id) + '/game.pck';
}

export function modsDir(): string {
  return FILES + '/mods';
}

export function inboxDir(): string {
  return FILES + '/inbox';
}

// Instances MUST live in the shared Download/HSL tree: the runtime app is a
// different bundle and cannot read this app's sandbox, while both bundles hold
// ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY. <instance>/{mods,save,logs}
// are handed to the runtime as Want parameters, so a sandbox path here means
// "launcher works, game sees no mods and writes no saves".
export function instancesDir(): string {
  return FILES + '/instances';
}

// Per-instance mod directory (enabled) and its disabled sibling. Presence is
// the single source of truth: the game scans mods/ and nothing else, so a mod
// is enabled exactly when it sits there.
export function instanceModsDir(id: string): string {
  return instanceDir(id) + '/mods';
}

export function modsDirFor(id: string): string {
  return instanceModsDir(id);
}

export function modsOffDirFor(id: string): string {
  return instanceDir(id) + '/mods-disabled';
}

// One shared `user://` for every instance and both runtime channels: STS2 forks
// saves by account/mod inside it (see SaveSlots.ets), so the player keeps one
// progress set while switching versions, channels or mod sets.
export function globalUserDataDir(): string {
  return storageRoot() + '/userdata';
}

export function instanceSaveDir(id: string): string {
  return instanceDir(id) + '/save';
}

export function instanceLogsDir(id: string): string {
  return instanceDir(id) + '/logs';
}

export function ensureInstanceDirs(id: string): void {
  mkdirp(instanceDir(id));
  mkdirp(instanceModsDir(id));
  mkdirp(instanceSaveDir(id));
  mkdirp(instanceLogsDir(id));
}

export function activeDir(): string {
  return SANDBOX + '/active';
}

export function activePck(): string {
  return activeDir() + '/game.pck';
}

// Public (Download/HSL) copy of a version's pack; the standalone runtime app
// reads it directly, so no sandbox copy is involved.
export function publicVersionPck(id: string): string {
  return versionDir(id) + '/game.pck';
}

// ArkTS fs.statSync(path) hides >= 1 GiB files in the public directory, and
// entry.hslPathSize() returns -1 in the launcher process where libgodot.so is
// not loaded. Probe native first, then statSync(path), then open(READ_ONLY) +
// fstat / lseek(SEEK_END) which reports exact 64-bit size even for >= 1 GiB
// files in Download/HSL.
export function fileSizeNative(path: string): number {
  if (path.length === 0) {
    return -1;
  }
  try {
    const n: number = entry.hslPathSize(path);
    if (n >= 0) {
      return n;
    }
  } catch (e) {
  }
  try {
    const st = fs.statSync(path);
    if (st.isDirectory()) {
      return -1;
    }
    if (st.isFile() && st.size >= 0) {
      return st.size;
    }
  } catch (e) {
  }
  try {
    const f: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      try {
        const fst = fs.statSync(f.fd);
        if (fst.isDirectory()) {
          return -1;
        }
        if (fst.isFile() && fst.size > 0) {
          return fst.size;
        }
      } catch (fe) {
      }
      const endPos: number = fs.lseek(f.fd, 0, fs.WhenceType.SEEK_END);
      if (endPos >= 0) {
        return endPos;
      }
    } finally {
      try { fs.closeSync(f.fd); } catch (ce) { }
    }
  } catch (e) {
  }
  return -1;
}

// Canonical public pack, plus a legacy `Download/HSL/versions/<id>/game.pck`
// fallback for trees produced by older builds. Always probed through the native
// stat: ArkTS fs.statSync() hides >= 1 GiB files in the public Download mount,
// which is exactly what a game PCK is.
export function resolvePublicVersionPck(versionId: string): string {
  if (versionId.length === 0) {
    return '';
  }
  const canonical: string = publicVersionPck(versionId);
  if (fileSizeNative(canonical) > 0) {
    return canonical;
  }
  const legacy: string = FILES + '/versions/' + versionId + '/game.pck';
  if (fileSizeNative(legacy) > 0) {
    return legacy;
  }
  return '';
}

export function publicPckSize(id: string): number {
  const path: string = resolvePublicVersionPck(id);
  if (path.length === 0) {
    return -1;
  }
  return fileSizeNative(path);
}

export function versionDir(id: string): string {
  return versionsDir() + '/' + id;
}

export function instanceDir(id: string): string {
  return instancesDir() + '/' + id;
}

export function settingsFilePath(): string {
  return FILES + '/config.json';
}

// accessSync returns a boolean on this API level and may also throw on some
// paths; never infer existence from "no exception".
export function exists(path: string): boolean {
  // statSync throws for missing paths on this API level; accessSync's return
  // value is not consistent across OHOS releases.
  try {
    fs.statSync(path);
    return true;
  } catch (e) {
    return false;
  }
}

export function mkdirp(path: string): void {
  if (path.length === 0 || (isPublicStoragePath(path) && !isDownloadPermissionGranted())) {
    return;
  }
  try {
    fs.mkdirSync(path, true);
  } catch (e) {
    // already exists or inaccessible
  }
}

function writeText(path: string, text: string): boolean {
  if (path.length === 0 || (isPublicStoragePath(path) && !isDownloadPermissionGranted())) {
    return false;
  }
  const tmp: string = path + '.tmp';
  try {
    const slash: number = path.lastIndexOf('/');
    if (slash > 0) {
      mkdirp(path.substring(0, slash));
    }
    const f: fs.File = fs.openSync(tmp,
      fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, text);
    } finally {
      fs.closeSync(f.fd);
    }
    fs.renameSync(tmp, path);
    return true;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'writeText failed path=%{public}s err=%{public}s',
      path, JSON.stringify(e));
    try {
      if (exists(tmp)) {
        fs.unlinkSync(tmp);
      }
    } catch (ue) {
    }
    return false;
  }
}

// UTF-8 BOM. Windows-authored manifests and configs carry it, and JSON.parse()
// rejects the leading U+FEFF - every JSON reader in the launcher goes through
// readText()/stripBom() so a BOM can never blank out metadata.
function stripBom(raw: string): string {
  return raw.length > 0 && raw.charCodeAt(0) === 0xFEFF ? raw.substring(1) : raw;
}

function readText(path: string): string {
  try {
    if (!exists(path)) {
      return '';
    }
    return stripBom(fs.readTextSync(path));
  } catch (e) {
    return '';
  }
}

function listDirs(path: string): string[] {
  const out: string[] = [];
  try {
    const names: string[] = fs.listFileSync(path);
    for (let i = 0; i < names.length; i++) {
      try {
        if (fs.statSync(path + '/' + names[i]).isDirectory()) {
          out.push(names[i]);
        }
      } catch (e) {
      }
    }
  } catch (e) {
  }
  return out;
}

function newId(prefix: string): string {
  return prefix + Date.now().toString(36);
}

// --- launcher settings --------------------------------------------------

export function defaultLauncherSettings(): LauncherSettings {
  return {
    selectedInstanceId: '',
    defaultRenderScale: 0.75,
    confirmBeforeDelete: true,
    showTechnicalPaths: false,
    installSource: 'auto',
    customMirrorUrl: '',
    customRuntimeUrl: '',
    customDietUrl: '',
    uiTheme: 'crimson',
    uiRadius: 'sharp',
    uiAnimations: true,
    runtimeChannel: 'coreclr',
    activeSaveSlot: 1,
    modWarmupEnabled: false,
    perfTuningEnabled: true,
    probeEnabled: false,
    themeVersion: 2,
    channelVersion: 3
  };
}

export function loadLauncherSettings(): LauncherSettings {
  const def: LauncherSettings = defaultLauncherSettings();
  if (!isPublicStorageWritable()) {
    return def;
  }
  let raw: string = readText(settingsFilePath());
  if (raw.length === 0) {
    raw = readText(FILES + '/settings.json');
  }
  if (raw.length === 0) {
    return def;
  }
  try {
    const parsed = JSON.parse(raw) as LauncherSettings;
    const rawTheme: string = typeof parsed.uiTheme === 'string' ? parsed.uiTheme : '';
    const rawThemeVersion: number = typeof parsed.themeVersion === 'number' ? parsed.themeVersion : 1;
    let uiTheme: string = (rawTheme.length > 0 && rawTheme !== 'light') ? rawTheme : def.uiTheme;
    let themeVersion: number = rawThemeVersion;
    let migrated: boolean = false;
    // One-time migration to Huawei Crimson default for pre-v2 installs stuck on 'blue'/'light'.
    if (themeVersion < 2) {
      if (uiTheme === 'blue' || rawTheme === 'light' || rawTheme.length === 0) {
        uiTheme = 'crimson';
      }
      themeVersion = 2;
      migrated = true;
    }
    const rawChannelVersion: number = typeof parsed.channelVersion === 'number' ? parsed.channelVersion : 2;
    const rawChannel: string = typeof parsed.runtimeChannel === 'string' ? parsed.runtimeChannel.trim() : '';
    let runtimeChannel: string = rawChannel.length > 0 ? rawChannel : 'coreclr';
    let channelVersion: number = rawChannelVersion;
    // Migrate legacy pre-3.0 runtime channels ('apk'/'hap') once; keep multi-runtime channels intact.
    if (channelVersion < 3) {
      if (rawChannel.length === 0 || rawChannel === 'apk' || rawChannel === 'hap') {
        runtimeChannel = 'coreclr';
      }
      channelVersion = 3;
      migrated = true;
    }
    const loaded: LauncherSettings = {
      selectedInstanceId: typeof parsed.selectedInstanceId === 'string' ? parsed.selectedInstanceId : def.selectedInstanceId,
      defaultRenderScale: typeof parsed.defaultRenderScale === 'number' ? parsed.defaultRenderScale : def.defaultRenderScale,
      confirmBeforeDelete: typeof parsed.confirmBeforeDelete === 'boolean' ? parsed.confirmBeforeDelete : def.confirmBeforeDelete,
      showTechnicalPaths: typeof parsed.showTechnicalPaths === 'boolean' ? parsed.showTechnicalPaths : def.showTechnicalPaths,
      installSource: typeof parsed.installSource === 'string' ? parsed.installSource : def.installSource,
      customMirrorUrl: typeof parsed.customMirrorUrl === 'string' ? parsed.customMirrorUrl : def.customMirrorUrl,
      customRuntimeUrl: typeof parsed.customRuntimeUrl === 'string' ? parsed.customRuntimeUrl : def.customRuntimeUrl,
      customDietUrl: typeof parsed.customDietUrl === 'string' ? parsed.customDietUrl : def.customDietUrl,
      uiTheme: uiTheme,
      uiRadius: typeof parsed.uiRadius === 'string' ? parsed.uiRadius : def.uiRadius,
      uiAnimations: typeof parsed.uiAnimations === 'boolean' ? parsed.uiAnimations : def.uiAnimations,
      runtimeChannel: runtimeChannel,
      activeSaveSlot: typeof parsed.activeSaveSlot === 'number' ? parsed.activeSaveSlot : def.activeSaveSlot,
      modWarmupEnabled: typeof parsed.modWarmupEnabled === 'boolean'
        ? parsed.modWarmupEnabled
        : def.modWarmupEnabled,
      perfTuningEnabled: typeof parsed.perfTuningEnabled === 'boolean'
        ? parsed.perfTuningEnabled
        : def.perfTuningEnabled,
      probeEnabled: typeof parsed.probeEnabled === 'boolean'
        ? parsed.probeEnabled
        : def.probeEnabled,
      themeVersion: themeVersion,
      channelVersion: channelVersion
    };
    if (migrated && isPublicStorageWritable()) {
      saveLauncherSettings(loaded);
    }
    return loaded;
  } catch (e) {
    return def;
  }
}

// --- small filesystem helpers for the launcher's pre-flight pass -----------
export function userFilePath(name: string): string {
  return globalUserDataDir() + '/' + name;
}

/** 0 when the file does not exist: callers compare mtimes, so 0 sorts first. */
export function userFileMtime(name: string): number {
  const p: string = userFilePath(name);
  try {
    if (!exists(p)) {
      return 0;
    }
    // OHOS stat returns seconds; callers only compare values, so multiply for
    // readability. Any failure sorts as "missing".
    return Math.round(fs.statSync(p).mtime * 1000);
  } catch (e) {
    return 0;
  }
}

export function writeUserFile(name: string, text: string): void {
  mkdirp(globalUserDataDir());
  writeText(userFilePath(name), text);
}

export function removeUserFile(name: string): void {
  const p: string = userFilePath(name);
  try {
    if (exists(p)) {
      fs.unlinkSync(p);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'removeUserFile %{public}s: %{public}s', p, JSON.stringify(e));
  }
}

/**
 * Deletes the warm-up stamp and every pipeline cache, so the next warm-up pass
 * really recompiles. This is the ONLY thing that rebuilds the caches now: a
 * warm stamp is otherwise permanent (see STAMP_GATED_KEYS in hsl_warmup.gd).
 */
export function clearWarmupCaches(): void {
  const dir: string = globalUserDataDir() + '/vulkan';
  try {
    const names: string[] = fs.listFileSync(dir);
    for (const n of names) {
      if (n === 'hsl_warmup.stamp' || n.startsWith('pipelines')) {
        fs.unlinkSync(dir + '/' + n);
      }
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'clearWarmupCaches: %{public}s', JSON.stringify(e));
  }
}

interface LogFileStat {
  size: number;
  mtime: number;
}

function statLogFile(path: string): LogFileStat | undefined {
  if (path.length === 0) {
    return undefined;
  }
  try {
    const st = fs.statSync(path);
    if (st.isDirectory()) {
      return undefined;
    }
    return { size: st.size, mtime: st.mtime };
  } catch (e) {
    return undefined;
  }
}

export function resolveLogFile(name: string): string {
  if (name === 'godot.log') {
    const candidates: string[] = [];
    if (APP_FILES.length > 0) {
      candidates.push(APP_FILES + '/godot.log');
    }
    candidates.push(SANDBOX + '/godot.log');
    if (FILES.length > 0) {
      candidates.push(FILES + '/godot.log');
    }
    if (storageRoot().length > 0) {
      candidates.push(globalUserDataDir() + '/logs/godot.log');
    }
    const instances: InstanceMeta[] = listInstances();
    for (let i = 0; i < instances.length; i++) {
      candidates.push(instanceLogsDir(instances[i].id) + '/godot.log');
    }
    let bestGodotPath: string = '';
    let bestGodotStat: LogFileStat | undefined = undefined;
    let emptyGodotPath: string = '';
    for (let i = 0; i < candidates.length; i++) {
      const p: string = candidates[i];
      const st: LogFileStat | undefined = statLogFile(p);
      if (st === undefined) {
        continue;
      }
      if (st.size > 0) {
        if (bestGodotStat === undefined || st.mtime > bestGodotStat.mtime) {
          bestGodotPath = p;
          bestGodotStat = st;
        }
      } else if (emptyGodotPath.length === 0) {
        emptyGodotPath = p;
      }
    }
    const bootLog: string = SANDBOX + '/runtime_boot.log';
    const bootStat: LogFileStat | undefined = statLogFile(bootLog);
    if (bestGodotStat === undefined || bestGodotStat.size <= 0) {
      if (bootStat !== undefined && bootStat.size > 0) {
        return bootLog;
      }
      return emptyGodotPath;
    }
    if (bootStat !== undefined && bootStat.size > 0 && bootStat.mtime > bestGodotStat.mtime) {
      return bootLog;
    }
    return bestGodotPath;
  }
  const roots: string[] = [APP_FILES, SANDBOX, FILES];
  let bestPath: string = '';
  let bestMtime: number = -1;
  let emptyPath: string = '';
  for (let i = 0; i < roots.length; i++) {
    if (roots[i].length === 0) {
      continue;
    }
    const candidate: string = roots[i] + '/' + name;
    const st: LogFileStat | undefined = statLogFile(candidate);
    if (st === undefined) {
      continue;
    }
    if (st.size > 0) {
      if (bestMtime < 0 || st.mtime > bestMtime) {
        bestPath = candidate;
        bestMtime = st.mtime;
      }
    } else if (emptyPath.length === 0) {
      emptyPath = candidate;
    }
  }
  if (bestPath.length > 0) {
    return bestPath;
  }
  return emptyPath;
}

export function saveLauncherSettings(settings: LauncherSettings): void {
  if (!isPublicStorageWritable()) {
    return;
  }
  try {
    mkdirp(FILES);
    writeText(settingsFilePath(), JSON.stringify(settings, null, 2));
  } catch (e) {
    console.error(TAG, 'save settings failed');
  }
}

// --- versions -----------------------------------------------------------

export function listVersions(): VersionMeta[] {
  const out: VersionMeta[] = [];
  if (!isPublicStorageWritable()) {
    return out;
  }
  const dirs: string[] = listDirs(versionsDir());
  for (let i = 0; i < dirs.length; i++) {
    if (dirs[i].startsWith('.')) {
      continue;
    }
    const metaPath: string = versionDir(dirs[i]) + '/meta.json';
    const raw: string = readText(metaPath);
    if (raw.length === 0) {
      continue;
    }
    try {
      const meta: VersionMeta = JSON.parse(raw) as VersionMeta;
      // Self-heal meta.json files tagged 'sts2' by older builds that matched
      // the `/games/sts2/` directory name instead of the PCK filename.
      if (meta.engineKind === 'sts2' && !hasSts2VersionEvidence(meta)) {
        const pubPck: string = resolvePublicVersionPck(meta.id);
        const pckPath: string = pubPck.length > 0 ? pubPck : resolveVersionPck(meta.id);
        const repaired: GameEngineKind = pckPath.length > 0
          ? detectPckEngineKind(pckPath, meta.hasData, meta.name)
          : 'godot4';
        if (repaired !== 'sts2') {
          meta.engineKind = repaired;
          writeText(metaPath, JSON.stringify(meta, null, 2));
        }
      }
      out.push(meta);
    } catch (e) {
      console.error(TAG, 'bad meta for ' + dirs[i]);
    }
  }
  out.sort((a: VersionMeta, b: VersionMeta): number => b.importedAt - a.importedAt);
  return out;
}

export function findVersion(id: string): VersionMeta | undefined {
  const all: VersionMeta[] = listVersions();
  for (let i = 0; i < all.length; i++) {
    if (all[i].id === id) {
      return all[i];
    }
  }
  return undefined;
}

export function resolveVersionPck(versionId: string): string {
  if (versionId.length === 0) {
    return '';
  }
  const cached: string = sandboxPck(versionId);
  try {
    const cst = fs.statSync(cached);
    console.info(TAG, 'resolve ' + versionId + ' sandbox ' + cached + ' size=' + cst.size);
    return cached;
  } catch (ce) {
  }
  // Legacy: the shared launch cache may already hold this version's PCK
  // (written before sandbox-per-version storage). Match by size.
  try {
    const metaTxt = stripBom(fs.readTextSync(versionDir(versionId) + '/meta.json'));
    const meta = JSON.parse(metaTxt) as VersionMeta;
    const cache = '/data/storage/el2/base/files/games/dev/game.pck';
    if (fs.statSync(cache).size === meta.pckBytes) {
      console.info(TAG, 'resolve ' + versionId + ' legacy cache ' + cache);
      return cache;
    }
  } catch (le) {
  }
  const direct: string = versionDir(versionId) + '/game.pck';
  if (fileSizeNative(direct) > 0) {
    return direct;
  }
  try {
    const st = fs.statSync(direct);
    console.info(TAG, 'resolve ' + versionId + ' hit ' + direct + ' size=' + st.size);
    return direct;
  } catch (e) {
    let listing: string = '';
    try {
      listing = JSON.stringify(fs.listFileSync(versionDir(versionId)));
    } catch (le) {
      listing = 'list-err=' + JSON.stringify(le);
    }
    let dst: string = '';
    try {
      dst = JSON.stringify(fs.statSync(versionDir(versionId)));
    } catch (de) {
      dst = 'dir-err=' + JSON.stringify(de);
    }
    const probes: string[] = [
      versionDir(versionId) + '/meta.json',
      storageRoot() + '/SlayTheSpire2.diet.zip',
      storageRoot() + '/runtimes/active.json',
      storageRoot() + '/settings.json'
    ];
    let pinfo: string = '';
    for (let pi = 0; pi < probes.length; pi++) {
      try {
        pinfo += ' OK(' + fs.statSync(probes[pi]).size + '):' + probes[pi];
      } catch (pe) {
        pinfo += ' ERR:' + probes[pi] + '=' + JSON.stringify(pe);
      }
    }
    console.info(TAG, 'resolve ' + versionId + ' miss ' + direct + ' err=' + JSON.stringify(e) + ' dir=' + dst + ' list=' + listing + pinfo);
  }
  if (versionId === 'dev') {
    if (exists(activePck())) {
      return activePck();
    }
    if (exists(GAME_CACHE)) {
      return GAME_CACHE;
    }
  }
  return '';
}

// --- Plan A: Vulkan PSO cache -------------------------------------------
//
// Maleoon 935 only flushes `pipelines.mobile.maleoon_935.cache` when the pack
// directory carries an override.cfg that shrinks the save chunk size; without it
// the cache is only written on a clean shutdown (lost on force-stop). 0.25 MB
// chunks make Godot flush asynchronously mid-session and are GPU-agnostic.

const PSO_OVERRIDE_SECTION: string = '[rendering]';
const PSO_OVERRIDE_KEY: string = 'rendering_device/pipeline_cache/save_chunk_size_mb';
const PSO_OVERRIDE_LINE: string = PSO_OVERRIDE_KEY + '=0.25';
const PSO_OVERRIDE_BODY: string = PSO_OVERRIDE_SECTION + '\n' + PSO_OVERRIDE_LINE + '\n';
// Godot names the cache after the GPU, so seeding this file is a no-op on any
// other device (it is silently ignored, never an error).
const PSO_SEED_NAME: string = 'pipelines.mobile.maleoon_935.cache';
// Written by clearVulkanShaderCache(): a manual "重新编译着色器" is a full cold rebuild,
// so the tiny Maleoon seed must never be re-applied on top of it.
const PSO_NO_SEED: string = '.no_seed';

const CFG_RENDERING: string = '[rendering]';
const CFG_AUTOLOAD: string = '[autoload]';
const CFG_CHUNK_KEY: string = 'rendering_device/pipeline_cache/save_chunk_size_mb';
const CFG_CHUNK_LINE: string = CFG_CHUNK_KEY + '=0.1';
// Turbulence is 291 of the 1424 shipped particle materials, and on Maleoon 935
// every one of those shaders costs vkCreateComputePipelines 1.09 s (50 of them
// in a cold sweep = 56 s of stutter). The generated 4D gradient noise inlines
// ~288 gradient evaluations; a scalar-hash value noise with the same lattice,
// rotation, curl construction and range costs about half. So the light preset
// trades the exact noise pattern for a cheaper compile; "完整" keeps upstream.
const CFG_CHEAP_NOISE_KEY: string = 'particles/cheap_turbulence_noise';
// "极简": do not generate the turbulence code at all. It is the only thing that
// makes a particle shader cost 0.5-1.1 s to compile here (50/50 of the slow
// pipelines had it, 0 of the fast ones did), and skipping the block at generation
// time takes them to 0.5-7 ms. The particles stop swirling; everything else stays.
const CFG_NO_TURB_KEY: string = 'particles/disable_turbulence';
// Older launcher builds wrote 0.25; upgrade exactly that value, never a custom one.
const CFG_CHUNK_LEGACY: string = CFG_CHUNK_KEY + '=0.25';
// Render scale: the engine patch (scene/main/window.cpp) allocates the root
// viewport at screen_size * render_scale and lets the compositor upscale, so
// the UI layout and mouse mapping stay untouched. Read once at boot from
// `display/window/stretch/render_scale`.
const CFG_DISPLAY: string = '[display]';
const CFG_SCALE_KEY: string = 'window/stretch/render_scale';
const CFG_WARMUP_KEY: string = 'HslWarmup';
const CFG_WARMUP_LINE: string = 'HslWarmup="*user://hsl_warmup.gd"';
const CFG_PARTICLES_KEY: string = 'HslParticles';
const CFG_PARTICLES_LINE: string = 'HslParticles="*user://hsl_particles.gd"';
const WARMUP_SCRIPT: string = 'hsl_warmup.gd';
const PARTICLES_SCRIPT: string = 'hsl_particles.gd';

/** Inserts `line` as the first entry of `section`, creating the section if needed. */
function insertIntoCfg(raw: string, section: string, line: string): string {
  const idx: number = raw.indexOf(section);
  if (idx >= 0) {
    const after: number = idx + section.length;
    return raw.substring(0, after) + '\n' + line + raw.substring(after);
  }
  const sep: string = raw.length > 0 && !raw.endsWith('\n') ? '\n' : '';
  return raw + sep + section + '\n' + line + '\n';
}

/** Strips leftover STS2-only autoload entries (`HslWarmup`, `HslParticles`). */
function stripSts2AutoloadLines(raw: string): string {
  const lines: string[] = raw.split('\n');
  const kept: string[] = [];
  for (let i = 0; i < lines.length; i++) {
    const trimmed: string = lines[i].trim();
    if (/^(HslWarmup|HslParticles)\s*=/.test(trimmed)) {
      continue;
    }
    kept.push(lines[i]);
  }
  return kept.join('\n');
}

/**
 * Writes/patches `<pck_dir>/override.cfg` for generic (non-STS2) Godot games:
 * only sets PSO chunk size, mobile/Vulkan renderer fallback (for gl_compatibility
 * projects on OpenHarmony's Vulkan-only backend), and render_scale.
 * Strips any leftover STS2 HslWarmup / HslParticles autoload lines.
 */
export function ensureGenericOverrideCfg(pckPath: string, renderScale: number = 1.0): boolean {
  if (pckPath.length === 0) {
    return false;
  }
  const slash: number = pckPath.lastIndexOf('/');
  if (slash <= 0) {
    return false;
  }
  const target: string = pckPath.substring(0, slash) + '/override.cfg';
  try {
    let raw: string = exists(target) ? readText(target) : '';
    let changed: boolean = false;
    const stripped: string = stripSts2AutoloadLines(raw);
    if (stripped !== raw) {
      raw = stripped;
      changed = true;
    }
    if (raw.indexOf(CFG_CHUNK_KEY) < 0) {
      raw = insertIntoCfg(raw, CFG_RENDERING, CFG_CHUNK_LINE);
      changed = true;
    }
    const scale: number = renderScale >= 0.1 && renderScale <= 1.0 ? renderScale : 1.0;
    const scaleLine: string = CFG_SCALE_KEY + '=' + scale.toFixed(2);
    if (raw.indexOf(CFG_SCALE_KEY) < 0) {
      raw = insertIntoCfg(raw, CFG_DISPLAY, scaleLine);
      changed = true;
    } else {
      const next: string = raw.replace(new RegExp(CFG_SCALE_KEY + '=[^\n]*'), scaleLine);
      if (next !== raw) {
        raw = next;
        changed = true;
      }
    }
    if (!changed) {
      return false;
    }
    if (!raw.endsWith('\n')) {
      raw += '\n';
    }
    writeText(target, raw);
    hilog.info(DOMAIN, TAG, 'generic override.cfg updated: %{public}s', target);
    return true;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'generic override.cfg failed for %{public}s: %{public}s',
      target, JSON.stringify(e));
    return false;
  }
}

/**
 * Minimal Godot 3 override.cfg writer: avoids Godot 4-only keys such as
 * `rendering_device/pipeline_cache/save_chunk_size_mb`, `rendering/scaling_3d/scale`,
 * and `window/stretch/render_scale`.
 */
export function ensureGodot3OverrideCfg(pckPath: string): boolean {
  if (pckPath.length === 0) {
    return false;
  }
  const slash: number = pckPath.lastIndexOf('/');
  if (slash <= 0) {
    return false;
  }
  const target: string = pckPath.substring(0, slash) + '/override.cfg';
  try {
    let raw: string = exists(target) ? readText(target) : '';
    let changed: boolean = false;
    const stripped: string = stripSts2AutoloadLines(raw);
    if (stripped !== raw) {
      raw = stripped;
      changed = true;
    }
    const hidpiKey: string = 'window/dpi/allow_hidpi';
    if (raw.indexOf(hidpiKey) < 0) {
      raw = insertIntoCfg(raw, CFG_DISPLAY, hidpiKey + '=true');
      changed = true;
    }
    if (!changed) {
      return false;
    }
    if (!raw.endsWith('\n')) {
      raw += '\n';
    }
    writeText(target, raw);
    hilog.info(DOMAIN, TAG, 'godot3 override.cfg updated: %{public}s', target);
    return true;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'godot3 override.cfg failed for %{public}s: %{public}s',
      target, JSON.stringify(e));
    return false;
  }
}

function pathBaseName(p: string): string {
  const slash: number = p.lastIndexOf('/');
  const bslash: number = p.lastIndexOf('\\');
  const sep: number = slash > bslash ? slash : bslash;
  return sep >= 0 ? p.substring(sep + 1) : p;
}

function pckFileStem(pckPathOrUri: string): string {
  let name: string = '';
  if (pckPathOrUri.startsWith('file://')) {
    try {
      name = new fileUri.FileUri(pckPathOrUri).name;
    } catch (e) {
    }
  }
  if (name.length === 0) {
    name = pathBaseName(pckPathOrUri);
  }
  return name.replace(/\.pck$/i, '');
}

function isSts2NameHint(label: string): boolean {
  const lower: string = label.toLowerCase();
  return lower.indexOf('slay') >= 0 || lower.indexOf('spire') >= 0 ||
    lower.indexOf('sts2') >= 0 || lower.indexOf('杀戮尖塔') >= 0;
}

function hasSts2VersionEvidence(v: VersionMeta): boolean {
  return v.hasData || exists(versionDir(v.id) + '/release_info.json') || isSts2NameHint(v.name);
}

export function gameEngineLabel(kind: GameEngineKind): string {
  if (kind === 'sts2') {
    return 'STS2 · .NET';
  }
  if (kind === 'godot4') {
    return 'Godot 4';
  }
  if (kind === 'godot3') {
    return 'Godot 3';
  }
  if (kind === 'renpy') {
    return 'Ren\'Py';
  }
  if (kind === 'rpgmaker') {
    return 'RPG Maker';
  }
  return '未知引擎';
}

export function detectPckEngineKind(
  pckPath: string,
  hasData?: boolean,
  nameHint?: string
): GameEngineKind {
  const pckBaseName: string = pathBaseName(pckPath);
  if (hasData === true || (nameHint !== undefined && isSts2NameHint(nameHint)) || isSts2NameHint(pckBaseName)) {
    return 'sts2';
  }
  if (pckPath.length > 0) {
    try {
      const f: fs.File = fs.openSync(pckPath, fs.OpenMode.READ_ONLY);
      try {
        const buf: ArrayBuffer = new ArrayBuffer(16);
        const n: number = fs.readSync(f.fd, buf, { offset: 0, length: 16 });
        if (n >= 12) {
          const bytes: Uint8Array = new Uint8Array(buf);
          if (bytes[0] === 0x47 && bytes[1] === 0x44 && bytes[2] === 0x50 && bytes[3] === 0x43) {
            const verMajor: number = (bytes[8] | (bytes[9] << 8) | (bytes[10] << 16) | (bytes[11] << 24)) >>> 0;
            if (verMajor === 4) {
              return 'godot4';
            }
            if (verMajor === 3) {
              return 'godot3';
            }
          }
        }
      } finally {
        fs.closeSync(f.fd);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'detectPckEngineKind failed for %{public}s: %{public}s',
        pckPath, formatIoError(e as Object));
    }
  }
  return 'godot4';
}

export function detectFolderEngineKind(dirPath: string): GameEngineKind {
  if (dirPath.length === 0 || !exists(dirPath)) {
    return 'unknown';
  }
  if (exists(dirPath + '/game/script.rpy') || isDirPath(dirPath + '/renpy')) {
    return 'renpy';
  }
  if (exists(dirPath + '/www/js/rpg_core.js') || exists(dirPath + '/js/rmmz_core.js')) {
    return 'rpgmaker';
  }
  const projectFile: string = dirPath + '/project.godot';
  if (exists(projectFile)) {
    try {
      const f: fs.File = fs.openSync(projectFile, fs.OpenMode.READ_ONLY);
      try {
        const buf: ArrayBuffer = new ArrayBuffer(1024);
        const n: number = fs.readSync(f.fd, buf, { offset: 0, length: 1024 });
        if (n > 0) {
          const head: string = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buf.slice(0, n)));
          if (head.indexOf('config_version=4') >= 0) {
            return 'godot3';
          }
        }
      } finally {
        fs.closeSync(f.fd);
      }
    } catch (e) {
    }
    return 'godot4';
  }
  return 'unknown';
}

export function resolveInstanceEngineKind(
  inst: InstanceMeta | undefined,
  ver?: VersionMeta
): GameEngineKind {
  const v: VersionMeta | undefined = ver ??
    (inst !== undefined && inst.versionId.length > 0 ? findVersion(inst.versionId) : undefined);
  if (v !== undefined) {
    if (hasSts2VersionEvidence(v)) {
      return 'sts2';
    }
    if (v.engineKind !== undefined && v.engineKind !== 'unknown' && v.engineKind !== 'sts2') {
      return v.engineKind;
    }
    const pubPck: string = resolvePublicVersionPck(v.id);
    const pckPath: string = pubPck.length > 0 ? pubPck : resolveVersionPck(v.id);
    if (pckPath.length > 0) {
      return detectPckEngineKind(pckPath, v.hasData, v.name);
    }
    if (inst !== undefined && inst.engineKind !== undefined &&
      inst.engineKind !== 'unknown' && inst.engineKind !== 'sts2') {
      return inst.engineKind;
    }
    return 'godot4';
  }
  if (inst !== undefined) {
    if (inst.versionId.length > 0 && exists(versionDir(inst.versionId) + '/release_info.json')) {
      return 'sts2';
    }
    if (inst.engineKind !== undefined && inst.engineKind !== 'unknown') {
      return inst.engineKind;
    }
    if (isSts2NameHint(inst.name)) {
      return 'sts2';
    }
  }
  return 'godot4';
}

/**
 * Returns true when an instance belongs to Slay the Spire 2 (and should keep
 * all STS2-specific warmup, particle, save-slot, and CoreCLR tuning intact).
 */
export function isSts2Instance(instance: InstanceMeta, ver?: VersionMeta): boolean {
  return resolveInstanceEngineKind(instance, ver) === 'sts2';
}

/**
 * Writes/patches `<pck_dir>/override.cfg`.
 *
 *   [rendering]  save_chunk_size_mb=0.1   -> Godot flushes the PSO cache
 *                                            asynchronously mid-session
 *   [autoload]   HslWarmup="*user://hsl_warmup.gd" -> the first-launch shader
 *                                            compilation overlay
 *
 * Existing sections and keys are preserved; a key is only added when missing.
 */
export function ensurePckOverrideCfg(pckPath: string, renderScale: number = 1.0, cheapNoise: boolean = false, noTurbulence: boolean = false, particlesDisabled: boolean = false): boolean {
  if (pckPath.length === 0) {
    return false;
  }
  const slash: number = pckPath.lastIndexOf('/');
  if (slash <= 0) {
    return false;
  }
  const target: string = pckPath.substring(0, slash) + '/override.cfg';
  try {
    let raw: string = exists(target) ? readText(target) : '';
    let changed: boolean = false;
    if (raw.indexOf(CFG_CHUNK_KEY) < 0) {
      raw = insertIntoCfg(raw, CFG_RENDERING, CFG_CHUNK_LINE);
      changed = true;
    } else if (raw.indexOf(CFG_CHUNK_LEGACY) >= 0) {
      // Devices provisioned by an older launcher still carry 0.25: bump it to
      // 0.1, which flushes even more often. Any other user value is left alone.
      raw = raw.replace(CFG_CHUNK_LEGACY, CFG_CHUNK_LINE);
      changed = true;
    }
    if (raw.indexOf(CFG_WARMUP_KEY) < 0) {
      raw = insertIntoCfg(raw, CFG_AUTOLOAD, CFG_WARMUP_LINE);
      changed = true;
    }
    if (raw.indexOf(CFG_PARTICLES_KEY) < 0) {
      raw = insertIntoCfg(raw, CFG_AUTOLOAD, CFG_PARTICLES_LINE);
      changed = true;
    }
    const turbLine: string = CFG_NO_TURB_KEY + '=' + (noTurbulence ? 'true' : 'false');
    if (raw.indexOf(CFG_NO_TURB_KEY) < 0) {
      raw = insertIntoCfg(raw, CFG_RENDERING, turbLine);
      changed = true;
    } else {
      const nextT: string = raw.replace(new RegExp(CFG_NO_TURB_KEY + '=[^\n]*'), turbLine);
      if (nextT !== raw) {
        raw = nextT;
        changed = true;
      }
    }
    const cheapLine: string = CFG_CHEAP_NOISE_KEY + '=' + (cheapNoise ? 'true' : 'false');
    if (raw.indexOf(CFG_CHEAP_NOISE_KEY) < 0) {
      raw = insertIntoCfg(raw, CFG_RENDERING, cheapLine);
      changed = true;
    } else {
      const next: string = raw.replace(new RegExp(CFG_CHEAP_NOISE_KEY + '=[^\n]*'), cheapLine);
      if (next !== raw) {
        raw = next;
        changed = true;
      }
    }
    const disabledKey: string = 'particles/disabled';
    const disabledLine: string = disabledKey + '=' + (particlesDisabled ? 'true' : 'false');
    if (raw.indexOf(disabledKey) < 0) {
      raw = insertIntoCfg(raw, CFG_RENDERING, disabledLine);
      changed = true;
    } else {
      const nextD: string = raw.replace(new RegExp(disabledKey + '=[^\n]*'), disabledLine);
      if (nextD !== raw) {
        raw = nextD;
        changed = true;
      }
    }
    const scale: number = renderScale >= 0.1 && renderScale <= 1.0 ? renderScale : 1.0;
    const scaleLine: string = CFG_SCALE_KEY + '=' + scale.toFixed(2);
    if (raw.indexOf(CFG_SCALE_KEY) < 0) {
      raw = insertIntoCfg(raw, CFG_DISPLAY, scaleLine);
      changed = true;
    } else {
      const next: string = raw.replace(new RegExp(CFG_SCALE_KEY + '=[^\n]*'), scaleLine);
      if (next !== raw) {
        raw = next;
        changed = true;
      }
    }
    if (!changed) {
      return false;
    }
    if (!raw.endsWith('\n')) {
      raw += '\n';
    }
    writeText(target, raw);
    hilog.info(DOMAIN, TAG, 'override.cfg updated: %{public}s', target);
    return true;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'override.cfg failed for %{public}s: %{public}s',
      target, JSON.stringify(e));
    return false;
  }
}

const WARMUP_PLAN: string = 'hsl_warmup_plan.json';

function sameBytes(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      return false;
    }
  }
  return true;
}

/**
 * Copies one packaged rawfile into `user://` and returns its byte length.
 *
 * A byte-identical destination is left alone. The warm-up plan is compared by
 * mtime against the warm-up stamp (warmupPassNeeded()), so rewriting the same
 * plan on every launch made every launch look like a plan change -- which
 * re-ran the whole 2100-item pre-flight (minutes) every single time.
 */
function writeRawFile(resMgr: resourceManager.ResourceManager, name: string,
  userDataDir: string): number {
  const content: Uint8Array = resMgr.getRawFileContentSync(name);
  if (content === undefined || content.length === 0) {
    hilog.warn(DOMAIN, TAG, 'rawfile missing: %{public}s', name);
    return -1;
  }
  const dest: string = userDataDir + '/' + name;
  if (exists(dest)) {
    try {
      if (fs.statSync(dest).size === content.length) {
        const rbuf: ArrayBuffer = new ArrayBuffer(content.length);
        const rf: fs.File = fs.openSync(dest, fs.OpenMode.READ_ONLY);
        try {
          fs.readSync(rf.fd, rbuf);
        } finally {
          fs.closeSync(rf.fd);
        }
        if (sameBytes(new Uint8Array(rbuf), content)) {
          return content.length;
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'rawfile compare %{public}s: %{public}s', name, JSON.stringify(e));
    }
  }
  const buf: ArrayBuffer = new ArrayBuffer(content.length);
  new Uint8Array(buf).set(content);
  const f: fs.File = fs.openSync(userDataDir + '/' + name,
    fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(f.fd, buf);
  } finally {
    fs.closeSync(f.fd);
  }
  return content.length;
}

const WARMUP_CFG: string = 'hsl_warmup_cfg.json';

/**
 * Writes `<user://>/hsl_warmup_cfg.json`, which hsl_warmup.gd reads to decide
 * whether it also mounts the enabled mods to warm their shaders/effects.
 */
export function writeWarmupConfig(userDataDir: string, enabled: boolean): void {
  if (userDataDir.length === 0) {
    return;
  }
  try {
    mkdirp(userDataDir);
    writeText(userDataDir + '/' + WARMUP_CFG,
      JSON.stringify({ mod_warmup: enabled === true }));
    hilog.info(DOMAIN, TAG, 'warmup cfg: mod_warmup=%{public}s', enabled ? 'true' : 'false');
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'warmup cfg failed: %{public}s', JSON.stringify(e));
  }
}

/**
 * Copies the warmup script **and** its plan file into `user://`, plus the config
 * file that tells the script whether mod shaders should be warmed as well.
 *
 * Both assets are always rewritten (~160 KB together, well under 2 ms on this
 * device): always copying means a v2 -> v3 upgrade can never be blocked by a
 * stale file that happens to have the same length.
 */
export function ensureWarmupScript(userDataDir: string, enableModWarmup?: boolean): boolean {
  if (userDataDir.length === 0 || RES_MGR === undefined) {
    return false;
  }
  try {
    mkdirp(userDataDir);
    const scriptBytes: number = writeRawFile(RES_MGR, WARMUP_SCRIPT, userDataDir);
    const planBytes: number = writeRawFile(RES_MGR, WARMUP_PLAN, userDataDir);
    writeWarmupConfig(userDataDir, enableModWarmup === true);
    if (scriptBytes <= 0) {
      return false;
    }
    hilog.info(DOMAIN, TAG, 'warmup assets synced: %{public}s=%{public}d B, %{public}s=%{public}d B',
      WARMUP_SCRIPT, scriptBytes, WARMUP_PLAN, planBytes > 0 ? planBytes : 0);
    return true;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'warmup sync failed for %{public}s: %{public}s',
      userDataDir, JSON.stringify(e));
    return false;
  }
}

/**
 * FastModeType.Instant is unreachable in a release build: NGame.Init rewrites it
 * to Fast at startup (NGame.cs:461) and the settings UI only offers Normal/Fast.
 * The HSL mod `HslFastMode` puts it back on the first frames, and only when this
 * marker exists, so the choice stays under the user's control.
 */
/**
 * The HslVfxPrewarm mod instantiates every res://scenes/vfx scene on frames that
 * are otherwise idle (about 7-10 ms of vsyncwait on this device), so the first-use
 * particle compiles and scene setup are paid while the main thread is already
 * waiting instead of on the frame a card is played. Measured on device: frames
 * >=250 ms caused by VFX instantiation went 10/4.6 s (max 818 ms) -> 1/0.29 s.
 * Steady-state frame time is unchanged.
 */
/**
 * HslGcTune removes the game's three explicit blocking GC.Collect() calls inside
 * PreloadManager. Measured: gc2 went from 44->57 (13 collections) to 2->8 in a
 * comparable session, and the 64-104 ms GC pauses on long frames went to 0.
 */
function ensureGcTune(userDataDir: string): void {
  const target: string = userDataDir + '/hsl_gctune.on';
  try {
    if (!exists(target)) {
      writeText(target, '1');
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'gctune marker failed: %{public}s', JSON.stringify(e));
  }
}

function ensureVfxPrewarm(userDataDir: string): void {
  const target: string = userDataDir + '/hsl_vfxprewarm.on';
  try {
    const want: string = 'interval=1\nbudget_ms=8\ndraw=1\ndraw_frames=1';
    if (!exists(target) || readText(target).trim() !== want) {
      writeText(target, want + '\n');
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'vfx prewarm marker failed: %{public}s', JSON.stringify(e));
  }
}

function ensureFastInstantMarker(userDataDir: string, wantInstant: boolean): void {
  const target: string = userDataDir + '/hsl_fast_instant.on';
  try {
    if (wantInstant) {
      if (!exists(target)) {
        writeText(target, '1');
      }
    } else if (exists(target)) {
      fs.unlinkSync(target);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'fast-instant marker failed: %{public}s', JSON.stringify(e));
  }
}

/** Copies `hsl_particles.gd` into `user://` and writes the selected mode. */
export function ensureParticlesScript(userDataDir: string, mode: string): boolean {
  if (userDataDir.length === 0 || RES_MGR === undefined) {
    return false;
  }
  // full -> untouched, simple -> the minimal budget in hsl_particles.gd (0.15
  // amount, 20 fps, decorative emitters hidden), none -> 'off' hides everything.
  // 'none' is additionally removed at the pipeline level by the engine switch,
  // so not even a particle shader is compiled.
  const want: string = (mode === 'full' || mode === 'none') ? (mode === 'none' ? 'off' : 'full') : 'minimal';
  try {
    mkdirp(userDataDir);
    const bytes: number = writeRawFile(RES_MGR, PARTICLES_SCRIPT, userDataDir);
    if (bytes <= 0) {
      return false;
    }
    const target: string = userDataDir + '/hsl_particles.cfg';
    writeText(target, want + "\n");
    hilog.info(DOMAIN, TAG, 'particles: %{public}s (%{public}d B)', want, bytes);
    return true;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'particles sync failed: %{public}s', JSON.stringify(e));
    return false;
  }
}

/** Newest/largest legacy `<instance>/save/vulkan/*.cache`, or '' when none. */
function findLegacyPsoCache(): string {
  const instRoot: string = storageRoot() + '/instances';
  let best: string = '';
  let bestSize: number = 0;
  let ids: string[] = [];
  try {
    ids = fs.listFileSync(instRoot);
  } catch (e) {
    return '';
  }
  for (let i = 0; i < ids.length; i++) {
    const dir: string = instRoot + '/' + ids[i] + '/save/vulkan';
    let names: string[] = [];
    try {
      names = fs.listFileSync(dir);
    } catch (e) {
      continue;
    }
    for (let j = 0; j < names.length; j++) {
      if (names[j].indexOf('pipelines.') !== 0 || !names[j].endsWith('.cache')) {
        continue;
      }
      try {
        const size: number = fs.statSync(dir + '/' + names[j]).size;
        if (size > bestSize) {
          bestSize = size;
          best = dir + '/' + names[j];
        }
      } catch (e) {
      }
    }
  }
  return best;
}

/** Copies the largest legacy `<instance>/save/shader_cache` when the target is empty. */
function seedShaderCacheLegacy(userDataDir: string): boolean {
  const target: string = userDataDir + '/shader_cache';
  // A manual reset removed shader_cache on purpose: do not resurrect an old tree.
  if (exists(userDataDir + '/vulkan/' + PSO_NO_SEED)) {
    return false;
  }
  let existing: string[] = [];
  try {
    existing = fs.listFileSync(target);
  } catch (e) {
    existing = [];
  }
  if (existing.length > 0) {
    return false;
  }
  const instRoot: string = storageRoot() + '/instances';
  let ids: string[] = [];
  try {
    ids = fs.listFileSync(instRoot);
  } catch (e) {
    return false;
  }
  let best: string = '';
  let bestSize: number = -1;
  for (let i = 0; i < ids.length; i++) {
    const src: string = instRoot + '/' + ids[i] + '/save/shader_cache';
    let names: string[] = [];
    try {
      names = fs.listFileSync(src);
    } catch (e) {
      continue;
    }
    let size: number = 0;
    for (let j = 0; j < names.length; j++) {
      try {
        size += fs.statSync(src + '/' + names[j]).size;
      } catch (e) {
      }
    }
    if (names.length > 0 && size > bestSize) {
      bestSize = size;
      best = src;
    }
  }
  if (best.length === 0) {
    return false;
  }
  mkdirp(target);
  try {
    const names: string[] = fs.listFileSync(best);
    for (let i = 0; i < names.length; i++) {
      try {
        fs.copyFileSync(best + '/' + names[i], target + '/' + names[i]);
      } catch (e) {
      }
    }
  } catch (e) {
    return false;
  }
  hilog.info(DOMAIN, TAG, 'kept legacy shader_cache from %{public}s', best);
  return true;
}

/**
 * Drops the pre-warmed Maleoon 935 PSO cache into `<user://>/vulkan/`.
 *
 * Priority: (1) an existing cache is never touched, (2) the warmest legacy
 * `<instance>/save/vulkan` cache is carried over so the player does not lose the
 * 1.4 MB they already built up, (3) otherwise the bundled 0.8 MB seed.
 */
export function seedVulkanPsoCache(userDataDir: string): boolean {
  if (userDataDir.length === 0) {
    return false;
  }
  const vulkanDir: string = userDataDir + '/vulkan';
  const target: string = vulkanDir + '/' + PSO_SEED_NAME;
  try {
    mkdirp(vulkanDir);
    // 「重新编译着色器」 wrote `.no_seed`: seeding an 800 KB v1 cache on top of a
    // from-scratch compilation is exactly what made the counter look "stuck".
    if (exists(vulkanDir + '/' + PSO_NO_SEED)) {
      hilog.info(DOMAIN, TAG, 'PSO seed skipped (cache was reset for cold rebuild)');
      return false;
    }
    seedShaderCacheLegacy(userDataDir);
    if (exists(target) && fs.statSync(target).size > 0) {
      return false;
    }
    const legacy: string = findLegacyPsoCache();
    if (legacy.length > 0) {
      if (exists(target)) {
        try {
          fs.unlinkSync(target);
        } catch (e) {
        }
      }
      fs.copyFileSync(legacy, target);
      hilog.info(DOMAIN, TAG, 'kept legacy Maleoon 935 PSO cache (%{public}d B) from %{public}s',
        fs.statSync(target).size, legacy);
      return true;
    }
    if (RES_MGR === undefined) {
      return false;
    }
    const content: Uint8Array = RES_MGR.getRawFileContentSync(PSO_SEED_NAME);
    if (content === undefined || content.length === 0) {
      hilog.warn(DOMAIN, TAG, 'PSO seed rawfile missing');
      return false;
    }
    const buf: ArrayBuffer = new ArrayBuffer(content.length);
    new Uint8Array(buf).set(content);
    const f: fs.File = fs.openSync(target,
      fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, buf);
    } finally {
      fs.closeSync(f.fd);
    }
    hilog.info(DOMAIN, TAG, 'seeded Maleoon 935 PSO cache (%{public}d B) -> %{public}s',
      content.length, target);
    return true;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'PSO seed failed for %{public}s: %{public}s',
      target, JSON.stringify(e));
    return false;
  }
}

export interface VulkanCacheInfo {
  /** `user:///vulkan/pipelines.*.cache` bytes (the Vulkan PSO cache). */
  psoBytes: number;
  /** `user:///shader_cache/` bytes (Godot's shader variant cache). */
  shaderBytes: number;
  /** Number of files inside `user:///shader_cache/`. */
  shaderFiles: number;
  /** psoBytes + shaderBytes - what "运行缓存" really occupies. */
  bytes: number;
  hasStamp: boolean;
  /** True after 「重新编译着色器」: the tiny seed must not be re-applied. */
  coldOnly: boolean;
}

function dirUsage(dir: string): number[] {
  // [files, bytes]
  let files: number = 0;
  let bytes: number = 0;
  let names: string[] = [];
  try {
    names = fs.listFileSync(dir);
  } catch (e) {
    return [0, 0];
  }
  for (let i = 0; i < names.length; i++) {
    const abs: string = dir + '/' + names[i];
    try {
      const st = fs.statSync(abs);
      if (st.isDirectory()) {
        const sub: number[] = dirUsage(abs);
        files += sub[0];
        bytes += sub[1];
      } else {
        files += 1;
        bytes += st.size;
      }
    } catch (e) {
    }
  }
  return [files, bytes];
}

/**
 * PSO cache + Godot shader cache. Both halves are reported: showing only the
 * 800 KB seed while `shader_cache/` holds tens of MB made users think a reset had
 * broken the warmup.
 */
export function getVulkanCacheInfo(): VulkanCacheInfo {
  const userDir: string = globalUserDataDir();
  const dir: string = userDir + '/vulkan';
  let psoBytes: number = 0;
  let hasStamp: boolean = false;
  let coldOnly: boolean = false;
  let names: string[] = [];
  try {
    names = fs.listFileSync(dir);
  } catch (e) {
    names = [];
  }
  for (let i = 0; i < names.length; i++) {
    if (names[i] === 'hsl_warmup.stamp') {
      hasStamp = true;
      continue;
    }
    if (names[i] === PSO_NO_SEED) {
      coldOnly = true;
      continue;
    }
    if (!names[i].startsWith('pipelines.') || !names[i].endsWith('.cache')) {
      continue;
    }
    try {
      psoBytes += fs.statSync(dir + '/' + names[i]).size;
    } catch (e) {
    }
  }
  const shader: number[] = dirUsage(userDir + '/shader_cache');
  return {
    psoBytes: psoBytes,
    shaderBytes: shader[1],
    shaderFiles: shader[0],
    bytes: psoBytes + shader[1],
    hasStamp: hasStamp,
    coldOnly: coldOnly
  };
}

/**
 * True 100% cold reset: drops the warmup stamp, every `pipelines.*.cache` AND the
 * whole Godot `shader_cache/` tree, then leaves a `.no_seed` marker so
 * `seedVulkanPsoCache()` never re-injects the 800 KB Maleoon 935 seed on top of
 * the fresh multi-MB compilation.
 */
export function clearVulkanShaderCache(): boolean {
  const userDir: string = globalUserDataDir();
  const dir: string = userDir + '/vulkan';
  let removed: boolean = false;
  let names: string[] = [];
  try {
    names = fs.listFileSync(dir);
  } catch (e) {
    names = [];
  }
  for (let i = 0; i < names.length; i++) {
    const isCache: boolean = names[i].startsWith('pipelines.') && names[i].endsWith('.cache');
    if (names[i] !== 'hsl_warmup.stamp' && !isCache) {
      continue;
    }
    try {
      fs.unlinkSync(dir + '/' + names[i]);
      removed = true;
    } catch (e) {
    }
  }
  const shaderDir: string = userDir + '/shader_cache';
  const shaderUsage: number[] = dirUsage(shaderDir);
  if (shaderUsage[0] > 0) {
    removeTree(shaderDir);
    removed = true;
    hilog.info(DOMAIN, TAG, 'shader_cache dropped (was %{public}d B)', shaderUsage[1]);
  }
  // Manual reset => next launch must compile from scratch, never re-seed.
  try {
    mkdirp(dir);
    const marker: fs.File = fs.openSync(dir + '/' + PSO_NO_SEED,
      fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(marker.fd, new Date().toISOString());
    } finally {
      fs.closeSync(marker.fd);
    }
    removed = true;
  } catch (e) {
  }
  if (removed) {
    hilog.info(DOMAIN, TAG, 'vulkan + shader cache cleared (cold rebuild next launch)');
  }
  return removed;
}

// --- Plan D: texture format of a game pack ------------------------------

export function inspectPckTextureFormat(path: string): string {
  if (path.length === 0) {
    hilog.warn(DOMAIN, TAG, 'inspectPckTextureFormat: empty path');
    return 'unknown';
  }
  try {
    hilog.info(DOMAIN, TAG, 'inspectPckTextureFormat fn=%{public}s path=%{public}s',
      typeof entry.hslInspectPckTextureFormat, path);
    const verdict: string = entry.hslInspectPckTextureFormat(path);
    hilog.info(DOMAIN, TAG, 'inspectPckTextureFormat verdict=%{public}s', String(verdict));
    return (verdict === 'astc' || verdict === 'desktop') ? verdict : 'unknown';
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'inspectPckTextureFormat threw: %{public}s', String(e));
    return 'unknown';
  }
}

/** Cached format from meta.json ('' when never inspected). */
export function textureFormatOf(versionId: string): string {
  const v: VersionMeta | undefined = findVersion(versionId);
  if (v === undefined || v.textureFormat === undefined) {
    return '';
  }
  return v.textureFormat;
}

/**
 * Lazily probe a game pack and remember the result in meta.json.
 *
 * The native side only touches the 112-byte header, the directory and ~16
 * `.ctex` headers, so this is a few milliseconds even for a 1.6 GB pack and
 * safe to call from the UI thread.
 */
export function ensureVersionTextureFormat(versionId: string): string {
  const v: VersionMeta | undefined = findVersion(versionId);
  if (v === undefined) {
    return 'unknown';
  }
  if (v.textureFormat !== undefined && v.textureFormat.length > 0 && v.textureFormat !== 'unknown') {
    return v.textureFormat;
  }
  const pck: string = resolvePublicVersionPck(versionId);
  const path: string = pck.length > 0 ? pck : resolveVersionPck(versionId);
  hilog.info(DOMAIN, TAG, 'ensureVersionTextureFormat id=%{public}s public=%{public}s path=%{public}s',
    versionId, pck, path);
  if (path.length === 0) {
    return 'unknown';
  }
  const fmt: string = inspectPckTextureFormat(path);
  if (fmt !== 'unknown') {
    v.textureFormat = fmt;
    try {
      writeText(versionDir(versionId) + '/meta.json', JSON.stringify(v, null, 2));
      hilog.info(DOMAIN, TAG, 'meta.json written textureFormat=%{public}s id=%{public}s', fmt, versionId);
    } catch (e) {
      console.error(TAG, 'persist textureFormat failed');
    }
  }
  return fmt;
}

/** One-liner for banners/toasts: what a non-ASTC pack costs the player. */
export function textureFormatHint(fmt: string): string {
  if (fmt === 'desktop') {
    return '原版 PCK 使用桌面端 BC7/PNG 纹理，鸿蒙 GPU 会实时 CPU 软解导致首次动画明显卡顿且显存暴涨约 4 倍；建议通过「一键安装」获取 Diet ASTC 优化包（或运行 pck_diet.py 转换）。';
  }
  return '';
}

export function isVersionReady(versionId: string): boolean {
  // The standalone runtime reads the pack straight out of Download/HSL, so a
  // public copy is enough (ArkTS cannot stat >= 1 GiB files, hence native).
  if (publicPckSize(versionId) > 0) {
    return true;
  }
  return resolveVersionPck(versionId).length > 0;
}

export function isInstanceCacheSynced(instance: InstanceMeta): boolean {
  // A pack in the shared Download/HSL tree is read in place by the runtime app:
  // there is no sandbox cache to sync (and no room for a second 2 GB copy).
  if (resolvePublicVersionPck(instance.versionId).length > 0) {
    return true;
  }
  const pck: string = resolveVersionPck(instance.versionId);
  if (pck.length === 0) {
    return false;
  }
  if (pck === GAME_CACHE) {
    return true;
  }
  return isCacheSyncedFor(pck, instance.versionId);
}

export function renameVersion(id: string, newName: string): boolean {
  const trimmed: string = newName.trim();
  if (trimmed.length === 0) {
    return false;
  }
  const v: VersionMeta | undefined = findVersion(id);
  if (v === undefined) {
    return false;
  }
  v.name = trimmed;
  try {
    writeText(versionDir(id) + '/meta.json', JSON.stringify(v, null, 2));
    return true;
  } catch (e) {
    return false;
  }
}

export function deleteVersion(id: string): boolean {
  if (id.length === 0) {
    return false;
  }
  removeTree(versionDir(id));
  removeTree(sandboxVersionDir(id));
  return !exists(versionDir(id));
}

export function ensureDevActive(): boolean {
  const active: string = activePck();
  if (exists(active)) {
    return true;
  }
  const pck: string = versionDir('dev') + '/game.pck';
  if (!exists(pck)) {
    return false;
  }
  try {
    try { fs.unlinkSync(active); } catch (e) { }
    mkdirp(activeDir());
    fs.renameSync(pck, active);
    return exists(active);
  } catch (e) {
    console.error(TAG, 'ensureDevActive: ' + JSON.stringify(e));
    return false;
  }
}

// --- instances ----------------------------------------------------------

function makeReadableVersionId(displayName: string, fileStem: string = '', isSts2?: boolean): string {
  const lower: string = displayName.toLowerCase();
  const stemLower: string = fileStem.toLowerCase();
  let base: string = 'game';
  const sts2: boolean = isSts2 !== undefined
    ? isSts2
    : (isSts2NameHint(displayName) || isSts2NameHint(fileStem));
  if (sts2) {
    base = (lower.indexOf('diet') >= 0 || stemLower.indexOf('diet') >= 0) ? 'sts2-diet' : 'sts2';
  } else {
    const nameSlug: string = lower.replace(/[^a-z0-9_-]+/g, '-').replace(/^-+|-+$/g, '');
    const stemSlug: string = stemLower.replace(/[^a-z0-9_-]+/g, '-').replace(/^-+|-+$/g, '');
    const chosen: string = nameSlug.length > 0 ? nameSlug : stemSlug;
    if (chosen.length > 0 && !isSts2NameHint(chosen)) {
      base = chosen.substring(0, 32);
    }
  }
  if (!exists(versionDir(base)) && !exists(sandboxVersionDir(base))) {
    return base;
  }
  for (let i = 2; i < 100; i++) {
    const cand: string = base + '-' + i.toString();
    if (!exists(versionDir(cand)) && !exists(sandboxVersionDir(cand))) {
      return cand;
    }
  }
  return newId('v');
}

export function listInstances(): InstanceMeta[] {
  const out: InstanceMeta[] = [];
  if (!isPublicStorageWritable()) {
    return out;
  }
  mkdirp(instancesDir());
  let dirs: string[] = listDirs(instancesDir());
  // Migrate legacy Download/HSL/instances/<id>/instance.json on first load
  if (dirs.length === 0 && exists(FILES + '/instances')) {
    const legacyDirs: string[] = listDirs(FILES + '/instances');
    for (let i = 0; i < legacyDirs.length; i++) {
      const legacyJson: string = readText(FILES + '/instances/' + legacyDirs[i] + '/instance.json');
      if (legacyJson.length > 0) {
        try {
          const parsed = JSON.parse(legacyJson) as InstanceMeta;
          saveInstance(parsed);
        } catch (e) {
        }
      }
    }
    dirs = listDirs(instancesDir());
  }
  for (let i = 0; i < dirs.length; i++) {
    const raw: string = readText(instanceDir(dirs[i]) + '/instance.json');
    if (raw.length === 0) {
      continue;
    }
    try {
      const parsed = JSON.parse(raw) as InstanceMeta;
      if (parsed.mods === undefined) {
        parsed.mods = [];
      }
      if (!Array.isArray(parsed.modOrder)) {
        parsed.modOrder = [];
      } else {
        const cleanOrder: string[] = [];
        for (let k = 0; k < parsed.modOrder.length; k++) {
          if (typeof parsed.modOrder[k] === 'string' && parsed.modOrder[k].length > 0) {
            cleanOrder.push(parsed.modOrder[k]);
          }
        }
        parsed.modOrder = cleanOrder;
      }
      if (typeof parsed.renderScale !== 'number') {
        parsed.renderScale = 1.0;
      }
      if (typeof parsed.windowMode !== 'string' || parsed.windowMode.length === 0) {
        parsed.windowMode = 'fullscreen';
      }
      if (typeof parsed.resWidth !== 'number') {
        parsed.resWidth = 0;
      }
      if (typeof parsed.resHeight !== 'number') {
        parsed.resHeight = 0;
      }
      if (typeof parsed.particleDensity !== 'string') {
        parsed.particleDensity = 'none';
      }
      // The product default is "no particles", so every legacy value (light /
      // minimal / off) migrates to 'none'. A user who wants effects picks
      // 精简 or 完全 in the launcher; nothing silently keeps the old tuning.
      if (parsed.particleDensity !== 'full' && parsed.particleDensity !== 'simple') {
        parsed.particleDensity = 'none';
      }
      if (typeof parsed.fastMode !== 'string' ||
          (parsed.fastMode !== 'normal' && parsed.fastMode !== 'fast' &&
           parsed.fastMode !== 'instant')) {
        parsed.fastMode = 'fast';
      }
      if (typeof parsed.keepScreenOn !== 'boolean') {
        parsed.keepScreenOn = true;
      }
      if (typeof parsed.mpHost !== 'string') {
        parsed.mpHost = '';
      }
      if (typeof parsed.consoleUnlocked !== 'boolean') {
        parsed.consoleUnlocked = false;
      }
      out.push(parsed);
    } catch (e) {
      console.error(TAG, 'bad instance ' + dirs[i]);
    }
  }
  out.sort((a: InstanceMeta, b: InstanceMeta): number => b.lastPlayed - a.lastPlayed);
  return out;
}

export function findInstance(id: string): InstanceMeta | undefined {
  const all: InstanceMeta[] = listInstances();
  for (let i = 0; i < all.length; i++) {
    if (all[i].id === id) {
      return all[i];
    }
  }
  return undefined;
}

export function saveInstance(instance: InstanceMeta): void {
  if (!isPublicStorageWritable()) {
    hilog.warn(DOMAIN, TAG, 'saveInstance skipped: download permission not granted');
    return;
  }
  try {
    ensureInstanceDirs(instance.id);
    writeText(instanceDir(instance.id) + '/instance.json', JSON.stringify(instance, null, 2));
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'saveInstance failed id=%{public}s err=%{public}s',
      instance.id, JSON.stringify(e));
  }
}

export function deleteInstance(id: string): void {
  removeTree(instanceDir(id));
}

export function createInstance(name: string, versionId: string, renderScale: number = 0.75): InstanceMeta {
  const now: number = Date.now();
  const instance: InstanceMeta = {
    id: newId('i'),
    name: name.length > 0 ? name : '默认配置',
    versionId: versionId,
    mods: [],
    modOrder: [],
    renderScale: renderScale,
    windowMode: 'fullscreen',
    resWidth: 0,
    resHeight: 0,
    // Tuned baseline: fast animation + minimal particles. Every optimisation
    // in docs/hitch-plan.md is measured under this preset.
    particleDensity: 'none',
    fastMode: 'fast',
    keepScreenOn: true,
    mpHost: '',
    consoleUnlocked: false,
    createdAt: now,
    lastPlayed: now
  };
  if (isPublicStorageWritable()) {
    saveInstance(instance);
  }
  return instance;
}

export function duplicateInstance(sourceId: string): InstanceMeta | undefined {
  const src: InstanceMeta | undefined = findInstance(sourceId);
  if (src === undefined) {
    return undefined;
  }
  const now: number = Date.now();
  const copyMods: string[] = [];
  for (let i = 0; i < src.mods.length; i++) {
    copyMods.push(src.mods[i]);
  }
  const copyOrder: string[] = [];
  const srcOrder: string[] = src.modOrder ?? [];
  for (let i = 0; i < srcOrder.length; i++) {
    copyOrder.push(srcOrder[i]);
  }
  const clone: InstanceMeta = {
    id: newId('i'),
    name: src.name + ' 副本',
    versionId: src.versionId,
    mods: copyMods,
    modOrder: copyOrder,
    renderScale: src.renderScale,
    windowMode: src.windowMode,
    resWidth: src.resWidth,
    resHeight: src.resHeight,
    particleDensity: src.particleDensity,
    fastMode: src.fastMode,
    keepScreenOn: src.keepScreenOn,
    mpHost: src.mpHost,
    consoleUnlocked: src.consoleUnlocked,
    runtimeChannel: src.runtimeChannel,
    engineKind: src.engineKind,
    extraArgs: src.extraArgs,
    createdAt: now,
    lastPlayed: now
  };
  saveInstance(clone);

  // Whole mods tree (directory mods keep lib/, compat/, shared/ intact).
  copyTreeInto(instanceModsDir(src.id), instanceModsDir(clone.id));
  copyTreeInto(modsOffDirFor(src.id), modsOffDirFor(clone.id));
  clone.mods = [];
  for (let i = 0; i < src.mods.length; i++) {
    clone.mods.push(src.mods[i]);
  }
  saveInstance(clone);
  return clone;
}

export function touchInstance(id: string): void {
  const instance: InstanceMeta | undefined = findInstance(id);
  if (instance === undefined) {
    return;
  }
  instance.lastPlayed = Date.now();
  saveInstance(instance);
}

// --- mods ---------------------------------------------------------------

export interface ModToggleResult {
  ok: boolean;
  message: string;
}

function isDirPath(path: string): boolean {
  try {
    return fs.statSync(path).isDirectory();
  } catch (e) {
    return false;
  }
}

function stemOfName(name: string): string {
  const dot: number = name.lastIndexOf('.');
  return dot > 0 ? name.substring(0, dot) : name;
}

function extOfName(name: string): string {
  const dot: number = name.lastIndexOf('.');
  return dot >= 0 ? name.substring(dot + 1).toLowerCase() : '';
}

function listNamesIn(dir: string): string[] {
  try {
    return fs.listFileSync(dir);
  } catch (e) {
    return [];
  }
}

// Finds the manifest of a mod directory: `<dir>.json` first, then the legacy
// `mod_manifest.json`, then any json that looks like a mod manifest.
function manifestInDir(dir: string): string {
  const names: string[] = listNamesIn(dir);
  const stem: string = dir.substring(dir.lastIndexOf('/') + 1);
  const preferred: string[] = [stem + '.json', 'mod_manifest.json', 'manifest.json', 'mod.json'];
  for (let i = 0; i < preferred.length; i++) {
    for (let j = 0; j < names.length; j++) {
      if (names[j].toLowerCase() === preferred[i].toLowerCase()) {
        return dir + '/' + names[j];
      }
    }
  }
  for (let j = 0; j < names.length; j++) {
    if (extOfName(names[j]) !== 'json') {
      continue;
    }
    const raw: string = readText(dir + '/' + names[j]);
    if (raw.length === 0) {
      continue;
    }
    try {
      const doc = JSON.parse(raw) as Record<string, Object>;
      if (doc['id'] !== undefined || doc['pck_name'] !== undefined || doc['has_dll'] !== undefined ||
        doc['has_pck'] !== undefined || doc['autoload'] !== undefined) {
        return dir + '/' + names[j];
      }
    } catch (e) {
    }
  }
  return '';
}

function dirBytes(dir: string): number {
  let total: number = 0;
  const names: string[] = listNamesIn(dir);
  for (let i = 0; i < names.length; i++) {
    const full: string = dir + '/' + names[i];
    if (isDirPath(full)) {
      total += dirBytes(full);
    } else {
      try {
        total += fs.statSync(full).size;
      } catch (e) {
      }
    }
  }
  return total;
}

function countFiles(dir: string): number {
  let n: number = 0;
  const names: string[] = listNamesIn(dir);
  for (let i = 0; i < names.length; i++) {
    const full: string = dir + '/' + names[i];
    if (isDirPath(full)) {
      n += countFiles(full);
    } else {
      n++;
    }
  }
  return n;
}

// One ModEntry per installed mod of this instance. Directory mods (loader mods
// with lib/, compat/, shared/) and legacy flat pck/dll pairs are both reported.
export function listInstanceMods(instance: InstanceMeta): ModEntry[] {
  const out: ModEntry[] = [];
  const onDir: string = instanceModsDir(instance.id);
  const offDir: string = modsOffDirFor(instance.id);
  mkdirp(onDir);
  collectModEntries(onDir, true, out);
  collectModEntries(offDir, false, out);
  const orderMap: Map<string, number> = new Map<string, number>();
  const order: string[] = instance.modOrder ?? [];
  for (let i = 0; i < order.length; i++) {
    if (!orderMap.has(order[i])) {
      orderMap.set(order[i], i);
    }
  }
  out.sort((a: ModEntry, b: ModEntry): number => {
    const ra: number | undefined = orderMap.get(a.fileName);
    const rb: number | undefined = orderMap.get(b.fileName);
    if (ra !== undefined && rb !== undefined) {
      return ra - rb;
    }
    if (ra !== undefined) {
      return -1;
    }
    if (rb !== undefined) {
      return 1;
    }
    if (a.enabled !== b.enabled) {
      return a.enabled ? -1 : 1;
    }
    if (a.displayName === b.displayName) {
      return 0;
    }
    return a.displayName < b.displayName ? -1 : 1;
  });
  return out;
}

function collectModEntries(dir: string, enabled: boolean, out: ModEntry[]): void {
  const names: string[] = listNamesIn(dir);
  for (let i = 0; i < names.length; i++) {
    const name: string = names[i];
    const full: string = dir + '/' + name;
    const isDir: boolean = isDirPath(full);
    const ext: string = isDir ? 'dir' : extOfName(name);
    if (!isDir && ext !== 'pck' && ext !== 'dll') {
      continue;
    }
    const key: string = name;
    const stem: string = isDir ? name : stemOfName(name);
    let manifestPath: string = '';
    let hasManifest: boolean = false;
    let displayName: string = stem;
    let version: string = '';
    let autoload: string = '';
    let hasDll: boolean = !isDir && ext === 'dll';
    let kind: string = isDir ? 'loader' : (ext === 'dll' ? 'dll' : 'content');
    let fileCount: number = 1;
    let bytes: number = 0;
    let hasPck: boolean = !isDir && ext === 'pck';
    if (isDir) {
      manifestPath = manifestInDir(full);
      hasManifest = manifestPath.length > 0;
      fileCount = countFiles(full);
      bytes = dirBytes(full);
      // Any root payload inside the mod directory counts.
      const inner: string[] = listNamesIn(full);
      for (let j = 0; j < inner.length; j++) {
        const e: string = extOfName(inner[j]);
        if (e === 'pck') {
          hasPck = true;
        } else if (e === 'dll') {
          hasDll = true;
        }
      }
    } else {
      manifestPath = dir + '/' + stem + '.json';
      hasManifest = exists(manifestPath);
      try {
        bytes = fs.statSync(full).size;
      } catch (e) {
      }
    }
    if (hasManifest) {
      const raw: string = readText(manifestPath);
      if (raw.length > 0) {
        try {
          const m = JSON.parse(raw) as ModManifestJson;
          if (m.name !== undefined && m.name.length > 0) {
            displayName = m.name;
          }
          if (m.version !== undefined) {
            version = m.version;
          }
          if (m.autoload !== undefined) {
            autoload = m.autoload;
          }
          if (m.script !== undefined && autoload.length === 0) {
            autoload = m.script;
          }
          if (m.has_dll === true) {
            hasDll = true;
          }
          if (m.has_pck === true) {
            hasPck = true;
          }
        } catch (e) {
        }
      }
    }
    if (hasDll) {
      kind = hasPck ? 'pck+dll' : 'dll';
    } else if (autoload.length > 0) {
      kind = 'autoload';
    }
    out.push({
      fileName: key,
      stem: stem,
      ext: ext,
      bytes: bytes,
      enabled: enabled,
      hasManifest: hasManifest,
      displayName: displayName,
      version: version,
      autoload: autoload,
      hasDll: hasDll,
      hasPck: hasPck,
      isDirEntry: isDir,
      files: fileCount,
      kind: kind
    });
  }
}

/**
 * The mods the launcher itself installs are options, not user mods: they are
 * hidden from the mod list and driven by two settings.
 *
 *   performance tuning -> HslGcTune (drops the game's forced GC.Collect) and
 *                         HslVfxPrewarm (pays first-use VFX cost on idle frames)
 *   diagnostic probe   -> HslPerfProbe (per-frame Stopwatch + GC counters; the
 *                         engine tracer measured it inside `pf_signal`, which is
 *                         18% of the slowest 1% of frames, so it is opt-in)
 */
export const BUILTIN_MOD_KEYS: string[] = ['HslGcTune', 'HslVfxPrewarm', 'HslPerfProbe'];

export function applyBuiltinMods(instanceId: string, perfTuning: boolean, probe: boolean): void {
  const want: Map<string, boolean> = new Map<string, boolean>();
  want.set('HslGcTune', perfTuning);
  want.set('HslVfxPrewarm', perfTuning);
  want.set('HslPerfProbe', probe);
  BUILTIN_MOD_KEYS.forEach((key: string) => {
    try {
      setModEnabled(instanceId, key, want.get(key) === true);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'builtin mod %{public}s: %{public}s', key, JSON.stringify(e));
    }
  });
}

// Moves a mod between mods/ (enabled) and mods-disabled/ (disabled). The
// runtime only ever scans the former, so this is what actually turns a mod off.
export function setModEnabled(instanceId: string, key: string, on: boolean): ModToggleResult {
  const onDir: string = instanceModsDir(instanceId);
  const offDir: string = modsOffDirFor(instanceId);
  mkdirp(onDir);
  mkdirp(offDir);
  const from: string = (on ? offDir : onDir) + '/' + key;
  const to: string = (on ? onDir : offDir) + '/' + key;
  if (!exists(from)) {
    return { ok: false, message: '找不到 ' + key };
  }
  if (exists(to)) {
    removeTree(to);
  }
  try {
    fs.renameSync(from, to);
  } catch (e) {
    // Cross-directory fallback: copy then drop the source.
    copyTreeInto(from, to);
    removeTree(from);
  }
  const inst: InstanceMeta | undefined = findInstance(instanceId);
  if (inst !== undefined) {
    const idx: number = inst.mods.indexOf(key);
    if (on && idx < 0) {
      inst.mods.push(key);
    } else if (!on && idx >= 0) {
      inst.mods.splice(idx, 1);
    }
    saveInstance(inst);
  }
  return { ok: true, message: (on ? '已启用 ' : '已禁用 ') + key };
}

export function moveModOrder(instanceId: string, key: string, delta: -1 | 1): boolean {
  if (BUILTIN_MOD_KEYS.indexOf(key) >= 0) {
    return false;
  }
  const inst: InstanceMeta | undefined = findInstance(instanceId);
  if (inst === undefined) {
    return false;
  }
  const entries: ModEntry[] = listInstanceMods(inst).filter(
    (m: ModEntry): boolean => BUILTIN_MOD_KEYS.indexOf(m.fileName) < 0
  );
  const keys: string[] = [];
  for (let i = 0; i < entries.length; i++) {
    keys.push(entries[i].fileName);
  }
  const idx: number = keys.indexOf(key);
  const target: number = idx + delta;
  if (idx < 0 || target < 0 || target >= keys.length) {
    return false;
  }
  const tmp: string = keys[idx];
  keys[idx] = keys[target];
  keys[target] = tmp;
  inst.modOrder = keys;
  saveInstance(inst);
  return true;
}

export function setAllModsEnabled(instanceId: string, on: boolean): ModToggleResult {
  const inst: InstanceMeta | undefined = findInstance(instanceId);
  if (inst === undefined) {
    return { ok: false, message: '找不到当前配置' };
  }
  const entries: ModEntry[] = listInstanceMods(inst);
  const onDir: string = instanceModsDir(instanceId);
  const offDir: string = modsOffDirFor(instanceId);
  mkdirp(onDir);
  mkdirp(offDir);
  let changed: number = 0;
  for (let i = 0; i < entries.length; i++) {
    const m: ModEntry = entries[i];
    if (BUILTIN_MOD_KEYS.indexOf(m.fileName) >= 0 || m.enabled === on) {
      continue;
    }
    const from: string = (on ? offDir : onDir) + '/' + m.fileName;
    const to: string = (on ? onDir : offDir) + '/' + m.fileName;
    if (!exists(from)) {
      continue;
    }
    if (exists(to)) {
      removeTree(to);
    }
    try {
      fs.renameSync(from, to);
    } catch (e) {
      copyTreeInto(from, to);
      removeTree(from);
    }
    const idx: number = inst.mods.indexOf(m.fileName);
    if (on && idx < 0) {
      inst.mods.push(m.fileName);
    } else if (!on && idx >= 0) {
      inst.mods.splice(idx, 1);
    }
    changed++;
  }
  if (changed > 0) {
    saveInstance(inst);
  }
  if (changed === 0) {
    return { ok: true, message: on ? '所有 Mod 已是启用状态' : '所有 Mod 已是禁用状态' };
  }
  return {
    ok: true,
    message: (on ? '已启用全部 ' : '已禁用全部 ') + changed.toString() + ' 个 Mod'
  };
}

export function deleteModEntry(instanceId: string, key: string): void {
  removeTree(instanceModsDir(instanceId) + '/' + key);
  removeTree(modsOffDirFor(instanceId) + '/' + key);
  const inst: InstanceMeta | undefined = findInstance(instanceId);
  if (inst !== undefined) {
    let dirty: boolean = false;
    const idx: number = inst.mods.indexOf(key);
    if (idx >= 0) {
      inst.mods.splice(idx, 1);
      dirty = true;
    }
    if (inst.modOrder !== undefined) {
      const ordIdx: number = inst.modOrder.indexOf(key);
      if (ordIdx >= 0) {
        inst.modOrder.splice(ordIdx, 1);
        dirty = true;
      }
    }
    if (dirty) {
      saveInstance(inst);
    }
  }
}

// --- import -------------------------------------------------------------

export interface ImportResult {
  ok: boolean;
  message: string;
  version?: VersionMeta;
}

export function findGamePckInDir(dir: string): string {
  // OHOS hides >= 1 GiB files in public Download from ArkTS statSync/listFileSync,
  // so probe the usual names with fileSizeNative (lseek fallback) first.
  const exact: string[] = ['SlayTheSpire2.pck', 'SlayTheSpire2.diet.pck', 'game.pck'];
  for (let i = 0; i < exact.length; i++) {
    const p: string = dir + '/' + exact[i];
    if (fileSizeNative(p) > 0 || exists(p)) {
      return p;
    }
  }
  try {
    const names: string[] = fs.listFileSync(dir);
    for (let i = 0; i < names.length; i++) {
      const lower: string = names[i].toLowerCase();
      if (lower.endsWith('.pck') && lower.indexOf('slaythespire2') >= 0) {
        return dir + '/' + names[i];
      }
    }
  } catch (e) {
  }
  return '';
}

export function locateGameRoot(root: string): string {
  if (findGamePckInDir(root).length > 0) {
    return root;
  }
  let names: string[] = [];
  try {
    names = fs.listFileSync(root);
  } catch (e) {
    return '';
  }
  for (let i = 0; i < names.length; i++) {
    const p: string = root + '/' + names[i];
    try {
      if (fs.statSync(p).isDirectory() && findGamePckInDir(p).length > 0) {
        return p;
      }
    } catch (e) {
    }
  }
  return '';
}

function finalizeImportedVersion(
  id: string,
  dir: string,
  pckDst: string,
  displayName: string,
  pckBytes: number,
  hasData: boolean,
  onStep: (msg: string) => void,
  onProgress?: ProgressCallback
): ImportResult {
  const hasReleaseInfo: boolean = exists(dir + '/release_info.json');
  const engineKind: GameEngineKind = (hasData || hasReleaseInfo)
    ? 'sts2'
    : detectPckEngineKind(pckDst, hasData, displayName);
  // Plan A: let Godot flush the Vulkan PSO cache mid-session (pack directory).
  if (engineKind === 'sts2') {
    ensurePckOverrideCfg(pckDst);
  } else if (engineKind === 'godot4' || engineKind === 'unknown') {
    ensureGenericOverrideCfg(pckDst);
  } else if (engineKind === 'godot3') {
    ensureGodot3OverrideCfg(pckDst);
  }
  // Plan D: classify the pack we just wrote (native probe, milliseconds).
  const textureFormat: string = (engineKind === 'sts2' || engineKind === 'godot4')
    ? inspectPckTextureFormat(pckDst)
    : 'unknown';
  const fallbackName: string = engineKind === 'sts2' ? 'Slay the Spire 2' : 'Godot Game';
  const meta: VersionMeta = {
    id: id,
    name: displayName.length > 0 ? displayName : fallbackName,
    importedAt: Date.now(),
    pckBytes: pckBytes,
    hasData: hasData,
    textureFormat: textureFormat,
    engineKind: engineKind
  };
  if (!writeText(dir + '/meta.json', JSON.stringify(meta, null, 2))) {
    hilog.error(DOMAIN, TAG, 'write meta.json failed dir=%{public}s', dir);
    removeTree(dir);
    return { ok: false, message: '写入版本元数据失败（' + dir + '/meta.json）' };
  }
  onStep('完成');
  if (onProgress !== undefined) {
    onProgress({ phase: '完成', detail: meta.name, percent: 100 });
  }
  let done: string = '导入成功';
  if (engineKind === 'sts2') {
    done = textureFormat === 'astc'
      ? '导入成功（ASTC 优化包）'
      : (textureFormat === 'desktop' ? '导入成功（原版桌面纹理，建议改用 Diet ASTC 优化包）' : '导入成功');
  } else {
    done = '导入成功（' + gameEngineLabel(engineKind) + '）';
  }
  return { ok: true, message: done, version: meta };
}

export async function importGameFolder(srcRoot: string, displayName: string,
  onStep: (msg: string) => void, onProgress?: ProgressCallback,
  moveInPlace: boolean = false): Promise<ImportResult> {
  if (!isPublicStorageWritable()) {
    hilog.error(DOMAIN, TAG, 'importGameFolder blocked: files=%{public}s public=%{public}s perm=%{public}s',
      FILES, isPublic() ? 'yes' : 'no', isDownloadPermissionGranted() ? 'yes' : 'no');
    return { ok: false, message: publicStorageBlockReason() };
  }
  let root: string = '';
  try {
    root = locateGameRoot(srcRoot);
  } catch (e) {
    const errDesc: string = formatIoError(e as Object);
    hilog.error(DOMAIN, TAG, 'locateGameRoot failed src=%{public}s err=%{public}s', srcRoot, errDesc);
    return { ok: false, message: '无法读取所选目录（' + errDesc + '）' };
  }
  if (root.length === 0) {
    return { ok: false, message: '目录里没有 SlayTheSpire2.pck' };
  }

  const pckSrc: string = findGamePckInDir(root);
  if (pckSrc.length === 0) {
    return { ok: false, message: '目录里没有 SlayTheSpire2.pck' };
  }

  const pckStem: string = pckFileStem(pckSrc);
  const isSts2Folder: boolean = exists(root + '/data_sts2_windows_x86_64') ||
    exists(root + '/release_info.json') || isSts2NameHint(displayName) || isSts2NameHint(pckStem);
  const id: string = makeReadableVersionId(displayName, pckStem.toLowerCase() !== 'game' ? pckStem : '', isSts2Folder);
  const dir: string = versionDir(id);
  mkdirp(dir);
  // The pack must live in the SHARED Download/HSL tree: the runtime apps are
  // separate bundles and cannot read this app's sandbox.
  const pckDst: string = publicVersionPck(id);

  let pckBytes: number = fileSizeNative(pckSrc);
  if (pckBytes < 0) {
    pckBytes = 0;
  }
  let movedOk: boolean = false;
  if (moveInPlace) {
    onStep('部署游戏本体 ' + formatBytes(pckBytes) + '…');
    if (onProgress !== undefined) {
      onProgress({
        phase: '部署游戏本体',
        detail: pckBytes > 0 ? ('移动 ' + formatBytes(pckBytes) + ' 到游戏目录…') : '正在部署…',
        percent: 95
      });
    }
    try {
      fs.renameSync(pckSrc, pckDst);
      const movedSize: number = fileSizeNative(pckDst);
      if (movedSize > 0 && (pckBytes <= 0 || movedSize === pckBytes)) {
        pckBytes = movedSize;
        movedOk = true;
        hilog.info(DOMAIN, TAG, 'moved PCK in-place %{public}s -> %{public}s (%{public}d B)',
          pckSrc, pckDst, pckBytes);
      } else {
        hilog.warn(DOMAIN, TAG,
          'in-place move size check mismatch src=%{public}d dst=%{public}d, falling back to copy',
          pckBytes, movedSize);
      }
    } catch (re) {
      hilog.warn(DOMAIN, TAG, 'in-place rename failed %{public}s -> %{public}s: %{public}s, falling back to copy',
        pckSrc, pckDst, formatIoError(re as Object));
    }
  }

  if (!movedOk) {
    onStep('复制游戏本体 ' + formatBytes(pckBytes) + '…');
    try {
      const copied: number = await copyFileWithProgress(
        pckSrc,
        pckDst,
        '导入游戏本体',
        onProgress,
        pckBytes > 0 ? pckBytes : undefined
      );
      const written: number = fileSizeNative(pckDst);
      if (copied <= 0 || written <= 0) {
        throw new Error('目标文件校验失败 (copied=' + copied.toString() + ', size=' + written.toString() + ')');
      }
      if (pckBytes > 0 && copied !== pckBytes) {
        throw new Error('复制字节数不匹配 (' + copied.toString() + ' != ' + pckBytes.toString() + ')');
      }
      if (written !== copied) {
        throw new Error('落盘字节数不匹配 (' + written.toString() + ' != ' + copied.toString() + ')');
      }
      pckBytes = written;
    } catch (e) {
      const errDesc: string = formatIoError(e as Object);
      hilog.error(DOMAIN, TAG,
        'importGameFolder failed src=%{public}s dst=%{public}s expected=%{public}d err=%{public}s',
        pckSrc, pckDst, pckBytes, errDesc);
      removeTree(dir);
      return { ok: false, message: '导入游戏本体失败：' + errDesc };
    }
  }

  // Managed assemblies are only needed by the CoreCLR milestone (P2), but
  // copying them now keeps a version directory self-describing.
  let hasData: boolean = false;
  const dataSrc: string = root + '/data_sts2_windows_x86_64';
  if (exists(dataSrc)) {
    const dataDst: string = dir + '/data';
    mkdirp(dataDst);
    const wanted: string[] = ['sts2.dll', 'GodotSharp.dll', '0Harmony.dll',
      'MonoMod.Backports.dll', 'MonoMod.ILHelpers.dll'];
    for (let i = 0; i < wanted.length; i++) {
      const src: string = dataSrc + '/' + wanted[i];
      if (!exists(src)) {
        continue;
      }
      const dst: string = dataDst + '/' + wanted[i];
      onStep('复制 ' + wanted[i]);
      if (onProgress !== undefined) {
        onProgress({ phase: '复制程序集', detail: wanted[i], percent: Math.round(((i + 1) / wanted.length) * 100) });
      }
      try {
        if (moveInPlace) {
          try {
            fs.renameSync(src, dst);
            hasData = true;
            continue;
          } catch (re) {
          }
        }
        await fs.copyFile(src, dst);
        hasData = true;
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'copy %{public}s failed: %{public}s', wanted[i], formatIoError(e as Object));
      }
    }
  }

  // The game (and mods such as RitsuLib / RandomForeseer) read release_info.json
  // from the instance root; keep a copy next to the pack so launches can seed it.
  const releaseSrc: string = root + '/release_info.json';
  if (exists(releaseSrc)) {
    const releaseDst: string = dir + '/release_info.json';
    try {
      if (moveInPlace) {
        try {
          fs.renameSync(releaseSrc, releaseDst);
        } catch (re) {
          fs.copyFileSync(releaseSrc, releaseDst);
        }
      } else {
        fs.copyFileSync(releaseSrc, releaseDst);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'copy release_info.json failed: %{public}s', formatIoError(e as Object));
    }
  }

  return finalizeImportedVersion(id, dir, pckDst, displayName, pckBytes, hasData, onStep, onProgress);
}

// --- launch -------------------------------------------------------------

export interface LaunchResult {
  ok: boolean;
  message: string;
  // Exact pack path the runtime must open. Empty when the launch must not
  // happen (the caller must never hand the runtime a guessed path).
  pckPath: string;
}

// Import a bare PCK file (drag-drop or download). Accepts filesystem path or
// file:// URI so dragged files with temporary URI grants work cleanly.
export async function importPckFile(pckPathOrUri: string, displayName: string,
  onStep: (msg: string) => void, onProgress?: ProgressCallback): Promise<ImportResult> {
  if (!isPublicStorageWritable()) {
    hilog.error(DOMAIN, TAG, 'importPckFile blocked: files=%{public}s public=%{public}s perm=%{public}s',
      FILES, isPublic() ? 'yes' : 'no', isDownloadPermissionGranted() ? 'yes' : 'no');
    return { ok: false, message: publicStorageBlockReason() };
  }
  const fileStem: string = pckFileStem(pckPathOrUri);
  const effectiveName: string = displayName.trim().length > 0
    ? displayName.trim()
    : (fileStem.length > 0 ? fileStem : 'Godot Game');
  const isSts2Pack: boolean = isSts2NameHint(effectiveName) || isSts2NameHint(fileStem);
  const id: string = makeReadableVersionId(effectiveName, fileStem, isSts2Pack);
  const dir: string = versionDir(id);
  mkdirp(dir);
  const pckDst: string = publicVersionPck(id);
  onStep('导入游戏本体…');
  let knownSize: number = fileSizeNative(pckPathOrUri);
  if (knownSize < 0) {
    knownSize = 0;
  }
  let size: number = 0;
  try {
    const copied: number = await copyFileWithProgress(
      pckPathOrUri,
      pckDst,
      '导入游戏本体',
      onProgress,
      knownSize > 0 ? knownSize : undefined
    );
    const written: number = fileSizeNative(pckDst);
    if (copied <= 0 || written <= 0) {
      throw new Error('目标文件校验失败 (copied=' + copied.toString() + ', size=' + written.toString() + ')');
    }
    if (knownSize > 0 && copied !== knownSize) {
      throw new Error('复制字节数不匹配 (' + copied.toString() + ' != ' + knownSize.toString() + ')');
    }
    if (written !== copied) {
      throw new Error('落盘字节数不匹配 (' + written.toString() + ' != ' + copied.toString() + ')');
    }
    size = written;
  } catch (e) {
    const errDesc: string = formatIoError(e as Object);
    hilog.error(DOMAIN, TAG,
      'importPckFile failed src=%{public}s dst=%{public}s expected=%{public}d err=%{public}s',
      pckPathOrUri, pckDst, knownSize, errDesc);
    removeTree(dir);
    return { ok: false, message: '导入游戏本体失败：' + errDesc };
  }
  return finalizeImportedVersion(id, dir, pckDst, effectiveName, size, false, onStep, onProgress);
}

interface ModsOrderJson {
  order: string[];
  enabled: string[];
}

function stageModsOrder(instance: InstanceMeta): void {
  try {
    const entries: ModEntry[] = listInstanceMods(instance).filter(
      (m: ModEntry): boolean => BUILTIN_MOD_KEYS.indexOf(m.fileName) < 0
    );
    const ordered: string[] = [];
    const enabledOrdered: string[] = [];
    for (let i = 0; i < entries.length; i++) {
      ordered.push(entries[i].fileName);
      if (entries[i].enabled) {
        enabledOrdered.push(entries[i].fileName);
      }
    }
    const payload: ModsOrderJson = {
      order: ordered,
      enabled: enabledOrdered
    };
    writeText(instanceDir(instance.id) + '/mods_order.json', JSON.stringify(payload, null, 2));
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'stage mods_order.json failed: %{public}s', JSON.stringify(e));
  }
}

export async function prepareLaunch(instance: InstanceMeta,
  onStep?: (msg: string) => void, onProgress?: ProgressCallback): Promise<LaunchResult> {
  // Plan A runs for every launch, on both channels and for existing instances:
  // the pack directory gets the mid-session PSO flush override and the instance
  // save dir gets the pre-warmed Maleoon 935 cache (never overwriting a warmer
  // cache the player already produced).
  const applyLaunchConfig = (pckPath: string): void => {
    const engineKind: GameEngineKind = resolveInstanceEngineKind(instance);
    ensureInstanceDirs(instance.id);
    const userData: string = globalUserDataDir();
    mkdirp(userData);
    if (engineKind === 'godot4' || engineKind === 'unknown') {
      ensureGenericOverrideCfg(pckPath, instance.renderScale);
      applyDisplay(instance.windowMode === 'fullscreen', instance.resWidth, instance.resHeight);
      return;
    }
    if (engineKind === 'godot3') {
      ensureGodot3OverrideCfg(pckPath);
      applyDisplay(instance.windowMode === 'fullscreen', instance.resWidth, instance.resHeight);
      return;
    }
    if (engineKind === 'renpy' || engineKind === 'rpgmaker') {
      applyDisplay(instance.windowMode === 'fullscreen', instance.resWidth, instance.resHeight);
      return;
    }
    syncReleaseInfo(instance.versionId, instance.id);
    // Global 3-slot saves: fold whatever the game wrote last session back into the
    // active slot (newest wins), then mirror it into all four account/mod trees so
    // this launch - offline or relay, vanilla or modded - starts from the same save.
    ensureInitialSaveMigration();
    reconcileActiveSlotFromUserData();
    mirrorActiveSlotToUserData();
    // Mod warmup costs a mod-mount poll (~4 s), so it is opt-in AND only pays off
    // with at least one enabled mod; 0-mod launches never wait.
    const settings: LauncherSettings = loadLauncherSettings();
    let effectiveModWarmup: boolean = false;
    if (settings.modWarmupEnabled === true) {
      const entries: ModEntry[] = listInstanceMods(instance);
      for (let i = 0; i < entries.length; i++) {
        if (entries[i].enabled) {
          effectiveModWarmup = true;
          break;
        }
      }
    }
    ensureWarmupScript(userData, effectiveModWarmup);
    const particleMode: string = instance.particleDensity ?? 'none';
    ensureParticlesScript(userData, particleMode);
    // simple = the union of the old light and minimal presets (cheap noise AND no
    // turbulence); none additionally removes particles at the pipeline level.
    ensurePckOverrideCfg(pckPath, instance.renderScale,
      particleMode === 'simple' || particleMode === 'none',
      particleMode === 'simple' || particleMode === 'none',
      particleMode === 'none');
    seedVulkanPsoCache(userData);
    writeMpHost(instance.mpHost.trim());
    applyConsole(instance.consoleUnlocked === true);
    applyDisplay(instance.windowMode === 'fullscreen', instance.resWidth, instance.resHeight);
    applyFastMode(instance.fastMode ?? 'fast');
    ensureFastInstantMarker(userData, (instance.fastMode ?? 'fast') === 'instant');
    ensureVfxPrewarm(userData);
    ensureGcTune(userData);
    // Built-in helpers are options: keep the mods/ directory in sync with them.
    applyBuiltinMods(instance.id, settings.perfTuningEnabled !== false,
      settings.probeEnabled === true);
    stageModsOrder(instance);
  };

  // Step 1: the shared Download/HSL copy - the only path the runtime bundle can
  // open (it cannot read this app's sandbox). Always verified with the native
  // stat, because ArkTS fs.statSync() is blind to >= 1 GiB public files.
  const pubPck: string = resolvePublicVersionPck(instance.versionId);
  if (pubPck.length > 0 && fileSizeNative(pubPck) > 0) {
    if (onStep !== undefined) {
      onStep('应用 Mod 与启动配置…');
    }
    if (onProgress !== undefined) {
      onProgress({ phase: '准备启动', detail: '应用 Mod 与启动配置…', percent: 90 });
    }
    applyLaunchConfig(pubPck);
    return {
      ok: true,
      message: isPublic() ? '就绪（直读 Download/HSL）' : '就绪（应用沙箱目录）',
      pckPath: pubPck
    };
  }

  // Step 2: older builds imported the pack into the launcher sandbox. Move it
  // once, transparently, so existing users do not have to re-import 2 GB.
  const srcPck: string = resolveVersionPck(instance.versionId);
  if (srcPck.length === 0) {
    if (instance.versionId === 'dev') {
      return { ok: false, message: '还没有导入游戏本体', pckPath: '' };
    }
    const version: VersionMeta | undefined = findVersion(instance.versionId);
    if (version === undefined) {
      return { ok: false, message: '所选游戏本体不存在', pckPath: '' };
    }
    return { ok: false, message: '游戏本体文件缺失，请重新导入', pckPath: '' };
  }

  if (srcPck.startsWith(FILES + '/')) {
    // Already outside the sandbox (e.g. a legacy versions/<id> tree); still
    // re-check that it is really a non-empty pack before handing it over.
    if (fileSizeNative(srcPck) > 0) {
      applyLaunchConfig(srcPck);
      return {
        ok: true,
        message: isPublic() ? '就绪（直读 Download/HSL）' : '就绪（应用沙箱目录）',
        pckPath: srcPck
      };
    }
    return { ok: false, message: '游戏本体文件为空，请重新导入', pckPath: '' };
  }

  const dstPublic: string = publicVersionPck(instance.versionId);
  const knownSize: number = fileSizeNative(srcPck);
  if (onStep !== undefined) {
    onStep('迁移游戏本体到共享目录…');
  }
  if (onProgress !== undefined) {
    onProgress({
      phase: '迁移游戏本体到共享目录',
      detail: knownSize > 0 ? formatBytes(knownSize) : srcPck,
      percent: -1
    });
  }
  mkdirp(versionDir(instance.versionId));
  try {
    const copied: number = await copyFileWithProgress(
      srcPck,
      dstPublic,
      '迁移游戏本体到共享目录',
      onProgress,
      knownSize > 0 ? knownSize : undefined
    );
    if (copied <= 0) {
      throw new Error('copy failed');
    }
  } catch (e) {
    console.error(TAG, 'pck migration failed: ' + JSON.stringify(e));
    return { ok: false, message: '游戏本体迁移到公共目录失败，请检查存储空间或重新导入', pckPath: '' };
  }
  const verifiedSize: number = fileSizeNative(dstPublic);
  if (verifiedSize <= 0) {
    return { ok: false, message: '游戏本体迁移到公共目录失败，请检查存储空间或重新导入', pckPath: '' };
  }
  if (onProgress !== undefined) {
    onProgress({ phase: '准备启动', detail: '应用 Mod 与启动配置…', percent: 90 });
  }
  applyLaunchConfig(dstPublic);
  return { ok: true, message: '就绪（已迁移至 Download/HSL）', pckPath: dstPublic };
}

// The game shows its version badge from <instanceRoot>/release_info.json, and
// mods (RitsuLib, RandomForeseer) bail out without it. Seeded from the version
// directory on import, then copied here once per instance - never overwritten,
// so a user-provided file always wins.
function syncReleaseInfo(versionId: string, instanceId: string): void {
  if (versionId.length === 0 || instanceId.length === 0) {
    return;
  }
  const src: string = versionDir(versionId) + '/release_info.json';
  const dst: string = instanceDir(instanceId) + '/release_info.json';
  if (!exists(src) || exists(dst)) {
    return;
  }
  try {
    fs.copyFileSync(src, dst);
  } catch (e) {
    console.error(TAG, 'sync release_info.json failed');
  }
}

// The native host (crash_guard.cpp) reads <files>/mp_host.txt and exports
// HSTS_MP_HOST before engine init. <files> is the app-level base dir shared by
// the shell and the :game process; the public Download mount is not visible to
// the latter.
const MP_HOST_FILE: string = '/data/storage/el2/base/files/mp_host.txt';

function writeMpHost(value: string): void {
  try {
    if (value.length > 0) {
      writeText(MP_HOST_FILE, value + '\n');
    } else if (exists(MP_HOST_FILE)) {
      fs.unlinkSync(MP_HOST_FILE);
    }
  } catch (e) {
    console.error(TAG, 'mp_host write failed');
  }
}
