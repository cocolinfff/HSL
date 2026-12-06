#!/usr/bin/env python3
"""Fail if the engine build tree has drifted from the engine repository.

The engine lives in the `engine/godot` git submodule (fork
`cocolinfff/godot-hsl-ohos`, branch `hsl-4.5.1-ohos`). Two layouts are supported:

  * HSL_ENGINE_SRC unset (clean clone): SCons builds *inside* `engine/godot`, so
    the tree and the repo are the same path and there is no copy to compare --
    the guard degrades to "the submodule worktree has no uncommitted source
    changes" (build output such as `bin/`, `*.gen.h` and the scons database is
    ignored, exactly as in the cross-tree case).

  * HSL_ENGINE_SRC pointing somewhere else (e.g. an incremental out-of-tree
    build): every file tracked by the engine repo must exist in that tree with
    the same content (line endings are normalised, so a CRLF checkout is fine),
    and every source-like file in the tree must be tracked by the repo, so a new
    file cannot be added silently.

Either way the point is the same: a measured binary must describe a commit.

Exit code 0 = in sync, 1 = drift (details printed), 2 = configuration error.

    py -3 -I scripts/engine_sync.py
    py -3 -I scripts/engine_sync.py --engine <out-of-tree SCons build dir>
    py -3 -I scripts/engine_sync.py --quiet        # only the exit code matters
"""
from __future__ import annotations

import argparse
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

DEFAULT_REPO = env.ENGINE_REPO

IGNORE_DIRS = {".git", ".venv", "bin", "__pycache__", "node_modules", ".sconsdb"}
IGNORE_SUFFIX = (
    ".gen.h", ".gen.inc", ".gen.cpp", ".dblite", ".o", ".a", ".so", ".pyc",
    ".tmp", ".log",
)
IGNORE_NAMES = {".scons_env.json", ".scons_node_count", "uv.lock", ".sconsign5.dblite"}


def ignored(rel: Path) -> bool:
    if any(part in IGNORE_DIRS for part in rel.parts):
        return True
    if rel.name in IGNORE_NAMES or rel.name.startswith(".scons"):
        return True
    return rel.name.endswith(IGNORE_SUFFIX)


def normalise(p: Path) -> bytes:
    return p.read_bytes().replace(b"\r\n", b"\n")


def repo_files(repo: Path) -> list[Path]:
    out = subprocess.run(["git", "-C", str(repo), "ls-files", "-z"],
                         capture_output=True, check=True)
    return [Path(p) for p in out.stdout.decode("utf-8").split("\0") if p]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", type=Path, default=DEFAULT_REPO,
                    help="engine repository (default: the engine/godot submodule)")
    ap.add_argument("--engine", type=Path, default=None,
                    help="build tree (default: HSL_ENGINE_SRC from hsl.env)")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()

    repo = args.repo
    engine = args.engine or env.ENGINE_SRC
    if not (repo / ".git").exists():
        print(f"!! {repo} is not the engine repository -- run\n"
              "   git submodule update --init --depth 1 engine/godot", file=sys.stderr)
        return 2
    if not (engine / "SConstruct").is_file():
        print(f"!! {engine} is not a Godot source tree (set hsl.env HSL_ENGINE_SRC)",
              file=sys.stderr)
        return 2

    head = subprocess.run(["git", "-C", str(repo), "rev-parse", "--short", "HEAD"],
                          capture_output=True, text=True).stdout.strip()
    branch = subprocess.run(["git", "-C", str(repo), "rev-parse", "--abbrev-ref", "HEAD"],
                            capture_output=True, text=True).stdout.strip()
    dirty = subprocess.run(["git", "-C", str(repo), "status", "--porcelain"],
                           capture_output=True, text=True).stdout.strip()

    in_place = repo.resolve() == engine.resolve()

    if in_place:
        # Nothing to compare: the tree *is* the worktree. Only uncommitted source
        # changes matter; build output is filtered out by `ignored()`.
        tracked = repo_files(repo)
        dirty_lines = []
        for line in dirty.splitlines():
            rel = Path(line[3:].strip().strip('"'))
            if not ignored(rel):
                dirty_lines.append(line)
        missing, differing, untracked = [], [], []
        drift = bool(dirty_lines)
        if not args.quiet:
            print(f"engine repo   {repo}  ({branch} @ {head})")
            print("engine tree   same path (building in place)")
            print(f"tracked       {len(tracked)} files")
            print("mode          in place: only uncommitted source changes count")
            if dirty_lines:
                print(f"\n  worktree has {len(dirty_lines)} uncommitted source change(s):")
                for line in dirty_lines[:20]:
                    print(f"    {line}")
                if len(dirty_lines) > 20:
                    print(f"    ... {len(dirty_lines) - 20} more")
            print("\n  RESULT:", "drift" if drift else "in sync")
        else:
            print(f"{'drift' if drift else 'in sync'} (in place, "
                  f"{len(dirty_lines)} source change(s))")
        return 1 if drift else 0

    tracked = repo_files(repo)
    missing, differing = [], []
    for rel in tracked:
        if ignored(rel):
            continue
        src = engine / rel
        want = repo / rel
        if not src.is_file():
            missing.append(str(rel))
        elif normalise(src) != normalise(want):
            differing.append(str(rel))

    untracked = []
    tracked_set = {str(p) for p in tracked}
    for p in engine.rglob("*"):
        if not p.is_file():
            continue
        rel = p.relative_to(engine)
        if ignored(rel) or str(rel) in tracked_set:
            continue
        untracked.append(str(rel))

    drift = bool(missing or differing or untracked or dirty)
    if not args.quiet:
        print(f"engine repo   {repo}  ({branch} @ {head})"
              f"{'  [DIRTY WORKTREE]' if dirty else ''}")
        print(f"engine tree   {engine}")
        print(f"tracked       {len(tracked)} files")
        for label, items in (("missing from tree", missing),
                             ("differs from repo", differing),
                             ("untracked in repo", untracked)):
            if items:
                print(f"\n  {label}: {len(items)}")
                for it in items[:20]:
                    print(f"    {it}")
                if len(items) > 20:
                    print(f"    ... {len(items) - 20} more")
        if dirty:
            print("\n  repo has uncommitted changes:")
            for line in dirty.splitlines()[:20]:
                print(f"    {line}")
        print("\n  RESULT:", "drift" if drift else "in sync")
    else:
        print(f"{'drift' if drift else 'in sync'} ({len(missing)} missing, "
              f"{len(differing)} differing, {len(untracked)} untracked)")
    return 1 if drift else 0


if __name__ == "__main__":
    sys.exit(main())
