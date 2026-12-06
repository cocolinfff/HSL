/**
 * HSL 3.0 ZIP CoreCLR Runtime manager.
 *
 * HSL 3.0 uses a single HAP (`com.sts2ohos.hsl`) with an in-sandbox ZIP runtime
 * at `<ctx.filesDir>/runtimes/coreclr` containing `libs/libgodot.so`, `managed/`,
 * `runtime_manifest.json`, and `.ready`. Launching starts in-app `GameAbility`
 * inside this same bundle (`process: ":game"`).
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { zlib } from '@kit.BasicServicesKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { sandboxRoot, removeTree } from './Store';
import { ProgressCallback } from './Theme';

export interface RuntimeChannel {
  channel: string;   // 'coreclr'
  label: string;
  detail: string;
  installed: boolean;
  isZipRuntime: boolean;
  runtimeDir: string;
  versionName: string;
  installedAt: number;
  sha256: string;
}

export interface RuntimeImportResult {
  ok: boolean;
  channel: string;
  versionName: string;
  installed: boolean;
  runtimeDir: string;
  message: string;
}

export interface ZipRuntimeReadyRecord {
  channel: string;
  version: string;
  sha256: string;
  installedAt: number;
}

export interface LaunchTarget {
  ok: boolean;
  bundleName: string;
  abilityName: string;
  runtimeDir: string;
  channel: string;
  message: string;
}

export const CORECLR_CHANNEL: string = 'coreclr';

export function zipRuntimeBaseDir(ctx?: common.Context): string {
  const base: string = ctx !== undefined ? ctx.filesDir : sandboxRoot();
  return base + '/runtimes';
}

export function zipRuntimeDir(ctx?: common.Context, channel: string = CORECLR_CHANNEL): string {
  const ch: string = channel.length > 0 ? channel : CORECLR_CHANNEL;
  return zipRuntimeBaseDir(ctx) + '/' + ch;
}

// HSL 3.0 natively hosts .NET 9 CoreCLR, so C# DLL mods are always supported.
export function channelSupportsDll(channel?: string): boolean {
  return channel === undefined || channel.length === 0 || channel === CORECLR_CHANNEL;
}

export function channelLabel(channel?: string): string {
  return 'CoreCLR 运行时（ZIP）';
}

export function channelShortLabel(channel?: string): string {
  return 'CoreCLR (ZIP)';
}

function fileExists(path: string): boolean {
  try {
    fs.statSync(path);
    return true;
  } catch (e) {
    return false;
  }
}

function fileSize(path: string): number {
  try {
    return fs.statSync(path).size;
  } catch (e) {
    return -1;
  }
}

function isDirPath(path: string): boolean {
  try {
    return fs.statSync(path).isDirectory();
  } catch (e) {
    return false;
  }
}

/**
 * Returns true if the 3.0 CoreCLR ZIP runtime at `<filesDir>/runtimes/coreclr`
 * has `libs/libgodot.so`, `managed/sts2.dll`, and `.ready` or `runtime_manifest.json`.
 */
export function isZipRuntimeReady(ctx?: common.Context, channel: string = CORECLR_CHANNEL): boolean {
  const dir: string = zipRuntimeDir(ctx, channel);
  if (fileSize(dir + '/libs/libgodot.so') <= 0) {
    return false;
  }
  if (fileSize(dir + '/managed/sts2.dll') <= 0) {
    return false;
  }
  return fileExists(dir + '/.ready') || fileExists(dir + '/runtime_manifest.json');
}

export function readZipRuntimeInfo(ctx?: common.Context, channel: string = CORECLR_CHANNEL): ZipRuntimeReadyRecord {
  const dir: string = zipRuntimeDir(ctx, channel);
  const out: ZipRuntimeReadyRecord = {
    channel: CORECLR_CHANNEL,
    version: '',
    sha256: '',
    installedAt: 0
  };
  const readyRaw: string = readText(dir + '/.ready');
  if (readyRaw.length > 0) {
    try {
      const parsed = JSON.parse(readyRaw) as Record<string, Object>;
      if (typeof parsed['version'] === 'string') {
        out.version = parsed['version'] as string;
      }
      if (typeof parsed['sha256'] === 'string') {
        out.sha256 = parsed['sha256'] as string;
      }
      if (typeof parsed['installedAt'] === 'number') {
        out.installedAt = parsed['installedAt'] as number;
      }
    } catch (e) {
      out.version = readyRaw.trim();
    }
  }
  if (out.version.length === 0) {
    const manifestRaw: string = readText(dir + '/runtime_manifest.json');
    if (manifestRaw.length > 0) {
      try {
        const doc = JSON.parse(manifestRaw) as Record<string, Object>;
        if (typeof doc['version'] === 'string') {
          out.version = doc['version'] as string;
        } else if (typeof doc['versionName'] === 'string') {
          out.version = doc['versionName'] as string;
        }
      } catch (e) {
      }
    }
  }
  if (out.installedAt <= 0) {
    try {
      const st = fs.statSync(dir + '/libs/libgodot.so');
      if (st.mtime > 0) {
        out.installedAt = Math.round(st.mtime * 1000);
      }
    } catch (e) {
    }
  }
  return out;
}

export function detectCoreclrRuntime(ctx?: common.Context): RuntimeChannel {
  const dir: string = zipRuntimeDir(ctx, CORECLR_CHANNEL);
  const ready: boolean = isZipRuntimeReady(ctx, CORECLR_CHANNEL);
  const info: ZipRuntimeReadyRecord = ready
    ? readZipRuntimeInfo(ctx, CORECLR_CHANNEL)
    : { channel: CORECLR_CHANNEL, version: '', sha256: '', installedAt: 0 };
  return {
    channel: CORECLR_CHANNEL,
    label: 'CoreCLR 运行时（ZIP）',
    detail: '内置加载 .NET 9 CoreCLR，支持全部原版与 C# DLL Mod（Harmony / BaseLib / RitsuLib）',
    installed: ready,
    isZipRuntime: true,
    runtimeDir: dir,
    versionName: ready ? (info.version.length > 0 ? info.version : '3.0-zip') : '',
    installedAt: info.installedAt,
    sha256: info.sha256
  };
}

export function detectAll(ctx?: common.Context): RuntimeChannel[] {
  return [detectCoreclrRuntime(ctx)];
}

/**
 * Resolves the 3.0 in-app `GameAbility` launch target inside THIS bundle (`com.sts2ohos.hsl`).
 */
export function resolveLaunchTarget(ctx: common.UIAbilityContext): LaunchTarget {
  const dir: string = zipRuntimeDir(ctx, CORECLR_CHANNEL);
  if (isZipRuntimeReady(ctx, CORECLR_CHANNEL)) {
    return {
      ok: true,
      bundleName: ctx.applicationInfo.name,
      abilityName: 'GameAbility',
      runtimeDir: dir,
      channel: CORECLR_CHANNEL,
      message: ''
    };
  }
  return {
    ok: false,
    bundleName: '',
    abilityName: '',
    runtimeDir: dir,
    channel: CORECLR_CHANNEL,
    message: '尚未安装 CoreCLR 运行时，请点击「一键安装」或导入 hsl-runtime-coreclr.zip'
  };
}

function writeTextAtomic(path: string, text: string): void {
  const tmp: string = path + '.tmp';
  const w = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(w.fd, text);
  } finally {
    fs.closeSync(w);
  }
  fs.renameSync(tmp, path);
}

function ensureDir(path: string): void {
  try {
    fs.mkdirSync(path, true);
  } catch (e) {
  }
}

function copyFile(src: string, dst: string, fallbackSrc?: string): void {
  ensureDir(dst.substring(0, dst.lastIndexOf('/')));
  const candidates: string[] = [];
  if (src.length > 0) {
    candidates.push(src);
  }
  if (fallbackSrc !== undefined && fallbackSrc.length > 0 && fallbackSrc !== src) {
    candidates.push(fallbackSrc);
  }
  let lastError: string = '';
  for (let i = 0; i < candidates.length; i++) {
    let input: fs.File | undefined = undefined;
    try {
      input = fs.openSync(candidates[i], fs.OpenMode.READ_ONLY);
      const output: fs.File = fs.openSync(dst,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.copyFileSync(input.fd, output.fd);
      } finally {
        fs.closeSync(output);
      }
      return;
    } catch (e) {
      lastError = JSON.stringify(e);
    } finally {
      if (input !== undefined) {
        try { fs.closeSync(input.fd); } catch (e) { }
      }
    }
  }
  throw new Error('cannot read ' + src + ': ' + lastError);
}

function copyTreeSync(src: string, dst: string): void {
  ensureDir(dst);
  const names: string[] = fs.listFileSync(src);
  for (let i = 0; i < names.length; i++) {
    const from: string = src + '/' + names[i];
    const to: string = dst + '/' + names[i];
    if (isDirPath(from)) {
      copyTreeSync(from, to);
    } else {
      fs.copyFileSync(from, to);
    }
  }
}

function stripBom(raw: string): string {
  return raw.length > 0 && raw.charCodeAt(0) === 0xFEFF ? raw.substring(1) : raw;
}

function readText(path: string): string {
  try {
    const stat = fs.statSync(path);
    const buf = new ArrayBuffer(stat.size);
    const rd = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      fs.readSync(rd.fd, buf);
    } finally {
      fs.closeSync(rd);
    }
    return stripBom(util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buf)));
  } catch (e) {
    return '';
  }
}

async function computeFileSha256(path: string): Promise<string> {
  const md = cryptoFramework.createMd('SHA256');
  const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
  const size: number = fs.statSync(path).size;
  const buf = new ArrayBuffer(2 * 1024 * 1024);
  let pos: number = 0;
  try {
    while (pos < size) {
      const n: number = fs.readSync(file.fd, buf, { offset: pos, length: buf.byteLength });
      if (n <= 0) {
        break;
      }
      await md.update({ data: new Uint8Array(buf.slice(0, n)) });
      pos += n;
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

function locateZipRuntimeRoot(extractedDir: string): string {
  if (fileSize(extractedDir + '/libs/libgodot.so') > 0) {
    return extractedDir;
  }
  try {
    const names: string[] = fs.listFileSync(extractedDir);
    for (let i = 0; i < names.length; i++) {
      const sub: string = extractedDir + '/' + names[i];
      if (isDirPath(sub) && fileSize(sub + '/libs/libgodot.so') > 0) {
        return sub;
      }
    }
  } catch (e) {
  }
  return '';
}

function readManifestVersion(payloadRoot: string): string {
  const manifestRaw: string = readText(payloadRoot + '/runtime_manifest.json');
  if (manifestRaw.length > 0) {
    try {
      const doc = JSON.parse(manifestRaw) as Record<string, Object>;
      if (typeof doc['version'] === 'string' && (doc['version'] as string).length > 0) {
        return doc['version'] as string;
      }
      if (typeof doc['versionName'] === 'string' && (doc['versionName'] as string).length > 0) {
        return doc['versionName'] as string;
      }
    } catch (e) {
    }
  }
  return '3.0-zip';
}

function installExtractedRuntimeTree(
  ctx: common.Context | undefined,
  payloadRoot: string,
  sha256: string,
  onStep?: (msg: string) => void,
  onProgress?: ProgressCallback
): RuntimeImportResult {
  if (fileSize(payloadRoot + '/libs/libgodot.so') <= 0) {
    return {
      ok: false, channel: CORECLR_CHANNEL, versionName: '',
      installed: false, runtimeDir: '',
      message: '运行时包缺少 libs/libgodot.so'
    };
  }
  if (fileSize(payloadRoot + '/managed/sts2.dll') <= 0) {
    return {
      ok: false, channel: CORECLR_CHANNEL, versionName: '',
      installed: false, runtimeDir: '',
      message: '运行时包缺少 managed/sts2.dll'
    };
  }

  const version: string = readManifestVersion(payloadRoot);
  const baseRoot: string = zipRuntimeBaseDir(ctx);
  ensureDir(baseRoot);
  const targetDir: string = zipRuntimeDir(ctx, CORECLR_CHANNEL);
  const backupDir: string = baseRoot + '/.' + CORECLR_CHANNEL + '-old-' + Date.now().toString(36);

  if (onStep !== undefined) {
    onStep('部署 CoreCLR 运行时…');
  }
  if (onProgress !== undefined) {
    onProgress({ phase: '部署运行时', detail: '写入沙盒目录…', percent: 90 });
  }

  let movedOld: boolean = false;
  try {
    if (fileExists(targetDir)) {
      try {
        fs.renameSync(targetDir, backupDir);
        movedOld = true;
      } catch (e) {
        removeTree(targetDir);
      }
    }
    try {
      fs.renameSync(payloadRoot, targetDir);
    } catch (e) {
      copyTreeSync(payloadRoot, targetDir);
    }
    const readyRec: ZipRuntimeReadyRecord = {
      channel: CORECLR_CHANNEL,
      version: version,
      sha256: sha256,
      installedAt: Date.now()
    };
    writeTextAtomic(targetDir + '/.ready', JSON.stringify(readyRec, null, 2));
    if (movedOld) {
      removeTree(backupDir);
    }
  } catch (e) {
    if (movedOld && !fileExists(targetDir) && fileExists(backupDir)) {
      try { fs.renameSync(backupDir, targetDir); } catch (re) { }
    }
    const errMsg: string = e instanceof Error ? e.message : JSON.stringify(e);
    return {
      ok: false, channel: CORECLR_CHANNEL, versionName: '',
      installed: false, runtimeDir: '',
      message: '部署运行时失败：' + errMsg
    };
  }

  if (onProgress !== undefined) {
    onProgress({ phase: '运行时就绪', detail: 'CoreCLR ZIP 已安装', percent: 100 });
  }
  return {
    ok: true,
    channel: CORECLR_CHANNEL,
    versionName: version,
    installed: true,
    runtimeDir: targetDir,
    message: '已安装 CoreCLR 运行时（' + version + '）'
  };
}

/**
 * Installs `hsl-runtime-coreclr.zip` directly into `<filesDir>/runtimes/coreclr`:
 * decompresses via `@ohos.zlib` into a staging dir, verifies `libs/libgodot.so`
 * and `managed/sts2.dll` (plus optional SHA-256), atomically swaps into place,
 * and writes `.ready`.
 */
export async function installRuntimeZip(
  ctx: common.Context | undefined,
  zipPath: string,
  expectedSha256?: string,
  onStep?: (msg: string) => void,
  onProgress?: ProgressCallback
): Promise<RuntimeImportResult> {
  const fail = (msg: string): RuntimeImportResult => {
    return {
      ok: false, channel: CORECLR_CHANNEL, versionName: '',
      installed: false, runtimeDir: '', message: msg
    };
  };

  const baseRoot: string = zipRuntimeBaseDir(ctx);
  ensureDir(baseRoot);
  const stamp: string = Date.now().toString(36);
  const staging: string = baseRoot + '/.staging-' + stamp;
  let stagedZip: string = '';

  try {
    let actualZip: string = zipPath;
    let needsStage: boolean = zipPath.startsWith('file://');
    if (!needsStage) {
      try {
        const probe = fs.openSync(zipPath, fs.OpenMode.READ_ONLY);
        fs.closeSync(probe);
      } catch (e) {
        needsStage = true;
      }
    }
    if (needsStage) {
      if (onStep !== undefined) {
        onStep('读取运行时压缩包…');
      }
      if (onProgress !== undefined) {
        onProgress({ phase: '读取运行时', detail: '正在复制压缩包…', percent: 10 });
      }
      stagedZip = baseRoot + '/.tmp-' + stamp + '.zip';
      let fallbackPath: string = zipPath;
      if (zipPath.startsWith('file://')) {
        try {
          fallbackPath = new fileUri.FileUri(zipPath).path;
        } catch (e) {
        }
      }
      copyFile(zipPath, stagedZip, fallbackPath);
      actualZip = stagedZip;
    }

    let actualSha256: string = '';
    const wantSha: string = expectedSha256 !== undefined ? expectedSha256.trim().toLowerCase() : '';
    try {
      if (wantSha.length > 0) {
        if (onStep !== undefined) {
          onStep('校验 SHA-256…');
        }
        if (onProgress !== undefined) {
          onProgress({ phase: '校验运行时', detail: '验证文件完整性…', percent: 25 });
        }
      }
      actualSha256 = await computeFileSha256(actualZip);
      if (wantSha.length > 0 && actualSha256.toLowerCase() !== wantSha) {
        return fail('运行时 SHA-256 校验不匹配');
      }
    } catch (e) {
      if (wantSha.length > 0) {
        return fail('无法校验运行时 SHA-256');
      }
    }

    if (onStep !== undefined) {
      onStep('解压运行时包…');
    }
    if (onProgress !== undefined) {
      onProgress({ phase: '解压运行时', detail: '正在解压到沙盒…', percent: 55 });
    }
    ensureDir(staging);
    await zlib.decompressFile(actualZip, staging);

    const payloadRoot: string = locateZipRuntimeRoot(staging);
    if (payloadRoot.length === 0) {
      return fail('压缩包缺少 libs/libgodot.so');
    }

    return installExtractedRuntimeTree(ctx, payloadRoot, actualSha256, onStep, onProgress);
  } catch (e) {
    const errMsg: string = e instanceof Error ? e.message : JSON.stringify(e);
    return fail('安装运行时失败：' + errMsg);
  } finally {
    removeTree(staging);
    if (stagedZip.length > 0) {
      removeTree(stagedZip);
    }
  }
}

/**
 * Manual runtime package import (3.0 `.zip` only, e.g. `hsl-runtime-coreclr.zip`).
 */
export async function importRuntimePackage(uri: string, fileName: string,
  onStep?: (msg: string) => void, ctx?: common.Context): Promise<RuntimeImportResult> {
  const lower: string = fileName.toLowerCase();
  if (!lower.endsWith('.zip')) {
    return {
      ok: false, channel: CORECLR_CHANNEL, versionName: '',
      installed: false, runtimeDir: '',
      message: 'HSL 3.0 仅支持运行时 .zip（如 hsl-runtime-coreclr.zip）'
    };
  }
  return await installRuntimeZip(ctx, uri, undefined, onStep);
}
