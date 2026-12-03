import { fileIo as fs } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { http } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import { mkdirp, exists } from './Store';
import { storageRoot } from './GameStorage';

// Runtime packs are data, not installed packages: the shell receives a zip
// (download / file picker / debug LAN), verifies every entry against
// runtime.json, and publishes it under <files>/runtime/<id>/.

export interface RuntimeFile {
  path: string;
  size: number;
  sha256: string;
}

export interface RuntimeManifest {
  schema: number;
  id: string;
  version: string;
  abi: string;
  engine: string;
  entry: string;
  payload: string;
  created: number;
  digest: string;
  files: RuntimeFile[];
}

export interface RuntimePack {
  id: string;
  version: string;
  bytes: number;
  installedAt: number;
  source: string;
  entry: string;
  payload: string;
}

export interface InstallResult {
  ok: boolean;
  message: string;
  pack?: RuntimePack;
}

const TAG: string = 'HSLRuntime';

// Multi-HAP note: context.filesDir is per-HAP (el2/base/haps/<module>/files).
// Runtime packs and game data must be visible to the game ability too, so use
// the app-level data dir when the sandbox allows it.
export function runtimeDir(): string {
  const d: string = storageRoot() + '/runtimes';
  mkdirp(d);
  return d;
}

export function packDir(id: string): string {
  return runtimeDir() + '/' + id;
}

function writeText(path: string, text: string): void {
  const f = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(f.fd, text);
  } finally {
    fs.closeSync(f.fd);
  }
}

function readText(path: string): string {
  try {
    return exists(path) ? fs.readTextSync(path) : '';
  } catch (e) {
    return '';
  }
}

export function removeTree(path: string): void {
  let isDir: boolean = false;
  try {
    isDir = fs.statSync(path).isDirectory();
  } catch (e) {
    return;
  }
  if (!isDir) {
    try { fs.unlinkSync(path); } catch (e) { }
    return;
  }
  try {
    const names: string[] = fs.listFileSync(path);
    for (let i = 0; i < names.length; i++) {
      removeTree(path + '/' + names[i]);
    }
    fs.rmdirSync(path);
  } catch (e) {
    console.error(TAG, 'removeTree ' + path);
  }
}

export function listRuntimePacks(): RuntimePack[] {
  const out: RuntimePack[] = [];
  const active: string = activeRuntimeId();
  try {
    const names: string[] = fs.listFileSync(runtimeDir());
    for (let i = 0; i < names.length; i++) {
      if (names[i].startsWith('.')) {
        continue;
      }
      const raw: string = readText(packDir(names[i]) + '/install.json');
      if (raw.length === 0) {
        continue;
      }
      try {
        out.push(JSON.parse(raw) as RuntimePack);
      } catch (e) {
      }
    }
  } catch (e) {
  }
  out.sort((a: RuntimePack, b: RuntimePack): number => b.installedAt - a.installedAt);
  return out;
}

export function activeRuntimeId(): string {
  const raw: string = readText(runtimeDir() + '/active.json');
  if (raw.length === 0) {
    return '';
  }
  try {
    return (JSON.parse(raw) as RuntimeActive).id;
  } catch (e) {
    return '';
  }
}

interface RuntimeActive {
  id: string;
}

export function setActiveRuntime(id: string): void {
  writeText(runtimeDir() + '/active.json', JSON.stringify({ id: id } as RuntimeActive, null, 2));
}

export function findRuntimePack(id: string): RuntimePack | undefined {
  const all: RuntimePack[] = listRuntimePacks();
  for (let i = 0; i < all.length; i++) {
    if (all[i].id === id) {
      return all[i];
    }
  }
  return undefined;
}

export function removeRuntimePack(id: string): void {
  removeTree(packDir(id));
  if (activeRuntimeId() === id) {
    const rest: RuntimePack[] = listRuntimePacks();
    if (rest.length > 0) {
      setActiveRuntime(rest[0].id);
    } else {
      writeText(runtimeDir() + '/active.json', '{}');
    }
  }
}

async function sha256File(path: string, onChunk?: (done: number) => void): Promise<string> {
  const md = cryptoFramework.createMd('SHA256');
  const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
  const size: number = fs.statSync(path).size;
  const buf = new ArrayBuffer(1 << 20);
  let pos = 0;
  try {
    while (pos < size) {
      const n: number = fs.readSync(file.fd, buf, { offset: pos, length: buf.byteLength });
      if (n <= 0) {
        break;
      }
      await md.update({ data: new Uint8Array(buf.slice(0, n)) });
      pos += n;
      if (onChunk !== undefined) {
        onChunk(pos);
      }
    }
  } finally {
    fs.closeSync(file);
  }
  const digest = await md.digest();
  let hex: string = '';
  for (let i = 0; i < digest.data.length; i++) {
    const b: number = digest.data[i];
    hex += (b < 16 ? '0' : '') + b.toString(16);
  }
  return hex;
}

// Installs a runtime zip already on disk (downloaded, picked, or LAN-received).
export async function installRuntimeZip(zipPath: string, source: string,
  onStep: (msg: string) => void): Promise<InstallResult> {
  const staging: string = runtimeDir() + '/.staging-' + Date.now().toString(36);
  mkdirp(staging);
  try {
    onStep('解压 runtime pack…');
    await zlib.decompressFile(zipPath, staging);

    const manifestPath: string = staging + '/runtime.json';
    if (!exists(manifestPath)) {
      throw new Error('runtime.json 缺失');
    }
    const manifest = JSON.parse(readText(manifestPath)) as RuntimeManifest;
    if (manifest.abi !== 'arm64-v8a') {
      throw new Error('ABI 不匹配: ' + manifest.abi);
    }
    if (manifest.id === undefined || manifest.id.length === 0) {
      throw new Error('manifest 缺少 id');
    }

    let bytes: number = 0;
    for (let i = 0; i < manifest.files.length; i++) {
      const f: RuntimeFile = manifest.files[i];
      const p: string = staging + '/' + f.path;
      if (!exists(p)) {
        throw new Error('缺少文件 ' + f.path);
      }
      if (fs.statSync(p).size !== f.size) {
        throw new Error('大小不符 ' + f.path);
      }
      const hex: string = await sha256File(p);
      if (hex !== f.sha256) {
        throw new Error('SHA-256 不符 ' + f.path);
      }
      bytes += f.size;
      onStep('校验 ' + (i + 1) + '/' + manifest.files.length);
    }

    const final: string = packDir(manifest.id);
    if (exists(final)) {
      removeTree(final);
    }
    console.info(TAG, 'publish ' + final);
    fs.renameSync(staging, final);

    const rec: RuntimePack = {
      id: manifest.id,
      version: manifest.version,
      bytes: bytes,
      installedAt: Date.now(),
      source: source,
      entry: manifest.entry,
      payload: manifest.payload
    };
    writeText(final + '/install.json', JSON.stringify(rec, null, 2));
    if (activeRuntimeId().length === 0) {
      setActiveRuntime(manifest.id);
    }
    return { ok: true, message: '已安装 ' + manifest.id, pack: rec };
  } catch (e) {
    removeTree(staging);
    return { ok: false, message: '安装失败: ' + JSON.stringify(e) };
  }
}

// Streams a pack from an HTTP(S) URL into the sandbox, then installs it.
export async function downloadRuntime(ctx: common.UIAbilityContext, url: string,
  onStep: (msg: string) => void): Promise<InstallResult> {
  if (!url.startsWith('http://') && !url.startsWith('https://')) {
    return { ok: false, message: '仅支持 http(s) URL' };
  }
  const tmp: string = runtimeDir() + '/.download-' + Date.now().toString(36) + '.zip';
  const req = http.createHttp();
  const file = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  let received: number = 0;
  req.on('dataReceive', (chunk: ArrayBuffer) => {
    fs.writeSync(file.fd, chunk);
    received += chunk.byteLength;
  });
  req.on('dataReceiveProgress', (info: http.DataReceiveProgressInfo) => {
    if (info.totalSize > 0) {
      onStep('下载 ' + (info.receiveSize / 1e6).toFixed(1) + ' / ' + (info.totalSize / 1e6).toFixed(1) + ' MB');
    } else {
      onStep('下载 ' + (received / 1e6).toFixed(1) + ' MB');
    }
  });
  try {
    onStep('连接 ' + url);
    await req.requestInStream(url, {
      method: http.RequestMethod.GET,
      connectTimeout: 15000,
      readTimeout: 0
    });
  } catch (e) {
    fs.closeSync(file.fd);
    req.destroy();
    removeTree(tmp);
    return { ok: false, message: '下载失败: ' + JSON.stringify(e) };
  }
  fs.closeSync(file.fd);
  req.destroy();
  const res: InstallResult = await installRuntimeZip(tmp, url, onStep);
  removeTree(tmp);
  return res;
}
