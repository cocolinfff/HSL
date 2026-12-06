#!/usr/bin/env python3
"""Fail if the engine build tree has drifted from the engine repository.

The engine build tree (HSL_ENGINE_SRC, currently Hsts1/build/engine-src) is a
checked-out copy that SCons compiles. Nothing forced it to match the repository
-- that is how ~9000 lines of port and instrumentation lived for days with no
provenance at all, and how a run could measure a binary no commit describes.

This script is the guard:

  * every file tracked by the engine repo must exist in the build tree with the
    same content (line endings are normalised, so a CRLF checkout is fine);
  * every source-like file in the build tree must be tracked by the repo, so a
    new file cannot be added silently.

Exit code 0 = in sync, 1 = drift (details printed), 2 = configuration error.

    py -3 scripts/engine_sync.py
    py -3 scripts/engine_sync.py --repo D:/py/godot-hsl-ohos
    py -3 scripts/engine_sync.py --quiet        # only the exit code matters

Generated files, build output and tool caches are ignored in both directions.
"""
from __future__ import annotations

import argparse
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

DEFAULT_REPO = Path(r"D:/py/godot-hsl-ohos")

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
    ap.add_argument("--repo", type=Path, default=DEFAULT_REPO)
    ap.add_argument("--engine", type=Path, default=None,
                    help="build tree (default: HSL_ENGINE_SRC from hsl.env)")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()

    repo = args.repo
    engine = args.engine or Path(os.environ.get("HSL_ENGINE_SRC", "")) or env.ENGINE
    if not (repo / ".git").exists():
        print(f"!! {repo} is not the engine repository", file=sys.stderr)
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
