import { zlib } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  downloadFileStream, DownloadCancelToken, DownloadResult
} from './Runtime';
import {
  importRuntimePackage, RuntimeImportResult
} from './Runtimes';
import {
  sandboxRoot, mkdirp, removeTree, locateGameRoot,
  importGameFolder, importPckFile, ImportResult
} from './Store';
import { ProgressInfo, ProgressCallback } from './Theme';

// One-click installer for the latest runtime HAP + Diet PCK from GitHub Releases.
//
// Scheme 2: a runtime is an installable HAP (its own bundle), not a zip pack, so
// step A downloads `hsl-runtime-<channel>-unsigned.hap`, validates it through
// importRuntimePackage() and - when this build cannot install bundles itself -
// leaves it in Download/HSL/runtimes/packages/<channel>/ for the user to install.
// Run `gh release upload` / the release workflow with exactly these asset names.

const DOMAIN: number = 0x3306;
const TAG: string = 'HSLOneClick';

export const DEFAULT_GITHUB_REPO: string = 'cocolinfff/HSL';

// Release asset names. They must match the uploaded assets byte for byte.
export const DEFAULT_RUNTIME_AOT_ASSET: string = 'hsl-runtime-aot-unsigned.hap';
export const DEFAULT_RUNTIME_CORECLR_ASSET: string = 'hsl-runtime-coreclr-unsigned.hap';
export const DEFAULT_RUNTIME_ASSET: string = DEFAULT_RUNTIME_AOT_ASSET;
export const DEFAULT_DIET_ASSET: string = 'SlayTheSpire2.diet.zip';

export const DEFAULT_GITHUB_BASE: string =
  'https://github.com/' + DEFAULT_GITHUB_REPO + '/releases/latest/download';
export const DEFAULT_CDN_BASE: string =
  'https://ghfast.top/https://github.com/' + DEFAULT_GITHUB_REPO + '/releases/latest/download';

/** Release asset for a runtime channel ('coreclr' -> CoreCLR, everything else AOT). */
export function defaultRuntimeAsset(channel: string): string {
  return channel === 'coreclr' ? DEFAULT_RUNTIME_CORECLR_ASSET : DEFAULT_RUNTIME_AOT_ASSET;
}

export type StepStatus = 'idle' | 'running' | 'done' | 'skipped' | 'error';

export interface OneClickOptions {
  installRuntime: boolean;
  installDiet: boolean;
  sourceMode: string; // 'auto' | 'cdn' | 'github' | 'custom'
  runtimeChannel: string; // 'aot' | 'coreclr'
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
  // Runtime step outcome, so the page can refresh the channel card and tell the
  // user where the .hap landed when the OS install is still pending.
  runtimeChannel: string;      // '' when the runtime step was skipped
  runtimeHapPath: string;      // file path when downloaded but not installed
  runtimeInstalled: boolean;   // already installed on device?
  runtimeVersionName: string;
}

export function buildCandidateUrls(
  assetName: string,
  sourceMode: string,
  customUrl: string
): string[] {
  const trimmedCustom: string = customUrl.trim();
  if (sourceMode === 'custom') {
    return trimmedCustom.length > 0 ? [trimmedCustom] : [];
  }
  const cdnUrl: string = DEFAULT_CDN_BASE + '/' + assetName;
  const ghUrl: string = DEFAULT_GITHUB_BASE + '/' + assetName;
  if (sourceMode === 'cdn') {
    return [cdnUrl];
  }
  if (sourceMode === 'github') {
    return [ghUrl];
  }
  // 'auto': CDN first, fallback to GitHub Releases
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
      ? (i === 0 ? (phase + ' (CDN)') : (phase + ' (GitHub)'))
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
        detail: 'CDN 不可用，切换 GitHub 重试…',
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

  const totalSteps: number = (opts.installRuntime ? 1 : 0) + (opts.installDiet ? 1 : 0);
  if (totalSteps === 0) {
    return {
      ok: false, message: '请至少选择一项安装内容', versionId: '',
      runtimeChannel: '', runtimeHapPath: '', runtimeInstalled: false, runtimeVersionName: ''
    };
  }

  let stepCursor: number = 0;
  let installedVersionId: string = '';
  let runtimeChannel: string = '';
  let runtimeHapPath: string = '';
  let runtimeInstalled: boolean = false;
  let runtimeVersionName: string = '';
  const tmpBase: string = sandboxRoot() + '/import-tmp';
  mkdirp(tmpBase);

  // Step A: Runtime HAP (scheme 2 bundle, installed by the OS - not a zip pack)
  if (opts.installRuntime) {
    stepCursor++;
    const stepNo: number = stepCursor;
    const channel: string = opts.runtimeChannel === 'coreclr' ? 'coreclr' : 'aot';
    const assetName: string = defaultRuntimeAsset(channel);
    runtimeChannel = channel;

    state.runtimeStatus = 'running';
    state.runtimeNote = '准备下载 ' + assetName;
    emit();

    const runtimeUrls: string[] = buildCandidateUrls(
      assetName,
      opts.sourceMode,
      opts.customRuntimeUrl
    );
    const firstUrl: string = runtimeUrls.length > 0 ? runtimeUrls[0].toLowerCase() : '';
    const isZip: boolean = firstUrl.endsWith('.zip');
    const rtTmp: string = tmpBase + '/oneclick-rt-' + Date.now().toString(36) + (isZip ? '.zip' : '.hap');
    // importRuntimePackage() decides by the file name: a custom URL may point at
    // a .zip that wraps the .hap, so the staged name has to carry that suffix.
    const importName: string = isZip ? (assetName.replace(/\.[a-z0-9]+$/i, '') + '.zip') : assetName;

    try {
      const dl: DownloadResult = await downloadWithFallback(
        runtimeUrls,
        rtTmp,
        '下载运行时 HAP',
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
        return {
          ok: false, message: '运行时下载失败：' + dl.message, versionId: '',
          runtimeChannel: channel, runtimeHapPath: '', runtimeInstalled: false, runtimeVersionName: ''
        };
      }

      state.runtimeNote = '校验安装包…';
      state.progress = {
        phase: '校验运行时 HAP',
        detail: assetName,
        percent: -1,
        stepIndex: stepNo,
        stepTotal: totalSteps
      };
      emit();

      const imported: RuntimeImportResult = await importRuntimePackage(
        rtTmp,
        importName,
        (msg: string) => {
          state.runtimeNote = msg;
          emit();
        }
      );

      if (!imported.ok) {
        state.runtimeStatus = 'error';
        state.runtimeNote = imported.message;
        emit();
        return {
          ok: false, message: imported.message, versionId: '',
          runtimeChannel: channel, runtimeHapPath: '', runtimeInstalled: false, runtimeVersionName: ''
        };
      }

      runtimeChannel = imported.channel.length > 0 ? imported.channel : channel;
      runtimeInstalled = imported.installed;
      runtimeVersionName = imported.versionName;
      runtimeHapPath = imported.installed ? '' : imported.hapPath;
      state.runtimeStatus = 'done';
      state.runtimeNote = imported.installed
        ? ('已安装 ' + imported.versionName + '（' + imported.channel + '）')
        : ('已下载到 ' + imported.hapPath + '（请签名并通过系统/hdc 安装后刷新）');
      emit();
    } finally {
      removeTree(rtTmp);
    }
  }

  // Step B: Diet Game Package (.pck or .zip wrapping one)
  if (opts.installDiet) {
    if (cancelToken.cancelled) {
      return {
        ok: false, message: '已取消安装', versionId: '',
        runtimeChannel: runtimeChannel, runtimeHapPath: runtimeHapPath,
        runtimeInstalled: runtimeInstalled, runtimeVersionName: runtimeVersionName
      };
    }
    stepCursor++;
    const stepNo: number = stepCursor;
    state.dietStatus = 'running';
    state.dietNote = '下载中…';
    emit();

    const dietUrls: string[] = buildCandidateUrls(
      DEFAULT_DIET_ASSET,
      opts.sourceMode,
      opts.customDietUrl
    );
    const isRawPck: boolean = dietUrls.length > 0 && dietUrls[0].toLowerCase().endsWith('.pck');
    const dietTmp: string = tmpBase + '/oneclick-diet-' + Date.now().toString(36) + (isRawPck ? '.pck' : '.zip');

    const dl: DownloadResult = await downloadWithFallback(
      dietUrls,
      dietTmp,
      '下载 Diet 游戏包',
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
      return {
        ok: false, message: 'Diet 游戏包下载失败：' + dl.message, versionId: '',
        runtimeChannel: runtimeChannel, runtimeHapPath: runtimeHapPath,
        runtimeInstalled: runtimeInstalled, runtimeVersionName: runtimeVersionName
      };
    }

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
      const extractDir: string = tmpBase + '/oneclick-extract-' + Date.now().toString(36);
      mkdirp(extractDir);
      try {
        state.dietNote = '解压 Diet 包…';
        state.progress = {
          phase: '解压 Diet 包',
          detail: '正在解压游戏资源…',
          percent: -1,
          stepIndex: stepNo,
          stepTotal: totalSteps
        };
        emit();
        await zlib.decompressFile(dietTmp, extractDir);
        const root: string = locateGameRoot(extractDir);
        if (root.length === 0) {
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
            }
          );
        }
      } catch (e) {
        importRes = { ok: false, message: '解压 Diet 包失败' };
      } finally {
        removeTree(extractDir);
        removeTree(dietTmp);
      }
    }

    if (!importRes.ok || importRes.version === undefined) {
      state.dietStatus = 'error';
      state.dietNote = importRes.message;
      emit();
      return {
        ok: false, message: importRes.message, versionId: '',
        runtimeChannel: runtimeChannel, runtimeHapPath: runtimeHapPath,
        runtimeInstalled: runtimeInstalled, runtimeVersionName: runtimeVersionName
      };
    }

    installedVersionId = importRes.version.id;
    state.dietStatus = 'done';
    state.dietNote = importRes.version.name;
    emit();
  }

  state.progress = { phase: '安装完成', detail: '已就绪，可以启动游戏', percent: 100 };
  emit();
  let message: string = '一键安装完成';
  if (runtimeChannel.length > 0 && !runtimeInstalled) {
    message = '运行时安装包已就绪，签名安装后即可启动';
  }
  return {
    ok: true,
    message: message,
    versionId: installedVersionId,
    runtimeChannel: runtimeChannel,
    runtimeHapPath: runtimeHapPath,
    runtimeInstalled: runtimeInstalled,
    runtimeVersionName: runtimeVersionName
  };
}
