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
 * The launcher therefore points every instance at one shared `user://`
 * (`Download/HSL/userdata`) and keeps the player-visible "save" in
 * `Download/HSL/saves/slot<N>/`:
 *
 *   launch      reconcile (newest wins) -> mirror slot into all four trees
 *   switch slot reconcile current -> set active -> mirror new slot
 *
 * Layout inside a slot: slot.json, settings.save, profile.save, mod_data/**,
 * profile1/**, profile2/**, profile3/**.
 */

const DOMAIN: number = 0x3308;
const TAG: string = 'HSLSaveSlots';

export const SLOT_COUNT: number = 3;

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
  path: string;      // tree holding profile.save + profile1..3
  accountDir: string; // tree holding settings.save + mod_data
  modded: boolean;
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

/** The four trees the mirror writes to (creates default/1 [+ modded]). */
function mirrorTargets(): SaveTree[] {
  const root: string = userDataRoot();
  const def: string = root + '/default/1';
  mkdirp(def);
  const out: SaveTree[] = [{ path: def, accountDir: def, modded: false }];
  // `modded/` is where the game looks when any mod is loaded; create it so the
  // very first modded launch already sees the mirrored save.
  mkdirp(def + '/modded');
  out.push({ path: def + '/modded', accountDir: def, modded: true });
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

const PROFILE_DIRS: string[] = ['profile1', 'profile2', 'profile3'];

/** Canonical save payload of one tree (settings/mod_data live at accountDir). */
function treeSaveItems(tree: SaveTree): string[] {
  const items: string[] = ['profile.save', 'profile1', 'profile2', 'profile3'];
  if (!tree.modded) {
    items.push('settings.save');
    items.push('mod_data');
  }
  return items;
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

// --- copy helpers --------------------------------------------------------

/** Copy `src` into `dst`, only when `src` is newer or `dst` is missing. */
function copyIfNewer(src: string, dst: string): number {
  let n: number = 0;
  if (isDir(src)) {
    mkdirp(dst);
    const names: string[] = listNames(src);
    for (let i = 0; i < names.length; i++) {
      n += copyIfNewer(src + '/' + names[i], dst + '/' + names[i]);
    }
    return n;
  }
  const srcTime: number = mtimeOf(src);
  if (exists(dst) && mtimeOf(dst) >= srcTime) {
    return 0;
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
  try {
    fs.copyFileSync(src, dst);
    return 1;
  } catch (e) {
    return 0;
  }
}

function ensureSlotMeta(slot: number): void {
  const dir: string = slotDir(slot);
  mkdirp(dir);
  if (!exists(dir + '/slot.json')) {
    writeText(dir + '/slot.json',
      JSON.stringify({ slot: slot, name: '槽位 ' + slot.toString(), updatedAt: Date.now() }, null, 2));
  }
}

// --- reconcile: userdata -> slot (newest wins) ---------------------------

function treeNewestProgress(tree: SaveTree): number {
  let newest: number = 0;
  for (let i = 0; i < PROFILE_DIRS.length; i++) {
    const p: number = mtimeOf(tree.path + '/' + PROFILE_DIRS[i] + '/saves/progress.save');
    if (p > newest) {
      newest = p;
    }
  }
  if (newest === 0) {
    newest = mtimeOf(tree.path + '/profile.save');
  }
  return newest;
}

/**
 * Ghost-run guard: if the freshest tree finished/abandoned its run (no
 * current_run.save) while the slot still holds an older current_run.save, drop
 * the slot's copy so a dead run cannot resurrect on the next launch.
 */
function dropStaleCurrentRun(slot: number, trees: SaveTree[]): void {
  let winner: SaveTree | undefined = undefined;
  let winnerTime: number = 0;
  for (let i = 0; i < trees.length; i++) {
    const t: number = treeNewestProgress(trees[i]);
    if (t > winnerTime) {
      winnerTime = t;
      winner = trees[i];
    }
  }
  if (winner === undefined || winnerTime === 0) {
    return;
  }
  for (let i = 0; i < PROFILE_DIRS.length; i++) {
    const profile: string = PROFILE_DIRS[i];
    const progressTime: number = mtimeOf(winner.path + '/' + profile + '/saves/progress.save');
    if (progressTime === 0) {
      continue;
    }
    const liveRun: boolean = exists(winner.path + '/' + profile + '/saves/current_run.save') ||
      exists(winner.path + '/' + profile + '/saves/current_run_mp.save');
    if (liveRun) {
      continue;
    }
    const slotRun: string = slotDir(slot) + '/' + profile + '/saves/current_run.save';
    const slotRunMp: string = slotDir(slot) + '/' + profile + '/saves/current_run_mp.save';
    if (exists(slotRun) && progressTime > mtimeOf(slotRun)) {
      try {
        fs.unlinkSync(slotRun);
      } catch (e) {
      }
    }
    if (exists(slotRunMp) && progressTime > mtimeOf(slotRunMp)) {
      try {
        fs.unlinkSync(slotRunMp);
      } catch (e) {
      }
    }
  }
}

export function reconcileActiveSlotFromUserData(): number {
  const slot: number = activeSaveSlot();
  const trees: SaveTree[] = userDataTrees();
  if (trees.length === 0) {
    return 0;
  }
  ensureSlotMeta(slot);
  let copied: number = 0;
  for (let i = 0; i < trees.length; i++) {
    const tree: SaveTree = trees[i];
    for (let j = 0; j < PROFILE_DIRS.length; j++) {
      copied += copyIfNewer(tree.path + '/' + PROFILE_DIRS[j], slotDir(slot) + '/' + PROFILE_DIRS[j]);
    }
    copied += copyIfNewer(tree.path + '/profile.save', slotDir(slot) + '/profile.save');
    copied += copyIfNewer(tree.accountDir + '/settings.save', slotDir(slot) + '/settings.save');
    copied += copyIfNewer(tree.accountDir + '/mod_data', slotDir(slot) + '/mod_data');
  }
  dropStaleCurrentRun(slot, trees);
  if (copied > 0) {
    hilog.info(DOMAIN, TAG, 'slot %{public}d reconciled (%{public}d files)', slot, copied);
  }
  return copied;
}

// --- mirror: slot -> all four trees -------------------------------------

export function mirrorActiveSlotToUserData(): number {
  const slot: number = activeSaveSlot();
  const dir: string = slotDir(slot);
  if (!slotHasAnySave(slot)) {
    return 0;
  }
  const targets: SaveTree[] = mirrorTargets();
  let copied: number = 0;
  for (let i = 0; i < targets.length; i++) {
    const tree: SaveTree = targets[i];
    // Clear the stale save payload of this tree, but never touch
    // userdata/shader_cache, userdata/vulkan or userdata/hsl_warmup.gd.
    for (let j = 0; j < PROFILE_DIRS.length; j++) {
      removeTree(tree.path + '/' + PROFILE_DIRS[j]);
    }
    try {
      fs.unlinkSync(tree.path + '/profile.save');
    } catch (e) {
    }
    // settings.save / mod_data are account-level: mirror them for every tree's
    // account dir (vanilla + modded share it, so this is idempotent).
    if (exists(dir + '/settings.save')) {
      copied += copyForce(dir + '/settings.save', tree.accountDir + '/settings.save');
    }
    if (exists(dir + '/mod_data')) {
      copied += copyForce(dir + '/mod_data', tree.accountDir + '/mod_data');
    }
    if (exists(dir + '/profile.save')) {
      copied += copyForce(dir + '/profile.save', tree.path + '/profile.save');
    }
    for (let j = 0; j < PROFILE_DIRS.length; j++) {
      const src: string = dir + '/' + PROFILE_DIRS[j];
      if (exists(src)) {
        copied += copyForce(src, tree.path + '/' + PROFILE_DIRS[j]);
      }
    }
  }
  if (copied > 0) {
    hilog.info(DOMAIN, TAG, 'slot %{public}d mirrored to %{public}d tree(s)', slot, targets.length);
  }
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
    // Oldest layout: settings.save / profile*.save directly in <instance>/save.
    if (exists(save + '/profile.save') || exists(save + '/settings.save') ||
      exists(save + '/profile1')) {
      out.push({ path: save, accountDir: save, newest: treeNewestProgress({ path: save, accountDir: save, modded: false }) });
    }
    const def: string = save + '/default/1';
    if (exists(def)) {
      out.push({ path: def, accountDir: def, newest: treeNewestProgress({ path: def, accountDir: def, modded: false }) });
      if (exists(def + '/modded')) {
        out.push({ path: def + '/modded', accountDir: def, newest: treeNewestProgress({ path: def + '/modded', accountDir: def, modded: true }) });
      }
    }
    const steamRoot: string = save + '/steam';
    const steamIds: string[] = listNames(steamRoot);
    for (let j = 0; j < steamIds.length; j++) {
      const acc: string = steamRoot + '/' + steamIds[j];
      if (!isDir(acc)) {
        continue;
      }
      out.push({ path: acc, accountDir: acc, newest: treeNewestProgress({ path: acc, accountDir: acc, modded: false }) });
      if (exists(acc + '/modded')) {
        out.push({ path: acc + '/modded', accountDir: acc, newest: treeNewestProgress({ path: acc + '/modded', accountDir: acc, modded: true }) });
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
    copied += copyIfNewer(winner.path + '/' + PROFILE_DIRS[j], target + '/' + PROFILE_DIRS[j]);
  }
  copied += copyIfNewer(winner.path + '/profile.save', target + '/profile.save');
  copied += copyIfNewer(winner.accountDir + '/settings.save', target + '/settings.save');
  copied += copyIfNewer(winner.accountDir + '/mod_data', target + '/mod_data');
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
    let name: string = '槽位 ' + slot.toString();
    let updatedAt: number = 0;
    const meta: string = readText(dir + '/slot.json');
    if (meta.length > 0) {
      try {
        const doc = JSON.parse(meta) as Record<string, Object>;
        const n = doc['name'];
        if (typeof n === 'string' && (n as string).length > 0) {
          name = n as string;
        }
        const u = doc['updatedAt'];
        if (typeof u === 'number') {
          updatedAt = u as number;
        }
      } catch (e) {
      }
    }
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
      name: name,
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

export function switchSaveSlot(targetSlot: number): SaveSlotOpResult {
  const target: number = clampSlot(targetSlot);
  const current: number = activeSaveSlot();
  if (target === current) {
    return { ok: false, message: '已经在使用槽位 ' + target.toString() };
  }
  reconcileActiveSlotFromUserData();
  setActiveSaveSlot(target);
  const mirrored: number = mirrorActiveSlotToUserData();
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
    writeText(target + '/slot.json',
      JSON.stringify({ slot: n, name: '槽位 ' + n.toString(), updatedAt: Date.now() }, null, 2));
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
    copied += copyIfNewer(winner.path + '/' + PROFILE_DIRS[j], target + '/' + PROFILE_DIRS[j]);
  }
  copied += copyIfNewer(winner.path + '/profile.save', target + '/profile.save');
  copied += copyIfNewer(winner.accountDir + '/settings.save', target + '/settings.save');
  copied += copyIfNewer(winner.accountDir + '/mod_data', target + '/mod_data');
  if (copied === 0) {
    return { ok: false, message: '旧实例存档已经是槽位 ' + n.toString() + ' 的内容' };
  }
  writeText(target + '/slot.json',
    JSON.stringify({ slot: n, name: '槽位 ' + n.toString(), updatedAt: Date.now() }, null, 2));
  if (n === activeSaveSlot()) {
    mirrorActiveSlotToUserData();
  }
  return { ok: true, message: '已从旧实例导入 ' + copied.toString() + ' 个存档文件' };
}
