import { common, abilityAccessCtrl, Permissions } from '@kit.AbilityKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { Environment, fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ProgressCallback, formatBytes, formatSpeed } from './Theme';

// One user-visible data root, following AMCL's GameStorage:
//   tablet/2in1: Environment.getUserDownloadDir() -> <Download>/HSL
//   phone / fallback: <filesDir>/HSL (sandbox), when public dir is unsupported or denied
//
// Everything the user manages by hand (game PCK, runtime packs, instances,
// mods) lives here; the shell never scatters data in per-HAP sandboxes.

const DOMAIN: number = 0x3303;
const TAG: string = 'HSLStorage';
export const DOWNLOAD_PERM: Permissions = 'ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY';
export const JIT_MEMORY_PERM: Permissions = 'ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY';

let ROOT: string = '';
let PUBLIC: boolean = false;
let HAS_PERMISSION: boolean = false;
let SANDBOX_FORCED: boolean = false;
let JIT_PERM_LOGGED: boolean = false;

export function supportsPublicDownloadStorage(): boolean {
  if (SANDBOX_FORCED) {
    return false;
  }
  if (deviceInfo.deviceType === 'phone') {
    return false;
  }
  if (!canIUse('SystemCapability.FileManagement.File.Environment.FolderObtain')) {
    return false;
  }
  return true;
}

export function getDeviceBadgeLabel(): string {
  const dt: string = deviceInfo.deviceType;
  if (dt === '2in1') {
    return 'HARMONY PC';
  }
  if (dt === 'tablet') {
    return 'HARMONY PAD';
  }
  if (dt === 'phone') {
    return 'HARMONY PHONE';
  }
  return 'HARMONYOS';
}

export function fallbackToSandboxStorage(ctx: common.UIAbilityContext, reason: string = ''): string {
  SANDBOX_FORCED = true;
  ROOT = ctx.filesDir + '/HSL';
  PUBLIC = false;
  HAS_PERMISSION = true;
  try {
    fs.mkdirSync(ROOT, true);
  } catch (e) {
  }
  hilog.warn(DOMAIN, TAG,
    'fallbackToSandboxStorage root=%{public}s device=%{public}s reason=%{public}s',
    ROOT, deviceInfo.deviceType, reason);
  return ROOT;
}

export function initStorage(ctx: common.UIAbilityContext): string {
  let dl: string = '';
  if (supportsPublicDownloadStorage()) {
    try {
      dl = Environment.getUserDownloadDir();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'getUserDownloadDir failed: %{public}s', JSON.stringify(e));
    }
  }
  if (dl.length > 0) {
    ROOT = dl + '/HSL';
    PUBLIC = true;
  } else {
    ROOT = ctx.filesDir + '/HSL';
    PUBLIC = false;
    HAS_PERMISSION = true;
  }
  const permOk: boolean = PUBLIC ? checkDownloadPermission(ctx) : true;
  if (permOk) {
    try {
      fs.mkdirSync(ROOT, true);
    } catch (e) {
    }
  }
  hilog.info(DOMAIN, TAG, 'root=%{public}s public=%{public}s perm=%{public}s device=%{public}s',
    ROOT, PUBLIC ? 'yes' : 'no', HAS_PERMISSION ? 'yes' : 'no', deviceInfo.deviceType);
  return ROOT;
}

export function storageRoot(): string {
  return ROOT;
}

export function isPublic(): boolean {
  return PUBLIC;
}

export function hasDownloadPermission(): boolean {
  return HAS_PERMISSION;
}

export function checkWritableCodeMemoryPermission(ctx: common.UIAbilityContext): boolean {
  let granted: boolean = false;
  try {
    const at = abilityAccessCtrl.createAtManager();
    const token: number = ctx.applicationInfo.accessTokenId;
    granted = at.checkAccessTokenSync(token, JIT_MEMORY_PERM) === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
  } catch (e) {
    granted = false;
  }
  if (!JIT_PERM_LOGGED) {
    JIT_PERM_LOGGED = true;
    hilog.info(DOMAIN, TAG, 'ALLOW_WRITABLE_CODE_MEMORY granted=%{public}s', granted ? 'yes' : 'no');
  }
  return granted;
}

export function setDownloadPermissionState(granted: boolean): void {
  HAS_PERMISSION = granted;
}

export function formatIoError(e: Object): string {
  const be = e as BusinessError;
  const codePart: string = typeof be.code === 'number' ? ('code=' + be.code.toString()) : '';
  let msgPart: string = typeof be.message === 'string' ? be.message : '';
  if (msgPart.length === 0 && e instanceof Error) {
    msgPart = e.message;
  }
  if (codePart.length > 0 && msgPart.length > 0) {
    return codePart + ' ' + msgPart;
  }
  if (codePart.length > 0) {
    return codePart;
  }
  if (msgPart.length > 0) {
    return msgPart;
  }
  try {
    return JSON.stringify(e);
  } catch (je) {
    return 'unknown error';
  }
}

export function checkDownloadPermission(ctx: common.UIAbilityContext): boolean {
  if (ROOT.length === 0) {
    initStorage(ctx);
    return HAS_PERMISSION;
  }
  if (!PUBLIC) {
    HAS_PERMISSION = true;
    return true;
  }
  try {
    const at = abilityAccessCtrl.createAtManager();
    const token = ctx.applicationInfo.accessTokenId;
    const status = at.checkAccessTokenSync(token, DOWNLOAD_PERM);
    HAS_PERMISSION = (status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED);
    return HAS_PERMISSION;
  } catch (e) {
    HAS_PERMISSION = false;
    return false;
  }
}

export async function requestDownloadPermission(ctx: common.UIAbilityContext): Promise<boolean> {
  if (ROOT.length === 0) {
    initStorage(ctx);
  }
  if (!PUBLIC) {
    HAS_PERMISSION = true;
    AppStorage.setOrCreate<boolean>('hslDownloadPermGranted', true);
    return true;
  }
  try {
    const at = abilityAccessCtrl.createAtManager();
    const token = ctx.applicationInfo.accessTokenId;
    const status = at.checkAccessTokenSync(token, DOWNLOAD_PERM);
    if (status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
      HAS_PERMISSION = true;
      return true;
    }
    hilog.info(DOMAIN, TAG, 'READ_WRITE_DOWNLOAD_DIRECTORY not granted yet, asking');
    const res = await at.requestPermissionsFromUser(ctx, [DOWNLOAD_PERM]);
    let ok = res.authResults.length > 0 && res.authResults[0] === 0;
    hilog.info(DOMAIN, TAG, 'READ_WRITE_DOWNLOAD_DIRECTORY granted=%{public}s', ok ? 'yes' : 'no');
    if (!ok) {
      // A second refusal is permanent on OHOS: the dialog will not show again,
      // so send the user to the per-app permission page instead of silently
      // ending up with an empty game list.
      try {
        const setting = await at.requestPermissionOnSetting(ctx, [DOWNLOAD_PERM]);
        ok = setting.length > 0 && setting[0] === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
        hilog.info(DOMAIN, TAG, 'READ_WRITE_DOWNLOAD_DIRECTORY granted=%{public}s (settings)', ok ? 'yes' : 'no');
      } catch (e) {
        const se = e as BusinessError;
        hilog.error(DOMAIN, TAG, 'requestPermissionOnSetting failed: %{public}s', JSON.stringify(e));
        if (se.code === 12100001 || se.code === 801) {
          fallbackToSandboxStorage(ctx, 'requestPermissionOnSetting code=' + se.code.toString());
          AppStorage.setOrCreate<boolean>('hslDownloadPermGranted', true);
          return true;
        }
      }
    }
    HAS_PERMISSION = ok;
    AppStorage.setOrCreate<boolean>('hslDownloadPermGranted', ok);
    return ok;
  } catch (e) {
    const be = e as BusinessError;
    hilog.error(DOMAIN, TAG, 'permission request failed: %{public}s', JSON.stringify(e));
    if (be.code === 12100001 || be.code === 801) {
      fallbackToSandboxStorage(ctx, 'requestPermissionsFromUser code=' + be.code.toString());
      AppStorage.setOrCreate<boolean>('hslDownloadPermGranted', true);
      return true;
    }
    HAS_PERMISSION = false;
    return false;
  }
}

// Legacy zip-pack channel only: the packed engine read a sandbox copy of the
// pack. The standalone runtime apps read the public Download/HSL pack in place,
// so this cache is kept solely for the old `GAME_CACHE` fallback path.
//
// There is deliberately no mods mirror here anymore: the runtime receives
// `<instance>/mods` as a Want parameter and reads Download/HSL directly, so
// copying mods into the sandbox only created a second, stale source of truth.
export const GAME_CACHE_DIR: string = '/data/storage/el2/base/files/games/dev';
export const GAME_CACHE: string = GAME_CACHE_DIR + '/game.pck';
const GAME_CACHE_MARKER: string = GAME_CACHE_DIR + '/.version';

export interface CacheStatus {
  exists: boolean;
  size: number;
  path: string;
  versionId: string;
}

function readMarker(): string {
  try {
    return fs.readTextSync(GAME_CACHE_MARKER).trim();
  } catch (e) {
    return '';
  }
}

function writeMarker(value: string): void {
  try {
    fs.mkdirSync(GAME_CACHE_DIR, true);
    const f = fs.openSync(GAME_CACHE_MARKER,
      fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, value);
    } finally {
      fs.closeSync(f.fd);
    }
  } catch (e) {
  }
}

export function getCacheStatus(): CacheStatus {
  let exists: boolean = false;
  let size: number = 0;
  try {
    size = fs.statSync(GAME_CACHE).size;
    exists = size > 0;
  } catch (e) {
  }
  const marker: string = readMarker();
  const sep: number = marker.indexOf(':');
  const vid: string = sep >= 0 ? marker.substring(0, sep) : '';
  return {
    exists: exists,
    size: size,
    path: GAME_CACHE,
    versionId: vid
  };
}

export function clearGameCache(): boolean {
  let removed: boolean = false;
  try {
    fs.unlinkSync(GAME_CACHE);
    removed = true;
  } catch (e) {
  }
  try {
    fs.unlinkSync(GAME_CACHE_MARKER);
  } catch (e) {
  }
  return removed;
}

export function isCacheSyncedFor(srcPck: string, versionId: string): boolean {
  if (srcPck.length === 0) {
    return false;
  }
  try {
    const sSize: number = fs.statSync(srcPck).size;
    const cSize: number = fs.statSync(GAME_CACHE).size;
    if (sSize <= 0 || cSize !== sSize) {
      return false;
    }
    const marker: string = readMarker();
    if (marker.length === 0) {
      // Legacy cache created without marker: treat matching size as valid when
      // versionId is 'dev' or unspecified, otherwise verify marker matches.
      return versionId === 'dev' || versionId.length === 0;
    }
    return marker === (versionId + ':' + sSize.toString());
  } catch (e) {
    return false;
  }
}

// Streams a file in 4 MiB async chunks so large PCK copies report smooth
// progress and speed instead of blocking without feedback. Accepts either a
// filesystem path or a file:// URI (e.g. from drag-and-drop / DocumentPicker).
//
// `knownSize` lets the caller supply the size when ArkTS cannot see it - a
// >= 1 GiB pack inside the public Download mount makes fs.statSync() fail, but
// the copy itself streams fine; without it the progress bar just stays
// indeterminate.
export async function copyFileWithProgress(
  srcPathOrUri: string,
  dstPath: string,
  phase: string,
  onProgress?: ProgressCallback,
  knownSize?: number
): Promise<number> {
  let srcFile: fs.File;
  try {
    srcFile = fs.openSync(srcPathOrUri, fs.OpenMode.READ_ONLY);
  } catch (e) {
    const errDesc: string = formatIoError(e as Object);
    hilog.error(DOMAIN, TAG, 'cannot open source %{public}s: %{public}s', srcPathOrUri, errDesc);
    throw new Error('无法读取源文件 (' + errDesc + ')');
  }
  let totalSize: number = 0;
  try {
    const fst = fs.statSync(srcFile.fd);
    if (fst.size > 0) {
      totalSize = fst.size;
    }
  } catch (e) {
  }
  if (totalSize <= 0) {
    try {
      totalSize = fs.statSync(srcPathOrUri).size;
    } catch (e2) {
      totalSize = 0;
    }
  }
  if (totalSize <= 0) {
    try {
      const endPos: number = fs.lseek(srcFile.fd, 0, fs.WhenceType.SEEK_END);
      if (endPos > 0) {
        totalSize = endPos;
      }
      fs.lseek(srcFile.fd, 0, fs.WhenceType.SEEK_SET);
    } catch (e3) {
    }
  }
  if (totalSize <= 0 && knownSize !== undefined && knownSize > 0) {
    totalSize = knownSize;
  }
  // Destination parents (Download/HSL/games/<id>) must exist before openSync.
  const slash: number = dstPath.lastIndexOf('/');
  if (slash > 0) {
    try {
      fs.mkdirSync(dstPath.substring(0, slash), true);
    } catch (e) {
    }
  }
  let dstFile: fs.File;
  try {
    dstFile = fs.openSync(dstPath, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  } catch (e) {
    try { fs.closeSync(srcFile.fd); } catch (ce) { }
    const errDesc: string = formatIoError(e as Object);
    hilog.error(DOMAIN, TAG, 'cannot create %{public}s: %{public}s', dstPath, errDesc);
    throw new Error('无法写入目标文件 (' + errDesc + ')');
  }
  const chunkSize: number = 4 * 1024 * 1024;
  const buf: ArrayBuffer = new ArrayBuffer(chunkSize);
  let copied: number = 0;
  const startMs: number = Date.now();
  let lastEmitMs: number = 0;
  try {
    try {
      fs.lseek(srcFile.fd, 0, fs.WhenceType.SEEK_SET);
    } catch (se) {
    }
    if (onProgress !== undefined) {
      onProgress({
        phase: phase,
        detail: totalSize > 0 ? ('0 MB / ' + formatBytes(totalSize)) : '准备复制…',
        percent: totalSize > 0 ? 0 : -1
      });
    }
    while (true) {
      const n: number = await fs.read(srcFile.fd, buf, { length: chunkSize });
      if (n <= 0) {
        break;
      }
      let writtenInChunk: number = 0;
      while (writtenInChunk < n) {
        const sliceBuf: ArrayBuffer = writtenInChunk === 0
          ? buf
          : buf.slice(writtenInChunk, n);
        const w: number = await fs.write(dstFile.fd, sliceBuf, { length: n - writtenInChunk });
        if (w <= 0) {
          throw new Error('short write w=' + w.toString() + ' at offset ' + (copied + writtenInChunk).toString());
        }
        writtenInChunk += w;
      }
      copied += n;
      const now: number = Date.now();
      if (onProgress !== undefined && (now - lastEmitMs >= 100 || (totalSize > 0 && copied >= totalSize))) {
        lastEmitMs = now;
        const elapsedSec: number = Math.max(0.05, (now - startMs) / 1000);
        const spd: string = formatSpeed(copied / elapsedSec);
        const pct: number = totalSize > 0 ? Math.min(100, Math.round((copied / totalSize) * 100)) : -1;
        const detail: string = totalSize > 0
          ? (formatBytes(copied) + ' / ' + formatBytes(totalSize) + (spd.length > 0 ? (' · ' + spd) : ''))
          : (formatBytes(copied) + (spd.length > 0 ? (' · ' + spd) : ''));
        onProgress({ phase: phase, detail: detail, percent: pct });
      }
    }
    await fs.fsync(dstFile.fd);
  } catch (e) {
    const errDesc: string = formatIoError(e as Object);
    hilog.error(DOMAIN, TAG,
      'copyFileWithProgress failed src=%{public}s dst=%{public}s copied=%{public}d total=%{public}d err=%{public}s',
      srcPathOrUri, dstPath, copied, totalSize, errDesc);
    throw new Error('复制中断 (' + formatBytes(copied) +
      (totalSize > 0 ? (' / ' + formatBytes(totalSize)) : '') + '): ' + errDesc);
  } finally {
    try { fs.closeSync(srcFile.fd); } catch (e) { }
    try { fs.closeSync(dstFile.fd); } catch (e) { }
  }
  if (totalSize > 0 && copied !== totalSize) {
    hilog.error(DOMAIN, TAG,
      'copyFileWithProgress size mismatch src=%{public}s dst=%{public}s copied=%{public}d expected=%{public}d',
      srcPathOrUri, dstPath, copied, totalSize);
    throw new Error('文件复制不完整 (' + copied.toString() + ' / ' + totalSize.toString() + ' B)');
  }
  return copied;
}

export async function ensureGameCacheFor(srcPck: string, versionId: string,
  onStep?: (msg: string) => void, onProgress?: ProgressCallback): Promise<boolean> {
  try {
    if (srcPck.length === 0) {
      return false;
    }
    const sSize: number = fs.statSync(srcPck).size;
    if (sSize <= 0) {
      return false;
    }
    if (srcPck === GAME_CACHE) {
      writeMarker(versionId + ':' + sSize.toString());
      return true;
    }
    if (isCacheSyncedFor(srcPck, versionId)) {
      hilog.info(DOMAIN, TAG, 'cache hit for %{public}s', versionId);
      return true;
    }
    try {
      fs.mkdirSync(GAME_CACHE_DIR, true);
    } catch (e) {
    }
    if (onStep !== undefined) {
      onStep('同步运行缓存 ' + formatBytes(sSize) + '…');
    }
    hilog.info(DOMAIN, TAG, 'caching %{public}s (%{public}d bytes) -> %{public}s',
      srcPck, sSize, GAME_CACHE);
    const copied: number = await copyFileWithProgress(srcPck, GAME_CACHE, '同步运行缓存', onProgress);
    if (copied !== sSize) {
      hilog.error(DOMAIN, TAG, 'cache size mismatch: %{public}d != %{public}d', copied, sSize);
      return false;
    }
    writeMarker(versionId + ':' + sSize.toString());
    hilog.info(DOMAIN, TAG, 'cache done');
    return true;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'cache failed: %{public}s', JSON.stringify(e));
    return false;
  }
}

export async function ensureGameCache(): Promise<boolean> {
  try {
    const candidates: string[] = [
      storageRoot() + '/games/dev/game.pck',
      storageRoot() + '/active/game.pck'
    ];
    let src: string = '';
    for (let i = 0; i < candidates.length; i++) {
      try {
        if (fs.statSync(candidates[i]).size > 0) {
          src = candidates[i];
          break;
        }
      } catch (e) {
      }
    }
    if (src.length === 0) {
      return false;
    }
    return await ensureGameCacheFor(src, 'dev');
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'cache failed: %{public}s', JSON.stringify(e));
    return false;
  }
}
