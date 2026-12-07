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

export type RuntimeKind = 'godot4' | 'godot3' | 'renpy' | 'rpgmaker' | 'custom';
export type GameEngineKind = 'sts2' | 'godot4' | 'godot3' | 'renpy' | 'rpgmaker' | 'unknown';

export interface RuntimeCapabilities {
  dotnet: boolean;
  gdscript: boolean;
  fmod: boolean;
  spine: boolean;
  vulkan: boolean;
  opengl3: boolean;
  gles2?: boolean;
  python?: boolean;
  webview?: boolean;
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
  runtimeKind: RuntimeKind;
  entryLib: string;
  displayName?: string;
  shortLabel?: string;
  description?: string;
  monoEnabled?: boolean;
  supportedEngines?: string[];
  engineMd5?: string;
  version?: string;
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

export function channelSupportsDll(channel?: string, rt?: RuntimeChannel): boolean {
  if (rt !== undefined) {
    return rt.capabilities.dotnet;
  }
  return channel === undefined || channel.length === 0 || channel === CORECLR_CHANNEL;
}

export function channelLabel(channel?: string, rt?: RuntimeChannel): string {
  if (rt !== undefined && rt.displayName !== undefined && rt.displayName.trim().length > 0) {
    return rt.displayName.trim();
  }
  const ch: string = (channel !== undefined && channel.trim().length > 0
    ? channel
    : (rt !== undefined ? rt.channel : '')).trim().toLowerCase();
  if (ch.length === 0 || ch === CORECLR_CHANNEL) {
    return 'CoreCLR 运行时（ZIP）';
  }
  if (ch === UNIVERSAL_CHANNEL) {
    return '通用 Godot 4.5 运行时';
  }
  if (ch === 'godot3') {
    return 'Godot 3 运行时';
  }
  if (ch === 'renpy') {
    return 'Ren\'Py 运行时';
  }
  if (ch === 'rpgmaker') {
    return 'RPG Maker 运行时';
  }
  if (rt !== undefined && rt.label.trim().length > 0) {
    return rt.label.trim();
  }
  const rawName: string = channel !== undefined && channel.trim().length > 0 ? channel.trim() : ch;
  return '自定义运行时 · ' + rawName;
}

export function channelShortLabel(channel?: string, rt?: RuntimeChannel): string {
  if (rt !== undefined && rt.shortLabel !== undefined && rt.shortLabel.trim().length > 0) {
    return rt.shortLabel.trim();
  }
  if (rt !== undefined && rt.displayName !== undefined && rt.displayName.trim().length > 0) {
    return rt.displayName.trim();
  }
  const ch: string = (channel !== undefined && channel.trim().length > 0
    ? channel
    : (rt !== undefined ? rt.channel : '')).trim().toLowerCase();
  if (ch.length === 0 || ch === CORECLR_CHANNEL) {
    return 'CoreCLR';
  }
  if (ch === UNIVERSAL_CHANNEL) {
    return 'Godot 4.5';
  }
  if (ch === 'godot3') {
    return 'Godot 3';
  }
  if (ch === 'renpy') {
    return 'Ren\'Py';
  }
  if (ch === 'rpgmaker') {
    return 'RPG Maker';
  }
  return channel !== undefined && channel.trim().length > 0 ? channel.trim() : '自定义';
}

const DEFAULT_ENTRY_LIB: string = 'libs/libgodot.so';

const STAGED_DOWNLOAD_ROOTS: string[] = [
  '/storage/Users/currentUser/Download/HSL',
  '/storage/media/100/local/files/Docs/Download/HSL'
];

function normalizeEntryLib(raw: string): string {
  let clean: string = raw.trim().replace(/\\/g, '/');
  while (clean.startsWith('./')) {
    clean = clean.substring(2);
  }
  while (clean.startsWith('/')) {
    clean = clean.substring(1);
  }
  return clean.length > 0 ? clean : DEFAULT_ENTRY_LIB;
}

function readEntryLib(dir: string): string {
  const raw: string = readText(dir + '/runtime_manifest.json');
  if (raw.length > 0) {
    try {
      const doc = JSON.parse(raw) as Record<string, Object>;
      if (typeof doc['entryLib'] === 'string' && (doc['entryLib'] as string).trim().length > 0) {
        return normalizeEntryLib(doc['entryLib'] as string);
      }
    } catch (e) {
    }
  }
  return DEFAULT_ENTRY_LIB;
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
 * Returns true if the ZIP runtime at `<filesDir>/runtimes/<channel>` has its
 * manifest-declared `entryLib` (default `libs/libgodot.so`) and `.ready` or
 * `runtime_manifest.json`.
 */
export function isZipRuntimeReady(ctx?: common.Context, channel: string = CORECLR_CHANNEL): boolean {
  const dir: string = zipRuntimeDir(ctx, channel);
  const entryLib: string = readEntryLib(dir);
  if (fileSize(dir + '/' + entryLib) <= 0) {
    return false;
  }
  return fileExists(dir + '/.ready') || fileExists(dir + '/runtime_manifest.json');
}

function parseTimestampValue(v: Object | undefined): number {
  if (typeof v === 'number') {
    const n: number = v as number;
    if (n > 0) {
      return n < 10000000000 ? Math.round(n * 1000) : Math.round(n);
    }
  } else if (typeof v === 'string') {
    const s: string = (v as string).trim();
    if (s.length > 0) {
      const parsed: number = Date.parse(s);
      if (!isNaN(parsed) && parsed > 0) {
        return parsed;
      }
    }
  }
  return 0;
}

export function readZipRuntimeInfo(ctx?: common.Context, channel: string = CORECLR_CHANNEL): ZipRuntimeReadyRecord {
  const ch: string = channel.length > 0 ? channel : CORECLR_CHANNEL;
  const dir: string = zipRuntimeDir(ctx, ch);
  const out: ZipRuntimeReadyRecord = {
    channel: ch,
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
  const manifestRaw: string = readText(dir + '/runtime_manifest.json');
  if (manifestRaw.length > 0) {
    try {
      const doc = JSON.parse(manifestRaw) as Record<string, Object>;
      if (out.version.length === 0) {
        if (typeof doc['version'] === 'string') {
          out.version = doc['version'] as string;
        } else if (typeof doc['versionName'] === 'string') {
          out.version = doc['versionName'] as string;
        }
      }
      if (out.installedAt <= 0) {
        const builtTs: number = parseTimestampValue(doc['builtAt'] ?? doc['created']);
        if (builtTs > 0) {
          out.installedAt = builtTs;
        }
      }
    } catch (e) {
    }
  }
  if (out.installedAt <= 0) {
    try {
      const entryLib: string = readEntryLib(dir);
      const st = fs.statSync(dir + '/' + entryLib);
      if (st.mtime > 0) {
        out.installedAt = Math.round(st.mtime * 1000);
      }
    } catch (e) {
    }
  }
  return out;
}

interface RuntimeMetaParsed {
  runtimeKind: RuntimeKind;
  entryLib: string;
  displayName?: string;
  shortLabel?: string;
  description?: string;
  monoEnabled?: boolean;
  supportedEngines?: string[];
  engineMd5?: string;
  version?: string;
  builtAt?: number;
  capabilities: RuntimeCapabilities;
  supportedGames: string[];
  excludedGames: string[];
}

function normalizeRuntimeKind(raw: string, channel: string): RuntimeKind {
  const lower: string = raw.trim().toLowerCase();
  if (lower === 'godot4' || lower === 'godot3' || lower === 'renpy' ||
    lower === 'rpgmaker' || lower === 'custom') {
    return lower as RuntimeKind;
  }
  const chLower: string = channel.trim().toLowerCase();
  if (chLower === 'godot3') {
    return 'godot3';
  }
  if (chLower === 'renpy') {
    return 'renpy';
  }
  if (chLower === 'rpgmaker') {
    return 'rpgmaker';
  }
  return 'godot4';
}

function defaultCapabilitiesFor(dir: string, channel: string): RuntimeCapabilities {
  const chLower: string = channel.trim().toLowerCase();
  if (chLower === UNIVERSAL_CHANNEL) {
    return {
      dotnet: false,
      gdscript: true,
      fmod: false,
      spine: false,
      vulkan: true,
      opengl3: false
    };
  }
  if (chLower === 'godot3') {
    return {
      dotnet: false,
      gdscript: true,
      fmod: false,
      spine: false,
      vulkan: false,
      opengl3: true,
      gles2: true
    };
  }
  if (chLower === 'renpy') {
    return {
      dotnet: false,
      gdscript: false,
      fmod: false,
      spine: false,
      vulkan: false,
      opengl3: true,
      python: true
    };
  }
  if (chLower === 'rpgmaker') {
    return {
      dotnet: false,
      gdscript: false,
      fmod: false,
      spine: false,
      vulkan: false,
      opengl3: false,
      webview: true
    };
  }
  const hasSts2: boolean = fileExists(dir + '/managed/sts2.dll') || chLower === CORECLR_CHANNEL;
  return {
    dotnet: hasSts2,
    gdscript: true,
    fmod: hasSts2,
    spine: hasSts2,
    vulkan: true,
    opengl3: false
  };
}

function readStringArrayLower(val: Object | undefined): string[] | undefined {
  if (!Array.isArray(val)) {
    return undefined;
  }
  const arr = val as Object[];
  const out: string[] = [];
  for (let i = 0; i < arr.length; i++) {
    if (typeof arr[i] === 'string') {
      const s: string = (arr[i] as string).trim().toLowerCase();
      if (s.length > 0) {
        out.push(s);
      }
    }
  }
  return out;
}

function readRuntimeMeta(dir: string, channel: string): RuntimeMetaParsed {
  const caps: RuntimeCapabilities = defaultCapabilitiesFor(dir, channel);
  let supported: string[] = ['*'];
  let excluded: string[] = channel.trim().toLowerCase() === UNIVERSAL_CHANNEL ? ['sts2'] : [];
  let runtimeKind: RuntimeKind = normalizeRuntimeKind('', channel);
  let entryLib: string = DEFAULT_ENTRY_LIB;
  let displayName: string | undefined = undefined;
  let shortLabel: string | undefined = undefined;
  let description: string | undefined = undefined;
  let monoEnabled: boolean | undefined = undefined;
  let supportedEngines: string[] | undefined = undefined;
  let engineMd5: string | undefined = undefined;
  let version: string | undefined = undefined;
  let builtAt: number | undefined = undefined;

  const raw: string = readText(dir + '/runtime_manifest.json');
  if (raw.length > 0) {
    try {
      const doc = JSON.parse(raw) as Record<string, Object>;
      if (typeof doc['runtimeKind'] === 'string') {
        runtimeKind = normalizeRuntimeKind(doc['runtimeKind'] as string, channel);
      } else if (typeof doc['runtime_kind'] === 'string') {
        runtimeKind = normalizeRuntimeKind(doc['runtime_kind'] as string, channel);
      }
      if (typeof doc['entryLib'] === 'string' && (doc['entryLib'] as string).trim().length > 0) {
        entryLib = normalizeEntryLib(doc['entryLib'] as string);
      }
      if (typeof doc['displayName'] === 'string' && (doc['displayName'] as string).trim().length > 0) {
        displayName = (doc['displayName'] as string).trim();
      }
      if (typeof doc['shortLabel'] === 'string' && (doc['shortLabel'] as string).trim().length > 0) {
        shortLabel = (doc['shortLabel'] as string).trim();
      }
      if (typeof doc['description'] === 'string' && (doc['description'] as string).trim().length > 0) {
        description = (doc['description'] as string).trim();
      }
      if (typeof doc['monoEnabled'] === 'boolean') {
        monoEnabled = doc['monoEnabled'] as boolean;
        caps.dotnet = monoEnabled;
      }
      if (typeof doc['version'] === 'string' && (doc['version'] as string).trim().length > 0) {
        version = (doc['version'] as string).trim();
      } else if (typeof doc['versionName'] === 'string' && (doc['versionName'] as string).trim().length > 0) {
        version = (doc['versionName'] as string).trim();
      }
      if (typeof doc['engineMd5Stripped'] === 'string' && (doc['engineMd5Stripped'] as string).trim().length > 0) {
        engineMd5 = (doc['engineMd5Stripped'] as string).trim();
      } else if (typeof doc['engine_md5_stripped'] === 'string' &&
        (doc['engine_md5_stripped'] as string).trim().length > 0) {
        engineMd5 = (doc['engine_md5_stripped'] as string).trim();
      } else if (typeof doc['engineMd5'] === 'string' && (doc['engineMd5'] as string).trim().length > 0) {
        engineMd5 = (doc['engineMd5'] as string).trim();
      }
      const parsedBuiltAt: number = parseTimestampValue(doc['builtAt'] ?? doc['created']);
      if (parsedBuiltAt > 0) {
        builtAt = parsedBuiltAt;
      }
      const cObj = doc['capabilities'] as Record<string, Object> | undefined;
      if (cObj !== undefined && typeof cObj === 'object') {
        if (typeof cObj['dotnet'] === 'boolean') caps.dotnet = cObj['dotnet'] as boolean;
        if (typeof cObj['gdscript'] === 'boolean') caps.gdscript = cObj['gdscript'] as boolean;
        if (typeof cObj['fmod'] === 'boolean') caps.fmod = cObj['fmod'] as boolean;
        if (typeof cObj['spine'] === 'boolean') caps.spine = cObj['spine'] as boolean;
        if (typeof cObj['vulkan'] === 'boolean') caps.vulkan = cObj['vulkan'] as boolean;
        if (typeof cObj['opengl3'] === 'boolean') caps.opengl3 = cObj['opengl3'] as boolean;
        if (typeof cObj['gles2'] === 'boolean') caps.gles2 = cObj['gles2'] as boolean;
        if (typeof cObj['python'] === 'boolean') caps.python = cObj['python'] as boolean;
        if (typeof cObj['webview'] === 'boolean') caps.webview = cObj['webview'] as boolean;
      }
      const parsedSupported: string[] | undefined = readStringArrayLower(doc['supportedGames']);
      if (parsedSupported !== undefined && parsedSupported.length > 0) {
        supported = parsedSupported;
      }
      const parsedExcluded: string[] | undefined = readStringArrayLower(doc['excludedGames']);
      if (parsedExcluded !== undefined) {
        excluded = parsedExcluded;
      }
      const parsedEngines: string[] | undefined = readStringArrayLower(doc['supportedEngines']);
      if (parsedEngines !== undefined && parsedEngines.length > 0) {
        supportedEngines = parsedEngines;
      }
    } catch (e) {
    }
  }
  return {
    runtimeKind: runtimeKind,
    entryLib: entryLib,
    displayName: displayName,
    shortLabel: shortLabel,
    description: description,
    monoEnabled: monoEnabled,
    supportedEngines: supportedEngines,
    engineMd5: engineMd5,
    version: version,
    builtAt: builtAt,
    capabilities: caps,
    supportedGames: supported,
    excludedGames: excluded
  };
}

export function checkRuntimeCompatibility(
  rt: RuntimeChannel | undefined,
  gameKind: GameEngineKind
): RuntimeCompatibility {
  if (rt === undefined || !rt.installed) {
    return { ok: false, level: 'error', reason: '运行时未安装，请先导入或安装运行时 ZIP' };
  }
  if (gameKind === 'sts2') {
    if (rt.excludedGames.indexOf('sts2') >= 0 || !rt.capabilities.dotnet) {
      return {
        ok: false,
        level: 'error',
        reason: '此游戏需要 .NET (CoreCLR) 运行时，当前运行时不支持 STS2 / C#'
      };
    }
    if (rt.supportedGames.indexOf('*') < 0 && rt.supportedGames.indexOf('sts2') < 0) {
      return {
        ok: false,
        level: 'error',
        reason: '运行时配置未声明支持 STS2'
      };
    }
    return { ok: true, level: 'ok', reason: '' };
  }
  if (gameKind === 'godot3') {
    const supportsG3: boolean = rt.runtimeKind === 'godot3' ||
      (rt.supportedEngines !== undefined && rt.supportedEngines.indexOf('godot3') >= 0);
    if (!supportsG3) {
      return {
        ok: false,
        level: 'error',
        reason: 'Godot 3 游戏需要 Godot 3 运行时，当前为 ' + channelShortLabel(rt.channel, rt)
      };
    }
    return { ok: true, level: 'ok', reason: '' };
  }
  if (gameKind === 'renpy') {
    const supportsRenpy: boolean = rt.runtimeKind === 'renpy' ||
      (rt.supportedEngines !== undefined && rt.supportedEngines.indexOf('renpy') >= 0);
    if (!supportsRenpy) {
      return {
        ok: false,
        level: 'error',
        reason: 'Ren\'Py 游戏需要 Ren\'Py 运行时'
      };
    }
    return { ok: true, level: 'ok', reason: '' };
  }
  if (gameKind === 'rpgmaker') {
    const supportsRpgMaker: boolean = rt.runtimeKind === 'rpgmaker' ||
      (rt.supportedEngines !== undefined && rt.supportedEngines.indexOf('rpgmaker') >= 0);
    if (!supportsRpgMaker) {
      return {
        ok: false,
        level: 'error',
        reason: 'RPG Maker 游戏需要 RPG Maker 运行时'
      };
    }
    return { ok: true, level: 'ok', reason: '' };
  }
  if (gameKind === 'godot4') {
    const supportsG4: boolean = rt.runtimeKind === 'godot4' ||
      (rt.supportedEngines !== undefined && rt.supportedEngines.indexOf('godot4') >= 0);
    if (!supportsG4) {
      return {
        ok: false,
        level: 'error',
        reason: 'Godot 4 游戏需要 Godot 4 运行时'
      };
    }
    if (!rt.capabilities.gdscript) {
      return { ok: false, level: 'error', reason: '当前运行时不支持 GDScript' };
    }
    return { ok: true, level: 'ok', reason: '' };
  }
  return { ok: true, level: 'ok', reason: '' };
}

export function findBestCompatibleRuntime(
  channels: RuntimeChannel[],
  gameKind: GameEngineKind
): RuntimeChannel | null {
  const compatible: RuntimeChannel[] = [];
  for (let i = 0; i < channels.length; i++) {
    const c: RuntimeChannel = channels[i];
    if (!c.installed) {
      continue;
    }
    const compat: RuntimeCompatibility = checkRuntimeCompatibility(c, gameKind);
    if (compat.level !== 'error') {
      compatible.push(c);
    }
  }
  if (compatible.length === 0) {
    return null;
  }
  if (gameKind === 'godot4') {
    for (let i = 0; i < compatible.length; i++) {
      if (compatible[i].channel === UNIVERSAL_CHANNEL) {
        return compatible[i];
      }
    }
    for (let i = 0; i < compatible.length; i++) {
      if (compatible[i].channel !== CORECLR_CHANNEL && compatible[i].runtimeKind === 'godot4') {
        return compatible[i];
      }
    }
    for (let i = 0; i < compatible.length; i++) {
      if (compatible[i].channel === CORECLR_CHANNEL) {
        return compatible[i];
      }
    }
  } else if (gameKind === 'sts2') {
    for (let i = 0; i < compatible.length; i++) {
      if (compatible[i].channel === CORECLR_CHANNEL) {
        return compatible[i];
      }
    }
  } else if (gameKind !== 'unknown') {
    for (let i = 0; i < compatible.length; i++) {
      if (compatible[i].runtimeKind === gameKind) {
        return compatible[i];
      }
    }
  }
  return compatible[0];
}

export function findStagedZipForChannel(ctx: common.Context | undefined, channel: string): string {
  const ch: string = channel.trim();
  if (ch.length === 0) {
    return '';
  }
  const fileName: string = 'hsl-runtime-' + ch + '.zip';
  for (let i = 0; i < STAGED_DOWNLOAD_ROOTS.length; i++) {
    const candidate: string = STAGED_DOWNLOAD_ROOTS[i] + '/' + ch + '/' + fileName;
    if (fileSize(candidate) > 0) {
      return candidate;
    }
  }
  if (ctx !== undefined) {
    const sandboxCandidate: string = zipRuntimeBaseDir(ctx) + '/staged/' + fileName;
    if (fileSize(sandboxCandidate) > 0) {
      return sandboxCandidate;
    }
  }
  return '';
}

function stagedZipExists(channel: string, ctx?: common.Context): boolean {
  return findStagedZipForChannel(ctx, channel).length > 0;
}

export function detectCoreclrRuntime(ctx?: common.Context): RuntimeChannel {
  const dir: string = zipRuntimeDir(ctx, CORECLR_CHANNEL);
  const ready: boolean = isZipRuntimeReady(ctx, CORECLR_CHANNEL);
  const info: ZipRuntimeReadyRecord = ready
    ? readZipRuntimeInfo(ctx, CORECLR_CHANNEL)
    : { channel: CORECLR_CHANNEL, version: '', sha256: '', installedAt: 0 };
  const meta: RuntimeMetaParsed = readRuntimeMeta(dir, CORECLR_CHANNEL);
  const resolvedVersion: string = ready
    ? (info.version.length > 0 ? info.version : (meta.version ?? '3.0-zip'))
    : '';
  return {
    channel: CORECLR_CHANNEL,
    label: meta.displayName ?? 'CoreCLR 运行时（ZIP）',
    detail: meta.description ??
      '内置加载 .NET 9 CoreCLR，支持全部原版与 C# DLL Mod（Harmony / BaseLib / RitsuLib）',
    installed: ready,
    isZipRuntime: true,
    runtimeDir: dir,
    versionName: resolvedVersion,
    installedAt: info.installedAt > 0 ? info.installedAt : (meta.builtAt ?? 0),
    sha256: info.sha256,
    capabilities: meta.capabilities,
    supportedGames: meta.supportedGames,
    excludedGames: meta.excludedGames,
    runtimeKind: meta.runtimeKind,
    entryLib: meta.entryLib,
    displayName: meta.displayName,
    shortLabel: meta.shortLabel,
    description: meta.description,
    monoEnabled: meta.monoEnabled,
    supportedEngines: meta.supportedEngines,
    engineMd5: meta.engineMd5,
    version: meta.version
  };
}

export function detectGenericRuntime(channel: string, ctx?: common.Context): RuntimeChannel {
  const ch: string = channel.length > 0 ? channel : CORECLR_CHANNEL;
  if (ch === CORECLR_CHANNEL) {
    return detectCoreclrRuntime(ctx);
  }
  const dir: string = zipRuntimeDir(ctx, ch);
  const unpacked: boolean = isZipRuntimeReady(ctx, ch);
  const staged: boolean = !unpacked && stagedZipExists(ch, ctx);
  const ready: boolean = unpacked || staged;
  const info: ZipRuntimeReadyRecord = unpacked
    ? readZipRuntimeInfo(ctx, ch)
    : { channel: ch, version: staged ? (ch + '-zip') : '', sha256: '', installedAt: 0 };
  const meta: RuntimeMetaParsed = readRuntimeMeta(dir, ch);
  const fallbackLabel: string = channelLabel(ch);
  const fallbackDetail: string = unpacked
    ? ('已导入的 ELF 兼容运行时（' + dir + '）')
    : ('已检测到待解包运行时包 hsl-runtime-' + ch + '.zip（启动时自动解包）');
  const resolvedVersion: string = ready
    ? (info.version.length > 0 ? info.version : (meta.version ?? ch))
    : '';
  return {
    channel: ch,
    label: meta.displayName ?? fallbackLabel,
    detail: meta.description ?? fallbackDetail,
    installed: ready,
    isZipRuntime: true,
    runtimeDir: dir,
    versionName: resolvedVersion,
    installedAt: info.installedAt > 0 ? info.installedAt : (meta.builtAt ?? 0),
    sha256: info.sha256,
    capabilities: meta.capabilities,
    supportedGames: meta.supportedGames,
    excludedGames: meta.excludedGames,
    runtimeKind: meta.runtimeKind,
    entryLib: meta.entryLib,
    displayName: meta.displayName,
    shortLabel: meta.shortLabel,
    description: meta.description,
    monoEnabled: meta.monoEnabled,
    supportedEngines: meta.supportedEngines,
    engineMd5: meta.engineMd5,
    version: meta.version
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
  for (let r = 0; r < STAGED_DOWNLOAD_ROOTS.length; r++) {
    try {
      const subs: string[] = fs.listFileSync(STAGED_DOWNLOAD_ROOTS[r]);
      for (let i = 0; i < subs.length; i++) {
        const ch: string = subs[i];
        if (ch.startsWith('.') || out.indexOf(ch) >= 0) {
          continue;
        }
        if (findStagedZipForChannel(ctx, ch).length > 0) {
          out.push(ch);
        }
      }
    } catch (e) {
    }
  }
  return out;
}

export function deleteRuntimeChannel(
  ctx: common.Context | undefined,
  channel: string,
  removeStagedZip: boolean = false
): boolean {
  const ch: string = channel.trim();
  if (ch.length === 0) {
    return false;
  }
  const dir: string = zipRuntimeDir(ctx, ch);
  removeTree(dir);
  if (removeStagedZip) {
    const fileName: string = 'hsl-runtime-' + ch + '.zip';
    for (let i = 0; i < STAGED_DOWNLOAD_ROOTS.length; i++) {
      const p: string = STAGED_DOWNLOAD_ROOTS[i] + '/' + ch + '/' + fileName;
      if (fileExists(p)) {
        removeTree(p);
      }
    }
    if (ctx !== undefined) {
      const sandboxStaged: string = zipRuntimeBaseDir(ctx) + '/staged/' + fileName;
      if (fileExists(sandboxStaged)) {
        removeTree(sandboxStaged);
      }
    }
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
  if (pref.length > 0 && (isZipRuntimeReady(ctx, pref) || stagedZipExists(pref, ctx))) {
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
  }
  const dir: string = zipRuntimeDir(ctx, CORECLR_CHANNEL);
  if (isZipRuntimeReady(ctx, CORECLR_CHANNEL) || stagedZipExists(CORECLR_CHANNEL, ctx)) {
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
    message: '尚未安装可用运行时，请导入运行时 .zip（含 runtime_manifest.json / entryLib）'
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
  const topEntry: string = readEntryLib(extractedDir);
  if (fileSize(extractedDir + '/' + topEntry) > 0) {
    return extractedDir;
  }
  try {
    const names: string[] = fs.listFileSync(extractedDir);
    for (let i = 0; i < names.length; i++) {
      const sub: string = extractedDir + '/' + names[i];
      if (isDirPath(sub)) {
        const subEntry: string = readEntryLib(sub);
        if (fileSize(sub + '/' + subEntry) > 0) {
          return sub;
        }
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
  const entryLib: string = readEntryLib(payloadRoot);
  if (fileSize(payloadRoot + '/' + entryLib) <= 0) {
    return {
      ok: false, channel: CORECLR_CHANNEL, versionName: '',
      installed: false, runtimeDir: '',
      message: '运行时包缺少 ' + entryLib
    };
  }

  const ch: string = readManifestChannel(payloadRoot, fallbackChannel);
  const meta: RuntimeMetaParsed = readRuntimeMeta(payloadRoot, ch);
  const label: string = meta.displayName ?? channelShortLabel(ch);
  const version: string = readManifestVersion(payloadRoot);
  const baseRoot: string = zipRuntimeBaseDir(ctx);
  ensureDir(baseRoot);
  const targetDir: string = zipRuntimeDir(ctx, ch);
  const backupDir: string = baseRoot + '/.' + ch + '-old-' + Date.now().toString(36);

  if (onStep !== undefined) {
    onStep('部署 ' + label + '…');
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
    onProgress({ phase: '运行时就绪', detail: label + '已安装', percent: 100 });
  }
  return {
    ok: true,
    channel: ch,
    versionName: version,
    installed: true,
    runtimeDir: targetDir,
    message: '已安装 ' + label + '（' + version + '）'
  };
}

/**
 * Installs a ZIP runtime (e.g. `hsl-runtime-coreclr.zip` or `hsl-runtime-universal.zip`)
 * directly into `<filesDir>/runtimes/<channel>`: decompresses via `@ohos.zlib` into a
 * staging dir, verifies the manifest's `entryLib` (default `libs/libgodot.so`) plus
 * optional SHA-256, atomically swaps into place, and writes `.ready`.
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
      return fail('压缩包缺少入口库（如 libs/libgodot.so）');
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
