import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { unifiedDataChannel } from '@kit.ArkData';
import {
  importGameFolder, importPckFile, createInstance, loadLauncherSettings,
  saveLauncherSettings, sandboxRoot, mkdirp, removeTree, exists,
  locateGameRoot, findGamePckInDir, findInstance, listInstances, saveInstance,
  importModUri, importModFolderUri, instanceDir
} from './Store';
import { copyFileWithProgress } from './GameStorage';
import { installRuntimeZip, setActiveRuntime } from './Runtime';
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

function newInstanceFor(versionId: string, name: string): void {
  const settings = loadLauncherSettings();
  let inst = settings.selectedInstanceId.length > 0 ? findInstance(settings.selectedInstanceId) : undefined;
  if (inst === undefined) {
    const all = listInstances();
    inst = all.length > 0 ? all[0] : createInstance(name.length > 0 ? name : '默认配置', versionId, settings.defaultRenderScale);
  }
  inst.versionId = versionId;
  saveInstance(inst);
  settings.selectedInstanceId = inst.id;
  saveLauncherSettings(settings);
}

function enableModsOnInstance(instanceId: string, fileNames: string[]): void {
  const inst = findInstance(instanceId);
  if (inst === undefined) {
    return;
  }
  let changed: boolean = false;
  for (let i = 0; i < fileNames.length; i++) {
    const n: string = fileNames[i];
    if ((n.endsWith('.pck') || n.endsWith('.dll')) && !inst.mods.includes(n)) {
      inst.mods.push(n);
      changed = true;
    }
  }
  if (changed) {
    saveInstance(inst);
  }
}

function importModsFromExtractedDir(dir: string, instanceId: string): number {
  const dstDir: string = instanceDir(instanceId) + '/mods';
  mkdirp(dstDir);
  const copied: string[] = [];
  const scanDir = (cur: string, depth: number): void => {
    if (depth > 2) {
      return;
    }
    let names: string[] = [];
    try {
      names = fs.listFileSync(cur);
    } catch (e) {
      return;
    }
    for (let i = 0; i < names.length; i++) {
      const n: string = names[i];
      const full: string = cur + '/' + n;
      if (isDirectoryPath(full)) {
        scanDir(full, depth + 1);
        continue;
      }
      const lower: string = n.toLowerCase();
      if (lower.endsWith('.pck') || lower.endsWith('.json') || lower.endsWith('.dll')) {
        try {
          fs.copyFileSync(full, dstDir + '/' + n);
          copied.push(n);
        } catch (e) {
        }
      }
    }
  };
  scanDir(dir, 0);
  if (copied.length > 0) {
    enableModsOnInstance(instanceId, copied);
  }
  return copied.length;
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
      const isDiet: boolean = pckFile.toLowerCase().indexOf('diet') >= 0;
      const displayName: string = isDiet ? 'Slay the Spire 2 (Diet)' : 'Slay the Spire 2';
      const res = await importGameFolder(root, displayName, onStep, onProgress);
      if (!res.ok || res.version === undefined) {
        return res.message;
      }
      newInstanceFor(res.version.id, res.version.name);
      return '已导入游戏本体 ' + res.version.name;
    }
    if (targetInstanceId !== undefined && targetInstanceId.length > 0) {
      const modFiles: string[] = await importModFolderUri(targetInstanceId, rawUri);
      if (modFiles.length > 0) {
        enableModsOnInstance(targetInstanceId, modFiles);
        return '已导入 Mod 目录 (' + modFiles.length.toString() + ' 个文件)';
      }
    }
    return '目录中未找到游戏本体或 Mod 文件';
  }

  // 2. Dropped .pck file (game body or Mod)
  if (lower.endsWith('.pck')) {
    const size: number = probeFileSize(fsPath, rawUri);
    const isGameBody: boolean = lower.indexOf('slaythespire2') >= 0 || size >= GAME_PCK_MIN_BYTES;
    if (isGameBody) {
      const src: string = canReadPathDirectly(fsPath) ? fsPath : rawUri;
      const displayName: string = lower.indexOf('diet') >= 0
        ? 'Slay the Spire 2 (Diet)'
        : 'Slay the Spire 2';
      const res = await importPckFile(src, displayName, onStep, onProgress);
      if (!res.ok || res.version === undefined) {
        return res.message;
      }
      newInstanceFor(res.version.id, res.version.name);
      return '已导入游戏本体 ' + res.version.name;
    }
    if (targetInstanceId !== undefined && targetInstanceId.length > 0) {
      try {
        const added: string = await importModUri(targetInstanceId, rawUri);
        enableModsOnInstance(targetInstanceId, [added]);
        return '已导入 Mod ' + added;
      } catch (e) {
        return '导入 Mod 失败: ' + fileName;
      }
    }
    return '请先创建实例后再拖入 Mod';
  }

  // 3. Dropped Mod sidecar (.json / .dll)
  if (lower.endsWith('.json') || lower.endsWith('.dll')) {
    if (targetInstanceId !== undefined && targetInstanceId.length > 0) {
      try {
        const added: string = await importModUri(targetInstanceId, rawUri);
        enableModsOnInstance(targetInstanceId, [added]);
        return '已导入 Mod 文件 ' + added;
      } catch (e) {
        return '导入失败: ' + fileName;
      }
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
        const isDiet: boolean = lower.indexOf('diet') >= 0 || pckFile.toLowerCase().indexOf('diet') >= 0;
        const displayName: string = isDiet ? 'Slay the Spire 2 (Diet)' : 'Slay the Spire 2';
        const res = await importGameFolder(root, displayName, onStep, onProgress);
        if (!res.ok || res.version === undefined) {
          return res.message;
        }
        newInstanceFor(res.version.id, res.version.name);
        return '已导入游戏本体 ' + res.version.name;
      }
      if (targetInstanceId !== undefined && targetInstanceId.length > 0) {
        const modCount: number = importModsFromExtractedDir(tmpDir, targetInstanceId);
        if (modCount > 0) {
          return '已从压缩包导入 ' + modCount.toString() + ' 个 Mod 文件';
        }
      }
      return '压缩包内未找到游戏本体或运行时';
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
