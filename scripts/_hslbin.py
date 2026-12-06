#!/usr/bin/env python3
"""Tiny pure-Python PE / ELF64 helpers shared by the HSL staging scripts.

`stage_dotnet.py` needs three things that `readelf`/`objdump` would normally
provide, but the pipeline has to work on bare Windows machines and inside the
packing step, so they are implemented here with `struct` only:

    pe_info(data)                  .NET assembly facts (machine + CLI CorFlags)
    elf_dynamic(data)              DT_NEEDED / RPATH / RUNPATH + .dynstr location
    patch_needed(path, old, new)   in-place .dynstr rewrite (same byte length)
    so_files(root)                 every `*.so*` below a directory

The rewrite keeps the file size and every offset intact, which is why the payload
checks compare SHA-256 instead of sizes.

Self-check: `py -3 scripts/_hslbin.py <dir>` prints what both gates would report.
"""
from __future__ import annotations

import os
import re
import shutil
import struct
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path

# --------------------------------------------------------------------------- #
# PE / .NET assemblies
# --------------------------------------------------------------------------- #

IMAGE_DIRECTORY_ENTRY_COM_DESCRIPTOR = 14
COMIMAGE_FLAGS_ILONLY = 0x00000001

MACHINE_I386 = 0x014C  # AnyCPU assemblies carry this
MACHINE_AMD64 = 0x8664
MACHINE_ARM = 0x01C4
MACHINE_IA64 = 0x0200
MACHINE_ARM64_WIN = 0xAA64
# The official linux-musl-arm64 runtime pack ships ReadyToRun images whose PE
# machine field is 0xD11D (crossgen2's non-Windows arm64 marker; the probe boot
# proved these load fine on arm64). Both values mean "arm64" for our purposes.
MACHINE_ARM64_R2R = 0xD11D
MACHINE_ARM64 = (MACHINE_ARM64_WIN, MACHINE_ARM64_R2R)

MACHINE_NAMES = {
    MACHINE_I386: "i386",
    MACHINE_AMD64: "x64",
    MACHINE_ARM: "arm",
    MACHINE_IA64: "ia64",
    MACHINE_ARM64_WIN: "arm64",
    MACHINE_ARM64_R2R: "arm64",
}


@dataclass
class PeInfo:
    machine: int
    sections: int
    cli_flags: int | None  # None -> the file has no COM/CLI descriptor

    @property
    def has_cli(self) -> bool:
        return self.cli_flags is not None

    @property
    def il_only(self) -> bool:
        return bool(self.cli_flags is not None and self.cli_flags & COMIMAGE_FLAGS_ILONLY)

    @property
    def machine_name(self) -> str:
        return MACHINE_NAMES.get(self.machine, f"0x{self.machine:04x}")

    @property
    def is_arm64(self) -> bool:
        return self.machine in MACHINE_ARM64


COMIMAGE_FLAGS_STRONGNAMESIGNED = 0x00000008


def patch_pe_x64_il_to_arm64(path) -> bool:
    """Retag a pure-IL x64 assembly as arm64 (`Machine` 0x8664 -> 0xaa64).

    A PE32+ ILONLY image is architecture-tagged by CoreCLR from its machine
    field alone, so an AnyCPU-ish `sts2.dll`/`Steamworks.NET.dll` built for
    win-x64 is refused by the arm64 binder. Because such an image holds only
    IL, flipping the two-byte `Machine` field is enough (and the PE header
    checksum is not verified on OHOS, so it is zeroed too).

    Only touches files that are strictly safe to retag:
    `machine == 0x8664`, PE32+, ILONLY, no ReadyToRun/ILLIBRARY payload,
    not strong-name signed. Returns True when the file was rewritten.
    """
    p = Path(path)
    try:
        data = bytearray(p.read_bytes())
    except OSError:
        return False
    if len(data) < 0x40 or data[:2] != b"MZ":
        return False
    pe_off = struct.unpack_from("<I", data, 0x3C)[0]
    if pe_off + 24 > len(data) or data[pe_off:pe_off + 4] != b"PE\0\0":
        return False
    machine = struct.unpack_from("<H", data, pe_off + 4)[0]
    if machine != MACHINE_AMD64:
        return False
    opt_off = pe_off + 24
    magic = struct.unpack_from("<H", data, opt_off)[0]
    if magic != 0x20B:  # only PE32+ is retagged by CoreCLR from Machine
        return False
    info = pe_info(bytes(data))
    if info is None or not info.il_only:
        return False
    flags = info.cli_flags or 0
    if flags & COMIMAGE_FLAGS_STRONGNAMESIGNED:
        return False
    if flags & 0x00000004:  # COMIMAGE_FLAGS_ILLIBRARY: not plain IL
        return False
    cor_off = cli_header_offset(bytes(data))
    if cor_off is None:
        return False
    # IMAGE_COR20_HEADER.ManagedNativeHeader (dd index 4) -> ReadyToRun body.
    if cor_off + 72 <= len(data) and any(data[cor_off + 64:cor_off + 72]):
        return False
    struct.pack_into("<H", data, pe_off + 4, MACHINE_ARM64_WIN)
    struct.pack_into("<I", data, pe_off + 24 + 64, 0)  # OptionalHeader.CheckSum
    p.write_bytes(bytes(data))
    return True


def cli_header_offset(data: bytes) -> int | None:
    """File offset of the IMAGE_COR20_HEADER, or None when the PE has no CLI."""
    if len(data) < 0x40 or data[:2] != b"MZ":
        return None
    pe_off = struct.unpack_from("<I", data, 0x3C)[0]
    if pe_off + 24 > len(data) or data[pe_off:pe_off + 4] != b"PE\0\0":
        return None
    nsect = struct.unpack_from("<H", data, pe_off + 6)[0]
    opt_size = struct.unpack_from("<H", data, pe_off + 20)[0]
    opt_off = pe_off + 24
    magic = struct.unpack_from("<H", data, opt_off)[0]
    dd_off = opt_off + (0x70 if magic == 0x20B else 0x60 if magic == 0x10B else 0)
    if not dd_off or dd_off + (IMAGE_DIRECTORY_ENTRY_COM_DESCRIPTOR + 1) * 8 > len(data):
        return None
    cli_rva, cli_size = struct.unpack_from(
        "<II", data, dd_off + IMAGE_DIRECTORY_ENTRY_COM_DESCRIPTOR * 8)
    if not cli_rva or cli_size < 20:
        return None
    sect_off = opt_off + opt_size
    for i in range(nsect):
        o = sect_off + i * 40
        if o + 40 > len(data):
            return None
        vsize, vaddr, rsize, raddr = struct.unpack_from("<IIII", data, o + 8)
        if vaddr <= cli_rva < vaddr + max(vsize, rsize):
            off = raddr + (cli_rva - vaddr)
            return off if off + 20 <= len(data) else None
    return None


def patch_harmony_ohos_linux(path) -> bool:
    """Retag 0Harmony's platform detection `Posix` -> `Linux` for OHOS.

    `MonoMod.Utils.PlatformDetection::DetectPlatformInfo()` classifies the OS
    from `Environment.Platform` first: OHOS reports "Unix", so the method takes
    the `UNIX` branch and stores `OSKind.Posix` (1). It then calls
    `DetectInfoPosix()`, which only upgrades to `OSKind.Linux` when
    `uname(2)`.sysname contains "LINUX" — HarmonyOS returns "HarmonyOS", and
    `/system/build.prop` does not exist either, so `OSKind.Android` (41) never
    applies. Harmony/MonoMod then picks a Posix platform triple it cannot emit
    detours for, which is why every BaseLib patch failed.

    The fix is inside `DetectInfoPosix()`, on the `uname()` -> "LINUX" arm:

        ... 6f <tok>      // callvirt String::Contains("LINUX") -> bool
        2c 05             // brfalse.s +5  (skip `oSKind = OSKind.Linux`)
        1f 09 0a          // ldc.i4.s 9; stloc.0
        2b 23             // br.s +0x23

    becomes

        26 00             // pop; nop -> drop the bool and fall through

    so `oSKind = OSKind.Linux` runs unconditionally on any Posix-like host.
    Exactly 2 bytes in, exactly 2 bytes out: no IL offset shifts, no branch
    fixups. Idempotent when the bytes are already `26 00`.
    """
    p = Path(path)
    if not p.is_file():
        raise ValueError("0Harmony.dll missing")
    data = bytearray(p.read_bytes())
    pat = re.compile(rb"\x1a\x6f(....)\x2c\x05\x1f\x09\x0a\x2b", re.S)
    done = re.compile(rb"\x1a\x6f(....)\x26\x00\x1f\x09\x0a\x2b", re.S)
    hits = list(pat.finditer(bytes(data)))
    if not hits:
        if len(list(done.finditer(bytes(data)))) == 1:
            return False  # already patched
        raise ValueError("uname->LINUX arm not found; 0Harmony layout changed")
    if len(hits) != 1:
        raise ValueError(f"expected exactly 1 uname->LINUX arm, found {len(hits)}")
    off = hits[0].start() + 6  # the `2c 05` straight after the Contains callvirt
    if data[off] != 0x2C or data[off + 1] != 0x05:
        raise ValueError(f"unexpected branch 0x{data[off]:02x}0x{data[off + 1]:02x}")
    data[off] = 0x26  # pop (the bool pushed by Contains)
    data[off + 1] = 0x00  # nop
    # PE32/PE32+: OptionalHeader.CheckSum is not verified on OHOS; zero it so the
    # header does not claim a checksum the new body no longer matches.
    if data[:2] == b"MZ":
        pe_off = struct.unpack_from("<I", data, 0x3C)[0]
        if pe_off + 24 < len(data) and data[pe_off:pe_off + 4] == b"PE\0\0":
            magic = struct.unpack_from("<H", data, pe_off + 24)[0]
            if magic in (0x10B, 0x20B):
                struct.pack_into("<I", data, pe_off + 24 + 64, 0)
    p.write_bytes(bytes(data))
    if p.read_bytes()[off:off + 2] != b"\x26\x00":
        raise ValueError("write verification failed")

    # Second fix, same file: PosixNativeLibraryDrop::DropLibrary() must return the
    # MONOMOD_HelperDropPath override directly. Its normal path writes the embedded
    # helper to /tmp/mm-exhelper.so.XXXXXX via mkstemp() (ENOENT in the OHOS
    # sandbox) and OHOS would refuse dlopen() from the app data dir anyway.
    _patch_drop_library(data, p)
    return True


def _patch_drop_library(data: bytearray, p: Path) -> None:
    """`if (value is string path) { return path; }` as a 3-byte IL swap.

    After `ldloc.3` (path) and the `brfalse`, the body starts with
    `ldarg.2; ldc.i4.s 47` = `04 1f 2f` (LastIndexOf('/') on the default
    template). Rewriting those three bytes to `09 2a 00` (ldloc.3; ret; nop)
    returns the override path, keeps the IL length, and shifts nothing.
    """
    pat = re.compile(rb"\x09\x39(....)\x04\x1f\x2f", re.S)
    done = re.compile(rb"\x09\x39(....)\x09\x2a\x00", re.S)
    blob = bytes(data)
    hits = list(pat.finditer(blob))
    if not hits:
        if len(list(done.finditer(blob))) == 1:
            return
        raise ValueError("PosixNativeLibraryDrop::DropLibrary arm not found")
    if len(hits) != 1:
        raise ValueError(f"expected 1 DropLibrary arm, found {len(hits)}")
    off = hits[0].start() + 6  # the `ldarg.2; ldc.i4.s 47`
    if data[off:off + 3] != b"\x04\x1f\x2f":
        raise ValueError("unexpected DropLibrary body bytes")
    data[off:off + 3] = b"\x09\x2a\x00"  # ldloc.3; ret; nop
    if data[:2] == b"MZ":
        pe_off = struct.unpack_from("<I", data, 0x3C)[0]
        if pe_off + 24 < len(data) and data[pe_off:pe_off + 4] == b"PE\0\0":
            if struct.unpack_from("<H", data, pe_off + 24)[0] in (0x10B, 0x20B):
                struct.pack_into("<I", data, pe_off + 24 + 64, 0)
    p.write_bytes(bytes(data))
    if p.read_bytes()[off:off + 3] != b"\x09\x2a\x00":
        raise ValueError("DropLibrary write verification failed")


def extract_harmony_exhelper(dll_path, out_so) -> int:
    """Pull the embedded AArch64 exception helper out of 0Harmony.dll.

    MonoMod ships `exhelper_linux_arm64.so` as a length-prefixed blob inside the
    assembly and drops it to /tmp at runtime. We extract it once at build time to
    bundle it in the HAP libs dir, where OHOS lets the app dlopen() it.

    Returns the number of bytes written. Only accepts a DYN ELF64 AArch64 image
    exporting `eh_get_exception_ptr` with no DT_NEEDED entries.
    """
    dll = Path(dll_path)
    data = dll.read_bytes()
    for magic_at in _find_elf_offsets(data, machine=0xB7):
        off = _elf_extent(data, magic_at)
        if not off:
            continue
        end, blob = off
        if b"eh_get_exception_ptr" not in blob:
            continue
        dyn = elf_dynamic(blob)
        if dyn is not None and dyn.needed:
            continue
        out = Path(out_so)
        out.write_bytes(blob)
        return len(blob)
    raise ValueError("no arm64 exception-helper ELF blob found in 0Harmony.dll")


def _find_elf_offsets(data: bytes, machine: int):
    i = 0
    while True:
        i = data.find(b"\x7fELF", i)
        if i < 0:
            return
        if len(data) >= i + 20 and struct.unpack_from("<H", data, i + 18)[0] == machine:
            yield i
        i += 4


def _elf_extent(data: bytes, off: int) -> tuple[int, bytes] | None:
    """End offset of the embedded ELF image that starts at `off`."""
    try:
        e_shoff = struct.unpack_from("<Q", data, off + 0x28)[0]
        e_shentsize = struct.unpack_from("<H", data, off + 0x3A)[0]
        e_shnum = struct.unpack_from("<H", data, off + 0x3C)[0]
        e_phoff = struct.unpack_from("<Q", data, off + 0x20)[0]
        e_phentsize = struct.unpack_from("<H", data, off + 0x36)[0]
        e_phnum = struct.unpack_from("<H", data, off + 0x38)[0]
    except struct.error:
        return None
    size = e_shoff + e_shnum * e_shentsize
    for i in range(e_phnum):
        p = off + e_phoff + i * e_phentsize
        if p + 40 > len(data):
            return None
        seg_off = struct.unpack_from("<Q", data, p + 8)[0]
        seg_filesz = struct.unpack_from("<Q", data, p + 32)[0]
        size = max(size, seg_off + seg_filesz)
    if size <= 0 or off + size > len(data):
        return None
    return off + size, data[off:off + size]


def _ascii_tail(proc, limit: int = 300) -> str:
    """Printable tail of a failed subprocess' output.

    Captured as **bytes** on purpose: `text=True` plus a WSL localised (UTF-16)
    warning kills the stdout/stderr reader thread and leaves `returncode` None,
    so a strict decode turns a working call into a phantom failure. Only ASCII
    survives here, because the caller prints it to a console that may be GBK.
    """
    raw = (proc.stderr or b"") + (proc.stdout or b"")
    text = raw.decode("utf-8", "replace")
    kept = "".join(c if " " <= c <= "~" else " " for c in text)
    return " ".join(kept.split())[-limit:]


def add_dt_needed(path, needed=("libgcc_s.so.1", "libc.so")) -> list[str]:
    """Give a NEEDED-less ELF its dependencies (via `patchelf`).

    musl only resolves an undefined symbol for a dlopen'd object through that
    object's own DT_NEEDED chain. MonoMod's embedded exception helper has no
    DT_NEEDED at all, so `_Unwind_RaiseException` (libgcc_s) and the libc symbols
    failed with "symbol not found" even though both libraries were already
    loaded. Returns the resulting NEEDED list.

    `patchelf` is the one external tool the staging step needs. It is called
    natively when it is on `PATH` (Linux, macOS, WSL, MSYS2/Git-Bash) and only
    falls back to `wsl -e bash -lc patchelf ...` on Windows when no native copy
    exists -- so a Linux/macOS builder never grows a dependency on WSL.
    """
    p = Path(path)
    if not p.is_file():
        raise ValueError(f"{p} missing")
    absolute = p.resolve()
    exe = shutil.which("patchelf")
    if exe:
        cmd = [exe]
        for n in needed:
            cmd += ["--add-needed", n]
        cmd.append(str(absolute))
        proc = subprocess.run(cmd, capture_output=True)
    elif os.name == "nt":
        drive = absolute.drive.rstrip(":").lower()
        rest = absolute.as_posix().split(":", 1)[-1].lstrip("/")
        wsl_path = f"/mnt/{drive}/{rest}"
        args = " ".join(f"--add-needed {n}" for n in needed)
        proc = subprocess.run(["wsl", "-e", "bash", "-lc",
                               f"patchelf {args} '{wsl_path}'"],
                              capture_output=True)
    else:
        raise ValueError(
            "patchelf not found on PATH; install it "
            "(apt install patchelf / brew install patchelf) -- see docs/building.md")
    if proc.returncode != 0:
        raise ValueError(f"patchelf exited {proc.returncode}: {_ascii_tail(proc)}")
    info = elf_dynamic(p.read_bytes())
    if info is None or info.error:
        raise ValueError(f"patched ELF unreadable: {info.error if info else 'n/a'}")
    got = info.needed_names
    for lib in needed:
        if lib not in got:
            raise ValueError(f"NEEDED {lib} missing after patchelf (got {got})")
    return got


def pe_info(data: bytes) -> PeInfo | None:
    """Parse the PE/COFF header + CLI CorFlags; None when the file is not PE."""
    if len(data) < 0x40 or data[:2] != b"MZ":
        return None
    pe_off = struct.unpack_from("<I", data, 0x3C)[0]
    if pe_off + 24 > len(data) or data[pe_off:pe_off + 4] != b"PE\0\0":
        return None
    machine, nsect = struct.unpack_from("<HH", data, pe_off + 4)
    opt_size = struct.unpack_from("<H", data, pe_off + 20)[0]
    opt_off = pe_off + 24
    if opt_off + 2 > len(data):
        return None
    magic = struct.unpack_from("<H", data, opt_off)[0]
    # PE32+ (0x20b) puts 16 more bytes of the optional header before the dirs.
    dd_off = opt_off + (0x70 if magic == 0x20B else 0x60 if magic == 0x10B else 0)
    if not dd_off:
        return PeInfo(machine, nsect, None)

    sections = []
    sect_off = opt_off + opt_size
    for i in range(nsect):
        o = sect_off + i * 40
        if o + 40 > len(data):
            break
        vsize, vaddr, rsize, raddr = struct.unpack_from("<IIII", data, o + 8)
        sections.append((vaddr, max(vsize, rsize), raddr))

    cli_flags: int | None = None
    try:
        cli_rva, cli_size = struct.unpack_from("<II", data, dd_off + IMAGE_DIRECTORY_ENTRY_COM_DESCRIPTOR * 8)
    except struct.error:
        cli_rva, cli_size = 0, 0
    if cli_rva and cli_size >= 20:
        for vaddr, size, raddr in sections:
            if vaddr <= cli_rva < vaddr + size:
                off = raddr + (cli_rva - vaddr)
                # IMAGE_COR20_HEADER: cb(4) major(2) minor(2) metaDD(8) flags(4)
                if off + 20 <= len(data):
                    cli_flags = struct.unpack_from("<I", data, off + 16)[0]
                break
    return PeInfo(machine, nsect, cli_flags)


# Verdict buckets for staged managed assemblies.
BUCKET_ARM64_R2R = "arm64-r2r"
BUCKET_ARM64_IL = "arm64-il"
BUCKET_ANYCPU = "anycpu-il"
BUCKET_X64_IL = "x64-il"
BUCKET_X64_R2R = "x64-r2r"
BUCKET_OTHER = "other"


@dataclass
class ManagedVerdict:
    bucket: str
    problem: str | None = None

    @property
    def ok(self) -> bool:
        return self.problem is None


def managed_verdict(info: PeInfo | None) -> ManagedVerdict:
    """Classify an assembly in a staged arm64 payload, flagging the killers."""
    if info is None or not info.has_cli:
        return ManagedVerdict("no-cli", "PE file has no COM/CLI descriptor (Windows native DLL)")
    if info.is_arm64:
        if info.il_only:
            return ManagedVerdict(BUCKET_ARM64_IL)
        return ManagedVerdict(BUCKET_ARM64_R2R)
    if info.machine == MACHINE_I386:
        if info.il_only:
            return ManagedVerdict(BUCKET_ANYCPU)
        return ManagedVerdict(BUCKET_OTHER, "x86 native image (machine 0x014c without ILONLY)")
    if info.machine == MACHINE_AMD64:
        if info.il_only:
            # CoreCLR's binder (assemblybindercommon.cpp GetPEKind) derives PeKind
            # from the machine field *even for ILONLY images* as soon as the
            # optional header is PE32+ (0x20b), and IsValidArchitecture() then
            # rejects peAMD64 on an arm64 process with ERROR_BAD_FORMAT.
            # stage_dotnet.py rewrites these to 0xaa64; an unpatched one is fatal.
            return ManagedVerdict(
                BUCKET_X64_IL,
                "x64 IL-only PE32+ image (machine 0x8664) - arm64 CoreCLR "
                "rejects it (patch_pe_x64_il_to_arm64)",
            )
        # The 0x8007000B disaster: ReadyToRun compiled for win-x64.
        return ManagedVerdict(BUCKET_X64_R2R, "x64 ReadyToRun image (machine 0x8664 without ILONLY)")
    if info.il_only:
        return ManagedVerdict(BUCKET_OTHER)
    return ManagedVerdict(
        BUCKET_OTHER, f"native image for machine 0x{info.machine:04x} (not arm64)"
    )


# --------------------------------------------------------------------------- #
# ELF64
# --------------------------------------------------------------------------- #

ELF_MAGIC = b"\x7fELF"
# Alpine / musl-arm64: OHOS has no such soname, the loader only knows libc.so.
MUSL_LIBC = "libc.musl-aarch64.so.1"
LIBC = "libc.so"

_SHT_DYNAMIC = 6
_SHT_STRTAB = 3
_PT_LOAD = 1
_PT_DYNAMIC = 2

_DT_NEEDED = 1
_DT_SONAME = 14
_DT_RPATH = 15
_DT_RUNPATH = 29
_DT_STRTAB = 5
_DT_STRSZ = 10
_DT_NULL = 0

# Bionic has no liblttng-ust: only the (unused) LTTng trace provider links it.
SOFT_MISSING = ("liblttng-ust.so.0",)


@dataclass
class ElfDynamic:
    """What the dynamic section of one ELF64 shared object says."""

    needed: list[tuple[str, int]] = field(default_factory=list)  # (name, .dynstr offset)
    rpath: list[str] = field(default_factory=list)
    runpath: list[str] = field(default_factory=list)
    strtab_off: int = 0
    strtab_size: int = 0
    # strtab offset -> tags referencing it, so a rewrite can spot shared names.
    str_refs: dict[int, list[str]] = field(default_factory=dict)
    error: str = ""

    @property
    def needed_names(self) -> list[str]:
        return [n for n, _ in self.needed]


def _elf_header(data) -> tuple | None:
    if len(data) < 64 or bytes(data[:4]) != ELF_MAGIC:
        return None
    if data[4] != 2 or data[5] != 1:  # ELFCLASS64 + ELFDATA2LSB only
        return None
    e_phoff = struct.unpack_from("<Q", data, 0x20)[0]
    e_shoff = struct.unpack_from("<Q", data, 0x28)[0]
    e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHHHH", data, 0x36)
    return e_phoff, e_phentsize, e_phnum, e_shoff, e_shentsize, e_shnum, e_shstrndx


def _sections(data, hdr) -> list[dict]:
    _, _, _, shoff, shentsize, shnum, _ = hdr
    if not shoff or not shnum:
        return []
    sects = []
    for i in range(shnum):
        o = shoff + i * shentsize
        if o + 64 > len(data):
            break
        name, typ, flags, addr, off, size, link, info, align, entsize = struct.unpack_from(
            "<IIQQQQIIQQ", data, o)
        sects.append({"idx": i, "type": typ, "addr": addr, "off": off, "size": size, "link": link})
    return sects


def _segments(data, hdr) -> list[dict]:
    phoff, phentsize, phnum, _, _, _, _ = hdr
    if not phoff or not phnum:
        return []
    segs = []
    for i in range(phnum):
        o = phoff + i * phentsize
        if o + 56 > len(data):
            break
        p_type, _flags, off, vaddr, _paddr, filesz, _memsz, _align = struct.unpack_from(
            "<IIQQQQQQ", data, o)
        segs.append({"type": p_type, "off": off, "vaddr": vaddr, "filesz": filesz})
    return segs


def elf_dynamic(data) -> ElfDynamic | None:
    """Read DT_NEEDED/DT_RPATH, preferring section headers, falling back to
    PT_DYNAMIC (stripped `.so` files keep the dynamic segment)."""
    hdr = _elf_header(data)
    if hdr is None:
        return None
    info = ElfDynamic()
    sects = _sections(data, hdr)
    segs = _segments(data, hdr)

    dyn_off = dyn_size = 0
    strtab_off = strtab_size = 0
    for s in sects:
        if s["type"] == _SHT_DYNAMIC and s["size"]:
            dyn_off, dyn_size = s["off"], s["size"]
            if 0 <= s["link"] < len(sects):
                st = sects[s["link"]]
                if st["type"] == _SHT_STRTAB:
                    strtab_off, strtab_size = st["off"], st["size"]
            break
    if not dyn_off:
        for seg in segs:
            if seg["type"] == _PT_DYNAMIC and seg["filesz"]:
                dyn_off, dyn_size = seg["off"], seg["filesz"]
                break
    if not dyn_off:
        info.error = "no dynamic section"
        return info

    entries = []
    for o in range(dyn_off, min(dyn_off + dyn_size, len(data) - 15), 16):
        tag, val = struct.unpack_from("<QQ", data, o)
        if tag == _DT_NULL:
            break
        entries.append((tag, val))

    if not strtab_off:
        strtab_vaddr = next((v for t, v in entries if t == _DT_STRTAB), 0)
        strtab_size = next((v for t, v in entries if t == _DT_STRSZ), 0)
        for seg in segs:
            if seg["type"] == _PT_LOAD and seg["vaddr"] <= strtab_vaddr < seg["vaddr"] + seg["filesz"]:
                strtab_off = seg["off"] + (strtab_vaddr - seg["vaddr"])
                break
    if not strtab_off or not strtab_size:
        info.error = "no .dynstr"
        return info
    info.strtab_off, info.strtab_size = strtab_off, strtab_size
    strtab = bytes(data[strtab_off:strtab_off + strtab_size])

    def read_str(off: int) -> str:
        if off >= len(strtab):
            return ""
        end = strtab.find(b"\0", off)
        return strtab[off:end if end >= 0 else len(strtab)].decode("utf-8", "replace")

    names = {
        _DT_NEEDED: "NEEDED", _DT_SONAME: "SONAME", _DT_RPATH: "RPATH", _DT_RUNPATH: "RUNPATH",
    }
    for tag, val in entries:
        kind = names.get(tag)
        if kind is None:
            continue
        text = read_str(val)
        info.str_refs.setdefault(val, []).append(kind)
        if tag == _DT_NEEDED:
            info.needed.append((text, val))
        elif tag == _DT_RPATH:
            info.rpath.append(text)
        elif tag == _DT_RUNPATH:
            info.runpath.append(text)
    return info


def patch_needed(path: Path, old: str, new: str) -> int:
    """Rewrite DT_NEEDED strings `old` -> `new` in place inside `.dynstr`.

    `new` must not be longer than `old`; the remainder is NUL padded so the file
    size, section offsets and every other string stay exactly where they were.
    Returns how many DT_NEEDED entries got rewritten.
    """
    old_b, new_b = old.encode(), new.encode()
    if len(new_b) > len(old_b):
        raise ValueError(f"cannot grow DT_NEEDED {old!r} -> {new!r} in place")
    data = bytearray(Path(path).read_bytes())
    info = elf_dynamic(data)
    if info is None:
        raise ValueError(f"{path}: not an ELF64 little-endian shared object")
    if info.error:
        raise ValueError(f"{path}: {info.error}")
    offsets = sorted({off for name, off in info.needed if name == old})
    if not offsets:
        return 0
    for off in offsets:
        start = info.strtab_off + off
        if bytes(data[start:start + len(old_b)]) != old_b:
            raise ValueError(f"{path.name}: unexpected .dynstr bytes at {start}")
        shared = [t for t in info.str_refs.get(off, []) if t != "NEEDED"]
        if shared:
            raise ValueError(
                f"{path.name}: {old!r} is shared with {','.join(shared)}; refusing to rewrite")
        data[start:start + len(old_b)] = new_b + b"\0" * (len(old_b) - len(new_b))
    with Path(path).open("r+b") as f:
        f.seek(0)
        f.write(data)
    return len(offsets)


def patch_musl_libc(path: Path) -> int:
    """`libc.musl-aarch64.so.1` -> `libc.so` (what OHOS' linker knows)."""
    return patch_needed(path, MUSL_LIBC, LIBC)


def so_files(root: Path):
    """Every shared object in `root` (name contains `.so`, i.e. `.so`/`.so.6`)."""
    for f in sorted(Path(root).iterdir()):
        if f.is_file() and ".so" in f.name:
            yield f


def elf_gate(name: str, data: bytes) -> tuple[list[str], list[str]]:
    """(problems, notes) for one staged shared object."""
    problems: list[str] = []
    notes: list[str] = []
    info = elf_dynamic(data)
    if info is None:
        return [f"{name}: not an ELF64 shared object"], notes
    if info.error:
        return [f"{name}: unreadable dynamic section ({info.error})"], notes
    if MUSL_LIBC in info.needed_names:
        problems.append(f"{name}: DT_NEEDED {MUSL_LIBC} (OHOS only has {LIBC})")
    for tag, values in (("RPATH", info.rpath), ("RUNPATH", info.runpath)):
        for value in values:
            dirs = [d for d in value.split(":") if d]
            if all(d in ("$ORIGIN", "${ORIGIN}") for d in dirs):
                notes.append(f"{name}: {tag}={value} (self-relative, ignored by OHOS)")
            else:
                problems.append(f"{name}: {tag}={value} points outside the HAP")
    for lib in info.needed_names:
        if lib in SOFT_MISSING:
            notes.append(f"{name}: DT_NEEDED {lib} (absent on OHOS, never loaded)")
    return problems, notes


def elf_gate_file(path: Path) -> tuple[list[str], list[str]]:
    """`elf_gate` for a file on disk."""
    return elf_gate(Path(path).name, Path(path).read_bytes())


# --------------------------------------------------------------------------- #
# CLI self-check
# --------------------------------------------------------------------------- #

def _main(argv: list[str]) -> int:
    if len(argv) != 2:
        print("usage: _hslbin.py <dir>")
        return 2
    root = Path(argv[1])
    buckets: dict[str, int] = {}
    problems = 0
    for f in sorted(root.iterdir()):
        if not f.is_file():
            continue
        with f.open("rb") as fh:
            head = fh.read(4096)
        if head[:2] == b"MZ":
            info = pe_info(f.read_bytes())
            v = managed_verdict(info)
            buckets[v.bucket] = buckets.get(v.bucket, 0) + 1
            if not v.ok:
                problems += 1
                print(f"  !! {f.name}: {v.problem}")
        elif ".so" in f.name:
            bad, notes = elf_gate_file(f)
            problems += len(bad)
            for b in bad:
                print(f"  !! {b}")
            for n in notes:
                print(f"  -- {n}")
    print("  assemblies: " + ", ".join(f"{k}={v}" for k, v in sorted(buckets.items())))
    print(f"  {problems} problem(s)")
    return 0 if problems == 0 else 1


if __name__ == "__main__":
    sys.exit(_main(sys.argv))
