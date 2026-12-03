import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import {
  storageRoot, publishMods, ensureGameCacheFor, isCacheSyncedFor,
  copyFileWithProgress, GAME_CACHE
} from './GameStorage';
import { applyConsole } from './Console';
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
}

export interface InstanceMeta {
  id: string;
  name: string;
  versionId: string;
  mods: string[];
  renderScale: number;
  windowMode: string; // 'fullscreen' | 'windowed' | 'borderless'
  resWidth: number;   // 0 = auto (follow window)
  resHeight: number;  // 0 = auto (follow window)
  keepScreenOn: boolean;
  mpHost: string;
  consoleUnlocked: boolean;
  createdAt: number;
  lastPlayed: number;
}

export interface ModEntry {
  fileName: string;
  stem: string;
  ext: string;
  bytes: number;
  enabled: boolean;
  hasManifest: boolean;
  displayName: string;
  version: string;
  autoload: string;
  hasDll: boolean;
  // autoload: Godot script entry; content: mounts resources only;
  // dll: needs a managed runtime (unsupported by the AOT runtime).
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
  customRuntimeUrl: string;
  customDietUrl: string;
  uiTheme: string;       // 'blue' | 'teal' | 'violet' | 'slate' | 'light'
  uiRadius: string;      // 'sharp' | 'compact' | 'rounded'
  uiAnimations: boolean;
  runtimeChannel: string; // 'aot' | 'coreclr' | 'beta'
}

const TAG: string = 'HSLStore';

let FILES: string = '';
let SANDBOX: string = '/data/storage/el2/base/files';

export function sharedRoot(): string {
  return storageRoot();
}

export function storeInit(sandboxFilesDir: string): void {
  if (sandboxFilesDir.length > 0) {
    SANDBOX = sandboxFilesDir;
  }
  const root: string = storageRoot();
  FILES = root.length > 0 ? root : SANDBOX + '/HSL';
  mkdirp(FILES);
  mkdirp(versionsDir());
  mkdirp(modsDir());
  mkdirp(inboxDir());
  mkdirp(SANDBOX + '/games');
  migrateLegacyLayout();
  // Drop stale extraction dirs from interrupted imports.
  const tmp: string = SANDBOX + '/import-tmp';
  try {
    const names: string[] = fs.listFileSync(tmp);
    for (let i = 0; i < names.length; i++) {
      removeTree(tmp + '/' + names[i]);
    }
  } catch (e) {
  }
  console.info(TAG, 'layout public=' + FILES + ' sandbox=' + SANDBOX);
}

// Migrates older Download/HSL/instances/<id>/mods into flat Download/HSL/mods
// and removes empty obsolete folders (such as active/) without data loss.
function migrateLegacyLayout(): void {
  const legacyInstances: string = FILES + '/instances';
  if (exists(legacyInstances)) {
    const dirs: string[] = listDirs(legacyInstances);
    const dstMods: string = modsDir();
    for (let i = 0; i < dirs.length; i++) {
      const srcMods: string = legacyInstances + '/' + dirs[i] + '/mods';
      if (!exists(srcMods)) {
        continue;
      }
      try {
        const names: string[] = fs.listFileSync(srcMods);
        for (let j = 0; j < names.length; j++) {
          const dst: string = dstMods + '/' + names[j];
          if (!exists(dst)) {
            try {
              fs.copyFileSync(srcMods + '/' + names[j], dst);
            } catch (ce) {
            }
          }
        }
      } catch (e) {
      }
    }
  }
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
    fs.rmdirSync(path);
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

export function instancesDir(): string {
  return SANDBOX + '/profiles';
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

// ArkTS fs hides >= 1 GiB files in the public directory; go through native stat.
export function fileSizeNative(path: string): number {
  try {
    return entry.hslPathSize(path);
  } catch (e) {
    return -1;
  }
}

export function publicPckSize(id: string): number {
  const path: string = publicVersionPck(id);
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
  try {
    fs.mkdirSync(path, true);
  } catch (e) {
    // already exists
  }
}

function writeText(path: string, text: string): void {
  const tmp: string = path + '.tmp';
  const f: fs.File = fs.openSync(tmp,
    fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(f.fd, text);
  } finally {
    fs.closeSync(f.fd);
  }
  fs.renameSync(tmp, path);
}

function readText(path: string): string {
  try {
    if (!exists(path)) {
      return '';
    }
    return fs.readTextSync(path);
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
    customRuntimeUrl: '',
    customDietUrl: '',
    uiTheme: 'blue',
    uiRadius: 'sharp',
    uiAnimations: true,
    runtimeChannel: 'aot'
  };
}

export function loadLauncherSettings(): LauncherSettings {
  const def: LauncherSettings = defaultLauncherSettings();
  let raw: string = readText(settingsFilePath());
  if (raw.length === 0) {
    raw = readText(FILES + '/settings.json');
  }
  if (raw.length === 0) {
    return def;
  }
  try {
    const parsed = JSON.parse(raw) as LauncherSettings;
    return {
      selectedInstanceId: typeof parsed.selectedInstanceId === 'string' ? parsed.selectedInstanceId : def.selectedInstanceId,
      defaultRenderScale: typeof parsed.defaultRenderScale === 'number' ? parsed.defaultRenderScale : def.defaultRenderScale,
      confirmBeforeDelete: typeof parsed.confirmBeforeDelete === 'boolean' ? parsed.confirmBeforeDelete : def.confirmBeforeDelete,
      showTechnicalPaths: typeof parsed.showTechnicalPaths === 'boolean' ? parsed.showTechnicalPaths : def.showTechnicalPaths,
      installSource: typeof parsed.installSource === 'string' ? parsed.installSource : def.installSource,
      customRuntimeUrl: typeof parsed.customRuntimeUrl === 'string' ? parsed.customRuntimeUrl : def.customRuntimeUrl,
      customDietUrl: typeof parsed.customDietUrl === 'string' ? parsed.customDietUrl : def.customDietUrl,
      uiTheme: typeof parsed.uiTheme === 'string' ? parsed.uiTheme : def.uiTheme,
      uiRadius: typeof parsed.uiRadius === 'string' ? parsed.uiRadius : def.uiRadius,
      uiAnimations: typeof parsed.uiAnimations === 'boolean' ? parsed.uiAnimations : def.uiAnimations,
      runtimeChannel: typeof parsed.runtimeChannel === 'string' ? parsed.runtimeChannel : def.runtimeChannel
    };
  } catch (e) {
    return def;
  }
}

export function resolveLogFile(name: string): string {
  const inSandbox: string = SANDBOX + '/' + name;
  if (exists(inSandbox)) {
    return inSandbox;
  }
  const inFiles: string = FILES + '/' + name;
  if (exists(inFiles)) {
    return inFiles;
  }
  return '';
}

export function saveLauncherSettings(settings: LauncherSettings): void {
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
  const dirs: string[] = listDirs(versionsDir());
  for (let i = 0; i < dirs.length; i++) {
    const raw: string = readText(versionDir(dirs[i]) + '/meta.json');
    if (raw.length === 0) {
      continue;
    }
    try {
      out.push(JSON.parse(raw) as VersionMeta);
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
    const metaTxt = fs.readTextSync(versionDir(versionId) + '/meta.json');
    const meta = JSON.parse(metaTxt) as VersionMeta;
    const cache = '/data/storage/el2/base/files/games/dev/game.pck';
    if (fs.statSync(cache).size === meta.pckBytes) {
      console.info(TAG, 'resolve ' + versionId + ' legacy cache ' + cache);
      return cache;
    }
  } catch (le) {
  }
  const direct: string = versionDir(versionId) + '/game.pck';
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

export function isVersionReady(versionId: string): boolean {
  // The standalone runtime reads the pack straight out of Download/HSL, so a
  // public copy is enough (ArkTS cannot stat >= 1 GiB files, hence native).
  if (publicPckSize(versionId) > 0) {
    return true;
  }
  return resolveVersionPck(versionId).length > 0;
}

export function isInstanceCacheSynced(instance: InstanceMeta): boolean {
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

function makeReadableVersionId(displayName: string): string {
  const lower: string = displayName.toLowerCase();
  const base: string = lower.indexOf('diet') >= 0 ? 'sts2-diet' : 'sts2';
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
  mkdirp(instanceDir(instance.id));
  mkdirp(modsDir());
  writeText(instanceDir(instance.id) + '/instance.json', JSON.stringify(instance, null, 2));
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
    renderScale: renderScale,
    windowMode: 'fullscreen',
    resWidth: 0,
    resHeight: 0,
    keepScreenOn: true,
    mpHost: '',
    consoleUnlocked: false,
    createdAt: now,
    lastPlayed: now
  };
  saveInstance(instance);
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
  const clone: InstanceMeta = {
    id: newId('i'),
    name: src.name + ' 副本',
    versionId: src.versionId,
    mods: copyMods,
    renderScale: src.renderScale,
    windowMode: src.windowMode,
    resWidth: src.resWidth,
    resHeight: src.resHeight,
    keepScreenOn: src.keepScreenOn,
    mpHost: src.mpHost,
    consoleUnlocked: src.consoleUnlocked,
    createdAt: now,
    lastPlayed: now
  };
  saveInstance(clone);

  const srcModsDir: string = instanceDir(src.id) + '/mods';
  const dstModsDir: string = instanceDir(clone.id) + '/mods';
  mkdirp(dstModsDir);
  try {
    const names: string[] = fs.listFileSync(srcModsDir);
    for (let i = 0; i < names.length; i++) {
      try {
        fs.copyFileSync(srcModsDir + '/' + names[i], dstModsDir + '/' + names[i]);
      } catch (e) {
      }
    }
  } catch (e) {
  }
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

export function listModFiles(_instanceId?: string): string[] {
  const dir: string = modsDir();
  mkdirp(dir);
  const out: string[] = [];
  try {
    const names: string[] = fs.listFileSync(dir);
    for (let i = 0; i < names.length; i++) {
      if (names[i].endsWith('.dll') || names[i].endsWith('.pck')) {
        out.push(names[i]);
      }
    }
  } catch (e) {
  }
  out.sort();
  return out;
}

export function listInstanceMods(instance: InstanceMeta): ModEntry[] {
  const dir: string = modsDir();
  const files: string[] = listModFiles(instance.id);
  const out: ModEntry[] = [];
  for (let i = 0; i < files.length; i++) {
    const fn: string = files[i];
    const dot: number = fn.lastIndexOf('.');
    const stem: string = dot > 0 ? fn.substring(0, dot) : fn;
    const ext: string = dot > 0 ? fn.substring(dot + 1).toLowerCase() : '';
    let bytes: number = 0;
    try {
      bytes = fs.statSync(dir + '/' + fn).size;
    } catch (e) {
    }
    const manifestPath: string = dir + '/' + stem + '.json';
    const hasManifest: boolean = exists(manifestPath);
    let displayName: string = stem;
    let version: string = '';
    let autoload: string = '';
    let hasDll: boolean = ext === 'dll';
    let kind: string = ext === 'dll' ? 'dll' : (hasManifest ? 'content' : 'unknown');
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
          if (m.has_dll === true) {
            hasDll = true;
          }
          if (autoload.length > 0) {
            kind = 'autoload';
          } else if (hasDll) {
            kind = 'dll';
          }
        } catch (e) {
        }
      }
    }
    out.push({
      fileName: fn,
      stem: stem,
      ext: ext,
      bytes: bytes,
      enabled: instance.mods.includes(fn),
      hasManifest: hasManifest,
      displayName: displayName,
      version: version,
      autoload: autoload,
      hasDll: hasDll,
      kind: kind
    });
  }
  return out;
}

export function importMod(_instanceId: string, srcPath: string, fileName: string): void {
  const dir: string = modsDir();
  mkdirp(dir);
  try {
    fs.copyFileSync(srcPath, dir + '/' + fileName);
  } catch (e) {
    throw new Error('复制 Mod 失败: ' + fileName);
  }
}

export async function importModUri(_instanceId: string, uri: string): Promise<string> {
  const dir: string = modsDir();
  mkdirp(dir);
  const fu = new fileUri.FileUri(uri);
  const name: string = fu.name;
  const dst: string = dir + '/' + name;
  try {
    await fs.copyFile(uri, dst);
    return name;
  } catch (e) {
    const srcFile: fs.File = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    try {
      await fs.copyFile(srcFile.fd, dst);
      return name;
    } finally {
      fs.closeSync(srcFile.fd);
    }
  }
}

// Imports a Workshop-style mod folder (flat: <name>.pck + <name>.json) into
// Download/HSL/mods/. Extra files (readme, dll) are copied too, so the manifest
// and pack stay next to each other as the engine loader expects.
export async function importModFolderUri(_instanceId: string, uri: string): Promise<string[]> {
  const dir: string = modsDir();
  mkdirp(dir);
  const src: string = new fileUri.FileUri(uri).path;
  const names: string[] = fs.listFileSync(src);
  const copied: string[] = [];
  for (let i = 0; i < names.length; i++) {
    const n: string = names[i];
    const lower: string = n.toLowerCase();
    if (!lower.endsWith('.pck') && !lower.endsWith('.json') &&
      !lower.endsWith('.dll') && !lower.endsWith('.txt')) {
      continue;
    }
    try {
      await fs.copyFile(src + '/' + n, dir + '/' + n);
      copied.push(n);
    } catch (e) {
      console.warn(TAG + ' copy ' + n + ' failed: ' + JSON.stringify(e));
    }
  }
  return copied;
}

export function deleteModFile(_instanceId: string, fileName: string): void {
  const dir: string = modsDir();
  try {
    fs.unlinkSync(dir + '/' + fileName);
  } catch (e) {
  }
  if (fileName.endsWith('.pck')) {
    const sidecar: string = fileName.substring(0, fileName.length - 4) + '.json';
    try {
      if (exists(dir + '/' + sidecar)) {
        fs.unlinkSync(dir + '/' + sidecar);
      }
    } catch (e) {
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
  const exact: string[] = ['SlayTheSpire2.pck', 'SlayTheSpire2.diet.pck'];
  for (let i = 0; i < exact.length; i++) {
    const p: string = dir + '/' + exact[i];
    if (exists(p)) {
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
  const names: string[] = fs.listFileSync(root);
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

export async function importGameFolder(srcRoot: string, displayName: string,
  onStep: (msg: string) => void, onProgress?: ProgressCallback): Promise<ImportResult> {
  let root: string = '';
  try {
    root = locateGameRoot(srcRoot);
  } catch (e) {
    return { ok: false, message: '无法读取所选目录（权限或路径无效）' };
  }
  if (root.length === 0) {
    return { ok: false, message: '目录里没有 SlayTheSpire2.pck' };
  }

  const pckSrc: string = findGamePckInDir(root);
  if (pckSrc.length === 0) {
    return { ok: false, message: '目录里没有 SlayTheSpire2.pck' };
  }

  const id: string = makeReadableVersionId(displayName);
  const dir: string = versionDir(id);
  mkdirp(dir);
  const pckDst: string = sandboxPck(id);
  mkdirp(sandboxVersionDir(id));

  let pckBytes: number = 0;
  try {
    pckBytes = fs.statSync(pckSrc).size;
  } catch (e) {
  }
  onStep('复制游戏本体 ' + formatBytes(pckBytes) + '…');
  try {
    const copied: number = await copyFileWithProgress(pckSrc, pckDst, '导入游戏本体', onProgress);
    if (copied <= 0 || (pckBytes > 0 && copied !== pckBytes)) {
      throw new Error('size mismatch');
    }
    pckBytes = copied;
  } catch (e) {
    removeTree(dir);
    removeTree(sandboxVersionDir(id));
    return { ok: false, message: '复制 PCK 失败: ' + JSON.stringify(e) };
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
      onStep('复制 ' + wanted[i]);
      if (onProgress !== undefined) {
        onProgress({ phase: '复制程序集', detail: wanted[i], percent: Math.round(((i + 1) / wanted.length) * 100) });
      }
      try {
        await fs.copyFile(src, dataDst + '/' + wanted[i]);
        hasData = true;
      } catch (e) {
        console.error(TAG, 'copy ' + wanted[i] + ' failed');
      }
    }
  }

  const meta: VersionMeta = {
    id: id,
    name: displayName.length > 0 ? displayName : 'Slay the Spire 2',
    importedAt: Date.now(),
    pckBytes: pckBytes,
    hasData: hasData
  };
  writeText(dir + '/meta.json', JSON.stringify(meta, null, 2));
  onStep('完成');
  if (onProgress !== undefined) {
    onProgress({ phase: '完成', detail: meta.name, percent: 100 });
  }
  return { ok: true, message: '导入成功', version: meta };
}

// --- launch -------------------------------------------------------------

export interface LaunchResult {
  ok: boolean;
  message: string;
}

// Import a bare PCK file (drag-drop or download). Accepts filesystem path or
// file:// URI so dragged files with temporary URI grants work cleanly.
export async function importPckFile(pckPathOrUri: string, displayName: string,
  onStep: (msg: string) => void, onProgress?: ProgressCallback): Promise<ImportResult> {
  const id: string = makeReadableVersionId(displayName);
  const dir: string = versionDir(id);
  mkdirp(dir);
  const pckDst: string = sandboxPck(id);
  mkdirp(sandboxVersionDir(id));
  onStep('导入游戏本体…');
  let size: number = 0;
  try {
    size = await copyFileWithProgress(pckPathOrUri, pckDst, '导入游戏本体', onProgress);
    if (size <= 0) {
      throw new Error('empty pck');
    }
  } catch (e) {
    removeTree(dir);
    removeTree(sandboxVersionDir(id));
    return { ok: false, message: '读取或复制 PCK 失败' };
  }
  const meta: VersionMeta = {
    id: id,
    name: displayName.length > 0 ? displayName : 'Slay the Spire 2',
    importedAt: Date.now(),
    pckBytes: size,
    hasData: false
  };
  writeText(dir + '/meta.json', JSON.stringify(meta, null, 2));
  onStep('完成');
  if (onProgress !== undefined) {
    onProgress({ phase: '完成', detail: meta.name, percent: 100 });
  }
  return { ok: true, message: '导入成功', version: meta };
}

export async function prepareLaunch(instance: InstanceMeta,
  onStep?: (msg: string) => void, onProgress?: ProgressCallback): Promise<LaunchResult> {
  // Zero-copy path: the runtime app opens the public pack directly, so there is
  // no sandbox cache to sync.
  const publicSize: number = publicPckSize(instance.versionId);
  if (publicSize > 0) {
    if (onStep !== undefined) {
      onStep('应用 Mod 与启动配置…');
    }
    if (onProgress !== undefined) {
      onProgress({ phase: '准备启动', detail: '应用 Mod 与启动配置…', percent: 90 });
    }
    publishMods(instance.id, instance.mods);
    writeMpHost(instance.mpHost.trim());
    applyConsole(instance.consoleUnlocked === true);
    return { ok: true, message: '就绪（直读 Download/HSL）' };
  }

  const pck: string = resolveVersionPck(instance.versionId);
  if (pck.length === 0) {
    if (instance.versionId === 'dev') {
      return { ok: false, message: '还没有导入游戏本体' };
    }
    const version: VersionMeta | undefined = findVersion(instance.versionId);
    if (version === undefined) {
      return { ok: false, message: '所选游戏本体不存在' };
    }
    return { ok: false, message: '游戏本体文件缺失' };
  }

  if (pck !== GAME_CACHE) {
    const cached: boolean = await ensureGameCacheFor(pck, instance.versionId, onStep, onProgress);
    if (!cached) {
      return { ok: false, message: '同步运行缓存失败' };
    }
  }

  if (onStep !== undefined) {
    onStep('应用 Mod 与启动配置…');
  }
  if (onProgress !== undefined) {
    onProgress({ phase: '准备启动', detail: '应用 Mod 与启动配置…', percent: 90 });
  }
  publishMods(instance.id, instance.mods);
  writeMpHost(instance.mpHost.trim());
  applyConsole(instance.consoleUnlocked === true);
  if (onProgress !== undefined) {
    onProgress({ phase: '准备启动', detail: '正在启动游戏…', percent: 100 });
  }
  return { ok: true, message: 'ok' };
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
