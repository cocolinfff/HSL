import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { storageRoot } from './GameStorage';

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

function pushUnique(out: string[], path: string): void {
  if (!out.includes(path)) {
    out.push(path);
  }
}

/** settings.save of one account/modded tree (plus the older nested profile shape). */
function collectTreeSettings(dir: string, out: string[]): void {
  const direct: string = dir + '/settings.save';
  if (exists(direct)) {
    pushUnique(out, direct);
  }
  let names: string[] = [];
  try {
    names = fs.listFileSync(dir);
  } catch (e) {
    return;
  }
  for (let i = 0; i < names.length; i++) {
    const nested: string = dir + '/' + names[i] + '/settings.save';
    if (exists(nested)) {
      pushUnique(out, nested);
    }
  }
}

/**
 * Every `settings.save` the game may consult.
 *
 * Since the global-save change the game runs on one shared `user://`
 * (Download/HSL/userdata) that STS2 forks into default/1, default/1/modded,
 * steam/<id> and steam/<id>/modded; the launcher additionally keeps the same file
 * in each global save slot. The old sandbox roots stay as a legacy fallback.
 * `applyConsole()` therefore patches userdata *and* the active slot, so unlocking
 * the console survives every channel/mod combination.
 */
export function settingsFiles(): string[] {
  const out: string[] = [];
  const root: string = storageRoot();

  const userData: string = root + '/userdata';
  collectTreeSettings(userData + '/default/1', out);
  collectTreeSettings(userData + '/default/1/modded', out);
  const steamRoot: string = userData + '/steam';
  let ids: string[] = [];
  try {
    ids = fs.listFileSync(steamRoot);
  } catch (e) {
    ids = [];
  }
  for (let i = 0; i < ids.length; i++) {
    collectTreeSettings(steamRoot + '/' + ids[i], out);
    collectTreeSettings(steamRoot + '/' + ids[i] + '/modded', out);
  }

  for (let s = 1; s <= 3; s++) {
    const slot: string = root + '/saves/slot' + s.toString() + '/settings.save';
    if (exists(slot)) {
      pushUnique(out, slot);
    }
  }

  for (let r = 0; r < ROOTS.length; r++) {
    collectTreeSettings(FILES + '/' + ROOTS[r], out);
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

// --- display settings (window mode / size) --------------------------------
//
// The launcher's 窗口模式 / 分辨率 only reached the ArkUI window, and the game
// then re-applied its own `settings.save` (`fullscreen: true`,
// `window_size: 1920x1080`) on startup, so the choice looked ignored. Patch the
// same two keys the game reads, textually, right before launch.
//
// Same rule as above: never JSON round-trip this file (the game renames a
// round-tripped file to *.UNR.corrupt).

export interface DisplayResult {
  changed: number;
  found: number;
}

function patchBool(text: string, key: string, value: boolean): string {
  const at: number = text.indexOf(key);
  if (at < 0) {
    return text;
  }
  const colon: number = text.indexOf(':', at);
  if (colon < 0) {
    return text;
  }
  const rest: string = text.substring(colon + 1);
  const m: RegExpMatchArray | null = rest.match(/^\s*(true|false)/);
  if (m === null) {
    return text;
  }
  const lit: string = m[1];
  const start: number = colon + 1 + m[0].lastIndexOf(lit);
  return text.substring(0, start) + (value ? 'true' : 'false') +
    text.substring(start + lit.length);
}

function patchWindowSize(text: string, width: number, height: number): string {
  const key: string = '"window_size"';
  const at: number = text.indexOf(key);
  if (at < 0) {
    return text;
  }
  const open: number = text.indexOf('{', at);
  if (open < 0) {
    return text;
  }
  const close: number = text.indexOf('}', open);
  if (close < 0) {
    return text;
  }
  const block: string = '{\n    "X": ' + width.toString() +
    ',\n    "Y": ' + height.toString() + '\n  }';
  return text.substring(0, open) + block + text.substring(close + 1);
}

/**
 * Applies the launcher's window mode / resolution to every settings.save tree.
 * `width`/`height` of 0 keep the game's current window size.
 */
export function applyDisplay(fullscreen: boolean, width: number, height: number): DisplayResult {
  const files: string[] = settingsFiles();
  let changed: number = 0;
  for (let i = 0; i < files.length; i++) {
    const before: string = readText(files[i]);
    if (before.length === 0) {
      continue;
    }
    let after: string = patchBool(before, '"fullscreen"', fullscreen);
    if (width >= 640 && height >= 360) {
      after = patchWindowSize(after, width, height);
    }
    if (after !== before && writeText(files[i], after)) {
      changed++;
    }
  }
  hilog.info(DOMAIN, TAG, 'display fullscreen=%{public}s size=%{public}dx%{public}d files=%{public}d changed=%{public}d',
    fullscreen ? 'on' : 'off', width, height, files.length, changed);
  return { changed: changed, found: files.length };
}

// --- fast mode (the game's own animation speed setting) --------------------
//
// prefs.save carries `"fast_mode": "normal" | "fast" | "instant"`
// (MegaCrit.Sts2.Core.Settings.FastModeType). Patching it is the least
// invasive way to shorten or skip battle animations: the game itself decides
// what to speed up, so gameplay logic stays untouched.

function collectTreePrefs(tree: string, out: string[]): void {
  for (let p = 1; p <= 3; p++) {
    const f: string = tree + '/profile' + p.toString() + '/saves/prefs.save';
    if (exists(f)) {
      pushUnique(out, f);
    }
  }
}

export function prefsFiles(): string[] {
  const out: string[] = [];
  const root: string = storageRoot();
  const userData: string = root + '/userdata';
  collectTreePrefs(userData + '/default/1', out);
  collectTreePrefs(userData + '/default/1/modded', out);
  let ids: string[] = [];
  try {
    ids = fs.listFileSync(userData + '/steam');
  } catch (e) {
    ids = [];
  }
  for (let i = 0; i < ids.length; i++) {
    collectTreePrefs(userData + '/steam/' + ids[i], out);
    collectTreePrefs(userData + '/steam/' + ids[i] + '/modded', out);
  }
  for (let s = 1; s <= 3; s++) {
    collectTreePrefs(root + '/saves/slot' + s.toString(), out);
  }
  for (let r = 0; r < ROOTS.length; r++) {
    collectTreePrefs(FILES + '/' + ROOTS[r], out);
  }
  return out;
}

/** Rewrites `"fast_mode": "<value>"` textually (never JSON round-trips). */
export function applyFastMode(mode: string): number {
  const want: string = (mode === 'fast' || mode === 'instant') ? mode : 'normal';
  const files: string[] = prefsFiles();
  let changed: number = 0;
  for (let i = 0; i < files.length; i++) {
    const before: string = readText(files[i]);
    if (before.length === 0) {
      continue;
    }
    const key: string = '"fast_mode"';
    const at: number = before.indexOf(key);
    if (at < 0) {
      continue;
    }
    const colon: number = before.indexOf(':', at);
    if (colon < 0) {
      continue;
    }
    const open: number = before.indexOf('"', colon);
    const close: number = open < 0 ? -1 : before.indexOf('"', open + 1);
    if (open < 0 || close < 0) {
      continue;
    }
    const after: string = before.substring(0, open + 1) + want + before.substring(close);
    if (after !== before && writeText(files[i], after)) {
      changed++;
    }
  }
  hilog.info(DOMAIN, TAG, 'fast_mode=%{public}s files=%{public}d changed=%{public}d',
    want, files.length, changed);
  return changed;
}
