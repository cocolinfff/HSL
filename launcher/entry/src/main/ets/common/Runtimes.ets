/**
 * Runtime channels.
 *
 * Under plan 2 every runtime is a separate app bundle (the engine lives in that
 * app and is loaded by the system linker). The launcher therefore does not load
 * an engine itself: it only reports which runtime apps are present, lets the
 * user pick one, and accepts an install package (.hap, or a .zip containing one).
 *
 * Note on installing: a normal (non-system) app is not allowed to install
 * bundles on OpenHarmony, so `importRuntimePackage()` does everything it can
 * locally -- validate the HAP, unpack it, drop it in a shared folder -- and the
 * caller shows the remaining step to the user.
 */
import { bundleManager, common } from '@kit.AbilityKit';
import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { zlib } from '@kit.BasicServicesKit';
import { sharedRoot } from './Store';

export interface RuntimeChannel {
  channel: string;   // 'aot' | 'coreclr' | 'beta'
  bundle: string;
  label: string;
  detail: string;
  installed: boolean;
  // A HAP can be downloaded/imported long before the user installs it through
  // HoKit: `downloaded` is "a package is staged on disk", `installed` is "the OS
  // actually reports this bundle". Never conflate the two.
  downloaded: boolean;
  versionName: string;
  versionCode: number;
  hapPath: string;   // last imported package, if any
}

export interface RuntimeImportResult {
  ok: boolean;
  channel: string;
  bundle: string;
  versionName: string;
  hapPath: string;
  installed: boolean;
  message: string;
}

const LAUNCHER_BUNDLE: string = 'com.sts2ohos.hsl';

// Two shipping channels (+ one legacy alias). The labels and capability notes
// are user-visible, so they say what actually differs: only CoreCLR can load
// C# DLL mods (Harmony/BaseLib/RitsuLib), AOT is the stable resource-mod channel.
const DESCRIPTORS: string[][] = [
  ['aot', 'aot', '稳定版（AOT）',
    '内置 NativeAOT 运行时，启动快、只支持资源类 Mod（.pck），不支持 C# DLL Mod'],
  ['coreclr', 'coreclr', '测试版（CoreCLR / DLL Mod）',
    '完整 .NET 9 CoreCLR，支持 C# DLL Mod：Harmony / BaseLib / RitsuLib / 随机数预测等'],
  ['beta', 'beta', '测试版（旧 beta 通道）',
    '预发布 AOT 引擎，功能最新但可能不稳定；不支持 DLL Mod']
];

export function runtimesRoot(): string {
  return sharedRoot() + '/runtimes';
}

export function packagesDir(): string {
  return runtimesRoot() + '/packages';
}

export function channelBundle(channel: string): string {
  return LAUNCHER_BUNDLE + '.runtime.' + channel;
}

// Only the CoreCLR channel hosts a managed runtime, so DLL/Harmony mods load
// there. Used by the launcher to warn before launching AOT with DLL mods on.
export function channelSupportsDll(channel: string): boolean {
  return channel === 'coreclr';
}

export function channelLabel(channel: string): string {
  for (const d of DESCRIPTORS) {
    if (d[0] === channel) {
      return d[2];
    }
  }
  return channel;
}

export function runtimeChannels(): RuntimeChannel[] {
  const out: RuntimeChannel[] = [];
  for (const d of DESCRIPTORS) {
    out.push({
      channel: d[0],
      bundle: channelBundle(d[0]),
      label: d[2],
      detail: d[3],
      installed: false,
      downloaded: false,
      versionName: '',
      versionCode: 0,
      hapPath: ''
    });
  }
  return out;
}

export function findChannel(channel: string): RuntimeChannel | undefined {
  for (const c of runtimeChannels()) {
    if (c.channel === channel) {
      return c;
    }
  }
  return undefined;
}

/** Fills in install state for one channel. Never throws. */
export function detectChannel(ch: RuntimeChannel): void {
  try {
    const info = bundleManager.getBundleInfoSync(ch.bundle,
      bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
    ch.installed = true;
    ch.versionName = info.versionName;
    ch.versionCode = info.versionCode;
    return;
  } catch (e) {
    ch.installed = false;
  }
  // `getBundleInfoSync()` can be refused for non-system apps on some builds, so
  // fall back to the record we only ever write after the OS probe succeeded
  // (installed.json). Older builds wrote it on download as well, which produced
  // false "已安装" badges - see importRuntimePackage() for the repair.
  try {
    const meta = stripBom(fs.readTextSync(runtimesRoot() + '/' + ch.channel + '/installed.json'));
    const parsed = JSON.parse(meta) as RuntimeRecord;
    if (parsed.versionName !== undefined && parsed.versionName.length > 0) {
      ch.installed = true;
      ch.versionName = parsed.versionName;
      ch.versionCode = parsed.versionCode;
    }
  } catch (e) {
    // nothing recorded
  }
}

export function detectAll(): RuntimeChannel[] {
  const list: RuntimeChannel[] = runtimeChannels();
  for (const ch of list) {
    ch.hapPath = findPackage(ch.channel);
    ch.downloaded = ch.hapPath.length > 0;
    detectChannel(ch);
  }
  return list;
}

function findPackage(channel: string): string {
  const dir: string = packagesDir() + '/' + channel;
  try {
    const names = fs.listFileSync(dir);
    for (const n of names) {
      if (n.endsWith('.hap')) {
        return dir + '/' + n;
      }
    }
  } catch (e) {
    // no package yet
  }
  return '';
}

/**
 * Record that a channel really is installed.
 *
 * `bundleManager.getBundleInfoSync(otherBundle)` needs a system permission and
 * fails with `8521226` on a normal (non `-g`) install, so the OS probe can never
 * confirm a runtime HAP by itself. A successful `startAbility()` into that bundle
 * is the strongest signal available, and the Launcher calls this right after it.
 * Falls back to `downloaded.json` (or a minimal record) so the badge survives
 * app restarts. Never throws.
 */
export function markChannelInstalled(channel: string): void {
  if (channel.length === 0) {
    return;
  }
  try {
    const dir: string = runtimesRoot() + '/' + channel;
    ensureDir(dir);
    const record: RuntimeRecord = {
      bundle: channelBundle(channel),
      versionName: '已安装',
      versionCode: 1,
      hapPath: findPackage(channel)
    };
    try {
      const raw: string = stripBom(fs.readTextSync(dir + '/downloaded.json'));
      const parsed = JSON.parse(raw) as RuntimeRecord;
      if (parsed.bundle !== undefined && parsed.bundle.length > 0) {
        record.bundle = parsed.bundle;
      }
      if (parsed.versionName !== undefined && parsed.versionName.length > 0) {
        record.versionName = parsed.versionName;
      }
      if (typeof parsed.versionCode === 'number' && parsed.versionCode > 0) {
        record.versionCode = parsed.versionCode;
      }
      if (parsed.hapPath !== undefined && parsed.hapPath.length > 0) {
        record.hapPath = parsed.hapPath;
      }
    } catch (e) {
      // no download record yet: the minimal record is enough
    }
    writeRecord(dir + '/installed.json', record);
  } catch (e) {
    // best effort only - the UI must never break because of this
  }
}

function writeRecord(path: string, record: RuntimeRecord): void {
  const w = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(w.fd, JSON.stringify(record));
  } finally {
    fs.closeSync(w);
  }
}

function ensureDir(path: string): void {
  try {
    fs.mkdirSync(path, true);
  } catch (e) {
    // already exists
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
      // The picker URI carries the temporary read grant; the plain path only
      // works for locations the app can already read (Download/HSL, sandbox).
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

// zlib.decompressFile() is async: awaiting it is mandatory, otherwise the
// caller reads a half-extracted directory (a 62 MB zip looked "empty").
async function unzip(zipPath: string, outDir: string): Promise<void> {
  ensureDir(outDir);
  await zlib.decompressFile(zipPath, outDir);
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

interface RuntimeRecord {
  bundle: string;
  versionName: string;
  versionCode: number;
  hapPath: string;
}

interface HapMeta {
  bundle: string;
  versionName: string;
  versionCode: number;
}

/** Reads app.bundleName/versionCode/versionName out of a HAP's module.json. */
async function readHapMeta(hapPath: string, workDir: string): Promise<HapMeta> {
  const meta: HapMeta = { bundle: '', versionName: '', versionCode: 0 };
  const unpacked: string = workDir + '/unpacked';
  try {
    await unzip(hapPath, unpacked);
  } catch (e) {
    return meta;
  }
  const raw: string = readText(unpacked + '/module.json');
  if (raw.length === 0) {
    return meta;
  }
  try {
    const doc = JSON.parse(raw) as Record<string, Object>;
    const app = doc['app'] as Record<string, Object> | undefined;
    if (app !== undefined) {
      const b = app['bundleName'];
      if (typeof b === 'string') {
        meta.bundle = b;
      }
      const vc = app['versionCode'];
      if (typeof vc === 'number') {
        meta.versionCode = vc;
      }
      const vn = app['versionName'];
      if (typeof vn === 'string') {
        meta.versionName = vn;
      }
    }
  } catch (e) {
    // unparsable metadata
  }
  return meta;
}

/**
 * Accepts a runtime install package: a `.hap`, or a `.zip` that contains one.
 * The package is validated, unpacked and stored under
 * `<shared>/HSL/runtimes/packages/<channel>/`.
 */
export async function importRuntimePackage(uri: string, fileName: string,
  onStep?: (msg: string) => void): Promise<RuntimeImportResult> {
  const fail = (msg: string): RuntimeImportResult => {
    return {
      ok: false, channel: '', bundle: '', versionName: '', hapPath: '',
      installed: false, message: msg
    };
  };
  const work: string = runtimesRoot() + '/import-tmp';
  ensureDir(work);
  const lower: string = fileName.toLowerCase();
  if (!lower.endsWith('.hap') && !lower.endsWith('.zip')) {
    return fail('只支持 .hap 或含 .hap 的 .zip');
  }
  if (onStep !== undefined) {
    onStep('读取安装包…');
  }
  const staged: string = work + '/' + fileName;
  let pathForm: string = uri;
  if (uri.startsWith('file://')) {
    try {
      pathForm = new fileUri.FileUri(uri).path;
    } catch (e) {
      pathForm = uri;
    }
  }
  try {
    copyFile(uri, staged, pathForm);
  } catch (e) {
    return fail('复制安装包失败');
  }

  let hapPath: string = staged;
  if (lower.endsWith('.zip')) {
    if (onStep !== undefined) {
      onStep('解压 zip…');
    }
    const out: string = work + '/zip';
    try {
      await unzip(staged, out);
    } catch (e) {
      return fail('解压 zip 失败');
    }
    hapPath = '';
    try {
      const names = fs.listFileSync(out);
      for (const n of names) {
        if (n.toLowerCase().endsWith('.hap')) {
          hapPath = out + '/' + n;
          break;
        }
      }
    } catch (e) {
      return fail('zip 内没有 .hap');
    }
    if (hapPath.length === 0) {
      return fail('zip 内没有 .hap');
    }
  }

  if (onStep !== undefined) {
    onStep('校验安装包…');
  }
  const meta: HapMeta = await readHapMeta(hapPath, work);
  if (meta.bundle.length === 0) {
    return fail('安装包缺少 module.json（不是有效的 HAP）');
  }
  if (!meta.bundle.startsWith(LAUNCHER_BUNDLE + '.runtime.')) {
    return fail('这不是 HSL 运行时安装包（' + meta.bundle + '）');
  }
  const channel: string = meta.bundle.substring((LAUNCHER_BUNDLE + '.runtime.').length);
  const targetDir: string = packagesDir() + '/' + channel;
  ensureDir(targetDir);
  const target: string = targetDir + '/' + fileName.replace(/\.zip$/i, '.hap');
  try {
    copyFile(hapPath, target);
  } catch (e) {
    return fail('保存安装包失败');
  }

  const ch = findChannel(channel);
  let installed: boolean = false;
  if (ch !== undefined) {
    detectChannel(ch);
    installed = ch.installed;
    const record: RuntimeRecord = {
      bundle: meta.bundle,
      versionName: meta.versionName,
      versionCode: meta.versionCode,
      hapPath: target
    };
    const channelDir: string = runtimesRoot() + '/' + channel;
    const installedPath: string = channelDir + '/installed.json';
    const downloadedPath: string = channelDir + '/downloaded.json';
    try {
      ensureDir(channelDir);
      // A staged package is never an installation: only record installed.json
      // once the OS reports the bundle, otherwise the UI (and detectChannel's
      // fallback) would claim "已安装" for a HAP that still needs HoKit signing.
      writeRecord(downloadedPath, record);
      if (installed) {
        writeRecord(installedPath, record);
      } else {
        // Repair the false positive left behind by older builds (unlink only
        // succeeds when the file exists).
        try {
          fs.unlinkSync(installedPath);
        } catch (e) {
        }
      }
    } catch (e) {
      // best effort
    }
  }

  try {
    fs.rmdirSync(work);
  } catch (e) {
    // ignore
  }

  if (installed) {
    return {
      ok: true, channel, bundle: meta.bundle, versionName: meta.versionName,
      hapPath: target, installed: true,
      message: '已安装 ' + meta.versionName + '（' + channel + '）'
    };
  }
  return {
    ok: true, channel, bundle: meta.bundle, versionName: meta.versionName,
    hapPath: target, installed: false,
    message: '安装包已就绪：' + target
  };
}
