import { common } from '@kit.AbilityKit';
import { BusinessError, zlib } from '@kit.BasicServicesKit';
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  downloadFileStream, DownloadCancelToken, DownloadResult
} from './Runtime';
import {
  installRuntimeZip, RuntimeImportResult, zipRuntimeDir, CORECLR_CHANNEL
} from './Runtimes';
import { formatIoError, isPublic } from './GameStorage';
import {
  sandboxRoot, versionsDir, mkdirp, removeTree, locateGameRoot,
  importGameFolder, importPckFile, ImportResult,
  isDownloadPermissionGranted, ensureDownloadPermission
} from './Store';
import { ProgressInfo, ProgressCallback } from './Theme';

// HSL 3.0 One-click installer:
//   Step A: downloads `hsl-runtime-coreclr.zip` and extracts it directly via
//     `installRuntimeZip()` into `<filesDir>/runtimes/coreclr/`.
//   Step B: downloads the Diet game pack (`SlayTheSpire2.diet.zip`, `sts2-diet.zip`,
//     or raw `.pck`) and imports it into `Download/HSL/games/<id>/`.
//
// Supports GitHub Releases / CDN presets AND any custom mirror / LAN release server
// serving either GitHub Release JSON, a `release.json` manifest, or direct asset files.

const DOMAIN: number = 0x3306;
const TAG: string = 'HSLOneClick';

export const DEFAULT_GITHUB_REPO: string = 'cocolinfff/HSL';

export const DEFAULT_RUNTIME_CORECLR_ASSET: string = 'hsl-runtime-coreclr.zip';
export const DEFAULT_RUNTIME_ASSET: string = DEFAULT_RUNTIME_CORECLR_ASSET;
export const DEFAULT_DIET_ASSET: string = 'SlayTheSpire2.diet.zip';

export const DEFAULT_GITHUB_BASE: string =
  'https://github.com/' + DEFAULT_GITHUB_REPO + '/releases/latest/download';
export const DEFAULT_CDN_BASE: string =
  'https://ghfast.top/https://github.com/' + DEFAULT_GITHUB_REPO + '/releases/latest/download';

// 3.0 production URL split:
//   - CoreCLR runtime follows the latest GitHub Release (`releases/latest/download`).
//   - Diet game pack stays pinned to the permanent `2.0` release and primary R2 CDN.
export const DEFAULT_RUNTIME_CDN_URL: string =
  DEFAULT_CDN_BASE + '/' + DEFAULT_RUNTIME_CORECLR_ASSET;
export const DEFAULT_RUNTIME_GITHUB_URL: string =
  DEFAULT_GITHUB_BASE + '/' + DEFAULT_RUNTIME_CORECLR_ASSET;

export const DEFAULT_DIET_RELEASE_TAG: string = '2.0';
export const DEFAULT_DIET_CDN_URL: string =
  'https://h-sts2-launcher.bond/' + DEFAULT_DIET_ASSET;
export const DEFAULT_DIET_GITHUB_URL: string =
  'https://github.com/' + DEFAULT_GITHUB_REPO + '/releases/download/' +
  DEFAULT_DIET_RELEASE_TAG + '/' + DEFAULT_DIET_ASSET;
export const DEFAULT_DIET_GHFAST_URL: string =
  'https://ghfast.top/' + DEFAULT_DIET_GITHUB_URL;

export function defaultRuntimeAsset(): string {
  return DEFAULT_RUNTIME_CORECLR_ASSET;
}

export type StepStatus = 'idle' | 'running' | 'done' | 'skipped' | 'error';

export interface OneClickOptions {
  ctx?: common.Context;
  installRuntime: boolean;
  installDiet: boolean;
  sourceMode: string; // 'auto' | 'cdn' | 'github' | 'custom'
  customMirrorUrl: string;
  customRuntimeUrl: string;
  customDietUrl: string;
}

export interface OneClickProgress {
  runtimeStatus: StepStatus;
  dietStatus: StepStatus;
  runtimeNote: string;
  dietNote: string;
  progress: ProgressInfo;
}

export interface OneClickResult {
  ok: boolean;
  message: string;
  versionId: string;
  runtimeChannel: string;
  runtimeInstalled: boolean;
  runtimeDir: string;
  runtimeVersionName: string;
}

interface ManifestAsset {
  name: string;
  url: string;
  sha256: string;
}

interface ResolvedMirrorAssets {
  version: string;
  runtimeUrl: string;
  runtimeSha256: string;
  dietUrl: string;
  dietSha256: string;
  baseDir: string;
}

function originOfUrl(url: string): string {
  const schemeEnd: number = url.indexOf('://');
  if (schemeEnd < 0) {
    return '';
  }
  const slash: number = url.indexOf('/', schemeEnd + 3);
  return slash >= 0 ? url.substring(0, slash) : url;
}

function parentDirOfUrl(url: string): string {
  const q: number = url.indexOf('?');
  const clean: string = q >= 0 ? url.substring(0, q) : url;
  const slash: number = clean.lastIndexOf('/');
  return slash > clean.indexOf('://') + 2 ? clean.substring(0, slash) : clean;
}

function resolveRelativeUrl(raw: string, baseDir: string): string {
  const trimmed: string = raw.trim();
  if (trimmed.length === 0) {
    return '';
  }
  if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
    return trimmed;
  }
  if (trimmed.startsWith('/')) {
    const origin: string = originOfUrl(baseDir);
    return origin.length > 0 ? (origin + trimmed) : (baseDir + trimmed);
  }
  return baseDir.replace(/\/+$/, '') + '/' + trimmed;
}

function cleanSha256(raw: Object | undefined): string {
  if (typeof raw !== 'string') {
    return '';
  }
  const s: string = (raw as string).trim().toLowerCase();
  if (s.startsWith('sha256:')) {
    return s.substring(7).trim();
  }
  return s;
}

function parseAssetEntry(obj: Record<string, Object>, baseDir: string): ManifestAsset | undefined {
  const nameRaw = obj['name'];
  const urlRaw = obj['browser_download_url'] !== undefined ? obj['browser_download_url'] : obj['url'];
  const name: string = typeof nameRaw === 'string' ? (nameRaw as string).trim() : '';
  const urlStr: string = typeof urlRaw === 'string' ? resolveRelativeUrl(urlRaw as string, baseDir) : '';
  if (urlStr.length === 0) {
    return undefined;
  }
  const shaRaw = obj['sha256'] !== undefined ? obj['sha256'] : obj['digest'];
  const sha: string = cleanSha256(shaRaw);
  const derivedName: string = name.length > 0 ? name : urlStr.substring(urlStr.lastIndexOf('/') + 1);
  return { name: derivedName, url: urlStr, sha256: sha };
}

function parseReleaseManifest(jsonText: string, baseDir: string): ResolvedMirrorAssets {
  const out: ResolvedMirrorAssets = {
    version: '',
    runtimeUrl: '',
    runtimeSha256: '',
    dietUrl: '',
    dietSha256: '',
    baseDir: baseDir
  };
  let doc: Record<string, Object>;
  try {
    doc = JSON.parse(jsonText) as Record<string, Object>;
  } catch (e) {
    return out;
  }
  if (typeof doc['tag_name'] === 'string') {
    out.version = doc['tag_name'] as string;
  } else if (typeof doc['version'] === 'string') {
    out.version = doc['version'] as string;
  }

  // 1. Standard GitHub Release JSON / assets[] array
  const assetsRaw = doc['assets'];
  if (Array.isArray(assetsRaw)) {
    const assets: ManifestAsset[] = [];
    for (let i = 0; i < assetsRaw.length; i++) {
      const item = assetsRaw[i] as Record<string, Object>;
      if (item !== undefined && item !== null) {
        const parsed: ManifestAsset | undefined = parseAssetEntry(item, baseDir);
        if (parsed !== undefined) {
          assets.push(parsed);
        }
      }
    }
    for (let i = 0; i < assets.length; i++) {
      const a: ManifestAsset = assets[i];
      const lower: string = a.name.toLowerCase();
      if (lower === 'hsl-runtime-coreclr.zip' ||
        (lower.indexOf('coreclr') >= 0 && lower.endsWith('.zip') && out.runtimeUrl.length === 0)) {
        out.runtimeUrl = a.url;
        out.runtimeSha256 = a.sha256;
      } else if ((lower === 'slaythespire2.diet.zip' || lower === 'sts2-diet.zip' ||
        lower === 'slaythespire2.diet.pck' || lower === 'game.pck' ||
        ((lower.indexOf('diet') >= 0 || lower.indexOf('sts2') >= 0 || lower.indexOf('slaythespire2') >= 0) &&
          lower.indexOf('runtime') < 0 && (lower.endsWith('.zip') || lower.endsWith('.pck')))) &&
        out.dietUrl.length === 0) {
        out.dietUrl = a.url;
        out.dietSha256 = a.sha256;
      }
    }
  }

  // 2. Simple HSL release.json object fields (`runtime` / `coreclr`, `diet` / `game`)
  const rtObjRaw = doc['runtime'] !== undefined ? doc['runtime'] : doc['coreclr'];
  if (out.runtimeUrl.length === 0 && rtObjRaw !== undefined && typeof rtObjRaw === 'object') {
    const parsed = parseAssetEntry(rtObjRaw as Record<string, Object>, baseDir);
    if (parsed !== undefined) {
      out.runtimeUrl = parsed.url;
      out.runtimeSha256 = parsed.sha256;
    }
  }
  const dietObjRaw = doc['diet'] !== undefined ? doc['diet'] : doc['game'];
  if (out.dietUrl.length === 0 && dietObjRaw !== undefined && typeof dietObjRaw === 'object') {
    const parsed = parseAssetEntry(dietObjRaw as Record<string, Object>, baseDir);
    if (parsed !== undefined) {
      out.dietUrl = parsed.url;
      out.dietSha256 = parsed.sha256;
    }
  }

  // 3. Flat fields (`runtimeUrl`, `dietUrl`, `gameUrl`, `pckUrl`)
  if (out.runtimeUrl.length === 0) {
    const rtFlat = doc['runtimeUrl'] !== undefined ? doc['runtimeUrl'] : doc['runtime_url'];
    if (typeof rtFlat === 'string') {
      out.runtimeUrl = resolveRelativeUrl(rtFlat as string, baseDir);
      out.runtimeSha256 = cleanSha256(doc['runtimeSha256']);
    }
  }
  if (out.dietUrl.length === 0) {
    const dtFlat = doc['dietUrl'] !== undefined ? doc['dietUrl']
      : (doc['diet_url'] !== undefined ? doc['diet_url']
        : (doc['gameUrl'] !== undefined ? doc['gameUrl'] : doc['pckUrl']));
    if (typeof dtFlat === 'string') {
      out.dietUrl = resolveRelativeUrl(dtFlat as string, baseDir);
      out.dietSha256 = cleanSha256(doc['dietSha256']);
    }
  }

  return out;
}

async function fetchManifestIfAvailable(mirrorUrl: string): Promise<ResolvedMirrorAssets> {
  const trimmed: string = mirrorUrl.trim();
  const empty: ResolvedMirrorAssets = {
    version: '', runtimeUrl: '', runtimeSha256: '', dietUrl: '', dietSha256: '', baseDir: ''
  };
  if (trimmed.length === 0 || (!trimmed.startsWith('http://') && !trimmed.startsWith('https://'))) {
    return empty;
  }

  const lower: string = trimmed.toLowerCase();
  if (lower.endsWith('.zip') || lower.endsWith('.pck')) {
    const baseDir: string = parentDirOfUrl(trimmed);
    const isRuntime: boolean = lower.indexOf('runtime') >= 0 || lower.indexOf('coreclr') >= 0;
    return {
      version: '',
      runtimeUrl: isRuntime ? trimmed : '',
      runtimeSha256: '',
      dietUrl: isRuntime ? '' : trimmed,
      dietSha256: '',
      baseDir: baseDir
    };
  }

  const isDirectJson: boolean = lower.endsWith('.json') || lower.endsWith('/releases/latest');
  const baseDir: string = isDirectJson ? parentDirOfUrl(trimmed) : trimmed.replace(/\/+$/, '');
  const manifestUrl: string = isDirectJson ? trimmed : (baseDir + '/release.json');
  const out: ResolvedMirrorAssets = {
    version: '', runtimeUrl: '', runtimeSha256: '', dietUrl: '', dietSha256: '', baseDir: baseDir
  };

  const req = http.createHttp();
  try {
    hilog.info(DOMAIN, TAG, 'probing manifest %{public}s', manifestUrl);
    const resp = await req.request(manifestUrl, {
      method: http.RequestMethod.GET,
      connectTimeout: 5000,
      readTimeout: 8000,
      expectDataType: http.HttpDataType.STRING
    });
    if (resp.responseCode >= 200 && resp.responseCode < 300 && typeof resp.result === 'string') {
      const parsed: ResolvedMirrorAssets = parseReleaseManifest(resp.result as string, baseDir);
      hilog.info(DOMAIN, TAG, 'manifest resolved rt=%{public}s diet=%{public}s',
        parsed.runtimeUrl, parsed.dietUrl);
      return parsed;
    }
  } catch (e) {
    hilog.info(DOMAIN, TAG, 'manifest probe skipped/404 for %{public}s, falling back to direct URLs', manifestUrl);
  } finally {
    try { req.destroy(); } catch (de) { }
  }
  return out;
}

function appendUniqueUrl(list: string[], url: string): void {
  const trimmed: string = url.trim();
  if (trimmed.length === 0) {
    return;
  }
  if (!list.includes(trimmed)) {
    list.push(trimmed);
  }
}

export function buildCandidateUrls(
  assetName: string,
  sourceMode: string,
  customUrl: string,
  mirrorBaseDir: string = '',
  manifestUrl: string = ''
): string[] {
  const urls: string[] = [];
  if (sourceMode === 'custom') {
    appendUniqueUrl(urls, customUrl);
    appendUniqueUrl(urls, manifestUrl);
    if (mirrorBaseDir.length > 0) {
      appendUniqueUrl(urls, mirrorBaseDir + '/' + assetName);
      if (assetName === DEFAULT_DIET_ASSET) {
        appendUniqueUrl(urls, mirrorBaseDir + '/sts2-diet.zip');
        appendUniqueUrl(urls, mirrorBaseDir + '/SlayTheSpire2.diet.pck');
        appendUniqueUrl(urls, mirrorBaseDir + '/game.pck');
        appendUniqueUrl(urls, mirrorBaseDir + '/SlayTheSpire2.pck');
      }
    }
    return urls;
  }
  if (assetName === DEFAULT_DIET_ASSET) {
    if (sourceMode === 'cdn') {
      return [DEFAULT_DIET_CDN_URL, DEFAULT_DIET_GHFAST_URL];
    }
    if (sourceMode === 'github') {
      return [DEFAULT_DIET_GITHUB_URL, DEFAULT_DIET_CDN_URL];
    }
    return [DEFAULT_DIET_CDN_URL, DEFAULT_DIET_GHFAST_URL, DEFAULT_DIET_GITHUB_URL];
  }
  const cdnUrl: string = assetName === DEFAULT_RUNTIME_CORECLR_ASSET
    ? DEFAULT_RUNTIME_CDN_URL
    : (DEFAULT_CDN_BASE + '/' + assetName);
  const ghUrl: string = assetName === DEFAULT_RUNTIME_CORECLR_ASSET
    ? DEFAULT_RUNTIME_GITHUB_URL
    : (DEFAULT_GITHUB_BASE + '/' + assetName);
  if (sourceMode === 'cdn') {
    return [cdnUrl];
  }
  if (sourceMode === 'github') {
    return [ghUrl];
  }
  return [cdnUrl, ghUrl];
}

async function downloadWithFallback(
  urls: string[],
  dstPath: string,
  phase: string,
  onProgress: ProgressCallback,
  cancelToken: DownloadCancelToken
): Promise<DownloadResult> {
  if (urls.length === 0) {
    return { ok: false, statusCode: 0, bytes: 0, message: '未配置下载地址' };
  }
  let lastRes: DownloadResult = { ok: false, statusCode: 0, bytes: 0, message: '下载失败' };
  for (let i = 0; i < urls.length; i++) {
    if (cancelToken.cancelled) {
      return { ok: false, statusCode: 0, bytes: 0, message: '已取消' };
    }
    const label: string = urls.length > 1
      ? (phase + ' (' + (i + 1).toString() + '/' + urls.length.toString() + ')')
      : phase;
    hilog.info(DOMAIN, TAG, 'downloading %{public}s -> %{public}s', urls[i], dstPath);
    const res: DownloadResult = await downloadFileStream(
      urls[i],
      dstPath,
      label,
      undefined,
      onProgress,
      cancelToken
    );
    if (res.ok || cancelToken.cancelled) {
      return res;
    }
    lastRes = res;
    if (i + 1 < urls.length) {
      onProgress({
        phase: phase,
        detail: '当前地址不可用，尝试备用地址…',
        percent: -1
      });
    }
  }
  return lastRes;
}

export async function runOneClickInstall(
  opts: OneClickOptions,
  onUpdate: (state: OneClickProgress) => void,
  cancelToken: DownloadCancelToken
): Promise<OneClickResult> {
  const state: OneClickProgress = {
    runtimeStatus: opts.installRuntime ? 'idle' : 'skipped',
    dietStatus: opts.installDiet ? 'idle' : 'skipped',
    runtimeNote: opts.installRuntime ? '等待下载' : '已跳过',
    dietNote: opts.installDiet ? '等待下载' : '已跳过',
    progress: { phase: '准备安装', detail: '初始化下载任务…', percent: -1 }
  };

  const emit = (): void => {
    onUpdate({
      runtimeStatus: state.runtimeStatus,
      dietStatus: state.dietStatus,
      runtimeNote: state.runtimeNote,
      dietNote: state.dietNote,
      progress: state.progress
    });
  };

  const failResult = (msg: string, installed: boolean, rtDir: string, rtVer: string): OneClickResult => {
    return {
      ok: false,
      message: msg,
      versionId: '',
      runtimeChannel: CORECLR_CHANNEL,
      runtimeInstalled: installed,
      runtimeDir: rtDir,
      runtimeVersionName: rtVer
    };
  };

  const totalSteps: number = (opts.installRuntime ? 1 : 0) + (opts.installDiet ? 1 : 0);
  if (totalSteps === 0) {
    return failResult('请至少选择一项安装内容', false, '', '');
  }

  if (opts.installDiet) {
    let permOk: boolean = opts.ctx !== undefined
      ? await ensureDownloadPermission(opts.ctx as common.UIAbilityContext)
      : isDownloadPermissionGranted();
    if (!permOk) {
      state.dietStatus = 'error';
      state.dietNote = '缺少下载目录权限';
      state.progress = { phase: '缺少权限', detail: '未授予下载目录读写权限', percent: -1 };
      emit();
      return failResult('未授予下载目录读写权限，请先允许访问「下载目录」后再试', false, '', '');
    }
  }

  const effectiveSource: string = opts.sourceMode;
  const mirrorInput: string = opts.customMirrorUrl.trim();
  if (mirrorInput.length > 0 && effectiveSource === 'custom') {
    state.progress = { phase: '获取清单', detail: '正在连接镜像源…', percent: -1 };
    emit();
  }
  const mirror: ResolvedMirrorAssets = effectiveSource === 'custom'
    ? await fetchManifestIfAvailable(mirrorInput)
    : { version: '', runtimeUrl: '', runtimeSha256: '', dietUrl: '', dietSha256: '', baseDir: '' };

  let stepCursor: number = 0;
  let installedVersionId: string = '';
  let runtimeInstalled: boolean = false;
  let runtimeDirOut: string = '';
  let runtimeVersionName: string = '';
  const tmpBase: string = sandboxRoot() + '/import-tmp';
  mkdirp(tmpBase);

  // Step A: 3.0 CoreCLR ZIP Runtime -> <filesDir>/runtimes/coreclr/
  if (opts.installRuntime) {
    stepCursor++;
    const stepNo: number = stepCursor;
    state.runtimeStatus = 'running';
    state.runtimeNote = '准备下载 ' + DEFAULT_RUNTIME_CORECLR_ASSET;
    emit();

    const runtimeUrls: string[] = buildCandidateUrls(
      DEFAULT_RUNTIME_CORECLR_ASSET,
      effectiveSource,
      opts.customRuntimeUrl,
      mirror.baseDir,
      mirror.runtimeUrl
    );
    const rtTmp: string = tmpBase + '/oneclick-rt-' + Date.now().toString(36) + '.zip';

    try {
      const dl: DownloadResult = await downloadWithFallback(
        runtimeUrls,
        rtTmp,
        '下载 CoreCLR 运行时',
        (p: ProgressInfo) => {
          state.runtimeNote = p.detail;
          state.progress = {
            phase: p.phase,
            detail: p.detail,
            percent: p.percent,
            stepIndex: stepNo,
            stepTotal: totalSteps
          };
          emit();
        },
        cancelToken
      );

      if (!dl.ok) {
        state.runtimeStatus = 'error';
        state.runtimeNote = dl.message;
        emit();
        return failResult('运行时下载失败：' + dl.message, false, '', '');
      }

      state.runtimeNote = '正在解压并校验运行时…';
      state.progress = {
        phase: '部署 CoreCLR 运行时',
        detail: '解压到沙盒并校验…',
        percent: -1,
        stepIndex: stepNo,
        stepTotal: totalSteps
      };
      emit();

      const zipRes: RuntimeImportResult = await installRuntimeZip(
        opts.ctx,
        rtTmp,
        mirror.runtimeSha256,
        (msg: string) => {
          state.runtimeNote = msg;
          emit();
        },
        (p: ProgressInfo) => {
          state.runtimeNote = p.detail;
          state.progress = {
            phase: p.phase,
            detail: p.detail,
            percent: p.percent,
            stepIndex: stepNo,
            stepTotal: totalSteps
          };
          emit();
        }
      );

      if (!zipRes.ok) {
        state.runtimeStatus = 'error';
        state.runtimeNote = zipRes.message;
        emit();
        return failResult(zipRes.message, false, '', '');
      }

      runtimeInstalled = true;
      runtimeDirOut = zipRes.runtimeDir.length > 0
        ? zipRes.runtimeDir
        : zipRuntimeDir(opts.ctx, CORECLR_CHANNEL);
      runtimeVersionName = zipRes.versionName;
      state.runtimeStatus = 'done';
      state.runtimeNote = '已安装 · ' + runtimeVersionName;
      emit();
    } finally {
      removeTree(rtTmp);
    }
  }

  // Step B: Diet Game Package (.zip or raw .pck)
  if (opts.installDiet) {
    if (cancelToken.cancelled) {
      return failResult('已取消安装', runtimeInstalled, runtimeDirOut, runtimeVersionName);
    }
    stepCursor++;
    const stepNo: number = stepCursor;
    state.dietStatus = 'running';
    state.dietNote = '下载中…';
    emit();

    const dietUrls: string[] = buildCandidateUrls(
      DEFAULT_DIET_ASSET,
      effectiveSource,
      opts.customDietUrl,
      mirror.baseDir,
      mirror.dietUrl
    );
    const dietTmp: string = tmpBase + '/oneclick-diet-' + Date.now().toString(36) + '.dl';

    const dl: DownloadResult = await downloadWithFallback(
      dietUrls,
      dietTmp,
      '下载游戏包',
      (p: ProgressInfo) => {
        state.dietNote = p.detail;
        state.progress = {
          phase: p.phase,
          detail: p.detail,
          percent: p.percent,
          stepIndex: stepNo,
          stepTotal: totalSteps
        };
        emit();
      },
      cancelToken
    );

    if (!dl.ok) {
      removeTree(dietTmp);
      state.dietStatus = 'error';
      state.dietNote = dl.message;
      emit();
      return failResult('游戏包下载失败：' + dl.message, runtimeInstalled, runtimeDirOut, runtimeVersionName);
    }

    const winningDietUrl: string = (dl.url ?? (dietUrls.length > 0 ? dietUrls[0] : '')).toLowerCase();
    const isRawPck: boolean = winningDietUrl.endsWith('.pck');
    let importRes: ImportResult = { ok: false, message: '导入失败' };
    if (isRawPck) {
      importRes = await importPckFile(
        dietTmp,
        'Slay the Spire 2 (Diet)',
        (msg: string) => { state.dietNote = msg; },
        (p: ProgressInfo) => {
          state.dietNote = p.detail;
          state.progress = {
            phase: p.phase,
            detail: p.detail,
            percent: p.percent,
            stepIndex: stepNo,
            stepTotal: totalSteps
          };
          emit();
        }
      );
      removeTree(dietTmp);
    } else {
      const pubRoot: string = versionsDir();
      const stamp: string = Date.now().toString(36);
      let extractDir: string = pubRoot.length > 0
        ? (pubRoot + '/.unpack_' + stamp)
        : (tmpBase + '/oneclick-extract-' + stamp);
      let moveInPlace: boolean = pubRoot.length > 0;
      mkdirp(extractDir);
      try {
        state.dietNote = '解压游戏包…';
        state.progress = {
          phase: '解压游戏包',
          detail: moveInPlace ? (isPublic() ? '正在直接解压到下载目录…' : '正在直接解压到游戏目录…') : '正在解压游戏资源…',
          percent: -1,
          stepIndex: stepNo,
          stepTotal: totalSteps
        };
        emit();
        try {
          await zlib.decompressFile(dietTmp, extractDir);
        } catch (ze) {
          const zErr = ze as BusinessError;
          if (moveInPlace && zErr.code === 900002) {
            hilog.warn(DOMAIN, TAG,
              'direct public decompress returned 900002 (%{public}s), falling back to sandbox extract',
              formatIoError(ze as Object));
            removeTree(extractDir);
            extractDir = tmpBase + '/oneclick-extract-' + stamp;
            moveInPlace = false;
            mkdirp(extractDir);
            state.progress = {
              phase: '解压游戏包',
              detail: '正在解压游戏资源…',
              percent: -1,
              stepIndex: stepNo,
              stepTotal: totalSteps
            };
            emit();
            await zlib.decompressFile(dietTmp, extractDir);
          } else {
            throw new Error(formatIoError(ze as Object));
          }
        }
        // Reclaim the 710 MB archive immediately before importing/moving.
        removeTree(dietTmp);
        const root: string = locateGameRoot(extractDir);
        if (root.length === 0) {
          hilog.error(DOMAIN, TAG, 'no game PCK found in unpacked dir %{public}s', extractDir);
          importRes = { ok: false, message: '压缩包中未找到游戏 PCK' };
        } else {
          importRes = await importGameFolder(
            root,
            'Slay the Spire 2 (Diet)',
            (msg: string) => { state.dietNote = msg; },
            (p: ProgressInfo) => {
              state.dietNote = p.detail;
              state.progress = {
                phase: p.phase,
                detail: p.detail,
                percent: p.percent,
                stepIndex: stepNo,
                stepTotal: totalSteps
              };
              emit();
            },
            moveInPlace
          );
        }
      } catch (e) {
        const errDesc: string = formatIoError(e as Object);
        hilog.error(DOMAIN, TAG, 'diet unpack/import failed src=%{public}s dir=%{public}s err=%{public}s',
          dietTmp, extractDir, errDesc);
        importRes = { ok: false, message: '解压游戏包失败：' + errDesc };
      } finally {
        removeTree(extractDir);
        removeTree(dietTmp);
      }
    }

    if (!importRes.ok || importRes.version === undefined) {
      state.dietStatus = 'error';
      state.dietNote = importRes.message;
      emit();
      return failResult(importRes.message, runtimeInstalled, runtimeDirOut, runtimeVersionName);
    }

    installedVersionId = importRes.version.id;
    state.dietStatus = 'done';
    state.dietNote = importRes.version.name;
    emit();
  }

  state.progress = { phase: '安装完成', detail: '100% 就绪，可以启动游戏', percent: 100 };
  emit();
  return {
    ok: true,
    message: '一键安装完成，已就绪',
    versionId: installedVersionId,
    runtimeChannel: CORECLR_CHANNEL,
    runtimeInstalled: runtimeInstalled,
    runtimeDir: runtimeDirOut,
    runtimeVersionName: runtimeVersionName
  };
}
