import { common, abilityAccessCtrl, Permissions } from '@kit.AbilityKit';
import { Environment, fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ProgressCallback, formatBytes, formatSpeed } from './Theme';

// One user-visible data root, following AMCL's GameStorage:
//   tablet/2in1: Environment.getUserDownloadDir() -> <Download>/HSL
//   fallback   : <filesDir>/HSL (sandbox), only when the public dir is denied
//
// Everything the user manages by hand (game PCK, runtime packs, instances,
// mods) lives here; the shell never scatters data in per-HAP sandboxes.

const DOMAIN: number = 0x3303;
const TAG: string = 'HSLStorage';
export const DOWNLOAD_PERM: Permissions = 'ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY';

let ROOT: string = '';
let PUBLIC: boolean = false;
let HAS_PERMISSION: boolean = false;

export function initStorage(ctx: common.UIAbilityContext): string {
  let dl: string = '';
  try {
    dl = Environment.getUserDownloadDir();
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'getUserDownloadDir failed: %{public}s', JSON.stringify(e));
  }
  if (dl.length > 0) {
    ROOT = dl + '/HSL';
    PUBLIC = true;
  } else {
    ROOT = ctx.filesDir + '/HSL';
    PUBLIC = false;
  }
  try {
    fs.mkdirSync(ROOT, true);
  } catch (e) {
  }
  hilog.info(DOMAIN, TAG, 'root=%{public}s public=%{public}s', ROOT, PUBLIC ? 'yes' : 'no');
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

export function checkDownloadPermission(ctx: common.UIAbilityContext): boolean {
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
  try {
    const at = abilityAccessCtrl.createAtManager();
    const token = ctx.applicationInfo.accessTokenId;
    const status = at.checkAccessTokenSync(token, DOWNLOAD_PERM);
    if (status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
      HAS_PERMISSION = true;
      return true;
    }
    const res = await at.requestPermissionsFromUser(ctx, [DOWNLOAD_PERM]);
    const ok = res.authResults.length > 0 && res.authResults[0] === 0;
    HAS_PERMISSION = ok;
    hilog.info(DOMAIN, TAG, 'READ_WRITE_DOWNLOAD_DIRECTORY granted=%{public}s', ok ? 'yes' : 'no');
    return ok;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'permission request failed: %{public}s', JSON.stringify(e));
    HAS_PERMISSION = false;
    return false;
  }
}

// The :game process can open /data/storage/el2/base/files but not the public
// Download mount, so the shell keeps a cached copy there for the engine. The
// canonical user file stays in Download/HSL.
export const GAME_CACHE_DIR: string = '/data/storage/el2/base/files/games/dev';
export const GAME_CACHE: string = GAME_CACHE_DIR + '/game.pck';
const GAME_CACHE_MARKER: string = GAME_CACHE_DIR + '/.version';

// The engine mounts <main pack dir>/mods/*.pck; the :game process can read the
// app-level sandbox but not the public Download mount, so mirror the selected
// instance's mods next to the cached PCK.
export const MODS_CACHE: string = '/data/storage/el2/base/files/mods';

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
export async function copyFileWithProgress(
  srcPathOrUri: string,
  dstPath: string,
  phase: string,
  onProgress?: ProgressCallback
): Promise<number> {
  const srcFile: fs.File = fs.openSync(srcPathOrUri, fs.OpenMode.READ_ONLY);
  let totalSize: number = 0;
  try {
    totalSize = fs.statSync(srcFile.fd).size;
  } catch (e) {
    try {
      totalSize = fs.statSync(srcPathOrUri).size;
    } catch (e2) {
      totalSize = 0;
    }
  }
  const dstFile: fs.File = fs.openSync(dstPath,
    fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  const chunkSize: number = 4 * 1024 * 1024;
  const buf: ArrayBuffer = new ArrayBuffer(chunkSize);
  let copied: number = 0;
  const startMs: number = Date.now();
  let lastEmitMs: number = 0;
  try {
    if (onProgress !== undefined) {
      onProgress({
        phase: phase,
        detail: totalSize > 0 ? ('0 MB / ' + formatBytes(totalSize)) : '准备复制…',
        percent: totalSize > 0 ? 0 : -1
      });
    }
    while (true) {
      const n: number = await fs.read(srcFile.fd, buf, { offset: copied, length: chunkSize });
      if (n <= 0) {
        break;
      }
      await fs.write(dstFile.fd, buf, { offset: copied, length: n });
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
  } finally {
    try { fs.closeSync(srcFile.fd); } catch (e) { }
    try { fs.closeSync(dstFile.fd); } catch (e) { }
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

export function publishMods(instanceId: string, enabledMods?: string[]): number {
  const flatSrc: string = storageRoot() + '/mods';
  const legacySrc: string = storageRoot() + '/instances/' + instanceId + '/mods';
  let src: string = flatSrc;
  try {
    if (fs.listFileSync(flatSrc).length === 0 && fs.listFileSync(legacySrc).length > 0) {
      src = legacySrc;
    }
  } catch (e) {
    src = flatSrc;
  }
  try {
    fs.mkdirSync(MODS_CACHE, true);
  } catch (e) {
  }
  try {
    const stale: string[] = fs.listFileSync(MODS_CACHE);
    for (let i = 0; i < stale.length; i++) {
      try {
        fs.unlinkSync(MODS_CACHE + '/' + stale[i]);
      } catch (e) {
      }
    }
  } catch (e) {
  }

  let allowAll: boolean = enabledMods === undefined;
  const allowed: string[] = [];
  if (enabledMods !== undefined) {
    for (let i = 0; i < enabledMods.length; i++) {
      const m: string = enabledMods[i];
      if (!allowed.includes(m)) {
        allowed.push(m);
      }
      if (m.endsWith('.pck')) {
        const sidecar: string = m.substring(0, m.length - 4) + '.json';
        if (!allowed.includes(sidecar)) {
          allowed.push(sidecar);
        }
      }
    }
  }

  let n: number = 0;
  try {
    const names: string[] = fs.listFileSync(src);
    for (let i = 0; i < names.length; i++) {
      const name: string = names[i];
      if (!name.endsWith('.pck') && !name.endsWith('.json')) {
        continue;
      }
      if (!allowAll && !allowed.includes(name)) {
        continue;
      }
      fs.copyFileSync(src + '/' + name, MODS_CACHE + '/' + name);
      n++;
    }
  } catch (e) {
  }
  hilog.info(DOMAIN, TAG, 'mods mirrored: %{public}d from %{public}s', n, src);
  return n;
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
