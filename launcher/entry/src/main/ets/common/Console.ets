import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

// The game gates its developer console on `full_console` in settings.save
// (normally %APPDATA%/SlayTheSpire2/steam/settings.save on desktop). On
// HarmonyOS the file lives in the app sandbox. The game re-serialises the file
// on save, so the flag has to be re-applied before each launch -- doing it from
// the shell (instead of a mod) keeps it an explicit per-instance choice.
//
// Textual insert only: the game rejects a round-tripped JSON and renames it to
// *.UNR.corrupt, so never parse/serialise the file.
const DOMAIN: number = 0x3304;
const TAG: string = 'HSLConsole';
const FILES: string = '/data/storage/el2/base/files';
const ROOTS: string[] = ['default', 'modded', 'steam'];

export interface ConsoleResult {
  changed: number;
  found: number;
  message: string;
}

function exists(path: string): boolean {
  try {
    fs.statSync(path);
    return true;
  } catch (e) {
    return false;
  }
}

function readText(path: string): string {
  try {
    return fs.readTextSync(path);
  } catch (e) {
    return '';
  }
}

function writeText(path: string, text: string): boolean {
  try {
    const f: fs.File = fs.openSync(path,
      fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, text);
    } finally {
      fs.closeSync(f.fd);
    }
    return true;
  } catch (e) {
    return false;
  }
}

// Insert after the opening brace, matching the game's two-space style.
function enable(text: string): string {
  if (text.indexOf('"full_console"') >= 0) {
    return text;
  }
  const brace: number = text.indexOf('{');
  if (brace < 0) {
    return text;
  }
  return text.substring(0, brace + 1) + '\n  "full_console": true,' + text.substring(brace + 1);
}

// Drop the member we inserted (with its trailing comma). A hand-edited file
// with a different shape is left alone rather than risking invalid JSON.
function disable(text: string): string {
  const re: RegExp = /\n[ \t]*"full_console"[ \t]*:[ \t]*(true|false)[ \t]*,/;
  return text.replace(re, '');
}

export function settingsFiles(): string[] {
  const out: string[] = [];
  for (let r = 0; r < ROOTS.length; r++) {
    const root: string = FILES + '/' + ROOTS[r];
    let names: string[] = [];
    try {
      names = fs.listFileSync(root);
    } catch (e) {
      continue;
    }
    for (let i = 0; i < names.length; i++) {
      const profile: string = root + '/' + names[i];
      const direct: string = profile + '/settings.save';
      if (exists(direct)) {
        out.push(direct);
        continue;
      }
      // steam/<steamid>/profile1/settings.save
      let sub: string[] = [];
      try {
        sub = fs.listFileSync(profile);
      } catch (e) {
        continue;
      }
      for (let j = 0; j < sub.length; j++) {
        const nested: string = profile + '/' + sub[j] + '/settings.save';
        if (exists(nested)) {
          out.push(nested);
        }
      }
    }
  }
  return out;
}

export function applyConsole(enabled: boolean): ConsoleResult {
  const files: string[] = settingsFiles();
  let changed: number = 0;
  for (let i = 0; i < files.length; i++) {
    const before: string = readText(files[i]);
    if (before.length === 0) {
      continue;
    }
    const after: string = enabled ? enable(before) : disable(before);
    if (after !== before && writeText(files[i], after)) {
      changed++;
    }
  }
  const msg: string = files.length === 0
    ? '未找到 settings.save（先启动一次游戏）'
    : (enabled ? '控制台已解锁' : '控制台已锁定');
  hilog.info(DOMAIN, TAG, 'console=%{public}s files=%{public}d changed=%{public}d',
    enabled ? 'on' : 'off', files.length, changed);
  return { changed: changed, found: files.length, message: msg };
}
