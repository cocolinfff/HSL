import { fileIo as fs } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { http } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import { mkdirp, exists, sandboxRoot } from './Store';
import { storageRoot } from './GameStorage';
import { ProgressCallback, formatBytes, formatSpeed } from './Theme';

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

function stripBom(raw: string): string {
  return raw.length > 0 && raw.charCodeAt(0) === 0xFEFF ? raw.substring(1) : raw;
}

function readText(path: string): string {
  try {
    return exists(path) ? stripBom(fs.readTextSync(path)) : '';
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

export interface DownloadCancelToken {
  cancelled: boolean;
  abort?: () => void;
}

export interface DownloadResult {
  ok: boolean;
  statusCode: number;
  bytes: number;
  message: string;
  url?: string;
}

// Streams an HTTP(S) URL directly to disk with HTTP status checking,
// speed/progress reporting and cancellation support.
export async function downloadFileStream(
  url: string,
  dstPath: string,
  phase: string,
  onStep?: (msg: string) => void,
  onProgress?: ProgressCallback,
  cancelToken?: DownloadCancelToken
): Promise<DownloadResult> {
  if (!url.startsWith('http://') && !url.startsWith('https://')) {
    return { ok: false, statusCode: 0, bytes: 0, message: '仅支持 http(s) 链接' };
  }
  if (cancelToken !== undefined && cancelToken.cancelled) {
    return { ok: false, statusCode: 0, bytes: 0, message: '已取消下载' };
  }
  const req = http.createHttp();
  const file = fs.openSync(dstPath, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  let closed: boolean = false;
  let received: number = 0;
  let totalBytes: number = 0;
  const startMs: number = Date.now();
  let lastEmitMs: number = 0;

  const closeFile = (): void => {
    if (!closed) {
      closed = true;
      try { fs.closeSync(file.fd); } catch (e) { }
    }
  };

  if (cancelToken !== undefined) {
    cancelToken.abort = (): void => {
      cancelToken.cancelled = true;
      try { req.destroy(); } catch (e) { }
    };
  }

  req.on('dataReceive', (chunk: ArrayBuffer) => {
    if (cancelToken !== undefined && cancelToken.cancelled) {
      return;
    }
    if (!closed) {
      try {
        fs.writeSync(file.fd, chunk);
      } catch (e) {
      }
    }
    received += chunk.byteLength;
  });

  req.on('dataReceiveProgress', (info: http.DataReceiveProgressInfo) => {
    if (cancelToken !== undefined && cancelToken.cancelled) {
      return;
    }
    if (info.totalSize > 0) {
      totalBytes = info.totalSize;
    }
    const now: number = Date.now();
    if (now - lastEmitMs < 100 && (totalBytes <= 0 || info.receiveSize < totalBytes)) {
      return;
    }
    lastEmitMs = now;
    const elapsedSec: number = Math.max(0.05, (now - startMs) / 1000);
    const done: number = Math.max(received, info.receiveSize);
    const spd: string = formatSpeed(done / elapsedSec);
    if (totalBytes > 0) {
      const pct: number = Math.min(100, Math.round((done / totalBytes) * 100));
      const detail: string = formatBytes(done) + ' / ' + formatBytes(totalBytes) +
        (spd.length > 0 ? (' · ' + spd) : '');
      if (onStep !== undefined) {
        onStep(phase + ' ' + pct.toString() + '%');
      }
      if (onProgress !== undefined) {
        onProgress({ phase: phase, detail: detail, percent: pct });
      }
    } else {
      const detail: string = formatBytes(done) + (spd.length > 0 ? (' · ' + spd) : '');
      if (onStep !== undefined) {
        onStep(phase + ' ' + formatBytes(done));
      }
      if (onProgress !== undefined) {
        onProgress({ phase: phase, detail: detail, percent: -1 });
      }
    }
  });

  let statusCode: number = 0;
  try {
    if (onStep !== undefined) {
      onStep('正在连接…');
    }
    if (onProgress !== undefined) {
      onProgress({ phase: phase, detail: '正在连接服务器…', percent: -1 });
    }
    statusCode = await req.requestInStream(url, {
      method: http.RequestMethod.GET,
      connectTimeout: 15000,
      readTimeout: 0
    });
  } catch (e) {
    closeFile();
    try { req.destroy(); } catch (de) { }
    removeTree(dstPath);
    if (cancelToken !== undefined && cancelToken.cancelled) {
      return { ok: false, statusCode: 0, bytes: 0, message: '已取消下载' };
    }
    return { ok: false, statusCode: 0, bytes: 0, message: '网络请求失败，请检查网络或下载源' };
  }

  closeFile();
  try { req.destroy(); } catch (de) { }

  if (cancelToken !== undefined && cancelToken.cancelled) {
    removeTree(dstPath);
    return { ok: false, statusCode: statusCode, bytes: 0, message: '已取消下载' };
  }

  if (statusCode < 200 || statusCode >= 300) {
    removeTree(dstPath);
    const reason: string = statusCode === 404
      ? '远程资源暂未发布 (HTTP 404)'
      : ('服务器返回 HTTP ' + statusCode.toString());
    return { ok: false, statusCode: statusCode, bytes: 0, message: reason };
  }

  if (received <= 0) {
    removeTree(dstPath);
    return { ok: false, statusCode: statusCode, bytes: 0, message: '下载内容为空' };
  }

  if (onProgress !== undefined) {
    onProgress({ phase: phase, detail: formatBytes(received), percent: 100 });
  }
  return { ok: true, statusCode: statusCode, bytes: received, message: '下载完成', url: url };
}

// Installs a runtime zip already on disk (downloaded, picked, or LAN-received).
export async function installRuntimeZip(zipPath: string, source: string,
  onStep: (msg: string) => void, onProgress?: ProgressCallback): Promise<InstallResult> {
  const staging: string = runtimeDir() + '/.staging-' + Date.now().toString(36);
  mkdirp(staging);
  try {
    onStep('解压运行时包…');
    if (onProgress !== undefined) {
      onProgress({ phase: '解压运行时', detail: '正在解压文件…', percent: -1 });
    }
    await zlib.decompressFile(zipPath, staging);

    const manifestPath: string = staging + '/runtime.json';
    if (!exists(manifestPath)) {
      throw new Error('缺少 runtime.json');
    }
    const manifest = JSON.parse(readText(manifestPath)) as RuntimeManifest;
    if (manifest.abi !== 'arm64-v8a') {
      throw new Error('ABI 不匹配: ' + manifest.abi);
    }
    if (manifest.id === undefined || manifest.id.length === 0) {
      throw new Error('manifest 缺少 id');
    }

    let totalBytes: number = 0;
    for (let i = 0; i < manifest.files.length; i++) {
      totalBytes += manifest.files[i].size;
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
      const baseBytes: number = bytes;
      const hex: string = await sha256File(p, (chunkDone: number) => {
        if (onProgress !== undefined && totalBytes > 0) {
          const pct: number = Math.min(99, Math.round(((baseBytes + chunkDone) / totalBytes) * 100));
          onProgress({
            phase: '校验运行时',
            detail: (i + 1).toString() + '/' + manifest.files.length.toString() + ' · ' + f.path,
            percent: pct
          });
        }
      });
      if (hex !== f.sha256) {
        throw new Error('SHA-256 不符 ' + f.path);
      }
      bytes += f.size;
      onStep('校验 ' + (i + 1).toString() + '/' + manifest.files.length.toString());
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
    if (onProgress !== undefined) {
      onProgress({ phase: '完成', detail: manifest.id + ' v' + manifest.version, percent: 100 });
    }
    return { ok: true, message: '已安装 ' + manifest.id, pack: rec };
  } catch (e) {
    removeTree(staging);
    const errMsg: string = e instanceof Error ? e.message : JSON.stringify(e);
    return { ok: false, message: '安装失败: ' + errMsg };
  }
}

// Streams a pack from an HTTP(S) URL into the sandbox, then installs it.
export async function downloadRuntime(ctx: common.UIAbilityContext, url: string,
  onStep: (msg: string) => void, onProgress?: ProgressCallback,
  cancelToken?: DownloadCancelToken): Promise<InstallResult> {
  const tmpDir: string = sandboxRoot() + '/import-tmp';
  mkdirp(tmpDir);
  const tmp: string = tmpDir + '/rt-' + Date.now().toString(36) + '.zip';
  const dl: DownloadResult = await downloadFileStream(url, tmp, '下载运行时', onStep, onProgress, cancelToken);
  if (!dl.ok) {
    return { ok: false, message: dl.message };
  }
  const res: InstallResult = await installRuntimeZip(tmp, url, onStep, onProgress);
  removeTree(tmp);
  return res;
}
