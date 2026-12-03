import { fileIo as fs } from '@kit.CoreFileKit';
import { storageRoot, publishMods } from './GameStorage';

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
  mpHost: string;
  createdAt: number;
  lastPlayed: number;
}

const TAG: string = 'HSLStore';

let FILES: string = '';

export function sharedRoot(): string {
  return storageRoot();
}

export function storeInit(filesDir: string): void {
  FILES = storageRoot();
  mkdirp(FILES);
  mkdirp(versionsDir());
  mkdirp(instancesDir());
  mkdirp(activeDir());
  dedupeInstances();
}

function removeTree(path: string): void {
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

// Dev iterations created one instance per push; keep the newest per version.
function dedupeInstances(): void {
  try {
    const all: InstanceMeta[] = listInstances();
    const seen: string[] = [];
    for (let i = 0; i < all.length; i++) {
      if (seen.indexOf(all[i].versionId) >= 0) {
        removeTree(instanceDir(all[i].id));
      } else {
        seen.push(all[i].versionId);
      }
    }
  } catch (e) {
  }
}

export function filesDir(): string {
  return FILES;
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

export function versionsDir(): string {
  return FILES + '/games';
}

export function instancesDir(): string {
  return FILES + '/instances';
}

export function activeDir(): string {
  return FILES + '/active';
}

export function activePck(): string {
  return activeDir() + '/game.pck';
}

export function versionDir(id: string): string {
  return versionsDir() + '/' + id;
}

export function instanceDir(id: string): string {
  return instancesDir() + '/' + id;
}

// fs.accessSync throws instead of returning false on this device.
export function exists(path: string): boolean {
  try {
    fs.accessSync(path);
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
  const f: fs.File = fs.openSync(path,
    fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(f.fd, text);
  } finally {
    fs.closeSync(f.fd);
  }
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

export function listInstances(): InstanceMeta[] {
  const out: InstanceMeta[] = [];
  const dirs: string[] = listDirs(instancesDir());
  for (let i = 0; i < dirs.length; i++) {
    const raw: string = readText(instanceDir(dirs[i]) + '/instance.json');
    if (raw.length === 0) {
      continue;
    }
    try {
      out.push(JSON.parse(raw) as InstanceMeta);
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
  mkdirp(instanceDir(instance.id) + '/mods');
  writeText(instanceDir(instance.id) + '/instance.json', JSON.stringify(instance, null, 2));
}

export function deleteInstance(id: string): void {
  try {
    fs.rmdirSync(instanceDir(id));
  } catch (e) {
  }
}

export function createInstance(name: string, versionId: string): InstanceMeta {
  const now: number = Date.now();
  const instance: InstanceMeta = {
    id: newId('i'),
    name: name.length > 0 ? name : '新实例',
    versionId: versionId,
    mods: [],
    renderScale: 1.0,
    mpHost: '',
    createdAt: now,
    lastPlayed: now
  };
  saveInstance(instance);
  return instance;
}

export function touchInstance(id: string): void {
  const instance: InstanceMeta | undefined = findInstance(id);
  if (instance === undefined) {
    return;
  }
  instance.lastPlayed = Date.now();
  saveInstance(instance);
}

export function listModFiles(instanceId: string): string[] {
  const dir: string = instanceDir(instanceId) + '/mods';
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
  return out;
}

export function importMod(instanceId: string, srcPath: string, fileName: string): void {
  const dir: string = instanceDir(instanceId) + '/mods';
  mkdirp(dir);
  try {
    fs.copyFileSync(srcPath, dir + '/' + fileName);
  } catch (e) {
    throw new Error('复制 Mod 失败: ' + fileName);
  }
}

// --- import -------------------------------------------------------------

export interface ImportResult {
  ok: boolean;
  message: string;
  version?: VersionMeta;
}

export function locateGameRoot(root: string): string {
  if (exists(root + '/SlayTheSpire2.pck')) {
    return root;
  }
  const names: string[] = fs.listFileSync(root);
  for (let i = 0; i < names.length; i++) {
    const p: string = root + '/' + names[i];
    try {
      if (fs.statSync(p).isDirectory() && exists(p + '/SlayTheSpire2.pck')) {
        return p;
      }
    } catch (e) {
    }
  }
  return '';
}

export async function importGameFolder(srcRoot: string, displayName: string,
  onStep: (msg: string) => void): Promise<ImportResult> {
  let root: string = '';
  try {
    root = locateGameRoot(srcRoot);
  } catch (e) {
    return { ok: false, message: '无法读取所选目录（权限或路径无效）' };
  }
  if (root.length === 0) {
    return { ok: false, message: '目录里没有 SlayTheSpire2.pck' };
  }

  const id: string = newId('v');
  const dir: string = versionDir(id);
  mkdirp(dir);

  const pckSrc: string = root + '/SlayTheSpire2.pck';
  let pckBytes: number = 0;
  try {
    pckBytes = fs.statSync(pckSrc).size;
  } catch (e) {
  }
  onStep('复制游戏数据 ' + (pckBytes / 1e9).toFixed(2) + ' GB …');
  try {
    await fs.copyFile(pckSrc, dir + '/game.pck');
  } catch (e) {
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
  return { ok: true, message: '导入成功', version: meta };
}

// --- launch -------------------------------------------------------------

export interface LaunchResult {
  ok: boolean;
  message: string;
}

export async function prepareLaunch(instance: InstanceMeta): Promise<LaunchResult> {
  if (instance.versionId === 'dev') {
    if (!ensureDevActive()) {
      return { ok: false, message: '还没有导入游戏 PCK' };
    }
    publishMods(instance.id);
    writeMpHost(instance.mpHost);
    return { ok: true, message: 'ok' };
  }
  const version: VersionMeta | undefined = findVersion(instance.versionId);
  if (version === undefined) {
    return { ok: false, message: '实例引用的版本不存在' };
  }
  const pck: string = versionDir(version.id) + '/game.pck';
  if (!exists(pck)) {
    return { ok: false, message: '版本缺少 game.pck' };
  }
  mkdirp(activeDir());
  try {
    if (exists(activePck())) {
      fs.unlinkSync(activePck());
    }
    fs.symlinkSync(pck, activePck());
  } catch (e) {
    return { ok: false, message: '无法建立 active 链接: ' + JSON.stringify(e) };
  }

  publishMods(instance.id);
  writeMpHost(instance.mpHost);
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
