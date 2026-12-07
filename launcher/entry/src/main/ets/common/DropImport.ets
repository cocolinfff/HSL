import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { unifiedDataChannel } from '@kit.ArkData';
import {
  importGameFolder, importPckFile, createInstance, loadLauncherSettings,
  saveLauncherSettings, sandboxRoot, mkdirp, removeTree, exists,
  locateGameRoot, findGamePckInDir, findInstance, listInstances, saveInstance,
  detectPckEngineKind, isSts2Instance
} from './Store';
import { importModsInto, ModImportResult } from './ModImport';
import { copyFileWithProgress } from './GameStorage';
import { installRuntimeZip, setActiveRuntime } from './Runtime';
import { installRuntimeZip as installRuntimeZip30, RuntimeImportResult, GameEngineKind } from './Runtimes';
import { ProgressCallback } from './Theme';

// Drag-drop entry point for the launcher window.
// Supports:
//  - Game body .pck (SlayTheSpire2.pck / SlayTheSpire2.diet.pck)
//  - Game body .zip or folder
//  - Runtime pack .zip (contains runtime.json)
//  - Mod .pck / .json / .dll files, mod folders, or mod .zip archives
const DOMAIN: number = 0x3305;
const TAG: string = 'HSLDrop';
const GAME_PCK_MIN_BYTES: number = 100 * 1024 * 1024;

export interface DropResult {
  ok: boolean;
  message: string;
}

interface UriLikeValue {
  uri?: string;
  oriUri?: string;
}

// Extracts all file/folder URIs or paths from an ArkUI DragEvent across
// HarmonyOS File Manager, Desktop, and text-path drops.
export function extractDropUris(event: DragEvent): string[] {
  const out: string[] = [];
  const pushUnique = (raw: string): void => {
    const trimmed: string = raw.trim();
    if (trimmed.length === 0) {
      return;
    }
    if (!out.includes(trimmed)) {
      out.push(trimmed);
    }
  };

  let data: UnifiedData | undefined = undefined;
  try {
    data = event.getData();
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'event.getData failed: %{public}s', JSON.stringify(e));
    return out;
  }
  if (data === undefined) {
    return out;
  }

  let records: unifiedDataChannel.UnifiedRecord[] = [];
  try {
    records = data.getRecords();
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'getRecords failed: %{public}s', JSON.stringify(e));
    return out;
  }

  for (let i = 0; i < records.length; i++) {
    const rec: unifiedDataChannel.UnifiedRecord = records[i];
    // 1. Standard unifiedDataChannel.File / Folder record
    const asFile = rec as unifiedDataChannel.File;
    if (typeof asFile.uri === 'string' && asFile.uri.length > 0) {
      pushUnique(asFile.uri);
      continue;
    }
    // 2. PlainText record (e.g. dragged path string)
    const asText = rec as unifiedDataChannel.PlainText;
    if (typeof asText.textContent === 'string' && asText.textContent.length > 0) {
      const lines: string[] = asText.textContent.split('\n');
      for (let j = 0; j < lines.length; j++) {
        const line: string = lines[j].trim();
        if (line.startsWith('file://') || line.startsWith('/')) {
          pushUnique(line);
        }
      }
      if (out.length > 0) {
        continue;
      }
    }
    // 3. Fallback to getValue()
    try {
      const val = rec.getValue();
      if (typeof val === 'string' && val.length > 0) {
        pushUnique(val);
      } else if (val !== undefined && val !== null && typeof val === 'object') {
        const obj = val as UriLikeValue;
        if (typeof obj.uri === 'string' && obj.uri.length > 0) {
          pushUnique(obj.uri);
        } else if (typeof obj.oriUri === 'string' && obj.oriUri.length > 0) {
          pushUnique(obj.oriUri);
        }
      }
    } catch (e) {
    }
  }
  return out;
}

function zipHasEntry(path: string, name: string): boolean {
  try {
    const size: number = fs.statSync(path).size;
    const start: number = Math.max(0, size - (256 * 1024));
    const f: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      fs.lseek(f.fd, start);
      const buf: ArrayBuffer = new ArrayBuffer(size - start);
      const n: number = fs.readSync(f.fd, buf);
      const text: string = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buf.slice(0, n)));
      return text.indexOf(name) >= 0;
    } finally {
      fs.closeSync(f.fd);
    }
  } catch (e) {
    return false;
  }
}

function canReadPathDirectly(path: string): boolean {
  if (path.length === 0) {
    return false;
  }
  try {
    const f: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
    fs.closeSync(f.fd);
    return true;
  } catch (e) {
    return false;
  }
}

function probeFileSize(fsPath: string, rawUri: string): number {
  try {
    return fs.statSync(fsPath).size;
  } catch (e) {
  }
  try {
    const f: fs.File = fs.openSync(rawUri, fs.OpenMode.READ_ONLY);
    try {
      return fs.statSync(f.fd).size;
    } finally {
      fs.closeSync(f.fd);
    }
  } catch (e2) {
    return 0;
  }
}

function isDirectoryPath(fsPath: string): boolean {
  if (fsPath.length === 0) {
    return false;
  }
  try {
    return fs.statSync(fsPath).isDirectory();
  } catch (e) {
    return false;
  }
}

function baseNameOf(rawUri: string, fsPath: string): string {
  if (rawUri.startsWith('file://')) {
    try {
      const fu = new fileUri.FileUri(rawUri);
      if (fu.name.length > 0) {
        return fu.name;
      }
    } catch (e) {
    }
  }
  const src: string = fsPath.length > 0 ? fsPath : rawUri;
  const parts: string[] = src.split('/');
  for (let i = parts.length - 1; i >= 0; i--) {
    if (parts[i].length > 0) {
      return parts[i];
    }
  }
  return src;
}

function newInstanceFor(versionId: string, name: string, engineKind?: GameEngineKind): void {
  const settings = loadLauncherSettings();
  let inst = settings.selectedInstanceId.length > 0 ? findInstance(settings.selectedInstanceId) : undefined;
  if (inst === undefined) {
    const all = listInstances();
    inst = all.length > 0 ? all[0] : createInstance(name.length > 0 ? name : '默认配置', versionId, settings.defaultRenderScale);
  }
  inst.versionId = versionId;
  inst.engineKind = engineKind;
  saveInstance(inst);
  settings.selectedInstanceId = inst.id;
  saveLauncherSettings(settings);
}

function modSummary(res: ModImportResult): string {
  let msg: string = res.message;
  for (let i = 0; i < res.mods.length; i++) {
    const repairs: string[] = res.mods[i].repairs;
    if (repairs.length > 0) {
      msg += '；' + res.mods[i].name + '：' + repairs.join('、');
    }
  }
  if (res.notes.length > 0) {
    msg += '；' + res.notes.join('；');
  }
  return msg;
}

async function dropOne(
  rawUri: string,
  onStep: (m: string) => void,
  onProgress?: ProgressCallback,
  targetInstanceId?: string
): Promise<string> {
  let fsPath: string = rawUri;
  if (rawUri.startsWith('file://')) {
    try {
      fsPath = new fileUri.FileUri(rawUri).path;
    } catch (e) {
      fsPath = '';
    }
  }
  const fileName: string = baseNameOf(rawUri, fsPath);
  const lower: string = fileName.toLowerCase();

  // 1. Dropped directory
  if (isDirectoryPath(fsPath)) {
    const root: string = locateGameRoot(fsPath);
    if (root.length > 0) {
      const pckFile: string = findGamePckInDir(root);
      const pckLower: string = baseNameOf('', pckFile).toLowerCase();
      const isDiet: boolean = pckLower.indexOf('diet') >= 0;
      const isSts2Dir: boolean = pckLower.indexOf('slaythespire2') >= 0 ||
        pckLower.indexOf('sts2') >= 0 || pckLower.indexOf('杀戮尖塔') >= 0 ||
        exists(root + '/release_info.json') || exists(root + '/data_sts2_windows_x86_64');
      const displayName: string = isSts2Dir
        ? (isDiet ? 'Slay the Spire 2 (Diet)' : 'Slay the Spire 2')
        : (fileName.length > 0 ? fileName : 'Godot Game');
      const res = await importGameFolder(root, displayName, onStep, onProgress);
      if (!res.ok || res.version === undefined) {
        return res.message;
      }
      newInstanceFor(res.version.id, res.version.name, res.version.engineKind);
      return '已导入游戏本体 ' + res.version.name;
    }
    if (targetInstanceId !== undefined && targetInstanceId.length > 0) {
      onStep('扫描 Mod 目录…');
      const res: ModImportResult = await importModsInto([rawUri], targetInstanceId, onStep);
      if (res.ok) {
        return modSummary(res);
      }
      return res.notes.length > 0 ? res.notes.join('；') : '目录中未找到 Mod';
    }
    return '请先创建实例后再拖入 Mod';
  }

  // 2. Dropped .pck file (game body or Mod)
  if (lower.endsWith('.pck')) {
    const size: number = probeFileSize(fsPath, rawUri);
    const isSts2Name: boolean = lower.indexOf('slaythespire2') >= 0 ||
      lower.indexOf('sts2') >= 0 || lower.indexOf('杀戮尖塔') >= 0;
    const hasTargetInst: boolean = targetInstanceId !== undefined && targetInstanceId.length > 0;
    const targetInst = hasTargetInst ? findInstance(targetInstanceId!) : undefined;
    const targetIsSts2: boolean = targetInst !== undefined ? isSts2Instance(targetInst) : false;
    let hasSidecarManifest: boolean = false;
    if (fsPath.length > 0) {
      const dot: number = fsPath.lastIndexOf('.');
      if (dot > 0) {
        hasSidecarManifest = exists(fsPath.substring(0, dot) + '.json');
      }
    }
    const pckProbePath: string = canReadPathDirectly(fsPath) ? fsPath : rawUri;
    const probedKind: GameEngineKind = detectPckEngineKind(pckProbePath, false, fileName);
    const isStandaloneGodot: boolean = (!hasSidecarManifest && !targetIsSts2) || probedKind === 'godot3';
    const isGameBody: boolean = isSts2Name || size >= GAME_PCK_MIN_BYTES ||
      !hasTargetInst || targetInst === undefined || !targetIsSts2 || isStandaloneGodot;
    if (isGameBody) {
      const src: string = canReadPathDirectly(fsPath) ? fsPath : rawUri;
      let displayName: string = fileName.replace(/\.pck$/i, '');
      if (isSts2Name) {
        displayName = lower.indexOf('diet') >= 0
          ? 'Slay the Spire 2 (Diet)'
          : 'Slay the Spire 2';
      }
      const res = await importPckFile(src, displayName, onStep, onProgress);
      if (!res.ok || res.version === undefined) {
        return res.message;
      }
      newInstanceFor(res.version.id, res.version.name, res.version.engineKind);
      return '已导入游戏本体 ' + res.version.name;
    }
    if (targetInstanceId !== undefined && targetInstanceId.length > 0) {
      const res: ModImportResult = await importModsInto([rawUri], targetInstanceId, onStep);
      return res.ok ? modSummary(res) : ('导入 Mod 失败: ' + fileName);
    }
    return '请先创建实例后再拖入 Mod';
  }

  // 3. Dropped Mod sidecar (.json / .dll)
  if (lower.endsWith('.json') || lower.endsWith('.dll')) {
    if (targetInstanceId !== undefined && targetInstanceId.length > 0) {
      const res: ModImportResult = await importModsInto([rawUri], targetInstanceId, onStep);
      return res.ok ? modSummary(res) : ('导入失败: ' + fileName);
    }
    return '请先创建实例后再拖入 Mod 文件';
  }

  // 4. Dropped .zip archive (runtime pack, game body/diet zip, or mod zip)
  if (!lower.endsWith('.zip')) {
    return '不支持的文件类型：' + fileName;
  }

  const tmpBase: string = sandboxRoot() + '/import-tmp';
  mkdirp(tmpBase);
  let stagedZip: string = '';
  let zipPath: string = fsPath;
  if (!canReadPathDirectly(fsPath)) {
    stagedZip = tmpBase + '/stage-' + Date.now().toString(36) + '.zip';
    onStep('读取拖入文件 ' + fileName + '…');
    try {
      await copyFileWithProgress(rawUri, stagedZip, '读取压缩包', onProgress);
      zipPath = stagedZip;
    } catch (e) {
      removeTree(stagedZip);
      return '无法读取拖入的压缩包：' + fileName;
    }
  }

  try {
    if (zipHasEntry(zipPath, 'libs/libgodot.so') || zipHasEntry(zipPath, 'runtime_manifest.json')) {
      const rtRes: RuntimeImportResult = await installRuntimeZip30(
        undefined, zipPath, undefined, onStep, onProgress, fileName);
      return rtRes.message;
    }
    if (zipHasEntry(zipPath, 'runtime.json')) {
      const res = await installRuntimeZip(zipPath, 'drop:' + fileName, onStep, onProgress);
      if (res.ok && res.pack !== undefined) {
        setActiveRuntime(res.pack.id);
      }
      return res.message;
    }

    const tmpDir: string = tmpBase + '/drop-' + Date.now().toString(36);
    mkdirp(tmpDir);
    try {
      onStep('解压 ' + fileName + '…');
      if (onProgress !== undefined) {
        onProgress({ phase: '解压文件', detail: fileName, percent: -1 });
      }
      await zlib.decompressFile(zipPath, tmpDir);
      const root: string = locateGameRoot(tmpDir);
      if (root.length > 0) {
        const pckFile: string = findGamePckInDir(root);
        const pckLower: string = baseNameOf('', pckFile).toLowerCase();
        const isDiet: boolean = lower.indexOf('diet') >= 0 || pckLower.indexOf('diet') >= 0;
        const isSts2Zip: boolean = lower.indexOf('sts2') >= 0 || lower.indexOf('slaythespire2') >= 0 ||
          lower.indexOf('杀戮尖塔') >= 0 || pckLower.indexOf('slaythespire2') >= 0 ||
          pckLower.indexOf('sts2') >= 0 || exists(root + '/release_info.json') ||
          exists(root + '/data_sts2_windows_x86_64');
        const displayName: string = isSts2Zip
          ? (isDiet ? 'Slay the Spire 2 (Diet)' : 'Slay the Spire 2')
          : fileName.replace(/\.zip$/i, '');
        const res = await importGameFolder(root, displayName, onStep, onProgress);
        if (!res.ok || res.version === undefined) {
          return res.message;
        }
        newInstanceFor(res.version.id, res.version.name, res.version.engineKind);
        return '已导入游戏本体 ' + res.version.name;
      }
      if (targetInstanceId !== undefined && targetInstanceId.length > 0) {
        const res: ModImportResult = await importModsInto([tmpDir], targetInstanceId, onStep);
        if (res.ok) {
          return modSummary(res);
        }
      }
      return '压缩包内未找到游戏本体、运行时或 Mod';
    } finally {
      removeTree(tmpDir);
    }
  } finally {
    if (stagedZip.length > 0) {
      removeTree(stagedZip);
    }
  }
}

export async function importDropped(
  uris: string[],
  onStep: (m: string) => void,
  onProgress?: ProgressCallback,
  targetInstanceId?: string
): Promise<DropResult> {
  const done: string[] = [];
  for (let i = 0; i < uris.length; i++) {
    const raw: string = uris[i];
    if (raw.length === 0) {
      continue;
    }
    hilog.info(DOMAIN, TAG, 'drop %{public}s', raw);
    const wrappedProgress: ProgressCallback | undefined = onProgress !== undefined
      ? (info) => {
        onProgress({
          phase: info.phase,
          detail: info.detail,
          percent: info.percent,
          stepIndex: uris.length > 1 ? (i + 1) : info.stepIndex,
          stepTotal: uris.length > 1 ? uris.length : info.stepTotal
        });
      }
      : undefined;
    const msg: string = await dropOne(raw, onStep, wrappedProgress, targetInstanceId);
    done.push(msg);
  }
  return { ok: done.length > 0, message: done.join('；') };
}
