import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { storageRoot } from './GameStorage';
import { loadLauncherSettings, saveLauncherSettings } from './Store';

/**
 * Global 3-slot save system (Launcher-only, no engine change).
 *
 * `sts2.dll` (UserDataPathProvider) forks saves into up to four trees inside
 * `user://` (= HSL_USER_DATA_DIR):
 *
 *     default/1/            offline, no mod
 *     default/1/modded/     offline, ANY mod loaded (even BaseLib)
 *     steam/<id>/           Steam Relay, no mod
 *     steam/<id>/modded/    Steam Relay, modded
 *
 * `shader_cache/` and `vulkan/` sit at the `user://` root and are NEVER forked,
 * so this module only ever touches the four save trees.
 *
 * Two rules make this bullet-proof (see the v2 comment blocks below):
 *   1. reconcile is TWO-PHASE: read every tree first, write the slot last. The
 *      naive "copy while comparing dst mtime" version destroyed modded saves,
 *      because `copyFileSync` stamps the destination with "now" and the next
 *      (staler) tree then looked newer.
 *   2. every tree write is remembered as `lastMirroredAt`, so "the player really
 *      played here" means `activity > lastMirroredAt`, not "some file is newer".
 */

const DOMAIN: number = 0x3308;
const TAG: string = 'HSLSaveSlots';

export const SLOT_COUNT: number = 3;
// Ghost-run guard: progress.save must be at least this much newer than the run
// file we are about to retire, otherwise we are looking at a copy artefact.
const RUN_RETIRE_MARGIN_MS: number = 1000;

export interface SaveSlotInfo {
  slot: number;
  name: string;
  active: boolean;
  hasProgress: boolean;
  hasCurrentRun: boolean;
  fileCount: number;
  totalBytes: number;
  updatedAt: number;
}

export interface SaveSlotOpResult {
  ok: boolean;
  message: string;
}

interface SaveTree {
  path: string;       // tree holding profile.save + profile1..3
  accountDir: string; // tree holding settings.save + mod_data
  modded: boolean;
}

interface SlotMeta {
  name: string;
  updatedAt: number;
  lastMirroredAt: number;
}

/** On-disk shape of `slot.json`; every field is optional (old files, hand edits). */
interface SlotMetaDoc {
  slot?: number;
  name?: string;
  updatedAt?: number;
  lastMirroredAt?: number;
}

interface TreeFile {
  rel: string;      // path inside the canonical slot layout
  abs: string;
  mtime: number;    // ms
  treePath: string;
}

// --- small fs helpers (kept local so this module never depends on Store) ---

function exists(path: string): boolean {
  try {
    fs.statSync(path);
    return true;
  } catch (e) {
    return false;
  }
}

function isDir(path: string): boolean {
  try {
    return fs.statSync(path).isDirectory();
  } catch (e) {
    return false;
  }
}

function mkdirp(path: string): void {
  try {
    fs.mkdirSync(path, true);
  } catch (e) {
  }
}

function listNames(path: string): string[] {
  try {
    return fs.listFileSync(path);
  } catch (e) {
    return [];
  }
}

function removeTree(path: string): void {
  try {
    if (!isDir(path)) {
      fs.unlinkSync(path);
      return;
    }
    const names: string[] = listNames(path);
    for (let i = 0; i < names.length; i++) {
      removeTree(path + '/' + names[i]);
    }
    fs.rmdirSync(path);
  } catch (e) {
  }
}

function copyTree(src: string, dst: string): number {
  let n: number = 0;
  if (isDir(src)) {
    mkdirp(dst);
    const names: string[] = listNames(src);
    for (let i = 0; i < names.length; i++) {
      n += copyTree(src + '/' + names[i], dst + '/' + names[i]);
    }
    return n;
  }
  try {
    fs.copyFileSync(src, dst);
    return 1;
  } catch (e) {
    return 0;
  }
}

function mtimeOf(path: string): number {
  try {
    return fs.statSync(path).mtime * 1000;
  } catch (e) {
    return 0;
  }
}

function readText(path: string): string {
  try {
    return fs.readTextSync(path);
  } catch (e) {
    return '';
  }
}

function writeText(path: string, text: string): void {
  try {
    const parent: number = path.lastIndexOf('/');
    if (parent > 0) {
      mkdirp(path.substring(0, parent));
    }
    const f: fs.File = fs.openSync(path,
      fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, text);
    } finally {
      fs.closeSync(f.fd);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'write failed: %{public}s', path);
  }
}

function countTree(path: string): number[] {
  // [files, bytes]
  let files: number = 0;
  let bytes: number = 0;
  if (isDir(path)) {
    const names: string[] = listNames(path);
    for (let i = 0; i < names.length; i++) {
      const sub: number[] = countTree(path + '/' + names[i]);
      files += sub[0];
      bytes += sub[1];
    }
    return [files, bytes];
  }
  try {
    return [1, fs.statSync(path).size];
  } catch (e) {
    return [0, 0];
  }
}

// --- paths ---------------------------------------------------------------

export function savesRoot(): string {
  return storageRoot() + '/saves';
}

/** Shared `user://` for every instance and both runtime channels. */
export function userDataRoot(): string {
  return storageRoot() + '/userdata';
}

export function slotDir(slot: number): string {
  return savesRoot() + '/slot' + slot.toString();
}

export function backupsRoot(): string {
  return storageRoot() + '/backups';
}

function clampSlot(slot: number): number {
  if (slot < 1) {
    return 1;
  }
  if (slot > SLOT_COUNT) {
    return SLOT_COUNT;
  }
  return Math.floor(slot);
}

export function activeSaveSlot(): number {
  const s = loadLauncherSettings();
  return clampSlot(typeof s.activeSaveSlot === 'number' ? s.activeSaveSlot : 1);
}

export function setActiveSaveSlot(slot: number): void {
  const s = loadLauncherSettings();
  s.activeSaveSlot = clampSlot(slot);
  saveLauncherSettings(s);
}

// --- trees ---------------------------------------------------------------

/** Every save tree currently present under `userdata/`. */
export function userDataTrees(): SaveTree[] {
  const out: SaveTree[] = [];
  const root: string = userDataRoot();
  const def: string = root + '/default/1';
  if (exists(def)) {
    out.push({ path: def, accountDir: def, modded: false });
  }
  if (exists(def + '/modded')) {
    out.push({ path: def + '/modded', accountDir: def, modded: true });
  }
  const steamRoot: string = root + '/steam';
  const ids: string[] = listNames(steamRoot);
  for (let i = 0; i < ids.length; i++) {
    const acc: string = steamRoot + '/' + ids[i];
    if (!isDir(acc)) {
      continue;
    }
    out.push({ path: acc, accountDir: acc, modded: false });
    if (exists(acc + '/modded')) {
      out.push({ path: acc + '/modded', accountDir: acc, modded: true });
    }
  }
  return out;
}

/**
 * The trees the mirror writes to. `modded/` is created for every account dir so
 * relay + modded stays unified even before the first modded launch.
 */
function mirrorTargets(): SaveTree[] {
  const root: string = userDataRoot();
  const def: string = root + '/default/1';
  mkdirp(def);
  mkdirp(def + '/modded');
  const out: SaveTree[] = [
    { path: def, accountDir: def, modded: false },
    { path: def + '/modded', accountDir: def, modded: true }
  ];
  const steamRoot: string = root + '/steam';
  const ids: string[] = listNames(steamRoot);
  for (let i = 0; i < ids.length; i++) {
    const acc: string = steamRoot + '/' + ids[i];
    if (!isDir(acc)) {
      continue;
    }
    mkdirp(acc + '/modded');
    out.push({ path: acc, accountDir: acc, modded: false });
    out.push({ path: acc + '/modded', accountDir: acc, modded: true });
  }
  return out;
}

const PROFILE_DIRS: string[] = ['profile1', 'profile2', 'profile3'];

// --- per-tree file inventory --------------------------------------------

function collectFiles(root: string, relBase: string, treePath: string, out: TreeFile[]): void {
  if (!isDir(root)) {
    return;
  }
  const names: string[] = listNames(root);
  for (let i = 0; i < names.length; i++) {
    const abs: string = root + '/' + names[i];
    const rel: string = relBase.length > 0 ? relBase + '/' + names[i] : names[i];
    if (isDir(abs)) {
      collectFiles(abs, rel, treePath, out);
    } else {
      out.push({ rel: rel, abs: abs, mtime: mtimeOf(abs), treePath: treePath });
    }
  }
}

/**
 * Canonical view of one tree: profile.save + profile1..3 from the tree dir,
 * settings.save + mod_data from the account dir. `rel` always matches the slot
 * layout, so every tree can be merged into one map.
 */
export function treeFiles(tree: SaveTree): TreeFile[] {
  const out: TreeFile[] = [];
  collectFiles(tree.path + '/profile1', 'profile1', tree.path, out);
  collectFiles(tree.path + '/profile2', 'profile2', tree.path, out);
  collectFiles(tree.path + '/profile3', 'profile3', tree.path, out);
  if (exists(tree.path + '/profile.save')) {
    out.push({ rel: 'profile.save', abs: tree.path + '/profile.save',
      mtime: mtimeOf(tree.path + '/profile.save'), treePath: tree.path });
  }
  if (exists(tree.accountDir + '/settings.save')) {
    out.push({ rel: 'settings.save', abs: tree.accountDir + '/settings.save',
      mtime: mtimeOf(tree.accountDir + '/settings.save'), treePath: tree.path });
  }
  collectFiles(tree.accountDir + '/mod_data', 'mod_data', tree.path, out);
  return out;
}

/** Max mtime (ms) of any save file in the tree. */
export function treeMaxActivity(tree: SaveTree): number {
  const files: TreeFile[] = treeFiles(tree);
  let max: number = 0;
  for (let i = 0; i < files.length; i++) {
    if (files[i].mtime > max) {
      max = files[i].mtime;
    }
  }
  return max;
}

/** rel -> mtime of everything currently in `<slot>`. */
function slotFileMtimes(slot: number): Map<string, number> {
  const out: Map<string, number> = new Map<string, number>();
  const files: TreeFile[] = [];
  collectFiles(slotDir(slot), '', '', files);
  for (let i = 0; i < files.length; i++) {
    if (files[i].rel === 'slot.json') {
      continue;
    }
    out.set(files[i].rel, files[i].mtime);
  }
  return out;
}

/** Max mtime (ms) of the slot payload - used to reset the mirror watermark. */
function maxSlotMtime(slot: number): number {
  let max: number = 0;
  const files: TreeFile[] = [];
  collectFiles(slotDir(slot), '', '', files);
  for (let i = 0; i < files.length; i++) {
    if (files[i].rel !== 'slot.json' && files[i].mtime > max) {
      max = files[i].mtime;
    }
  }
  return max;
}

function slotHasAnySave(slot: number): boolean {
  const dir: string = slotDir(slot);
  if (exists(dir + '/profile.save') || exists(dir + '/settings.save')) {
    return true;
  }
  for (let i = 0; i < PROFILE_DIRS.length; i++) {
    if (exists(dir + '/' + PROFILE_DIRS[i])) {
      return true;
    }
  }
  return false;
}

// --- slot.json -----------------------------------------------------------

function readSlotMeta(slot: number): SlotMeta {
  const meta: SlotMeta = {
    name: '槽位 ' + slot.toString(),
    updatedAt: 0,
    lastMirroredAt: 0
  };
  const raw: string = readText(slotDir(slot) + '/slot.json');
  if (raw.length === 0) {
    return meta;
  }
  try {
    const doc = JSON.parse(raw) as SlotMetaDoc;
    if (doc.name !== undefined && doc.name.length > 0) {
      meta.name = doc.name;
    }
    if (doc.updatedAt !== undefined) {
      meta.updatedAt = doc.updatedAt;
    }
    if (doc.lastMirroredAt !== undefined) {
      meta.lastMirroredAt = doc.lastMirroredAt;
    }
  } catch (e) {
  }
  return meta;
}

function writeSlotMeta(meta: SlotMeta, slot: number): void {
  writeText(slotDir(slot) + '/slot.json', JSON.stringify({
    slot: slot,
    name: meta.name,
    updatedAt: meta.updatedAt,
    lastMirroredAt: meta.lastMirroredAt
  }, null, 2));
}

function ensureSlotMeta(slot: number): void {
  if (!exists(slotDir(slot) + '/slot.json')) {
    mkdirp(slotDir(slot));
    writeSlotMeta(readSlotMeta(slot), slot);
  }
}

// --- copy helpers --------------------------------------------------------

/**
 * Copy only when `src` is strictly newer than `dst` (missing `dst` always wins).
 *
 * `copyForce` is unconditional, which is correct when the slot is known to hold
 * the canonical merge of every tree. It is wrong for the mirror pass: the mirror
 * runs at launch right after reconcile, so if reconcile declined to adopt a
 * file (watermark / adoptable rules) an unconditional copy replaces a newer save
 * with the older slot copy before the game ever reads it. That is exactly how
 * "played several times, save never updated" happens.
 */
function copyIfNewer(src: string, dst: string): number {
  if (isDir(src)) {
    let n: number = 0;
    const names: string[] = listNames(src);
    if (!isDir(dst)) {
      mkdirp(dst);
    }
    for (let i = 0; i < names.length; i++) {
      n += copyIfNewer(src + '/' + names[i], dst + '/' + names[i]);
    }
    return n;
  }
  if (!exists(src)) {
    return 0;
  }
  const srcTime: number = mtimeOf(src);
  const dstTime: number = exists(dst) ? mtimeOf(dst) : 0;
  if (dstTime !== 0 && srcTime <= dstTime) {
    return 0;
  }
  const parent: number = dst.lastIndexOf('/');
  if (parent > 0) {
    mkdirp(dst.substring(0, parent));
  }
  try {
    fs.copyFileSync(src, dst);
    return 1;
  } catch (e) {
    return 0;
  }
}

/** Replace `dst` with `src` (dirs) / overwrite (files). */
function copyForce(src: string, dst: string): number {
  if (isDir(src)) {
    removeTree(dst);
    mkdirp(dst);
    let n: number = 0;
    const names: string[] = listNames(src);
    for (let i = 0; i < names.length; i++) {
      n += copyForce(src + '/' + names[i], dst + '/' + names[i]);
    }
    return n;
  }
  const parent: number = dst.lastIndexOf('/');
  if (parent > 0) {
    mkdirp(dst.substring(0, parent));
  }
  try {
    fs.copyFileSync(src, dst);
    return 1;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'copy failed: %{public}s', src);
    return 0;
  }
}

// --- reconcile: userdata -> slot (newest wins, two-phase) ---------------

/**
 * Folds what the game wrote into the active slot.
 *
 * Phase 1 only *reads* every tree (activity + newest file per rel path) and
 * snapshots the slot's mtimes; Phase 2 performs a single write pass. Writing
 * while scanning is what used to wipe modded saves: `copyFileSync` stamps the
 * destination with "now", so the next tree always looked older.
 */
export function reconcileActiveSlotFromUserData(): number {
  const slot: number = activeSaveSlot();
  const trees: SaveTree[] = userDataTrees();
  if (trees.length === 0) {
    return 0;
  }
  const meta: SlotMeta = readSlotMeta(slot);
  const lastMirror: number = meta.lastMirroredAt;

  // ---- Phase 1: read-only -------------------------------------------------
  const preSlot: Map<string, number> = slotFileMtimes(slot);
  let activeTree: SaveTree | undefined = undefined;
  let activeActivity: number = 0;
  for (let i = 0; i < trees.length; i++) {
    const activity: number = treeMaxActivity(trees[i]);
    if (activity > lastMirror && activity > activeActivity) {
      activeActivity = activity;
      activeTree = trees[i];
    }
  }
  const newest: Map<string, TreeFile> = new Map<string, TreeFile>();
  for (let i = 0; i < trees.length; i++) {
    const tree: SaveTree = trees[i];
    const files: TreeFile[] = treeFiles(tree);
    for (let j = 0; j < files.length; j++) {
      const f: TreeFile = files[j];
      const cur: TreeFile | undefined = newest.get(f.rel);
      if (cur === undefined || f.mtime > cur.mtime) {
        newest.set(f.rel, f);
      } else if (f.mtime === cur.mtime && activeTree !== undefined &&
        tree.path === activeTree.path) {
        // Ties go to the tree the player actually used.
        newest.set(f.rel, f);
      }
    }
  }

  // ---- Phase 2: one deterministic write pass -----------------------------
  ensureSlotMeta(slot);
  let copied: number = 0;
  newest.forEach((f: TreeFile, rel: string) => {
    const dst: string = slotDir(slot) + '/' + rel;
    const base: number = preSlot.has(rel) ? (preSlot.get(rel) as number) : 0;
    const fromActive: boolean = activeTree !== undefined &&
      f.treePath === activeTree.path && f.mtime > lastMirror;
    // history/ and mod_data/ are union-merged: never delete, only add/refresh.
    // A slot that has a watermark only accepts files from the tree the player just
    // used - otherwise switching to an empty slot would adopt the slot we left.
    // EXCEPTION: if the slot already holds this file and the tree copy is strictly
    // newer, the player did write after the last mirror; refusing it is what made
    // a run disappear on the next launch.
    const strictlyNewer: boolean = base !== 0 && f.mtime > base;
    const adoptable: boolean = lastMirror === 0 || fromActive || strictlyNewer;
    if (fromActive || (adoptable && (base === 0 || f.mtime > base))) {
      copied += copyForce(f.abs, dst);
    }
  });
  if (dropStaleCurrentRun(slot, trees, activeTree, lastMirror, preSlot)) {
    copied++;
  }
  if (copied > 0) {
    meta.updatedAt = Date.now();
    meta.lastMirroredAt = Math.max(lastMirror, activeActivity);
    writeSlotMeta(meta, slot);
  }
  hilog.info(DOMAIN, TAG,
    'reconcile slot=%{public}d activeTree=%{public}s lastMirror=%{public}d copied=%{public}d',
    slot, activeTree !== undefined ? activeTree.path : '-', lastMirror, copied);
  return copied;
}

/**
 * Retires a finished/abandoned run - but ONLY when the evidence is unambiguous.
 * An Alt+F4 leaves `current_run.save` in the tree the player used, so the guard
 * can never fire on it.
 */
function dropStaleCurrentRun(slot: number, trees: SaveTree[], activeTree: SaveTree | undefined,
  lastMirror: number, preSlot: Map<string, number>): boolean {
  if (activeTree === undefined) {
    return false;
  }
  let removed: boolean = false;
  for (let i = 0; i < PROFILE_DIRS.length; i++) {
    const profile: string = PROFILE_DIRS[i];
    const liveRun: string = activeTree.path + '/' + profile + '/saves/current_run.save';
    const liveRunMp: string = activeTree.path + '/' + profile + '/saves/current_run_mp.save';
    // (2) the tree the player used has no live run any more
    if (exists(liveRun) || exists(liveRunMp)) {
      continue;
    }
    const progress: string = activeTree.path + '/' + profile + '/saves/progress.save';
    const progressTime: number = mtimeOf(progress);
    // (3) STS2 finalised progress AFTER the run existed
    if (progressTime <= lastMirror) {
      continue;
    }
    const relRun: string = profile + '/saves/current_run.save';
    const relRunMp: string = profile + '/saves/current_run_mp.save';
    const preRun: number = preSlot.has(relRun) ? (preSlot.get(relRun) as number) : 0;
    if (progressTime <= preRun + RUN_RETIRE_MARGIN_MS) {
      continue;
    }
    // (4) no other tree is holding a live run we would be destroying
    let otherLive: boolean = false;
    for (let t = 0; t < trees.length; t++) {
      if (trees[t].path === activeTree.path) {
        continue;
      }
      const m1: number = mtimeOf(trees[t].path + '/' + profile + '/saves/current_run.save');
      const m2: number = mtimeOf(trees[t].path + '/' + profile + '/saves/current_run_mp.save');
      if (m1 > lastMirror || m2 > lastMirror) {
        otherLive = true;
      }
    }
    if (otherLive) {
      continue;
    }
    // Alt+F4 with only a `.backup` left: keep everything as it is.
    const backupTime: number = mtimeOf(activeTree.path + '/' + profile + '/saves/current_run.save.backup');
    if (backupTime > lastMirror && progressTime <= backupTime) {
      continue;
    }
    const dstRun: string = slotDir(slot) + '/' + relRun;
    const dstRunMp: string = slotDir(slot) + '/' + relRunMp;
    try {
      if (exists(dstRun)) {
        fs.unlinkSync(dstRun);
        removed = true;
      }
    } catch (e) {
    }
    try {
      if (exists(dstRunMp)) {
        fs.unlinkSync(dstRunMp);
        removed = true;
      }
    } catch (e) {
    }
  }
  return removed;
}

// --- mirror: slot -> all four trees -------------------------------------

/**
 * Copies the active slot back into every existing account tree (creating
 * `default/1` and every `modded/` sibling). Only profiles that exist in the slot
 * are touched, so a retired profile is never resurrected; replacing a profile
 * wholesale is what retires `current_run.save` when the slot no longer has it.
 */
export function mirrorActiveSlotToUserData(): number {
  const slot: number = activeSaveSlot();
  if (!slotHasAnySave(slot)) {
    return 0;
  }
  const meta: SlotMeta = readSlotMeta(slot);
  const targets: SaveTree[] = mirrorTargets();
  const dir: string = slotDir(slot);
  let copied: number = 0;
  for (let i = 0; i < targets.length; i++) {
    const tree: SaveTree = targets[i];
    for (let p = 0; p < PROFILE_DIRS.length; p++) {
      const src: string = dir + '/' + PROFILE_DIRS[p];
      if (exists(src)) {
        copied += copyIfNewer(src, tree.path + '/' + PROFILE_DIRS[p]);
      }
    }
    if (exists(dir + '/profile.save')) {
      copied += copyIfNewer(dir + '/profile.save', tree.path + '/profile.save');
    }
    // settings.save / mod_data are account-level (vanilla + modded share them).
    if (exists(dir + '/settings.save')) {
      copied += copyIfNewer(dir + '/settings.save', tree.accountDir + '/settings.save');
    }
    if (exists(dir + '/mod_data')) {
      copied += copyIfNewer(dir + '/mod_data', tree.accountDir + '/mod_data');
    }
  }
  // Watermark: what we just wrote is our baseline for "the player played after".
  let maxMtime: number = meta.lastMirroredAt;
  for (let i = 0; i < targets.length; i++) {
    const files: TreeFile[] = treeFiles(targets[i]);
    for (let j = 0; j < files.length; j++) {
      if (files[j].mtime > maxMtime) {
        maxMtime = files[j].mtime;
      }
    }
  }
  meta.updatedAt = Date.now();
  meta.lastMirroredAt = maxMtime;
  writeSlotMeta(meta, slot);
  hilog.info(DOMAIN, TAG, 'mirror slot=%{public}d trees=%{public}d copied=%{public}d watermark=%{public}d',
    slot, targets.length, copied, maxMtime);
  return copied;
}

// --- one-time migration from per-instance saves -------------------------

interface LegacySource {
  path: string;
  accountDir: string;
  newest: number;
}

function legacySaveSources(): LegacySource[] {
  const out: LegacySource[] = [];
  const instRoot: string = storageRoot() + '/instances';
  const ids: string[] = listNames(instRoot);
  for (let i = 0; i < ids.length; i++) {
    const save: string = instRoot + '/' + ids[i] + '/save';
    if (!isDir(save)) {
      continue;
    }
    if (exists(save + '/profile.save') || exists(save + '/settings.save') ||
      exists(save + '/profile1')) {
      const t: SaveTree = { path: save, accountDir: save, modded: false };
      out.push({ path: save, accountDir: save, newest: treeMaxActivity(t) });
    }
    const def: string = save + '/default/1';
    if (exists(def)) {
      const t: SaveTree = { path: def, accountDir: def, modded: false };
      out.push({ path: def, accountDir: def, newest: treeMaxActivity(t) });
      if (exists(def + '/modded')) {
        const tm: SaveTree = { path: def + '/modded', accountDir: def, modded: true };
        out.push({ path: def + '/modded', accountDir: def, newest: treeMaxActivity(tm) });
      }
    }
    const steamRoot: string = save + '/steam';
    const steamIds: string[] = listNames(steamRoot);
    for (let j = 0; j < steamIds.length; j++) {
      const acc: string = steamRoot + '/' + steamIds[j];
      if (!isDir(acc)) {
        continue;
      }
      const t: SaveTree = { path: acc, accountDir: acc, modded: false };
      out.push({ path: acc, accountDir: acc, newest: treeMaxActivity(t) });
      if (exists(acc + '/modded')) {
        const tm: SaveTree = { path: acc + '/modded', accountDir: acc, modded: true };
        out.push({ path: acc + '/modded', accountDir: acc, newest: treeMaxActivity(tm) });
      }
    }
  }
  return out;
}

/** Pull legacy per-instance saves into slot 1 the first time we ever run. */
export function ensureInitialSaveMigration(): boolean {
  for (let s = 1; s <= SLOT_COUNT; s++) {
    if (slotHasAnySave(s)) {
      return false;
    }
  }
  const sources: LegacySource[] = legacySaveSources();
  if (sources.length === 0) {
    return false;
  }
  sources.sort((a: LegacySource, b: LegacySource): number => b.newest - a.newest);
  const winner: LegacySource = sources[0];
  const target: string = slotDir(1);
  ensureSlotMeta(1);
  let copied: number = 0;
  for (let j = 0; j < PROFILE_DIRS.length; j++) {
    if (exists(winner.path + '/' + PROFILE_DIRS[j])) {
      copied += copyForce(winner.path + '/' + PROFILE_DIRS[j], target + '/' + PROFILE_DIRS[j]);
    }
  }
  if (exists(winner.path + '/profile.save')) {
    copied += copyForce(winner.path + '/profile.save', target + '/profile.save');
  }
  if (exists(winner.accountDir + '/settings.save')) {
    copied += copyForce(winner.accountDir + '/settings.save', target + '/settings.save');
  }
  if (exists(winner.accountDir + '/mod_data')) {
    copied += copyForce(winner.accountDir + '/mod_data', target + '/mod_data');
  }
  const meta: SlotMeta = readSlotMeta(1);
  writeSlotMeta({
    name: meta.name,
    updatedAt: Date.now(),
    lastMirroredAt: Math.max(meta.lastMirroredAt, winner.newest)
  }, 1);
  hilog.info(DOMAIN, TAG, 'migrated legacy saves from %{public}s (%{public}d files)',
    winner.path, copied);
  return copied > 0;
}

// --- management API ------------------------------------------------------

export function listSaveSlots(): SaveSlotInfo[] {
  reconcileActiveSlotFromUserData();
  const active: number = activeSaveSlot();
  const out: SaveSlotInfo[] = [];
  for (let slot = 1; slot <= SLOT_COUNT; slot++) {
    const dir: string = slotDir(slot);
    const counts: number[] = countTree(dir);
    const meta: SlotMeta = readSlotMeta(slot);
    let updatedAt: number = meta.updatedAt;
    if (updatedAt === 0) {
      updatedAt = mtimeOf(dir);
    }
    let hasCurrentRun: boolean = false;
    for (let i = 0; i < PROFILE_DIRS.length; i++) {
      if (exists(dir + '/' + PROFILE_DIRS[i] + '/saves/current_run.save') ||
        exists(dir + '/' + PROFILE_DIRS[i] + '/saves/current_run_mp.save')) {
        hasCurrentRun = true;
      }
    }
    out.push({
      slot: slot,
      name: meta.name,
      active: slot === active,
      hasProgress: counts[0] > 0,
      hasCurrentRun: hasCurrentRun,
      fileCount: counts[0],
      totalBytes: counts[1],
      updatedAt: updatedAt
    });
  }
  return out;
}

/** Highest activity across every tree, i.e. "what currently sits in userdata". */
function maxTreeActivity(): number {
  const trees: SaveTree[] = userDataTrees();
  let max: number = 0;
  for (let i = 0; i < trees.length; i++) {
    const a: number = treeMaxActivity(trees[i]);
    if (a > max) {
      max = a;
    }
  }
  return max;
}

export function switchSaveSlot(targetSlot: number): SaveSlotOpResult {
  const target: number = clampSlot(targetSlot);
  const current: number = activeSaveSlot();
  if (target === current) {
    return { ok: false, message: '已经在使用槽位 ' + target.toString() };
  }
  reconcileActiveSlotFromUserData();
  setActiveSaveSlot(target);
  const mirrored: number = mirrorActiveSlotToUserData();
  if (mirrored === 0) {
    // Empty target: whatever is in userdata belongs to the slot we just left, so
    // claim it as "already mirrored" and never adopt it into the new slot.
    const meta: SlotMeta = readSlotMeta(target);
    writeSlotMeta({
      name: meta.name,
      updatedAt: meta.updatedAt,
      lastMirroredAt: maxTreeActivity()
    }, target);
  }
  return {
    ok: true,
    message: '已切换到槽位 ' + target.toString() +
      (mirrored > 0 ? '' : '（该槽位还没有存档）')
  };
}

function stamp(): string {
  const d: Date = new Date();
  const pad = (n: number): string => (n < 10 ? '0' + n.toString() : n.toString());
  return d.getFullYear().toString() + pad(d.getMonth() + 1) + pad(d.getDate()) + '-' +
    pad(d.getHours()) + pad(d.getMinutes()) + pad(d.getSeconds());
}

export async function exportSaveSlotZip(slot: number): Promise<SaveSlotOpResult> {
  const n: number = clampSlot(slot);
  if (!slotHasAnySave(n)) {
    return { ok: false, message: '槽位 ' + n.toString() + ' 还没有存档' };
  }
  if (n === activeSaveSlot()) {
    reconcileActiveSlotFromUserData();
  }
  mkdirp(backupsRoot());
  const out: string = backupsRoot() + '/hsl-save-slot' + n.toString() + '-' + stamp() + '.zip';
  try {
    await zlib.compressFile(slotDir(n), out, {});
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'export failed: %{public}s', JSON.stringify(e));
    return { ok: false, message: '导出失败：' + JSON.stringify(e) };
  }
  if (!exists(out)) {
    return { ok: false, message: '导出失败（没有生成文件）' };
  }
  return { ok: true, message: '已导出到 ' + out };
}

/** Finds the directory inside an extracted archive that holds the save files. */
function locateSaveRoot(dir: string, depth: number): string {
  if (depth > 4) {
    return '';
  }
  if (exists(dir + '/profile.save') || exists(dir + '/settings.save')) {
    return dir;
  }
  for (let i = 0; i < PROFILE_DIRS.length; i++) {
    if (exists(dir + '/' + PROFILE_DIRS[i])) {
      return dir;
    }
  }
  const names: string[] = listNames(dir);
  for (let i = 0; i < names.length; i++) {
    const sub: string = dir + '/' + names[i];
    if (!isDir(sub)) {
      continue;
    }
    const found: string = locateSaveRoot(sub, depth + 1);
    if (found.length > 0) {
      return found;
    }
  }
  return '';
}

export async function importSaveSlotZip(slot: number, uri: string): Promise<SaveSlotOpResult> {
  const n: number = clampSlot(slot);
  const tmpBase: string = storageRoot() + '/import-tmp/saves-' + Date.now().toString(36);
  const staged: string = tmpBase + '.zip';
  const out: string = tmpBase + '-x';
  mkdirp(storageRoot() + '/import-tmp');
  try {
    // Stage the picker URI first: the read grant is attached to the URI, not to
    // the bare path (Desktop / Documents picks).
    let input: fs.File | undefined = undefined;
    let output: fs.File | undefined = undefined;
    try {
      input = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      output = fs.openSync(staged,
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      fs.copyFileSync(input.fd, output.fd);
    } catch (e) {
      let path: string = uri;
      if (uri.startsWith('file://')) {
        try {
          path = new fileUri.FileUri(uri).path;
        } catch (pe) {
          path = uri;
        }
      }
      fs.copyFileSync(path, staged);
    } finally {
      if (input !== undefined) {
        try { fs.closeSync(input.fd); } catch (e) { }
      }
      if (output !== undefined) {
        try { fs.closeSync(output.fd); } catch (e) { }
      }
    }
    mkdirp(out);
    await zlib.decompressFile(staged, out);
    const root: string = locateSaveRoot(out, 0);
    if (root.length === 0) {
      return { ok: false, message: '压缩包里没有找到存档文件' };
    }
    const target: string = slotDir(n);
    removeTree(target);
    mkdirp(target);
    let copied: number = 0;
    for (let i = 0; i < PROFILE_DIRS.length; i++) {
      if (exists(root + '/' + PROFILE_DIRS[i])) {
        copied += copyForce(root + '/' + PROFILE_DIRS[i], target + '/' + PROFILE_DIRS[i]);
      }
    }
    if (exists(root + '/profile.save')) {
      copied += copyForce(root + '/profile.save', target + '/profile.save');
    }
    if (exists(root + '/settings.save')) {
      copied += copyForce(root + '/settings.save', target + '/settings.save');
    }
    if (exists(root + '/mod_data')) {
      copied += copyForce(root + '/mod_data', target + '/mod_data');
    }
    if (copied === 0) {
      return { ok: false, message: '压缩包里没有找到存档文件' };
    }
    writeSlotMeta({
      name: readSlotMeta(n).name,
      updatedAt: Date.now(),
      lastMirroredAt: maxSlotMtime(n)
    }, n);
    if (n === activeSaveSlot()) {
      mirrorActiveSlotToUserData();
    }
    return { ok: true, message: '已导入到槽位 ' + n.toString() + '（' + copied.toString() + ' 个文件）' };
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'import failed: %{public}s', JSON.stringify(e));
    return { ok: false, message: '导入失败：' + JSON.stringify(e) };
  } finally {
    removeTree(staged);
    removeTree(out);
  }
}

/** Removes the slot's save payload everywhere, keeping caches untouched. */
export function clearSaveSlot(slot: number): SaveSlotOpResult {
  const n: number = clampSlot(slot);
  removeTree(slotDir(n));
  if (n === activeSaveSlot()) {
    const targets: SaveTree[] = mirrorTargets();
    for (let i = 0; i < targets.length; i++) {
      for (let j = 0; j < PROFILE_DIRS.length; j++) {
        removeTree(targets[i].path + '/' + PROFILE_DIRS[j]);
      }
      try {
        fs.unlinkSync(targets[i].path + '/profile.save');
      } catch (e) {
      }
      try {
        fs.unlinkSync(targets[i].accountDir + '/settings.save');
      } catch (e) {
      }
      removeTree(targets[i].accountDir + '/mod_data');
    }
  }
  return { ok: true, message: '已清空槽位 ' + n.toString() };
}

/** Harvest the newest saves from legacy `instances/<id>/save/` trees. */
export function importLegacyInstanceSaves(slot: number): SaveSlotOpResult {
  const n: number = clampSlot(slot);
  const sources: LegacySource[] = legacySaveSources();
  if (sources.length === 0) {
    return { ok: false, message: '没有找到旧的实例存档' };
  }
  sources.sort((a: LegacySource, b: LegacySource): number => b.newest - a.newest);
  const winner: LegacySource = sources[0];
  const target: string = slotDir(n);
  ensureSlotMeta(n);
  let copied: number = 0;
  for (let j = 0; j < PROFILE_DIRS.length; j++) {
    if (exists(winner.path + '/' + PROFILE_DIRS[j])) {
      copied += copyForce(winner.path + '/' + PROFILE_DIRS[j], target + '/' + PROFILE_DIRS[j]);
    }
  }
  if (exists(winner.path + '/profile.save')) {
    copied += copyForce(winner.path + '/profile.save', target + '/profile.save');
  }
  if (exists(winner.accountDir + '/settings.save')) {
    copied += copyForce(winner.accountDir + '/settings.save', target + '/settings.save');
  }
  if (exists(winner.accountDir + '/mod_data')) {
    copied += copyForce(winner.accountDir + '/mod_data', target + '/mod_data');
  }
  if (copied === 0) {
    return { ok: false, message: '旧实例存档已经是槽位 ' + n.toString() + ' 的内容' };
  }
  writeSlotMeta({
    name: readSlotMeta(n).name,
    updatedAt: Date.now(),
    lastMirroredAt: maxSlotMtime(n)
  }, n);
  if (n === activeSaveSlot()) {
    mirrorActiveSlotToUserData();
  }
  return { ok: true, message: '已从旧实例导入 ' + copied.toString() + ' 个存档文件' };
}
