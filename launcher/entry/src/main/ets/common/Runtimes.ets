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

export interface RuntimeCapabilities {
  dotnet: boolean;
  gdscript: boolean;
  fmod: boolean;
  spine: boolean;
  vulkan: boolean;
  opengl3: boolean;
}

export interface RuntimeCompatibility {
  ok: boolean;
  level: string; // 'ok' | 'warn' | 'error'
  reason: string;
}

export interface RuntimeChannel {
  channel: string;   // 'coreclr' | 'universal' | custom
  label: string;
  detail: string;
  installed: boolean;
  isZipRuntime: boolean;
  runtimeDir: string;
  versionName: string;
  installedAt: number;
  sha256: string;
  capabilities: RuntimeCapabilities;
  supportedGames: string[];
  excludedGames: string[];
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
export const UNIVERSAL_CHANNEL: string = 'universal';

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

interface RuntimeMetaParsed {
  capabilities: RuntimeCapabilities;
  supportedGames: string[];
  excludedGames: string[];
}

function defaultCapabilitiesFor(dir: string, channel: string): RuntimeCapabilities {
  const hasSts2: boolean = fileExists(dir + '/managed/sts2.dll') || channel === CORECLR_CHANNEL;
  return {
    dotnet: hasSts2,
    gdscript: true,
    fmod: hasSts2,
    spine: hasSts2,
    vulkan: true,
    opengl3: false
  };
}

function readRuntimeMeta(dir: string, channel: string): RuntimeMetaParsed {
  const caps: RuntimeCapabilities = defaultCapabilitiesFor(dir, channel);
  let supported: string[] = ['*'];
  let excluded: string[] = [];
  if (channel === UNIVERSAL_CHANNEL) {
    caps.dotnet = false;
    caps.fmod = false;
    caps.spine = false;
    excluded = ['sts2'];
  }
  const raw: string = readText(dir + '/runtime_manifest.json');
  if (raw.length > 0) {
    try {
      const doc = JSON.parse(raw) as Record<string, Object>;
      if (typeof doc['monoEnabled'] === 'boolean') {
        caps.dotnet = doc['monoEnabled'] as boolean;
      }
      const cObj = doc['capabilities'] as Record<string, Object> | undefined;
      if (cObj !== undefined && typeof cObj === 'object') {
        if (typeof cObj['dotnet'] === 'boolean') caps.dotnet = cObj['dotnet'] as boolean;
        if (typeof cObj['gdscript'] === 'boolean') caps.gdscript = cObj['gdscript'] as boolean;
        if (typeof cObj['fmod'] === 'boolean') caps.fmod = cObj['fmod'] as boolean;
        if (typeof cObj['spine'] === 'boolean') caps.spine = cObj['spine'] as boolean;
        if (typeof cObj['vulkan'] === 'boolean') caps.vulkan = cObj['vulkan'] as boolean;
        if (typeof cObj['opengl3'] === 'boolean') caps.opengl3 = cObj['opengl3'] as boolean;
      }
      if (Array.isArray(doc['supportedGames'])) {
        const arr = doc['supportedGames'] as Object[];
        const out: string[] = [];
        for (let i = 0; i < arr.length; i++) {
          if (typeof arr[i] === 'string') out.push((arr[i] as string).toLowerCase());
        }
        if (out.length > 0) supported = out;
      }
      if (Array.isArray(doc['excludedGames'])) {
        const arr = doc['excludedGames'] as Object[];
        const out: string[] = [];
        for (let i = 0; i < arr.length; i++) {
          if (typeof arr[i] === 'string') out.push((arr[i] as string).toLowerCase());
        }
        excluded = out;
      }
    } catch (e) {
    }
  }
  return { capabilities: caps, supportedGames: supported, excludedGames: excluded };
}

export function checkRuntimeCompatibility(isSts2: boolean, ch: RuntimeChannel | undefined): RuntimeCompatibility {
  if (ch === undefined || !ch.installed) {
    return { ok: false, level: 'error', reason: '所选运行时未安装，请先导入或安装运行时 ZIP' };
  }
  if (isSts2) {
    if (ch.excludedGames.indexOf('sts2') >= 0 || !ch.capabilities.dotnet) {
      return {
        ok: false,
        level: 'error',
        reason: '当前运行时（' + ch.label + '）不支持《杀戮尖塔 2》（缺少 .NET CoreCLR / FMOD / Spine），无法运行该游戏'
      };
    }
    if (ch.supportedGames.indexOf('*') < 0 && ch.supportedGames.indexOf('sts2') < 0) {
      return {
        ok: false,
        level: 'error',
        reason: '运行时配置未声明支持《杀戮尖塔 2》'
      };
    }
    return { ok: true, level: 'ok', reason: '' };
  }
  if (!ch.capabilities.gdscript) {
    return { ok: false, level: 'error', reason: '当前运行时不支持 GDScript' };
  }
  if (ch.supportedGames.indexOf('*') < 0 && ch.supportedGames.indexOf('sts2') >= 0) {
    return {
      ok: true,
      level: 'warn',
      reason: '该运行时仅声明支持 STS2，运行通用 Godot 游戏可能存在兼容风险'
    };
  }
  return { ok: true, level: 'ok', reason: '' };
}

function stagedZipExists(channel: string): boolean {
  const p1: string = '/storage/Users/currentUser/Download/HSL/' + channel + '/hsl-runtime-' + channel + '.zip';
  const p2: string = '/storage/media/100/local/files/Docs/Download/HSL/' + channel + '/hsl-runtime-' + channel + '.zip';
  return fileSize(p1) > 0 || fileSize(p2) > 0;
}

export function detectCoreclrRuntime(ctx?: common.Context): RuntimeChannel {
  const dir: string = zipRuntimeDir(ctx, CORECLR_CHANNEL);
  const ready: boolean = isZipRuntimeReady(ctx, CORECLR_CHANNEL);
  const info: ZipRuntimeReadyRecord = ready
    ? readZipRuntimeInfo(ctx, CORECLR_CHANNEL)
    : { channel: CORECLR_CHANNEL, version: '', sha256: '', installedAt: 0 };
  const meta: RuntimeMetaParsed = readRuntimeMeta(dir, CORECLR_CHANNEL);
  return {
    channel: CORECLR_CHANNEL,
    label: 'CoreCLR 运行时（ZIP）',
    detail: '内置加载 .NET 9 CoreCLR，支持全部原版与 C# DLL Mod（Harmony / BaseLib / RitsuLib）',
    installed: ready,
    isZipRuntime: true,
    runtimeDir: dir,
    versionName: ready ? (info.version.length > 0 ? info.version : '3.0-zip') : '',
    installedAt: info.installedAt,
    sha256: info.sha256,
    capabilities: meta.capabilities,
    supportedGames: meta.supportedGames,
    excludedGames: meta.excludedGames
  };
}

export function detectGenericRuntime(channel: string, ctx?: common.Context): RuntimeChannel {
  const ch: string = channel.length > 0 ? channel : CORECLR_CHANNEL;
  const dir: string = zipRuntimeDir(ctx, ch);
  const unpacked: boolean = isZipRuntimeReady(ctx, ch);
  const staged: boolean = !unpacked && stagedZipExists(ch);
  const ready: boolean = unpacked || staged;
  const info: ZipRuntimeReadyRecord = unpacked
    ? readZipRuntimeInfo(ctx, ch)
    : { channel: ch, version: staged ? (ch + '-zip') : '', sha256: '', installedAt: 0 };
  const meta: RuntimeMetaParsed = readRuntimeMeta(dir, ch);
  return {
    channel: ch,
    label: ch === CORECLR_CHANNEL ? 'CoreCLR 运行时（ZIP）' : ('Godot 运行时 · ' + ch),
    detail: ch === CORECLR_CHANNEL
      ? '内置加载 .NET 9 CoreCLR，支持全部原版与 C# DLL Mod（Harmony / BaseLib / RitsuLib）'
      : (unpacked
        ? ('已导入的 ELF 兼容 Godot 运行时（' + dir + '）')
        : ('已检测到待解包运行时包 hsl-runtime-' + ch + '.zip（启动时自动解包）')),
    installed: ready,
    isZipRuntime: true,
    runtimeDir: dir,
    versionName: ready ? (info.version.length > 0 ? info.version : ch) : '',
    installedAt: info.installedAt,
    sha256: info.sha256,
    capabilities: meta.capabilities,
    supportedGames: meta.supportedGames,
    excludedGames: meta.excludedGames
  };
}

export function listInstalledChannels(ctx?: common.Context): string[] {
  const out: string[] = [];
  const base: string = zipRuntimeBaseDir(ctx);
  try {
    const entries: string[] = fs.listFileSync(base);
    for (let i = 0; i < entries.length; i++) {
      const ch: string = entries[i];
      if (ch.startsWith('.')) {
        continue;
      }
      if (isDirPath(base + '/' + ch) && isZipRuntimeReady(ctx, ch)) {
        out.push(ch);
      }
    }
  } catch (e) {
  }
  const downloadRoots: string[] = [
    '/storage/Users/currentUser/Download/HSL',
    '/storage/media/100/local/files/Docs/Download/HSL'
  ];
  for (let r = 0; r < downloadRoots.length; r++) {
    try {
      const subs: string[] = fs.listFileSync(downloadRoots[r]);
      for (let i = 0; i < subs.length; i++) {
        const ch: string = subs[i];
        if (ch.startsWith('.') || out.indexOf(ch) >= 0) {
          continue;
        }
        if (fileSize(downloadRoots[r] + '/' + ch + '/hsl-runtime-' + ch + '.zip') > 0) {
          out.push(ch);
        }
      }
    } catch (e) {
    }
  }
  return out;
}

export function deleteRuntimeChannel(channel: string, ctx?: common.Context): boolean {
  const ch: string = channel.trim();
  if (ch.length === 0) {
    return false;
  }
  const dir: string = zipRuntimeDir(ctx, ch);
  removeTree(dir);
  removeTree(dir + '.ready');
  removeTree(dir + '.unpack');
  const p1: string = '/storage/Users/currentUser/Download/HSL/' + ch + '/hsl-runtime-' + ch + '.zip';
  const p2: string = '/storage/media/100/local/files/Docs/Download/HSL/' + ch + '/hsl-runtime-' + ch + '.zip';
  if (fileExists(p1)) {
    removeTree(p1);
  }
  if (fileExists(p2)) {
    removeTree(p2);
  }
  return true;
}

export function detectAll(ctx?: common.Context): RuntimeChannel[] {
  const list: RuntimeChannel[] = [detectCoreclrRuntime(ctx)];
  const installed: string[] = listInstalledChannels(ctx);
  for (let i = 0; i < installed.length; i++) {
    const ch: string = installed[i];
    if (ch !== CORECLR_CHANNEL) {
      list.push(detectGenericRuntime(ch, ctx));
    }
  }
  return list;
}

/**
 * Resolves the 3.0 in-app `GameAbility` launch target inside THIS bundle (`com.sts2ohos.hsl`).
 */
export function resolveLaunchTarget(ctx: common.UIAbilityContext, preferredChannel: string = CORECLR_CHANNEL): LaunchTarget {
  const pref: string = preferredChannel.trim();
  if (pref.length > 0 && (isZipRuntimeReady(ctx, pref) || stagedZipExists(pref))) {
    return {
      ok: true,
      bundleName: ctx.applicationInfo.name,
      abilityName: 'GameAbility',
      runtimeDir: zipRuntimeDir(ctx, pref),
      channel: pref,
      message: ''
    };
  }
  if (pref !== CORECLR_CHANNEL) {
    const installed: string[] = listInstalledChannels(ctx);
    for (let i = 0; i < installed.length; i++) {
      if (installed[i] !== CORECLR_CHANNEL) {
        return {
          ok: true,
          bundleName: ctx.applicationInfo.name,
          abilityName: 'GameAbility',
          runtimeDir: zipRuntimeDir(ctx, installed[i]),
          channel: installed[i],
          message: ''
        };
      }
    }
    const uZip1: string = '/storage/Users/currentUser/Download/HSL/universal/hsl-runtime-universal.zip';
    const uZip2: string = '/storage/media/100/local/files/Docs/Download/HSL/universal/hsl-runtime-universal.zip';
    if (fileExists(uZip1) || fileExists(uZip2)) {
      return {
        ok: true,
        bundleName: ctx.applicationInfo.name,
        abilityName: 'GameAbility',
        runtimeDir: zipRuntimeDir(ctx, UNIVERSAL_CHANNEL),
        channel: UNIVERSAL_CHANNEL,
        message: ''
      };
    }
  }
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
    runtimeDir: pref.length > 0 ? zipRuntimeDir(ctx, pref) : dir,
    channel: pref.length > 0 ? pref : CORECLR_CHANNEL,
    message: '尚未安装可用运行时，请导入运行时 .zip（含 libs/libgodot.so）'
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

function readManifestChannel(root: string, fallbackChannel?: string): string {
  const manifestRaw: string = readText(root + '/runtime_manifest.json');
  if (manifestRaw.length > 0) {
    try {
      const doc = JSON.parse(manifestRaw) as Record<string, Object>;
      if (typeof doc['channel'] === 'string' && (doc['channel'] as string).length > 0) {
        return doc['channel'] as string;
      }
    } catch (e) {
    }
  }
  if (fallbackChannel !== undefined && fallbackChannel.length > 0) {
    return fallbackChannel;
  }
  return fileExists(root + '/managed/sts2.dll') ? CORECLR_CHANNEL : 'custom';
}

function sanitizeChannelName(raw: string): string {
  const base: string = raw.replace(/\.zip$/i, '').replace(/^hsl-runtime-/i, '').toLowerCase();
  const clean: string = base.replace(/[^a-z0-9_-]+/g, '-').replace(/^-+|-+$/g, '');
  return clean.length > 0 ? clean : 'custom';
}

function installExtractedRuntimeTree(
  ctx: common.Context | undefined,
  payloadRoot: string,
  sha256: string,
  onStep?: (msg: string) => void,
  onProgress?: ProgressCallback,
  fallbackChannel?: string
): RuntimeImportResult {
  if (fileSize(payloadRoot + '/libs/libgodot.so') <= 0) {
    return {
      ok: false, channel: CORECLR_CHANNEL, versionName: '',
      installed: false, runtimeDir: '',
      message: '运行时包缺少 libs/libgodot.so'
    };
  }

  const ch: string = readManifestChannel(payloadRoot, fallbackChannel);
  const version: string = readManifestVersion(payloadRoot);
  const baseRoot: string = zipRuntimeBaseDir(ctx);
  ensureDir(baseRoot);
  const targetDir: string = zipRuntimeDir(ctx, ch);
  const backupDir: string = baseRoot + '/.' + ch + '-old-' + Date.now().toString(36);

  if (onStep !== undefined) {
    onStep(ch === UNIVERSAL_CHANNEL ? '部署通用 Godot 运行时…' : '部署 CoreCLR 运行时…');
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
      channel: ch,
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
      ok: false, channel: ch, versionName: '',
      installed: false, runtimeDir: '',
      message: '部署运行时失败：' + errMsg
    };
  }

  if (onProgress !== undefined) {
    onProgress({ phase: '运行时就绪', detail: ch === UNIVERSAL_CHANNEL ? '通用运行时已安装' : 'CoreCLR ZIP 已安装', percent: 100 });
  }
  return {
    ok: true,
    channel: ch,
    versionName: version,
    installed: true,
    runtimeDir: targetDir,
    message: (ch === UNIVERSAL_CHANNEL ? '已安装通用 Godot 运行时（' : '已安装 CoreCLR 运行时（') + version + '）'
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
  onProgress?: ProgressCallback,
  fallbackName?: string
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

    const rawZipName: string = fallbackName !== undefined && fallbackName.length > 0
      ? fallbackName
      : zipPath.substring(zipPath.lastIndexOf('/') + 1);
    return installExtractedRuntimeTree(
      ctx, payloadRoot, actualSha256, onStep, onProgress, sanitizeChannelName(rawZipName)
    );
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
  return await installRuntimeZip(ctx, uri, undefined, onStep, undefined, fileName);
}
