import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { mkdirp, exists, removeTree, sandboxRoot, modsDirFor, modsOffDirFor } from './Store';

/**
 * Smart mod import for the launcher.
 *
 * Workshop / Nexus / Discord mods arrive in every shape imaginable, so the
 * importer works on *trees* instead of on single files:
 *
 *   1. pick every candidate file (zip / folder / bare .pck / .dll / .json),
 *   2. unzip to a scratch dir,
 *   3. walk the tree and find mod *roots* - a directory that directly holds a
 *      manifest json or a .pck/.dll - which automatically unwraps arbitrary
 *      wrapper nesting (SomeMod.zip -> SomeMod/BaseLib/BaseLib.json,
 *      3747602295/mod_manifest.json + compat/ + shared/, ...),
 *   4. repair the manifest (legacy `mod_manifest.json` without `id`,
 *      missing has_pck/has_dll/name/version, or no manifest at all),
 *   5. install each root as its own mod, preserving every internal
 *      subdirectory (compat/, shared/, lib/, ...) byte for byte.
 *
 * Flattening a loader mod's tree breaks RitsuLib / RandomForeseer with
 * FileNotFoundException, which is exactly what this module must never do.
 */

const DOMAIN: number = 0x3306;
const TAG: string = 'HSLModImport';
const MAX_DEPTH: number = 8;

// Manifest keys we understand (any of them marks a json as a mod manifest).
const MANIFEST_KEYS: string[] = [
  'id', 'pck_name', 'name', 'has_pck', 'has_dll', 'version',
  'autoload', 'script', 'affects_gameplay', 'author', 'description'
];
const KNOWN_MANIFESTS: string[] = ['mod_manifest.json', 'manifest.json', 'mod.json'];

export interface ModImportFile {
  rel: string;
  name: string;
  bytes: number;
}

export interface DetectedMod {
  id: string;
  name: string;
  version: string;
  hasPck: boolean;
  hasDll: boolean;
  kind: string;        // 'pck' | 'dll' | 'pck+dll' | 'autoload'
  manifest: string;    // file name of the manifest inside the mod root
  synthesized: boolean; // true when we had to create the json from scratch
  lone: boolean;        // true when built from individually picked files
  repairs: string[];   // human readable list of auto-repairs
  layout: string;      // 'flat' (mods/<id>.pck) | 'dir' (mods/<id>/...)
  dirName: string;     // key under the instance mods dir
  sourceDir: string;   // absolute mod root on disk
  srcPck: string;      // exact .pck to install ('' when none)
  srcDll: string;      // exact .dll to install ('' when none)
  files: number;
  bytes: number;
}

export interface ModImportResult {
  ok: boolean;
  message: string;
  mods: DetectedMod[];
  notes: string[];
}

export function modKindLabel(m: DetectedMod): string {
  return m.kind;
}

// --- fs helpers ---------------------------------------------------------

function isDir(path: string): boolean {
  try {
    return fs.statSync(path).isDirectory();
  } catch (e) {
    return false;
  }
}

function listNames(path: string): string[] {
  try {
    return fs.listFileSync(path);
  } catch (e) {
    return [];
  }
}

function sizeOf(path: string): number {
  try {
    return fs.statSync(path).size;
  } catch (e) {
    return 0;
  }
}

function lowerName(name: string): string {
  return name.toLowerCase();
}

function stemOf(name: string): string {
  const dot: number = name.lastIndexOf('.');
  return dot > 0 ? name.substring(0, dot) : name;
}

function extOf(name: string): string {
  const dot: number = name.lastIndexOf('.');
  return dot >= 0 ? lowerName(name.substring(dot + 1)) : '';
}

// Ids end up as file names and are matched by the game, so strip everything
// that a FAT/exFAT share or an ArkTS path join dislikes.
export function sanitizeId(raw: string): string {
  let out: string = '';
  const input: string = raw.trim();
  for (let i = 0; i < input.length; i++) {
    const c: string = input.charAt(i);
    if ('/\\:*?"<>|\n\r\t'.indexOf(c) >= 0) {
      out += '_';
    } else if (c === ' ') {
      out += '_';
    } else {
      out += c;
    }
  }
  while (out.startsWith('.')) {
    out = out.substring(1);
  }
  return out.length > 0 ? out : 'mod';
}

function copyTree(src: string, dst: string): number {
  let copied: number = 0;
  if (isDir(src)) {
    mkdirp(dst);
    const names: string[] = listNames(src);
    for (let i = 0; i < names.length; i++) {
      copied += copyTree(src + '/' + names[i], dst + '/' + names[i]);
    }
    return copied;
  }
  try {
    fs.copyFileSync(src, dst);
    return 1;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'copy failed %{public}s', src);
    return 0;
  }
}

function writeText(path: string, text: string): boolean {
  try {
    const f: fs.File = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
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

// Windows editors (and most STS2 mod authors) save manifests as UTF-8 *with
// BOM*; JSON.parse() rejects the leading U+FEFF, which used to make a perfectly
// good BaseLib.json / LexNinja2.json look "manifest-less" - and the importer then
// replaced it with a stub, dropping dependencies/affects_gameplay.
function stripBom(raw: string): string {
  return raw.length > 0 && raw.charCodeAt(0) === 0xFEFF ? raw.substring(1) : raw;
}

function readJson(path: string): Record<string, Object> | undefined {
  let raw: string = '';
  try {
    raw = fs.readTextSync(path);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'readJson open failed %{public}s: %{public}s', path, JSON.stringify(e));
    return undefined;
  }
  raw = stripBom(raw);
  if (raw.length === 0) {
    return undefined;
  }
  try {
    return JSON.parse(raw) as Record<string, Object>;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'readJson failed %{public}s: %{public}s', path, JSON.stringify(e));
    return undefined;
  }
}

function strField(json: Record<string, Object>, key: string): string {
  const v = json[key];
  return typeof v === 'string' ? (v as string) : '';
}

function boolField(json: Record<string, Object>, key: string): boolean {
  const v = json[key];
  if (typeof v === 'boolean') {
    return v as boolean;
  }
  if (typeof v === 'number') {
    return (v as number) !== 0;
  }
  if (typeof v === 'string') {
    const s: string = lowerName(v as string);
    return s === 'true' || s === '1' || s === 'yes';
  }
  return false;
}

function hasAnyManifestKey(json: Record<string, Object>): boolean {
  for (let i = 0; i < MANIFEST_KEYS.length; i++) {
    if (json[MANIFEST_KEYS[i]] !== undefined) {
      return true;
    }
  }
  return false;
}

// --- root discovery -----------------------------------------------------

interface RootRef {
  abs: string;
  rel: string;
}

function manifestsIn(dir: string): string[] {
  const out: string[] = [];
  const names: string[] = listNames(dir);
  for (let i = 0; i < names.length; i++) {
    const n: string = names[i];
    if (extOf(n) !== 'json') {
      continue;
    }
    const json: Record<string, Object> | undefined = readJson(dir + '/' + n);
    if (json !== undefined && hasAnyManifestKey(json)) {
      out.push(n);
    }
  }
  return out;
}

function hasPayloadIn(dir: string): boolean {
  const names: string[] = listNames(dir);
  for (let i = 0; i < names.length; i++) {
    const e: string = extOf(names[i]);
    if (e === 'pck' || e === 'dll') {
      return true;
    }
  }
  return false;
}

/**
 * Walks `dir` and returns every directory that is a mod root.
 *
 * A directory stops the descent as soon as it is a root itself, so a loader
 * mod's `lib/`, `compat/` and `shared/` stay inside that one root instead of
 * turning into bogus siblings. Wrapper-only directories (single folder, or a
 * Workshop id folder) are simply skipped because they hold no manifest and no
 * payload of their own.
 */
function findRoots(dir: string, rel: string, depth: number, out: RootRef[]): void {
  if (depth > MAX_DEPTH) {
    return;
  }
  const manifests: string[] = manifestsIn(dir);
  if (manifests.length > 0) {
    out.push({ abs: dir, rel: rel });
    return;
  }
  if (hasPayloadIn(dir)) {
    out.push({ abs: dir, rel: rel });
    return;
  }
  const names: string[] = listNames(dir);
  for (let i = 0; i < names.length; i++) {
    const full: string = dir + '/' + names[i];
    if (!isDir(full)) {
      continue;
    }
    findRoots(full, rel.length > 0 ? rel + '/' + names[i] : names[i], depth + 1, out);
  }
}

function pickManifest(dir: string, manifests: string[], id: string): string {
  for (let i = 0; i < manifests.length; i++) {
    if (lowerName(manifests[i]) === lowerName(id) + '.json') {
      return manifests[i];
    }
  }
  for (let i = 0; i < KNOWN_MANIFESTS.length; i++) {
    for (let j = 0; j < manifests.length; j++) {
      if (lowerName(manifests[j]) === KNOWN_MANIFESTS[i]) {
        return manifests[j];
      }
    }
  }
  return manifests.length > 0 ? manifests[0] : '';
}

function rootPayload(dir: string): string[] {
  const out: string[] = [];
  const names: string[] = listNames(dir);
  for (let i = 0; i < names.length; i++) {
    const e: string = extOf(names[i]);
    if (e === 'pck' || e === 'dll') {
      out.push(names[i]);
    }
  }
  return out;
}

function hasSubdirs(dir: string): boolean {
  const names: string[] = listNames(dir);
  for (let i = 0; i < names.length; i++) {
    if (isDir(dir + '/' + names[i])) {
      return true;
    }
  }
  return false;
}

function countTree(dir: string): ModImportFile[] {
  const out: ModImportFile[] = [];
  const walk = (cur: string, rel: string, depth: number): void => {
    if (depth > MAX_DEPTH) {
      return;
    }
    const names: string[] = listNames(cur);
    for (let i = 0; i < names.length; i++) {
      const n: string = names[i];
      const full: string = cur + '/' + n;
      const relPath: string = rel.length > 0 ? rel + '/' + n : n;
      if (isDir(full)) {
        walk(full, relPath, depth + 1);
      } else {
        out.push({ rel: relPath, name: n, bytes: sizeOf(full) });
      }
    }
  };
  walk(dir, '', 0);
  return out;
}

/**
 * Builds the DetectedMod description for one mod root, repairing whatever the
 * manifest left out. Never writes to disk.
 */
export function analyzeRoot(abs: string, rel: string): DetectedMod {
  const dirNameRaw: string = rel.length > 0 ? rel.substring(rel.lastIndexOf('/') + 1) : abs.substring(abs.lastIndexOf('/') + 1);
  const manifests: string[] = manifestsIn(abs);
  const payload: string[] = rootPayload(abs);
  let pckName: string = '';
  let dllName: string = '';
  for (let i = 0; i < payload.length; i++) {
    if (extOf(payload[i]) === 'pck' && pckName.length === 0) {
      pckName = payload[i];
    } else if (extOf(payload[i]) === 'dll' && dllName.length === 0) {
      dllName = payload[i];
    }
  }

  const repairs: string[] = [];
  let json: Record<string, Object> | undefined = undefined;
  let manifestName: string = '';
  let synthesized: boolean = false;
  // Prefer the manifest that matches the payload/dir, so a wrapper folder full
  // of unrelated json files cannot win.
  let chosen: string = '';
  for (let i = 0; i < manifests.length; i++) {
    const candidate: Record<string, Object> | undefined = readJson(abs + '/' + manifests[i]);
    if (candidate === undefined) {
      continue;
    }
    const cid: string = strField(candidate, 'id');
    if (cid.length > 0 && (cid === stemOf(pckName) || cid === stemOf(dllName) || cid === dirNameRaw)) {
      chosen = manifests[i];
      json = candidate;
      break;
    }
  }
  if (json === undefined && manifests.length > 0) {
    chosen = pickManifest(abs, manifests, dirNameRaw);
    json = readJson(abs + '/' + chosen);
  }

  let id: string = '';
  let name: string = '';
  let version: string = '';
  let hasPck: boolean = pckName.length > 0;
  let hasDll: boolean = dllName.length > 0;

  if (json !== undefined) {
    manifestName = chosen;
    id = strField(json, 'id');
    name = strField(json, 'name');
    version = strField(json, 'version');
    const declaredPck: string = strField(json, 'pck_name');
    if (declaredPck.length > 0) {
      hasPck = true;
      if (pckName.length === 0) {
        pckName = declaredPck;
      }
    }
    if (json['has_pck'] !== undefined) {
      hasPck = boolField(json, 'has_pck');
    }
    if (json['has_dll'] !== undefined) {
      hasDll = boolField(json, 'has_dll');
    }
    if (id.length === 0) {
      // Legacy Workshop manifests only carry pck_name / name.
      if (declaredPck.length > 0) {
        id = stemOf(declaredPck);
        repairs.push('id ← pck_name');
      } else if (dllName.length > 0) {
        id = stemOf(dllName);
        repairs.push('id ← dll 文件名');
      } else if (pckName.length > 0) {
        id = stemOf(pckName);
        repairs.push('id ← pck 文件名');
      } else if (name.length > 0) {
        id = sanitizeId(name);
        repairs.push('id ← name');
      } else {
        id = sanitizeId(dirNameRaw);
        repairs.push('id ← 目录名');
      }
    }
  } else {
    synthesized = true;
    id = pckName.length > 0 ? stemOf(pckName) : (dllName.length > 0 ? stemOf(dllName) : sanitizeId(dirNameRaw));
    manifestName = '';
    repairs.push('缺少清单，已自动生成 ' + sanitizeId(id) + '.json');
  }

  id = sanitizeId(id);
  if (name.length === 0) {
    name = id;
    if (!synthesized) {
      repairs.push('name ← id');
    }
  }
  if (version.length === 0) {
    version = '';
  }
  if (!hasPck && pckName.length > 0) {
    hasPck = true;
  }
  if (!hasDll && dllName.length > 0) {
    hasDll = true;
  }

  const autoload: boolean = json !== undefined &&
    (strField(json, 'autoload').length > 0 || strField(json, 'script').length > 0);
  let kind: string = 'pck';
  if (hasPck && hasDll) {
    kind = 'pck+dll';
  } else if (hasDll) {
    kind = 'dll';
  } else if (autoload) {
    kind = 'autoload';
  }

  // Loader mods (RitsuLib / RandomForeseer) keep their tree, everything else
  // that is a plain pck+json pair can live flat so the engine can mount it.
  const needsDir: boolean = hasDll || hasSubdirs(abs);
  const layout: string = needsDir ? 'dir' : 'flat';
  const files: ModImportFile[] = countTree(abs);
  let bytes: number = 0;
  for (let i = 0; i < files.length; i++) {
    bytes += files[i].bytes;
  }
  if (needsDir) {
    repairs.push('保留内部目录结构');
  }

  return {
    id: id,
    name: name,
    version: version,
    hasPck: hasPck,
    hasDll: hasDll,
    kind: kind,
    manifest: manifestName,
    synthesized: synthesized,
    lone: false,
    repairs: repairs,
    layout: layout,
    dirName: id,
    sourceDir: abs,
    srcPck: pckName.length > 0 ? abs + '/' + pckName : '',
    srcDll: dllName.length > 0 ? abs + '/' + dllName : '',
    files: files.length,
    bytes: bytes
  };
}

/** Finds and describes every mod inside an already extracted tree. */
export function scanModTree(root: string): DetectedMod[] {
  const roots: RootRef[] = [];
  findRoots(root, '', 0, roots);
  const out: DetectedMod[] = [];
  for (let i = 0; i < roots.length; i++) {
    // A flat folder can hold several mods side by side (BaseLib.json +
    // BaseLibCompatibilityHelper.json in one directory). Split those by stem;
    // directories are never split, their subfolders belong to the mod.
    const split: DetectedMod[] | undefined = splitFlatRoot(roots[i].abs);
    if (split !== undefined) {
      for (let k = 0; k < split.length; k++) {
        pushUniqueMod(out, split[k]);
      }
      continue;
    }
    const mod: DetectedMod = analyzeRoot(roots[i].abs, roots[i].rel);
    // Skip folders that are obviously not mods (no payload, no manifest).
    if (!mod.hasPck && !mod.hasDll) {
      continue;
    }
    pushUniqueMod(out, mod);
  }
  return out;
}

function pushUniqueMod(out: DetectedMod[], mod: DetectedMod): void {
  for (let j = 0; j < out.length; j++) {
    if (out[j].id === mod.id) {
      return;
    }
  }
  out.push(mod);
}

// --- manifest + install -------------------------------------------------

function normalizedManifest(mod: DetectedMod, original: Record<string, Object> | undefined): string {
  const doc: Record<string, Object> = {};
  if (original !== undefined) {
    const keys: string[] = Object.keys(original);
    for (let i = 0; i < keys.length; i++) {
      doc[keys[i]] = original[keys[i]];
    }
  }
  doc['id'] = mod.id;
  doc['name'] = mod.name;
  // Never downgrade a real version to '': the original manifest is the source of
  // truth for anything we did not have to repair.
  if (mod.version.length > 0) {
    doc['version'] = mod.version;
  }
  doc['has_pck'] = mod.hasPck;
  doc['has_dll'] = mod.hasDll;
  if (mod.hasPck) {
    doc['pck_name'] = mod.id + '.pck';
  }
  // dependencies / affects_gameplay / min_game_version / author / ... are copied
  // verbatim above via Object.keys(original) and deliberately never touched.
  return JSON.stringify(doc, null, 2);
}

// The manifest exists on disk but cannot be parsed. Overwriting it with a stub
// would silently erase `dependencies` / `affects_gameplay` (which reorders mod
// loading and breaks multiplayer matching), so keep the bytes and tell the user.
// Keep a manifest verbatim, but drop the BOM so Godot's JSON parser and the
// game's ModManager both read it cleanly.
function writeManifestVerbatim(srcPath: string, dstPath: string): boolean {
  try {
    writeText(dstPath, stripBom(fs.readTextSync(srcPath)));
    return true;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'keep manifest failed %{public}s: %{public}s',
      srcPath, JSON.stringify(e));
    return false;
  }
}

function notePreservedManifest(mod: DetectedMod): void {
  const note: string = '清单 JSON 解析失败，已保留原文件';
  if (!mod.repairs.includes(note)) {
    mod.repairs.push(note);
  }
  hilog.warn(DOMAIN, TAG, 'keeping unparsable manifest for %{public}s', mod.id);
}

function rootFileWithStem(dir: string, stem: string, ext: string): string {
  const names: string[] = listNames(dir);
  for (let i = 0; i < names.length; i++) {
    if (extOf(names[i]) === ext && stemOf(names[i]) === stem && !isDir(dir + '/' + names[i])) {
      return names[i];
    }
  }
  return '';
}

function firstWithExt(dir: string, ext: string): string {
  const names: string[] = listNames(dir);
  for (let i = 0; i < names.length; i++) {
    if (extOf(names[i]) === ext && !isDir(dir + '/' + names[i])) {
      return names[i];
    }
  }
  return '';
}

/** Installs one detected mod into `<instance>/mods` and returns its key. */
export function installMod(mod: DetectedMod, instanceId: string): string {
  const modsRoot: string = modsDirFor(instanceId);
  mkdirp(modsRoot);
  const offRoot: string = modsOffDirFor(instanceId);
  let original: Record<string, Object> | undefined = undefined;
  if (mod.manifest.length > 0) {
    original = readJson(mod.sourceDir + '/' + mod.manifest);
  }

  if (mod.layout === 'flat') {
    // Flat content mods: the engine mounts `mods/*.pck` and reads the sidecar
    // `<stem>.json` for autoloads, so the names must be `<id>.pck`/`<id>.json`.
    const fallback: string = mod.sourceDir + '/' + firstWithExt(mod.sourceDir, 'pck');
    const pck: string = mod.srcPck.length > 0 ? mod.srcPck : fallback;
    const dstJson: string = modsRoot + '/' + mod.id + '.json';
    const dstPck: string = modsRoot + '/' + mod.id + '.pck';
    if (mod.hasPck && pck.length > 1) {
      mkdirp(modsRoot);
      try {
        if (exists(dstPck)) {
          fs.unlinkSync(dstPck);
        }
        fs.copyFileSync(pck, dstPck);
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'flat copy failed %{public}s', pck);
      }
    }
    if (mod.manifest.length > 0 && original === undefined) {
      // Unparsable manifest: keep its text verbatim (BOM dropped) instead of
      // synthesising a stub that would drop its dependencies.
      writeManifestVerbatim(mod.sourceDir + '/' + mod.manifest, dstJson);
      notePreservedManifest(mod);
    } else {
      writeText(dstJson, normalizedManifest(mod, original));
    }
    // A previous install at the same id may also exist as a directory.
    if (isDir(modsRoot + '/' + mod.id) && !mod.hasDll) {
      removeTree(modsRoot + '/' + mod.id);
    }
    removeTree(offRoot + '/' + mod.id);
    return mod.id + '.pck';
  }

  const target: string = modsRoot + '/' + mod.dirName;
  if (exists(target)) {
    removeTree(target);
  }
  mkdirp(target);
  if (mod.lone) {
    // Individually picked files: copy exactly those, never the folder they
    // happen to live in (that would be the whole Downloads dir).
    if (mod.srcPck.length > 0) {
      try {
        fs.copyFileSync(mod.srcPck, target + '/' + mod.id + '.pck');
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'copy pck failed');
      }
    }
    if (mod.srcDll.length > 0) {
      try {
        fs.copyFileSync(mod.srcDll, target + '/' + mod.id + '.dll');
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'copy dll failed');
      }
    }
  } else {
    copyTree(mod.sourceDir, target);
  }

  // Normalise the root payload names so `<id>.dll` / `<id>.pck` match the
  // manifest, while leaving every nested file (lib/, compat/, shared/) alone.
  if (mod.hasPck) {
    const pck: string = firstWithExt(target, 'pck');
    if (pck.length > 0 && stemOf(pck) !== mod.id) {
      try {
        fs.renameSync(target + '/' + pck, target + '/' + mod.id + '.pck');
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'rename pck failed');
      }
    }
  }
  if (mod.hasDll) {
    const rootDll: string = rootFileWithStem(target, mod.id, 'dll');
    if (rootDll.length === 0) {
      const dll: string = firstWithExt(target, 'dll');
      if (dll.length > 0) {
        try {
          fs.renameSync(target + '/' + dll, target + '/' + mod.id + '.dll');
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'rename dll failed');
        }
      }
    }
  }

  // Exactly one manifest per mod root: the original file name when it had one
  // (loader mods reference `mod_manifest.json` in their own docs), else
  // `<id>.json`. Two manifests in one folder would register the mod twice.
  const manifestOut: string = mod.manifest.length > 0 ? mod.manifest : (mod.id + '.json');
  if (mod.manifest.length > 0 && original === undefined) {
    // copyTree() already placed the original bytes in the target directory;
    // rewrite just to drop the BOM so every parser downstream accepts it.
    writeManifestVerbatim(target + '/' + manifestOut, target + '/' + manifestOut);
    notePreservedManifest(mod);
  } else {
    writeText(target + '/' + manifestOut, normalizedManifest(mod, original));
  }
  removeTree(offRoot + '/' + mod.dirName);
  return mod.dirName;
}

// --- entry points -------------------------------------------------------

interface PickedGroup {
  stem: string;
  json: string;
  pck: string;
  dll: string;
}

function groupPicked(paths: string[]): PickedGroup[] {
  const groups: PickedGroup[] = [];
  for (let i = 0; i < paths.length; i++) {
    const p: string = paths[i];
    const name: string = p.substring(p.lastIndexOf('/') + 1);
    const ext: string = extOf(name);
    if (ext !== 'pck' && ext !== 'dll' && ext !== 'json') {
      continue;
    }
    const stem: string = stemOf(name);
    let g: PickedGroup | undefined = undefined;
    for (let j = 0; j < groups.length; j++) {
      if (groups[j].stem === stem) {
        g = groups[j];
      }
    }
    if (g === undefined) {
      g = { stem: stem, json: '', pck: '', dll: '' };
      groups.push(g);
    }
    if (ext === 'json') {
      g.json = p;
    } else if (ext === 'pck') {
      g.pck = p;
    } else {
      g.dll = p;
    }
  }
  return groups;
}

function filesInDir(dir: string): string[] {
  const out: string[] = [];
  const names: string[] = listNames(dir);
  for (let i = 0; i < names.length; i++) {
    const full: string = dir + '/' + names[i];
    if (!isDir(full)) {
      out.push(full);
    }
  }
  return out;
}

/**
 * Flat folder with several mods side by side: BaseLib.json + BaseLib.dll next to
 * BaseLibCompatibilityHelper.json + BaseLibCompatibilityHelper.dll. Only used
 * when the folder has no subdirectories (a tree always belongs to one mod).
 */
function splitFlatRoot(dir: string): DetectedMod[] | undefined {
  if (hasSubdirs(dir)) {
    return undefined;
  }
  const groups: PickedGroup[] = groupPicked(filesInDir(dir));
  let withPayload: number = 0;
  for (let i = 0; i < groups.length; i++) {
    if (groups[i].pck.length > 0 || groups[i].dll.length > 0) {
      withPayload++;
    }
  }
  if (withPayload <= 1) {
    return undefined;
  }
  const out: DetectedMod[] = [];
  for (let i = 0; i < groups.length; i++) {
    const mod: DetectedMod | undefined = modFromFiles(groups[i]);
    if (mod !== undefined && (mod.hasPck || mod.hasDll)) {
      out.push(mod);
    }
  }
  return out;
}

function modFromFiles(g: PickedGroup): DetectedMod | undefined {
  if (g.json.length === 0 && g.pck.length === 0 && g.dll.length === 0) {
    return undefined;
  }
  if (g.json.length > 0) {
    // Loose manifest (+ the pck/dll picked together): build the mod from that
    // exact manifest, never from whatever else happens to sit in the folder.
    const json: Record<string, Object> | undefined = readJson(g.json);
    const dir: string = g.json.substring(0, g.json.lastIndexOf('/'));
    const repairs: string[] = [];
    let id: string = json !== undefined ? strField(json, 'id') : '';
    if (id.length === 0) {
      const pckName: string = json !== undefined ? strField(json, 'pck_name') : '';
      if (pckName.length > 0) {
        id = stemOf(pckName);
        repairs.push('id ← pck_name');
      } else {
        id = g.stem;
        repairs.push('id ← 文件名');
      }
    }
    id = sanitizeId(id);
    let name: string = json !== undefined ? strField(json, 'name') : '';
    if (name.length === 0) {
      name = id;
    }
    const version: string = json !== undefined ? strField(json, 'version') : '';
    const declaredPck: boolean = json !== undefined &&
      (strField(json, 'pck_name').length > 0 || boolField(json, 'has_pck'));
    const declaredDll: boolean = json !== undefined && boolField(json, 'has_dll');
    const hasPck: boolean = g.pck.length > 0 || declaredPck;
    const hasDll: boolean = g.dll.length > 0 || declaredDll;
    const autoload: boolean = json !== undefined &&
      (strField(json, 'autoload').length > 0 || strField(json, 'script').length > 0);
    let kind: string = 'pck';
    if (hasPck && hasDll) {
      kind = 'pck+dll';
    } else if (hasDll) {
      kind = 'dll';
    } else if (autoload) {
      kind = 'autoload';
    }
    return {
      id: id,
      name: name,
      version: version,
      hasPck: hasPck,
      hasDll: hasDll,
      kind: kind,
      manifest: g.json.substring(g.json.lastIndexOf('/') + 1),
      synthesized: json === undefined,
      lone: true,
      repairs: repairs,
      layout: hasDll ? 'dir' : 'flat',
      dirName: id,
      sourceDir: dir,
      srcPck: g.pck,
      srcDll: g.dll,
      files: 1 + (g.pck.length > 0 ? 1 : 0) + (g.dll.length > 0 ? 1 : 0),
      bytes: sizeOf(g.pck) + sizeOf(g.dll) + sizeOf(g.json)
    };
  }
  // Bare .pck / .dll without any manifest: synthesize a complete one.
  const stem: string = sanitizeId(g.stem);
  const hasPck: boolean = g.pck.length > 0;
  const hasDll: boolean = g.dll.length > 0;
  const dir: string = (hasPck ? g.pck : g.dll).substring(0, (hasPck ? g.pck : g.dll).lastIndexOf('/'));
  return {
    id: stem,
    name: stem,
    version: '',
    hasPck: hasPck,
    hasDll: hasDll,
    kind: hasPck && hasDll ? 'pck+dll' : (hasDll ? 'dll' : 'pck'),
    manifest: '',
    synthesized: true,
    lone: true,
    repairs: ['缺少清单，已自动生成 ' + stem + '.json'],
    layout: hasDll ? 'dir' : 'flat',
    dirName: stem,
    sourceDir: dir,
    srcPck: g.pck,
    srcDll: g.dll,
    files: 1,
    bytes: sizeOf(hasPck ? g.pck : g.dll)
  };
}

function stripScheme(uri: string): string {
  if (uri.startsWith('file://')) {
    try {
      return new fileUri.FileUri(uri).path;
    } catch (e) {
      return uri;
    }
  }
  return uri;
}

// Can this path be opened as-is? A DocumentViewPicker grant lives on the URI it
// returned, so a bare path outside Download/HSL often cannot be opened even
// though the user just picked the file.
function canRead(path: string): boolean {
  try {
    const f: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
    fs.closeSync(f.fd);
    return true;
  } catch (e) {
    return false;
  }
}

/**
 * Copy `rawUriOrPath` (or `strippedPath` as a fallback) into the sandbox.
 *
 * Tries the picker URI first - that is the string the temporary read grant is
 * attached to - and only then the plain path. Throws when neither can be read.
 */
function stageUriToFile(rawUriOrPath: string, strippedPath: string, dst: string): void {
  const candidates: string[] = [];
  if (rawUriOrPath.length > 0) {
    candidates.push(rawUriOrPath);
  }
  if (strippedPath.length > 0 && strippedPath !== rawUriOrPath) {
    candidates.push(strippedPath);
  }
  for (let i = 0; i < candidates.length; i++) {
    let input: fs.File | undefined = undefined;
    let output: fs.File | undefined = undefined;
    try {
      input = fs.openSync(candidates[i], fs.OpenMode.READ_ONLY);
      output = fs.openSync(dst, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      fs.copyFileSync(input.fd, output.fd);
      return;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'stage failed for %{public}s: %{public}s',
        candidates[i], JSON.stringify(e));
    } finally {
      if (input !== undefined) {
        try { fs.closeSync(input.fd); } catch (e) { }
      }
      if (output !== undefined) {
        try { fs.closeSync(output.fd); } catch (e) { }
      }
    }
  }
  throw new Error('cannot read: ' + rawUriOrPath);
}

/**
 * Extract one archive and return the mods inside it.
 *
 * `zlib.decompressFile` is ASYNC: without `await` the scan below ran against a
 * half-extracted (or empty) directory, which is how a 62 MB LexNinja2.zip ended
 * up reported as "压缩包里没有找到 Mod". The archive is staged into the sandbox
 * first so a picker grant from Desktop/Documents keeps working.
 */
async function analyzeZip(rawUriOrPath: string, strippedPath: string,
  workBase: string, seq: number): Promise<DetectedMod[]> {
  const stamp: string = Date.now().toString(36);
  const stagedZip: string = workBase + '/in' + seq.toString() + '-' + stamp + '.zip';
  const out: string = workBase + '/z' + seq.toString() + '-' + stamp;
  stageUriToFile(rawUriOrPath, strippedPath, stagedZip);
  mkdirp(out);
  try {
    await zlib.decompressFile(stagedZip, out);
  } finally {
    removeTree(stagedZip);
  }
  if (listNames(out).length === 0) {
    throw new Error('empty extract');
  }
  // Keep `out` alive: importModsInto() installs from it and removes workBase in
  // its own finally block.
  return scanModTree(out);
}

/**
 * Imports any mix of zip / folder / bare files into one instance.
 *
 * Returns every mod it installed plus a short human readable summary, which the
 * UI shows in a toast and in the status line.
 */
export async function importModsInto(
  uris: string[],
  instanceId: string,
  onStep?: (msg: string) => void
): Promise<ModImportResult> {
  const mods: DetectedMod[] = [];
  const notes: string[] = [];
  const workBase: string = sandboxRoot() + '/import-tmp/mod-' + Date.now().toString(36);
  mkdirp(workBase);
  const filePaths: string[] = [];
  try {
    for (let i = 0; i < uris.length; i++) {
      const raw: string = uris[i];
      const path: string = stripScheme(raw);
      if (path.length === 0) {
        continue;
      }
      if (isDir(path)) {
        if (onStep !== undefined) {
          onStep('扫描文件夹 ' + (path.substring(path.lastIndexOf('/') + 1)) + '…');
        }
        const found: DetectedMod[] = scanModTree(path);
        if (found.length === 0) {
          notes.push('目录里没有找到 Mod');
        }
        for (let j = 0; j < found.length; j++) {
          mods.push(found[j]);
        }
        continue;
      }
      const ext: string = extOf(path);
      if (ext === 'zip') {
        if (onStep !== undefined) {
          onStep('解压 ' + path.substring(path.lastIndexOf('/') + 1) + '…');
        }
        let found: DetectedMod[] = [];
        try {
          found = await analyzeZip(raw, path, workBase, i);
        } catch (e) {
          hilog.error(DOMAIN, TAG, 'unzip failed for %{public}s: %{public}s',
            path.substring(path.lastIndexOf('/') + 1), JSON.stringify(e));
          notes.push('解压失败: ' + path.substring(path.lastIndexOf('/') + 1));
          continue;
        }
        if (found.length === 0) {
          notes.push('压缩包里没有找到 Mod');
        }
        for (let j = 0; j < found.length; j++) {
          mods.push(found[j]);
        }
        continue;
      }
      // A loose pick (Desktop/Documents) carries its read grant on the URI, not on
      // the bare path: stage it into the sandbox so installing it actually works.
      if (!canRead(path)) {
        const looseDir: string = workBase + '/loose' + i.toString();
        mkdirp(looseDir);
        const name: string = path.substring(path.lastIndexOf('/') + 1);
        const stagedLoose: string = looseDir + '/' + name;
        try {
          stageUriToFile(raw, path, stagedLoose);
          filePaths.push(stagedLoose);
        } catch (e) {
          hilog.error(DOMAIN, TAG, 'cannot read loose file %{public}s', name);
          notes.push('无法读取: ' + name);
        }
        continue;
      }
      filePaths.push(path);
    }

    const groups: PickedGroup[] = groupPicked(filePaths);
    for (let i = 0; i < groups.length; i++) {
      const mod: DetectedMod | undefined = modFromFiles(groups[i]);
      if (mod === undefined) {
        continue;
      }
      if (!mod.hasPck && !mod.hasDll) {
        // A loose manifest with no payload next to it: import would produce a
        // mod that can never load, so report it instead.
        notes.push('已跳过 ' + mod.name + '：缺少对应的 .pck/.dll 文件');
        continue;
      }
      mods.push(mod);
    }

    if (mods.length === 0) {
      return { ok: false, message: '没有识别到可导入的 Mod', mods: [], notes: notes };
    }

    const installed: DetectedMod[] = [];
    for (let i = 0; i < mods.length; i++) {
      if (onStep !== undefined) {
        onStep('安装 ' + mods[i].name + '…');
      }
      try {
        installMod(mods[i], instanceId);
        installed.push(mods[i]);
      } catch (e) {
        notes.push('安装失败: ' + mods[i].name);
        hilog.error(DOMAIN, TAG, 'install %{public}s failed: %{public}s', mods[i].id, JSON.stringify(e));
      }
    }
    let summary: string = '已导入 ' + installed.length.toString() + ' 个 Mod';
    if (installed.length === 1) {
      summary = '已导入 ' + installed[0].name + '（' + installed[0].kind + '）';
    }
    return { ok: installed.length > 0, message: summary, mods: installed, notes: notes };
  } finally {
    removeTree(workBase);
  }
}
