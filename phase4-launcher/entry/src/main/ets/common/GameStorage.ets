import { common, abilityAccessCtrl, Permissions } from '@kit.AbilityKit';
import { Environment, fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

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

export async function requestDownloadPermission(ctx: common.UIAbilityContext): Promise<boolean> {
  try {
    const at = abilityAccessCtrl.createAtManager();
    const token = ctx.applicationInfo.accessTokenId;
    const status = at.checkAccessTokenSync(token, DOWNLOAD_PERM);
    if (status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
      return true;
    }
    const res = await at.requestPermissionsFromUser(ctx, [DOWNLOAD_PERM]);
    const ok = res.authResults.length > 0 && res.authResults[0] === 0;
    hilog.info(DOMAIN, TAG, 'READ_WRITE_DOWNLOAD_DIRECTORY granted=%{public}s', ok ? 'yes' : 'no');
    return ok;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'permission request failed: %{public}s', JSON.stringify(e));
    return false;
  }
}


// The :game process can open /data/storage/el2/base/files but not the public
// Download mount, so the shell keeps a cached copy there for the engine. The
// canonical user file stays in Download/HSL.
export const GAME_CACHE: string = '/data/storage/el2/base/files/games/dev/game.pck';
// The engine mounts <main pack dir>/mods/*.pck; the :game process can read the
// app-level sandbox but not the public Download mount, so mirror the selected
// instance's mods next to the cached PCK.
export const MODS_CACHE: string = '/data/storage/el2/base/files/mods';

export function publishMods(instanceId: string): number {
  const src: string = storageRoot() + '/instances/' + instanceId + '/mods';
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
  let n: number = 0;
  try {
    const names: string[] = fs.listFileSync(src);
    for (let i = 0; i < names.length; i++) {
      const name: string = names[i];
      if (!name.endsWith('.pck') && !name.endsWith('.json')) {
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
    let sSize: number = 0;
    for (let i = 0; i < candidates.length; i++) {
      try {
        sSize = fs.statSync(candidates[i]).size;
        src = candidates[i];
        break;
      } catch (e) {
      }
    }
    hilog.info(DOMAIN, TAG, 'cache probe: src=%{public}s size=%{public}d', src, sSize);
    if (src.length === 0) {
      return false;
    }
    let cSize: number = 0;
    try {
      cSize = fs.statSync(GAME_CACHE).size;
    } catch (e) {
    }
    if (cSize === sSize) {
      hilog.info(DOMAIN, TAG, 'cache hit');
      return true;
    }
    const dir: string = '/data/storage/el2/base/files/games/dev';
    try { fs.mkdirSync(dir, true); } catch (e) { }
    hilog.info(DOMAIN, TAG, 'caching game.pck (%{public}d bytes) -> %{public}s', sSize, GAME_CACHE);
    await fs.copyFile(src, GAME_CACHE);
    hilog.info(DOMAIN, TAG, 'cache done');
    return true;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'cache failed: %{public}s', JSON.stringify(e));
    return false;
  }
}
