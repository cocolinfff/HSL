import { bundleManager, common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  downloadFileStream, DownloadCancelToken, DownloadResult
} from './Runtime';
import {
  installRuntimeZip, RuntimeImportResult, RuntimeChannel,
  detectCoreclrRuntime, CORECLR_CHANNEL
} from './Runtimes';
import {
  DEFAULT_GITHUB_REPO, DEFAULT_RUNTIME_CORECLR_ASSET,
  DEFAULT_CDN_BASE, DEFAULT_GITHUB_BASE,
  DEFAULT_RUNTIME_CDN_URL, DEFAULT_RUNTIME_GITHUB_URL
} from './OneClickInstall';
import {
  sandboxRoot, mkdirp, removeTree, ensureDownloadPermission
} from './Store';
import { storageRoot, formatIoError } from './GameStorage';
import { ProgressInfo, ProgressCallback, formatBytes } from './Theme';

const DOMAIN: number = 0x3308;
const TAG: string = 'HSLUpdateCheck';

export const LAUNCHER_RELEASE_VERSION: string = '3.0.0';
export const GITHUB_LATEST_API_URL: string =
  'https://api.github.com/repos/' + DEFAULT_GITHUB_REPO + '/releases/latest';
export const GITHUB_RELEASES_PAGE_URL: string =
  'https://github.com/' + DEFAULT_GITHUB_REPO + '/releases/latest';
export const CDN_MANIFEST_URL: string = DEFAULT_CDN_BASE + '/manifest.json';
export const GITHUB_MANIFEST_URL: string = DEFAULT_GITHUB_BASE + '/manifest.json';

export type UpdateStatus = 'up_to_date' | 'update_available' | 'not_installed' | 'unknown';

export interface ComponentUpdateInfo {
  status: UpdateStatus;
  localVersion: string;
  localCode: number;
  localSha256: string;
  remoteVersion: string;
  remoteCode: number;
  remoteSha256: string;
  downloadUrls: string[];
  assetName: string;
  assetSize: number;
  summary: string;
}

export interface UpdateCheckResult {
  ok: boolean;
  checkedAt: number;
  source: string;
  releaseTag: string;
  releaseName: string;
  releaseUrl: string;
  releaseNotes: string;
  publishedAt: string;
  launcher: ComponentUpdateInfo;
  runtime: ComponentUpdateInfo;
  message: string;
}

export interface LauncherDownloadResult {
  ok: boolean;
  path: string;
  message: string;
}

export interface LocalLauncherInfo {
  rawVersionName: string;
  semver: string;
  versionCode: number;
  displayText: string;
}

interface ManifestSource {
  label: string;
  url: string;
  isGitHubApi: boolean;
}

interface ParsedAssetEntry {
  name: string;
  url: string;
  size: number;
  sha256: string;
}

interface ParsedComponentRemote {
  version: string;
  code: number;
  sha256: string;
  downloadUrls: string[];
  assetName: string;
  assetSize: number;
}

interface ParsedReleaseMetadata {
  releaseTag: string;
  releaseName: string;
  releaseUrl: string;
  releaseNotes: string;
  publishedAt: string;
  launcher: ParsedComponentRemote;
  runtime: ParsedComponentRemote;
}

interface SemverTuple {
  major: number;
  minor: number;
  patch: number;
}

interface RequestHeaders {
  Accept: string;
  'User-Agent': string;
}

export function normalizeLauncherSemver(rawVersionName: string): string {
  const trimmed: string = rawVersionName.trim();
  const lower: string = trimmed.toLowerCase();
  const isLegacy8: boolean = /^v?8\.0\./.test(lower) && lower.indexOf('-hsllauncher') >= 0;
  if (isLegacy8) {
    return LAUNCHER_RELEASE_VERSION;
  }
  const m: RegExpMatchArray | null = trimmed.match(/^v?(\d+\.\d+(?:\.\d+)?)/);
  if (m !== null && m.length > 1 && m[1].length > 0) {
    return m[1];
  }
  return LAUNCHER_RELEASE_VERSION;
}

export function formatLauncherVersionDisplay(semver: string, versionCode: number): string {
  const ver: string = semver.length > 0 ? semver : LAUNCHER_RELEASE_VERSION;
  return versionCode > 0 ? ('v' + ver + ' (' + versionCode.toString() + ')') : ('v' + ver);
}

export function getLocalLauncherInfo(): LocalLauncherInfo {
  let rawName: string = '';
  let code: number = 0;
  try {
    const info = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
    rawName = info.versionName ?? '';
    code = info.versionCode ?? 0;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'getBundleInfoForSelfSync failed: %{public}s', formatIoError(e as Object));
  }
  const semver: string = normalizeLauncherSemver(rawName);
  return {
    rawVersionName: rawName,
    semver: semver,
    versionCode: code,
    displayText: formatLauncherVersionDisplay(semver, code)
  };
}

function normalizeRemoteSemver(raw: string): string {
  const trimmed: string = raw.trim();
  if (trimmed.length === 0) {
    return '';
  }
  const m: RegExpMatchArray | null = trimmed.match(/^v?(\d+\.\d+(?:\.\d+)?)/i);
  if (m !== null && m.length > 1 && m[1].length > 0) {
    return m[1];
  }
  return trimmed.startsWith('v') || trimmed.startsWith('V') ? trimmed.substring(1) : trimmed;
}

function parseSemverTuple(raw: string): SemverTuple | undefined {
  const trimmed: string = raw.trim();
  if (trimmed.length === 0) {
    return undefined;
  }
  const m: RegExpMatchArray | null = trimmed.match(/^v?(\d+)(?:\.(\d+))?(?:\.(\d+))?/i);
  if (m === null || m.length < 2) {
    return undefined;
  }
  const major: number = Number(m[1]);
  const minor: number = m[2] !== undefined ? Number(m[2]) : 0;
  const patch: number = m[3] !== undefined ? Number(m[3]) : 0;
  if (isNaN(major) || isNaN(minor) || isNaN(patch)) {
    return undefined;
  }
  return { major: major, minor: minor, patch: patch };
}

export function compareSemver(a: string, b: string): number {
  const pa: SemverTuple | undefined = parseSemverTuple(a);
  const pb: SemverTuple | undefined = parseSemverTuple(b);
  if (pa === undefined || pb === undefined) {
    return 0;
  }
  if (pa.major !== pb.major) {
    return pa.major > pb.major ? 1 : -1;
  }
  if (pa.minor !== pb.minor) {
    return pa.minor > pb.minor ? 1 : -1;
  }
  if (pa.patch !== pb.patch) {
    return pa.patch > pb.patch ? 1 : -1;
  }
  return 0;
}

function readStringField(obj: Record<string, Object>, keys: string[]): string {
  for (let i = 0; i < keys.length; i++) {
    const val: Object | undefined = obj[keys[i]];
    if (typeof val === 'string') {
      const trimmed: string = (val as string).trim();
      if (trimmed.length > 0) {
        return trimmed;
      }
    }
  }
  return '';
}

function readNumberField(obj: Record<string, Object>, keys: string[]): number {
  for (let i = 0; i < keys.length; i++) {
    const val: Object | undefined = obj[keys[i]];
    if (typeof val === 'number' && !isNaN(val as number)) {
      return val as number;
    }
    if (typeof val === 'string') {
      const n: number = Number((val as string).trim());
      if (!isNaN(n) && n > 0) {
        return n;
      }
    }
  }
  return 0;
}

function cleanSha256(raw: string): string {
  const s: string = raw.trim().toLowerCase();
  if (s.startsWith('sha256:')) {
    return s.substring(7).trim();
  }
  return s;
}

function trimReleaseNotes(raw: string): string {
  const normalized: string = raw.replace(/\r\n/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
  if (normalized.length <= 800) {
    return normalized;
  }
  return normalized.substring(0, 799).trimEnd() + '…';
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
  const cleanBase: string = baseDir.length > 0 ? baseDir.replace(/\/+$/, '') : DEFAULT_GITHUB_BASE;
  return cleanBase + '/' + trimmed;
}

function appendUniqueUrl(list: string[], url: string): void {
  const trimmed: string = url.trim();
  if (trimmed.length > 0 && !list.includes(trimmed)) {
    list.push(trimmed);
  }
}

function buildCdnAndDirectUrls(rawUrl: string, baseDir: string): string[] {
  const urls: string[] = [];
  const resolved: string = resolveRelativeUrl(rawUrl, baseDir);
  if (resolved.length === 0) {
    return urls;
  }
  const ghfastPrefix: string = 'https://ghfast.top/';
  if (resolved.startsWith(ghfastPrefix)) {
    appendUniqueUrl(urls, resolved);
    appendUniqueUrl(urls, resolved.substring(ghfastPrefix.length));
  } else if (resolved.startsWith('https://github.com/')) {
    appendUniqueUrl(urls, ghfastPrefix + resolved);
    appendUniqueUrl(urls, resolved);
  } else {
    appendUniqueUrl(urls, resolved);
  }
  return urls;
}

function emptyParsedComponent(): ParsedComponentRemote {
  return {
    version: '',
    code: 0,
    sha256: '',
    downloadUrls: [],
    assetName: '',
    assetSize: 0
  };
}

function scoreHapAsset(name: string): number {
  const lower: string = name.toLowerCase();
  let score: number = 0;
  if (lower.indexOf('signed') >= 0 || lower.indexOf('release') >= 0) {
    score += 4;
  }
  if (lower.indexOf('launcher') >= 0 || lower.indexOf('hsl') >= 0) {
    score += 2;
  }
  if (lower.indexOf('unsigned') < 0 && lower.indexOf('debug') < 0) {
    score += 1;
  }
  return score;
}

function parseAssetObject(obj: Record<string, Object>, baseDir: string): ParsedAssetEntry | undefined {
  const rawUrl: string = readStringField(obj, ['browser_download_url', 'url', 'file']);
  if (rawUrl.length === 0) {
    return undefined;
  }
  const resolvedUrl: string = resolveRelativeUrl(rawUrl, baseDir);
  const nameRaw: string = readStringField(obj, ['name', 'file', 'assetName']);
  const derivedName: string = nameRaw.length > 0
    ? nameRaw
    : resolvedUrl.substring(resolvedUrl.lastIndexOf('/') + 1);
  const size: number = readNumberField(obj, ['size', 'bytes']);
  const sha256: string = cleanSha256(readStringField(obj, ['sha256', 'digest']));
  return {
    name: derivedName,
    url: resolvedUrl,
    size: size,
    sha256: sha256
  };
}

function parseManifestComponent(
  obj: Record<string, Object>,
  baseDir: string,
  defaultAssetName: string
): ParsedComponentRemote {
  const out: ParsedComponentRemote = emptyParsedComponent();
  const rawVer: string = readStringField(obj, ['versionName', 'version', 'tag_name']);
  out.version = rawVer.length > 0 ? normalizeRemoteSemver(rawVer) : '';
  out.code = readNumberField(obj, ['versionCode', 'code']);
  out.sha256 = cleanSha256(readStringField(obj, ['sha256', 'digest']));
  out.assetSize = readNumberField(obj, ['size', 'bytes']);

  const fileField: string = readStringField(obj, ['file', 'assetName', 'name']);
  const urlField: string = readStringField(obj, ['url', 'browser_download_url']);
  if (fileField.length > 0) {
    out.assetName = fileField;
  } else if (urlField.length > 0) {
    const cleanUrl: string = urlField.split('?')[0];
    out.assetName = cleanUrl.substring(cleanUrl.lastIndexOf('/') + 1);
  } else {
    out.assetName = defaultAssetName;
  }

  const urlsRaw: Object | undefined = obj['downloadUrls'];
  if (Array.isArray(urlsRaw)) {
    const urlsArr: Object[] = urlsRaw as Object[];
    for (let i = 0; i < urlsArr.length; i++) {
      const urlItem: Object = urlsArr[i];
      if (typeof urlItem === 'string') {
        const candidates: string[] = buildCdnAndDirectUrls(urlItem as string, baseDir);
        for (let j = 0; j < candidates.length; j++) {
          appendUniqueUrl(out.downloadUrls, candidates[j]);
        }
      }
    }
  }

  if (urlField.length > 0) {
    const candidates: string[] = buildCdnAndDirectUrls(urlField, baseDir);
    for (let i = 0; i < candidates.length; i++) {
      appendUniqueUrl(out.downloadUrls, candidates[i]);
    }
  } else if (fileField.length > 0) {
    const candidates: string[] = buildCdnAndDirectUrls(fileField, baseDir);
    for (let i = 0; i < candidates.length; i++) {
      appendUniqueUrl(out.downloadUrls, candidates[i]);
    }
  }

  return out;
}

function parseReleaseDocument(jsonText: string, sourceUrl: string): ParsedReleaseMetadata | undefined {
  let parsedRaw: Object | undefined = undefined;
  try {
    parsedRaw = JSON.parse(jsonText) as Object;
  } catch (e) {
    return undefined;
  }
  if (parsedRaw === null || parsedRaw === undefined || typeof parsedRaw !== 'object' || Array.isArray(parsedRaw)) {
    return undefined;
  }
  const doc: Record<string, Object> = parsedRaw as Record<string, Object>;

  const hasRecognizedKey: boolean =
    doc['tag_name'] !== undefined ||
    doc['version'] !== undefined ||
    doc['label'] !== undefined ||
    doc['assets'] !== undefined ||
    doc['launcher'] !== undefined ||
    doc['runtime_zip'] !== undefined ||
    doc['runtime'] !== undefined;
  if (!hasRecognizedKey) {
    return undefined;
  }

  const baseDir: string = parentDirOfUrl(sourceUrl);
  const tagRaw: string = readStringField(doc, ['tag_name', 'label', 'version']);
  const nameRaw: string = readStringField(doc, ['name', 'releaseName', 'label', 'tag_name']);
  const releaseUrlRaw: string = readStringField(doc, ['html_url', 'release_url', 'releaseUrl']);
  const notesRaw: string = readStringField(doc, ['body', 'releaseNotes', 'notes', 'changelog']);
  const publishedRaw: string = readStringField(doc, ['published_at', 'publishedAt', 'updated_at']);

  const meta: ParsedReleaseMetadata = {
    releaseTag: tagRaw,
    releaseName: nameRaw.length > 0 ? nameRaw : tagRaw,
    releaseUrl: releaseUrlRaw.length > 0 ? releaseUrlRaw : GITHUB_RELEASES_PAGE_URL,
    releaseNotes: trimReleaseNotes(notesRaw),
    publishedAt: publishedRaw,
    launcher: emptyParsedComponent(),
    runtime: emptyParsedComponent()
  };

  // 1. Parse GitHub Release API `assets[]` if present
  const assetsRaw: Object | undefined = doc['assets'];
  if (Array.isArray(assetsRaw)) {
    const assetsArr: Object[] = assetsRaw as Object[];
    const hapCandidates: ParsedAssetEntry[] = [];
    for (let i = 0; i < assetsArr.length; i++) {
      const item: Object = assetsArr[i];
      if (item === null || item === undefined || typeof item !== 'object' || Array.isArray(item)) {
        continue;
      }
      const asset: ParsedAssetEntry | undefined = parseAssetObject(item as Record<string, Object>, baseDir);
      if (asset === undefined) {
        continue;
      }
      const lower: string = asset.name.toLowerCase();
      if (lower === DEFAULT_RUNTIME_CORECLR_ASSET ||
        (lower.indexOf('coreclr') >= 0 && lower.endsWith('.zip'))) {
        if (meta.runtime.downloadUrls.length === 0 || lower === DEFAULT_RUNTIME_CORECLR_ASSET) {
          meta.runtime.assetName = asset.name;
          meta.runtime.assetSize = asset.size;
          meta.runtime.sha256 = asset.sha256;
          meta.runtime.downloadUrls = buildCdnAndDirectUrls(asset.url, baseDir);
        }
      } else if (lower.endsWith('.hap')) {
        hapCandidates.push(asset);
      }
    }

    if (hapCandidates.length > 0) {
      let best: ParsedAssetEntry = hapCandidates[0];
      let bestScore: number = scoreHapAsset(best.name);
      for (let i = 1; i < hapCandidates.length; i++) {
        const s: number = scoreHapAsset(hapCandidates[i].name);
        if (s > bestScore) {
          best = hapCandidates[i];
          bestScore = s;
        }
      }
      meta.launcher.assetName = best.name;
      meta.launcher.assetSize = best.size;
      meta.launcher.sha256 = best.sha256;
      meta.launcher.downloadUrls = buildCdnAndDirectUrls(best.url, baseDir);
    }
  }

  // 2. Parse HSL `manifest.json` / `release.json` structured objects
  const launcherRaw: Object | undefined = doc['launcher'];
  if (launcherRaw !== undefined && launcherRaw !== null && typeof launcherRaw === 'object' &&
    !Array.isArray(launcherRaw)) {
    const parsedLauncher: ParsedComponentRemote = parseManifestComponent(
      launcherRaw as Record<string, Object>,
      baseDir,
      'hsl-launcher-latest.hap'
    );
    if (parsedLauncher.version.length > 0) {
      meta.launcher.version = parsedLauncher.version;
    }
    if (parsedLauncher.code > 0) {
      meta.launcher.code = parsedLauncher.code;
    }
    if (parsedLauncher.sha256.length > 0 && meta.launcher.sha256.length === 0) {
      meta.launcher.sha256 = parsedLauncher.sha256;
    }
    if (parsedLauncher.assetName.length > 0 && meta.launcher.assetName.length === 0) {
      meta.launcher.assetName = parsedLauncher.assetName;
    }
    if (parsedLauncher.assetSize > 0 && meta.launcher.assetSize === 0) {
      meta.launcher.assetSize = parsedLauncher.assetSize;
    }
    for (let i = 0; i < parsedLauncher.downloadUrls.length; i++) {
      appendUniqueUrl(meta.launcher.downloadUrls, parsedLauncher.downloadUrls[i]);
    }
  }

  const runtimeRaw: Object | undefined = doc['runtime_zip'] !== undefined
    ? doc['runtime_zip']
    : (doc['runtime'] !== undefined ? doc['runtime'] : doc['coreclr']);
  if (runtimeRaw !== undefined && runtimeRaw !== null && typeof runtimeRaw === 'object' &&
    !Array.isArray(runtimeRaw)) {
    const parsedRt: ParsedComponentRemote = parseManifestComponent(
      runtimeRaw as Record<string, Object>,
      baseDir,
      DEFAULT_RUNTIME_CORECLR_ASSET
    );
    if (parsedRt.version.length > 0) {
      meta.runtime.version = parsedRt.version;
    }
    if (parsedRt.sha256.length > 0 && meta.runtime.sha256.length === 0) {
      meta.runtime.sha256 = parsedRt.sha256;
    }
    if (parsedRt.assetName.length > 0 && meta.runtime.assetName.length === 0) {
      meta.runtime.assetName = parsedRt.assetName;
    }
    if (parsedRt.assetSize > 0 && meta.runtime.assetSize === 0) {
      meta.runtime.assetSize = parsedRt.assetSize;
    }
    for (let i = 0; i < parsedRt.downloadUrls.length; i++) {
      appendUniqueUrl(meta.runtime.downloadUrls, parsedRt.downloadUrls[i]);
    }
  }

  const tagSemver: string = normalizeRemoteSemver(tagRaw);
  if (meta.launcher.version.length === 0 && tagSemver.length > 0) {
    meta.launcher.version = tagSemver;
  }
  if (meta.runtime.version.length === 0 && meta.runtime.downloadUrls.length > 0 && tagSemver.length > 0) {
    meta.runtime.version = tagSemver;
  }
  if (meta.runtime.assetName.length === 0 && meta.runtime.downloadUrls.length > 0) {
    meta.runtime.assetName = DEFAULT_RUNTIME_CORECLR_ASSET;
  }
  if (meta.launcher.assetName.length === 0 && meta.launcher.downloadUrls.length > 0) {
    meta.launcher.assetName = 'hsl-launcher-latest.hap';
  }

  return meta;
}

function buildManifestSources(customUrl?: string): ManifestSource[] {
  const sources: ManifestSource[] = [];
  const seenUrls: string[] = [];

  const pushUnique = (label: string, url: string, isGitHubApi: boolean): void => {
    const trimmed: string = url.trim();
    if (trimmed.length === 0 || seenUrls.includes(trimmed)) {
      return;
    }
    seenUrls.push(trimmed);
    sources.push({ label: label, url: trimmed, isGitHubApi: isGitHubApi });
  };

  if (customUrl !== undefined && customUrl.trim().length > 0) {
    const trimmedCustom: string = customUrl.trim();
    pushUnique('自定义源', trimmedCustom, trimmedCustom.indexOf('api.github.com') >= 0);
  }

  pushUnique('GitHub Release API', GITHUB_LATEST_API_URL, true);
  pushUnique('CDN manifest', CDN_MANIFEST_URL, false);
  pushUnique('GitHub manifest', GITHUB_MANIFEST_URL, false);

  return sources;
}

async function fetchJsonMetadata(source: ManifestSource): Promise<ParsedReleaseMetadata | undefined> {
  const req = http.createHttp();
  const headers: RequestHeaders = {
    Accept: source.isGitHubApi ? 'application/vnd.github+json' : 'application/json',
    'User-Agent': 'HSL-Launcher/3.0'
  };
  try {
    hilog.info(DOMAIN, TAG, 'checking update source=%{public}s url=%{public}s', source.label, source.url);
    const resp = await req.request(source.url, {
      method: http.RequestMethod.GET,
      header: headers,
      connectTimeout: 8000,
      readTimeout: 8000,
      expectDataType: http.HttpDataType.STRING
    });
    if (resp.responseCode === 200 && typeof resp.result === 'string') {
      return parseReleaseDocument(resp.result as string, source.url);
    }
    hilog.warn(DOMAIN, TAG, 'source %{public}s returned HTTP %{public}d', source.label, resp.responseCode);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'source %{public}s failed: %{public}s', source.label, formatIoError(e as Object));
  } finally {
    try {
      req.destroy();
    } catch (de) {
    }
  }
  return undefined;
}

function evaluateLauncherStatus(
  local: LocalLauncherInfo,
  remote: ParsedComponentRemote
): ComponentUpdateInfo {
  let status: UpdateStatus = 'unknown';
  if (remote.code > 0 && local.versionCode > 0 && remote.code > local.versionCode) {
    status = 'update_available';
  } else if (remote.version.length > 0) {
    status = compareSemver(remote.version, local.semver) > 0 ? 'update_available' : 'up_to_date';
  } else if (remote.code > 0 && local.versionCode > 0) {
    status = 'up_to_date';
  }

  let summary: string = '暂未获取到远端版本信息';
  if (status === 'update_available') {
    const verLabel: string = remote.version.length > 0 ? ('v' + remote.version) : '';
    const codeLabel: string = remote.code > 0 ? (' (' + remote.code.toString() + ')') : '';
    summary = '发现新版本 ' + verLabel + codeLabel;
  } else if (status === 'up_to_date') {
    summary = '已是最新 ' + local.displayText;
  }

  return {
    status: status,
    localVersion: local.semver,
    localCode: local.versionCode,
    localSha256: '',
    remoteVersion: remote.version,
    remoteCode: remote.code,
    remoteSha256: remote.sha256,
    downloadUrls: remote.downloadUrls,
    assetName: remote.assetName,
    assetSize: remote.assetSize,
    summary: summary
  };
}

function evaluateRuntimeStatus(
  localRuntime: RuntimeChannel,
  remote: ParsedComponentRemote
): ComponentUpdateInfo {
  const localVer: string = localRuntime.installed ? localRuntime.versionName : '';
  const localSha: string = localRuntime.installed ? localRuntime.sha256 : '';
  let status: UpdateStatus = 'unknown';

  if (!localRuntime.installed) {
    status = 'not_installed';
  } else if (remote.sha256.length >= 32 && localSha.length >= 32) {
    status = remote.sha256.toLowerCase() !== localSha.toLowerCase() ? 'update_available' : 'up_to_date';
  } else if (remote.version.length > 0) {
    status = compareSemver(remote.version, localVer) > 0 ? 'update_available' : 'up_to_date';
  }

  let summary: string = '已安装 · 暂未获取到远端运行时信息';
  if (status === 'not_installed') {
    summary = remote.version.length > 0
      ? ('尚未安装 CoreCLR 运行时 · 远端 v' + remote.version)
      : '尚未安装 CoreCLR 运行时';
  } else if (status === 'update_available') {
    const sizePart: string = remote.assetSize > 0 ? (' · ' + formatBytes(remote.assetSize)) : '';
    const verPart: string = remote.version.length > 0 ? (' v' + remote.version) : '';
    summary = '有新版运行时' + verPart + sizePart;
  } else if (status === 'up_to_date') {
    summary = '已是最新 · ' + (localVer.length > 0 ? localVer : '已安装');
  }

  return {
    status: status,
    localVersion: localVer,
    localCode: 0,
    localSha256: localSha,
    remoteVersion: remote.version,
    remoteCode: 0,
    remoteSha256: remote.sha256,
    downloadUrls: remote.downloadUrls,
    assetName: remote.assetName,
    assetSize: remote.assetSize,
    summary: summary
  };
}

export async function checkAllUpdates(
  ctx: common.Context,
  customUrl?: string
): Promise<UpdateCheckResult> {
  const localLauncher: LocalLauncherInfo = getLocalLauncherInfo();
  const localRuntime: RuntimeChannel = detectCoreclrRuntime(ctx);
  const sources: ManifestSource[] = buildManifestSources(customUrl);
  const checkedAt: number = Date.now();

  let matchedSource: string = '';
  let parsed: ParsedReleaseMetadata | undefined = undefined;
  for (let i = 0; i < sources.length; i++) {
    parsed = await fetchJsonMetadata(sources[i]);
    if (parsed !== undefined) {
      matchedSource = sources[i].label;
      break;
    }
  }

  if (parsed === undefined) {
    const emptyLauncher: ComponentUpdateInfo = {
      status: 'unknown',
      localVersion: localLauncher.semver,
      localCode: localLauncher.versionCode,
      localSha256: '',
      remoteVersion: '',
      remoteCode: 0,
      remoteSha256: '',
      downloadUrls: [],
      assetName: '',
      assetSize: 0,
      summary: '检查更新失败，请检查网络连接'
    };
    const emptyRuntime: ComponentUpdateInfo = {
      status: localRuntime.installed ? 'unknown' : 'not_installed',
      localVersion: localRuntime.installed ? localRuntime.versionName : '',
      localCode: 0,
      localSha256: localRuntime.installed ? localRuntime.sha256 : '',
      remoteVersion: '',
      remoteCode: 0,
      remoteSha256: '',
      downloadUrls: [DEFAULT_RUNTIME_CDN_URL, DEFAULT_RUNTIME_GITHUB_URL],
      assetName: DEFAULT_RUNTIME_CORECLR_ASSET,
      assetSize: 0,
      summary: localRuntime.installed ? '检查更新失败，请稍后重试' : '尚未安装 CoreCLR 运行时'
    };
    return {
      ok: false,
      checkedAt: checkedAt,
      source: '',
      releaseTag: '',
      releaseName: '',
      releaseUrl: GITHUB_RELEASES_PAGE_URL,
      releaseNotes: '',
      publishedAt: '',
      launcher: emptyLauncher,
      runtime: emptyRuntime,
      message: '无法连接更新源，请检查网络后重试'
    };
  }

  const launcherInfo: ComponentUpdateInfo = evaluateLauncherStatus(localLauncher, parsed.launcher);
  const runtimeInfo: ComponentUpdateInfo = evaluateRuntimeStatus(localRuntime, parsed.runtime);

  let overallMsg: string = '检查完成';
  if (launcherInfo.status === 'update_available' && runtimeInfo.status === 'update_available') {
    overallMsg = '发现启动器与 CoreCLR 运行时更新';
  } else if (launcherInfo.status === 'update_available') {
    overallMsg = '发现启动器新版本';
  } else if (runtimeInfo.status === 'update_available') {
    overallMsg = '发现 CoreCLR 运行时新版本';
  } else if (runtimeInfo.status === 'not_installed') {
    overallMsg = '尚未安装 CoreCLR 运行时，可立即在线安装';
  } else if (launcherInfo.status === 'up_to_date' && runtimeInfo.status === 'up_to_date') {
    overallMsg = '启动器与运行时均已是最新版本';
  }

  return {
    ok: true,
    checkedAt: checkedAt,
    source: matchedSource,
    releaseTag: parsed.releaseTag,
    releaseName: parsed.releaseName,
    releaseUrl: parsed.releaseUrl,
    releaseNotes: parsed.releaseNotes,
    publishedAt: parsed.publishedAt,
    launcher: launcherInfo,
    runtime: runtimeInfo,
    message: overallMsg
  };
}

async function downloadWithFallbackUrls(
  urls: string[],
  dstPath: string,
  phase: string,
  onProgress: ProgressCallback,
  cancelToken: DownloadCancelToken
): Promise<DownloadResult> {
  if (urls.length === 0) {
    return { ok: false, statusCode: 0, bytes: 0, message: '未提供下载地址' };
  }
  const slash: number = dstPath.lastIndexOf('/');
  if (slash > 0) {
    mkdirp(dstPath.substring(0, slash));
  }
  let lastRes: DownloadResult = { ok: false, statusCode: 0, bytes: 0, message: '下载失败' };
  for (let i = 0; i < urls.length; i++) {
    if (cancelToken.cancelled) {
      return { ok: false, statusCode: 0, bytes: 0, message: '已取消下载' };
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
        detail: '当前线路不可用，切换备用下载地址…',
        percent: -1
      });
    }
  }
  return lastRes;
}

export async function updateRuntimeFromCheck(
  ctx: common.Context,
  info: ComponentUpdateInfo,
  onProgress: ProgressCallback,
  cancelToken: DownloadCancelToken
): Promise<RuntimeImportResult> {
  const fail = (msg: string): RuntimeImportResult => {
    return {
      ok: false,
      channel: CORECLR_CHANNEL,
      versionName: '',
      installed: false,
      runtimeDir: '',
      message: msg
    };
  };

  const urls: string[] = info.downloadUrls.length > 0
    ? info.downloadUrls
    : [DEFAULT_RUNTIME_CDN_URL, DEFAULT_RUNTIME_GITHUB_URL];
  const tmpBase: string = sandboxRoot() + '/import-tmp';
  mkdirp(tmpBase);
  const tmpPath: string = tmpBase + '/update-rt-' + Date.now().toString(36) + '.zip';

  try {
    const dl: DownloadResult = await downloadWithFallbackUrls(
      urls,
      tmpPath,
      '下载 CoreCLR 运行时',
      onProgress,
      cancelToken
    );
    if (!dl.ok) {
      return fail(cancelToken.cancelled ? '已取消更新' : ('下载运行时失败：' + dl.message));
    }

    onProgress({
      phase: '部署 CoreCLR 运行时',
      detail: '正在解压并校验完整性…',
      percent: -1
    });
    return await installRuntimeZip(ctx, tmpPath, info.remoteSha256, undefined, onProgress);
  } finally {
    removeTree(tmpPath);
  }
}

export async function downloadLauncherHap(
  ctx: common.UIAbilityContext,
  info: ComponentUpdateInfo,
  onProgress: ProgressCallback,
  cancelToken: DownloadCancelToken
): Promise<LauncherDownloadResult> {
  if (info.downloadUrls.length === 0) {
    return {
      ok: false,
      path: '',
      message: '远端发布未提供 .hap 安装包下载地址，请复制发布页链接手动下载'
    };
  }

  const permOk: boolean = await ensureDownloadPermission(ctx);
  const pubRoot: string = storageRoot();
  const baseDir: string = (permOk && pubRoot.length > 0)
    ? (pubRoot + '/updates')
    : (sandboxRoot() + '/updates');
  mkdirp(baseDir);

  const rawName: string = info.assetName.trim().replace(/[\\/]/g, '_');
  const fileName: string = rawName.length > 0 ? rawName : 'hsl-launcher-latest.hap';
  const dstPath: string = baseDir + '/' + fileName;

  const dl: DownloadResult = await downloadWithFallbackUrls(
    info.downloadUrls,
    dstPath,
    '下载启动器安装包',
    onProgress,
    cancelToken
  );

  if (!dl.ok) {
    removeTree(dstPath);
    return {
      ok: false,
      path: '',
      message: cancelToken.cancelled ? '已取消下载' : ('下载安装包失败：' + dl.message)
    };
  }

  return {
    ok: true,
    path: dstPath,
    message: '已下载至 ' + dstPath + '（请在文件管理中安装或签名安装）'
  };
}

export async function copyTextToClipboard(text: string): Promise<boolean> {
  if (text.trim().length === 0) {
    return false;
  }
  try {
    const data: pasteboard.PasteData = pasteboard.createData(
      pasteboard.MIMETYPE_TEXT_PLAIN,
      text
    );
    const board: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
    await board.setData(data);
    return true;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'pasteboard setData failed: %{public}s', JSON.stringify(e as Object));
    return false;
  }
}
