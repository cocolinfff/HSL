import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import {
  importGameFolder, importPckFile, createInstance, loadLauncherSettings,
  saveLauncherSettings, filesDir, mkdirp, removeTree, exists
} from './Store';
import { installRuntimeZip } from './Runtime';

// Drag-drop entry point for the launcher window. Accepts .pck files (game
// data), game .zip archives and runtime packs (.zip with runtime.json).
const DOMAIN: number = 0x3305;
const TAG: string = 'HSLDrop';

export interface DropResult {
  ok: boolean;
  message: string;
}

function zipHasEntry(path: string, name: string): boolean {
  // The central directory is at the end; both our packs have few entries so
  // the name is inside the last 256 KiB.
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

function gameRoot(dir: string): string {
  if (exists(dir + '/SlayTheSpire2.pck')) {
    return dir;
  }
  try {
    const names: string[] = fs.listFileSync(dir);
    for (let i = 0; i < names.length; i++) {
      const sub: string = dir + '/' + names[i];
      if (exists(sub + '/SlayTheSpire2.pck')) {
        return sub;
      }
    }
  } catch (e) {
  }
  return '';
}

async function dropOne(path: string, onStep: (m: string) => void): Promise<string> {
  const lower: string = path.toLowerCase();
  if (lower.endsWith('.pck')) {
    const res = await importPckFile(path, 'Slay the Spire 2', onStep);
    if (!res.ok || res.version === undefined) {
      return res.message;
    }
    newInstanceFor(res.version.id, res.version.name);
    return '已导入游戏本体 ' + res.version.name;
  }
  if (!lower.endsWith('.zip')) {
    return '不支持的文件：' + path;
  }
  if (zipHasEntry(path, 'runtime.json')) {
    const res = await installRuntimeZip(path, 'drop', onStep);
    return res.message;
  }
  const tmp: string = filesDir() + '/import-tmp/drop-' + Date.now().toString(36);
  mkdirp(tmp);
  try {
    onStep('解压 ' + path.split('/').pop() + ' …');
    await zlib.decompressFile(path, tmp);
    const root: string = gameRoot(tmp);
    if (root.length === 0) {
      return '压缩包里没有 SlayTheSpire2.pck';
    }
    const res = await importGameFolder(root, 'Slay the Spire 2', onStep);
    if (!res.ok || res.version === undefined) {
      return res.message;
    }
    newInstanceFor(res.version.id, res.version.name);
    return '已导入游戏本体 ' + res.version.name;
  } finally {
    removeTree(tmp);
  }
}

function newInstanceFor(versionId: string, name: string): void {
  const settings = loadLauncherSettings();
  const inst = createInstance(name, versionId, settings.defaultRenderScale);
  settings.selectedInstanceId = inst.id;
  saveLauncherSettings(settings);
}

export async function importDropped(uris: string[], onStep: (m: string) => void): Promise<DropResult> {
  const done: string[] = [];
  for (let i = 0; i < uris.length; i++) {
    let path: string = uris[i];
    if (path.startsWith('file://')) {
      try {
        path = new fileUri.FileUri(path).path;
      } catch (e) {
      }
    }
    if (path.length === 0) {
      continue;
    }
    hilog.info(DOMAIN, TAG, 'drop %{public}s', path);
    const msg: string = await dropOne(path, onStep);
    done.push(msg);
  }
  return { ok: done.length > 0, message: done.join('；') };
}
