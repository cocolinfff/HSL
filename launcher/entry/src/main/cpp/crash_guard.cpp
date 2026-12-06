// Hsts1 host boot layer: evidence channels before anything can silently die.
//
// The Godot OpenHarmony template only wires XComponent -> godot_init(). A crash
// inside the engine or the NativeAOT payload then leaves nothing behind (the
// Dfx dump is root-only and unsymbolized). This layer adds, before godot_init:
//
//   1. stdout/stderr redirected to <filesDir>/stdout.log / stderr.log
//   2. a fatal-signal handler writing <filesDir>/crash.txt with si_code,
//      fault pc, registers, thread name and an .eh_frame backtrace, and
//      mirroring the headline + every resolved module offset to HiLog
//   3. a boot banner (paths, library addresses) in both hilog and stdout.log
//
// Addresses are resolved through hsl_elf_loader's dladdr, not the platform one:
// on HSL 3.0 the engine (libgodot.so), CoreCLR and FMOD are mapped by our own
// loader, so the system resolver has no name for them at all and every frame in
// the interesting region came out as `0x...` with no module.
//
// Previous evidence is rotated to *.prev on the next start, never deleted.
//
// <filesDir> is asked from the platform (OH_AbilityRuntime_...GetFilesDir),
// which the app sees as /data/storage/el2/base/files and hdc sees as
// /data/app/el2/100/base/<bundle>/files (see docs/DEVICE.md).

#include "crash_guard.h"

// hsl_dladdr / owns_address: the only resolver that knows about images mapped by
// the in-process ELF loader (see the header for why they are not dlopen()ed).
#include "hsl_elf_loader.h"

#include <dlfcn.h>
#include <fcntl.h>
#include <hilog/log.h>
#include <pthread.h>
#include <signal.h>
#include <sys/stat.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>
#include <unwind.h>

#include <cerrno>
#include <dirent.h>
#include <functional>
#include <string>
#include <cstdint>
#include <cstdlib>
#include <cstdio>
#include <cstring>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x3200
#define LOG_TAG "HstsHost"

// Declared by hand instead of including the header: it drags in ArkTS
// refcounted types that do not belong in a libentry translation unit.
extern "C" int OH_AbilityRuntime_ApplicationContextGetFilesDir(char *buf, int32_t cap, int32_t *written);

namespace {

char g_files_dir[512] = "/data/storage/el2/base/files";
char g_crash_path[560];
volatile sig_atomic_t g_in_handler = 0;

constexpr int kBacktraceMax = 48;

struct BtState {
    int fd;
    int count;
};

void append_raw(int fd, const char *s, size_t n) {
    ssize_t w = write(fd, s, n);
    (void)w;
}

void append_str(int fd, const char *s) {
    append_raw(fd, s, strlen(s));
}

// ---- address resolution ----------------------------------------------------
//
// The platform dladdr() walks the kernel link map, which only holds what the
// system linker loaded. Every image HSL 3.0 actually runs (libgodot.so,
// libcoreclr.so, libfmod.so, the managed assemblies' native deps) was mapped by
// hsl_elf_loader into anonymous memory, so the system resolver returns 0 for the
// faulting pc and ALL its frames - that is exactly the blind spot that made a
// SEGV_ACCERR inside godot_init unreportable.
//
// hsl_dladdr() consults the loader's own object table first and only then falls
// back to the platform resolver, so it is the correct entry point for both cases.
// Cost: it takes the loader's g_mutex, which hsl_elf_loader.cpp declares as a
// std::recursive_mutex. Re-entry from the faulting thread is therefore safe when
// the fault happens while that thread is inside the loader (init_array,
// relocation) - the usual shape of a loader bug. If the loader is mid-operation
// on ANOTHER thread, taking the lock here can stall the handler, so the raw
// pc/lr/addr are written to crash.txt and HiLog BEFORE any resolution and the
// re-raise at the end still lets the platform fault logger produce its own dump.
bool resolve_addr(const void *addr, Dl_info *info) {
    if (addr == nullptr || info == nullptr) {
        return false;
    }
    memset(info, 0, sizeof(*info));
    if (hsl_dladdr(addr, info) != 0 && info->dli_fname != nullptr) {
        return true;
    }
    memset(info, 0, sizeof(*info));
    return dladdr(addr, info) != 0 && info->dli_fname != nullptr;
}

// Module file name (last path component) and offset relative to the image base -
// the pair addr2line / llvm-symbolizer / IDA want.
const char *module_name(const Dl_info &info) {
    if (info.dli_fname == nullptr) {
        return "?";
    }
    const char *slash = strrchr(info.dli_fname, '/');
    return slash ? slash + 1 : info.dli_fname;
}

void format_in_module(char *out, size_t cap, const char *label, const void *addr) {
    Dl_info info{};
    if (!resolve_addr(addr, &info)) {
        snprintf(out, cap, "  %s in 0x%lx (no module)\n", label,
                 static_cast<unsigned long>(reinterpret_cast<uintptr_t>(addr)));
        return;
    }
    const uintptr_t base = reinterpret_cast<uintptr_t>(info.dli_fbase);
    const unsigned long off = static_cast<unsigned long>(
        reinterpret_cast<uintptr_t>(addr) - base);
    if (info.dli_sname != nullptr) {
        const unsigned long symoff = static_cast<unsigned long>(
            reinterpret_cast<uintptr_t>(info.dli_saddr) - base);
        snprintf(out, cap, "  %s in %s + 0x%lx (%s+0x%lx)\n", label, module_name(info), off,
                 info.dli_sname, symoff);
    } else {
        snprintf(out, cap, "  %s in %s + 0x%lx\n", label, module_name(info), off);
    }
}

// HiLog is the only channel that survives when the sandbox files are unreadable
// or the process is killed before the file is flushed; every resolved address
// therefore goes to both.
void log_crash_line(const char *s) {
    OH_LOG_ERROR(LOG_APP, "%{public}s", s);
}

void report_address(int fd, const char *label, const void *addr) {
    if (addr == nullptr) {
        return;
    }
    char line[600];
    format_in_module(line, sizeof(line), label, addr);
    append_str(fd, line);
    log_crash_line(line);
}

// _Unwind_Backtrace needs no malloc in practice on this toolchain: it walks
// .eh_frame and only touches dladdr via our callback. Do not call printf here.
_Unwind_Reason_Code bt_callback(struct _Unwind_Context *ctx, void *arg) {
    BtState *st = static_cast<BtState *>(arg);
    // IP is the return address for outer frames; fine for symbol lookup.
    uintptr_t ip = _Unwind_GetIP(ctx);
    if (ip == 0) {
        return _URC_NO_REASON;
    }
    Dl_info info{};
    char line[600];
    if (resolve_addr(reinterpret_cast<void *>(ip), &info) && info.dli_fname) {
        const char *base = strrchr(info.dli_fname, '/');
        base = base ? base + 1 : info.dli_fname;
        unsigned long off = static_cast<unsigned long>(ip) -
                            reinterpret_cast<unsigned long>(info.dli_fbase);
        if (info.dli_sname) {
            snprintf(line, sizeof(line), "  #%02d %s+0x%lx %s+0x%lx\n",
                     st->count, info.dli_sname,
                     static_cast<unsigned long>(reinterpret_cast<uintptr_t>(info.dli_saddr) -
                                                reinterpret_cast<uintptr_t>(info.dli_fbase)),
                     base, off);
        } else {
            snprintf(line, sizeof(line), "  #%02d %s+0x%lx\n", st->count, base, off);
        }
    } else {
        snprintf(line, sizeof(line), "  #%02d 0x%lx (no module)\n", st->count,
                 static_cast<unsigned long>(ip));
    }
    append_str(st->fd, line);
    st->count++;
    return st->count >= kBacktraceMax ? _URC_END_OF_STACK : _URC_NO_REASON;
}

void thread_name(char *out, size_t cap) {
    out[0] = '\0';
    pthread_getname_np(pthread_self(), out, cap);
    if (out[0] == '\0') {
        snprintf(out, cap, "tid=%ld", static_cast<long>(gettid()));
    }
}

// OHOS app sandbox seccomp traps a handful of Linux syscalls with SIGSYS.
// NativeAOT's GC probes NUMA topology during startup; get_mempolicy (236) is
// one of them and a trap here kills the process before any managed code runs.
// Emulating ENOSYS at the faulting instruction is the standard escape hatch:
// the caller's own fallback path then takes over. Only syscalls whose failure
// has a defined fallback are listed; anything else keeps the fatal report.
bool emulate_syscall(int nr) {
    switch (nr) {
    case 235: // mbind
    case 236: // get_mempolicy
    case 237: // set_mempolicy
    case 239: // move_pages
    case 283: // membarrier
    case 293: // rseq
        return true;
    default:
        return false;
    }
}

void log_emulated_syscall(int nr) {
    static int logged = 0;
    if (logged >= 128) {
        return;
    }
    logged++;
    char path[600];
    snprintf(path, sizeof(path), "%s/seccomp.log", g_files_dir);
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) {
        return;
    }
    char line[160];
    int n = snprintf(line, sizeof(line), "EMULATED ENOSYS syscall %d tid %ld thread %s",
                     nr, static_cast<long>(gettid()), "");
    append_raw(fd, line, n > 0 ? static_cast<size_t>(n) : 0);
    static const char nl = 10;
    append_raw(fd, &nl, 1);
    close(fd);
}

void fp_backtrace(int fd, const ucontext_t *uc) {
#if defined(__aarch64__)
    // musl has no CFI for its signal trampoline, so _Unwind_Backtrace stops at
    // the handler. Walk the interrupted frame-pointer chain instead. NativeAOT
    // keeps x29 as a frame pointer on arm64 (verified on device).
    //
    // Bounds are STACK-RELATIVE, never absolute: Mate 90 Pro uses a 39-bit VA
    // space where the stack lives around 0x5a..-0x7f.., so the old hardcoded
    // 0x7e0000000000..0x800000000000 window rejected every frame on that device
    // (and the matching report showed an empty chain).
    uintptr_t fp = uc->uc_mcontext.regs[29];
    const uintptr_t sp = uc->uc_mcontext.sp;
    const uintptr_t limit = sp + (16UL * 1024 * 1024);
    int logged = 0;
    append_str(fd, "  frame-pointer chain (lr of each frame):\n");
    for (int i = 0; i < 40; i++) {
        if (fp < sp || fp > limit || (fp & 7) != 0) {
            break;
        }
        const uintptr_t *rec = reinterpret_cast<const uintptr_t *>(fp);
        uintptr_t next = rec[0];
        uintptr_t lr = rec[1];
        if (lr != 0) {
            char line[600];
            Dl_info info{};
            if (resolve_addr(reinterpret_cast<void *>(lr), &info)) {
                const uintptr_t base = reinterpret_cast<uintptr_t>(info.dli_fbase);
                const unsigned long off = static_cast<unsigned long>(lr - base);
                if (info.dli_sname != nullptr) {
                    snprintf(line, sizeof(line), "  fp#%02d 0x%lx (%s+0x%lx %s)\n", i,
                             static_cast<unsigned long>(lr), module_name(info), off,
                             info.dli_sname);
                } else {
                    snprintf(line, sizeof(line), "  fp#%02d 0x%lx (%s+0x%lx)\n", i,
                             static_cast<unsigned long>(lr), module_name(info), off);
                }
            } else {
                snprintf(line, sizeof(line), "  fp#%02d 0x%lx (no module)\n", i,
                         static_cast<unsigned long>(lr));
            }
            append_str(fd, line);
            // HiLog carries the first 12 frames: that is enough to reach the
            // faulting function and stays far below hilog's per-line budget.
            if (logged < 12) {
                log_crash_line(line);
                logged++;
            }
        }
        if (next <= fp || next > limit || (next & 7) != 0) {
            break;
        }
        fp = next;
    }
#else
    (void)fd;
    (void)uc;
#endif
}

// ---- memory sampling -------------------------------------------------------
// /proc/<pid>/smaps_rollup is not readable by `hdc shell` on this build, so Pss and
// Private_Dirty have to be reported by the process itself. Off by default: it is
// a diagnostic, and a shipping launcher should not write a log every 2 s. Arm it
// with `hsl_memsample.on` in the user-data directory (or HSL_MEMSAMPLE=1).
void append_kv(int fd, const char *label, long value) {
    char line[64];
    int n = snprintf(line, sizeof(line), " %s=%ld", label, value);
    append_raw(fd, line, n > 0 ? static_cast<size_t>(n) : 0);
}

long grab_kb(const char *path, const char *key) {
    FILE *f = fopen(path, "re");
    if (f == nullptr) return -1;
    char line[256];
    long value = -1;
    const size_t klen = strlen(key);
    while (fgets(line, sizeof(line), f) != nullptr) {
        if (strncmp(line, key, klen) == 0) {
            value = strtol(line + klen, nullptr, 10);
            break;
        }
    }
    fclose(f);
    return value;
}

void *mem_sampler_main(void *) {
    char path[600];
    snprintf(path, sizeof(path), "%s/mem.log", g_files_dir);
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return nullptr;
    char head[128];
    int hn = snprintf(head, sizeof(head), "# pid=%ld interval_ms=2000 samples=60\n",
                      static_cast<long>(getpid()));
    append_raw(fd, head, hn > 0 ? static_cast<size_t>(hn) : 0);
    for (int i = 0; i < 60; i++) {
        char line[256];
        int n = snprintf(line, sizeof(line), "t=%d00ms", i * 2);
        append_raw(fd, line, n > 0 ? static_cast<size_t>(n) : 0);
        append_kv(fd, "VmRSS", grab_kb("/proc/self/status", "VmRSS:"));
        append_kv(fd, "VmSize", grab_kb("/proc/self/status", "VmSize:"));
        append_kv(fd, "VmSwap", grab_kb("/proc/self/status", "VmSwap:"));
        append_kv(fd, "Threads", grab_kb("/proc/self/status", "Threads:"));
        append_kv(fd, "Pss", grab_kb("/proc/self/smaps_rollup", "Pss:"));
        append_kv(fd, "PrivateDirty", grab_kb("/proc/self/smaps_rollup", "Private_Dirty:"));
        append_kv(fd, "PrivateClean", grab_kb("/proc/self/smaps_rollup", "Private_Clean:"));
        append_kv(fd, "SharedClean", grab_kb("/proc/self/smaps_rollup", "Shared_Clean:"));
        append_kv(fd, "SharedDirty", grab_kb("/proc/self/smaps_rollup", "Shared_Dirty:"));
        append_str(fd, "\n");
        usleep(2000 * 1000);
    }
    close(fd);
    return nullptr;
}

bool mem_sampler_wanted() {
    const char *on = getenv("HSL_MEMSAMPLE");
    if (on != nullptr && on[0] != 0 && strcmp(on, "0") != 0) {
        return true;
    }
    char path[600];
    const char *save = getenv("HSL_USER_DATA_DIR");
    if (save != nullptr && save[0] != 0) {
        snprintf(path, sizeof(path), "%s/hsl_memsample.on", save);
        if (access(path, F_OK) == 0) {
            return true;
        }
    }
    snprintf(path, sizeof(path), "%s/hsl_memsample.on", g_files_dir);
    return access(path, F_OK) == 0;
}

void start_mem_sampler() {
    if (!mem_sampler_wanted()) {
        return;
    }
    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&attr, 64 * 1024);
    if (pthread_create(&th, &attr, mem_sampler_main, nullptr) != 0) {
        OH_LOG_WARN(LOG_APP, "mem sampler thread failed");
    }
    pthread_attr_destroy(&attr);
}

void on_fatal_signal(int sig, siginfo_t *info, void *uctx) {
    if (g_in_handler) {
        signal(sig, SIG_DFL);
        raise(sig);
        return;
    }
    g_in_handler = 1;

    int fd = open(g_crash_path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) {
        fd = 2; // stderr fallback: still lands in stderr.log
    }

    char tn[64];
    thread_name(tn, sizeof(tn));

    char head[1024];
    int n = snprintf(head, sizeof(head),
                     "\n*** FATAL SIGNAL %d (si_code=%d) addr=%p tid=%ld thread=%s ***\n",
                     sig, info ? info->si_code : -1, info ? info->si_addr : nullptr,
                     static_cast<long>(gettid()), tn);
    append_raw(fd, head, n > 0 ? static_cast<size_t>(n) : 0);
    // The headline goes to HiLog as well: crash.txt lives in the app sandbox and
    // a launch that dies before the file is synced leaves the log as the only
    // record of what happened.
    char loghead[320];
    snprintf(loghead, sizeof(loghead), "*** FATAL SIGNAL %d (si_code=%d) addr=%p tid=%ld thread=%s ***",
             sig, info ? info->si_code : -1, info ? info->si_addr : nullptr,
             static_cast<long>(gettid()), tn);
    log_crash_line(loghead);

    if (sig == SIGSYS && info && emulate_syscall(info->si_syscall)) {
        log_emulated_syscall(info->si_syscall);
        if (uctx) {
            ucontext_t *uc = static_cast<ucontext_t *>(uctx);
            const int nr = info->si_syscall;
            if (nr == 236) { // get_mempolicy:这台设备是 UMA，报 node 0 / 默认策略
                int *mode = reinterpret_cast<int *>(uc->uc_mcontext.regs[0]);
                unsigned long *mask = reinterpret_cast<unsigned long *>(uc->uc_mcontext.regs[1]);
                unsigned long maxnode = uc->uc_mcontext.regs[2];
                unsigned long flags = uc->uc_mcontext.regs[4];
                if (mode != nullptr) {
                    *mode = 0;
                }
                // MPOL_F_NODE (2) means "return the node of addr" -> mode = 0
                if (mask != nullptr && maxnode > 0 && (flags & 2) == 0) {
                    *mask = 1;
                }
            }
            // Report success and resume after svc #0. Returning -ENOSYS made the
            // NativeAOT GC fail-fast (SIGABRT) right afterwards.
            uc->uc_mcontext.regs[0] = 0;
            uc->uc_mcontext.pc = reinterpret_cast<unsigned long>(info->si_call_addr) + 4;
        }
        g_in_handler = 0;
        return;
    }

    if (sig == SIGSYS && info) {
        // seccomp trap: the kernel tells us exactly which syscall was refused.
        char sys[256];
        int sn = snprintf(sys, sizeof(sys),
                          "  SIGSYS: si_syscall=%d si_arch=%d si_call_addr=%p\n",
                          info->si_syscall, info->si_arch, info->si_call_addr);
        append_raw(fd, sys, sn > 0 ? static_cast<size_t>(sn) : 0);
    }

    if (uctx) {
        const ucontext_t *uc = static_cast<const ucontext_t *>(uctx);
        char regs[2048];
        int rn = 0;
#if defined(__aarch64__)
        rn = snprintf(regs, sizeof(regs),
                      "  pc=0x%lx lr=0x%lx sp=0x%lx pstate=0x%lx tp=0x%lx\n",
                      static_cast<unsigned long>(uc->uc_mcontext.pc),
                      static_cast<unsigned long>(uc->uc_mcontext.regs[30]),
                      static_cast<unsigned long>(uc->uc_mcontext.sp),
                      static_cast<unsigned long>(uc->uc_mcontext.pstate),
                      static_cast<unsigned long>(reinterpret_cast<uintptr_t>(__builtin_thread_pointer())));
        for (int i = 0; i < 29 && rn < (int)sizeof(regs) - 32; i++) {
            rn += snprintf(regs + rn, sizeof(regs) - rn, "  x%d=0x%lx\n", i,
                           static_cast<unsigned long>(uc->uc_mcontext.regs[i]));
        }
#else
        rn = snprintf(regs, sizeof(regs), "  (no register dump for this arch)\n");
#endif
        append_raw(fd, regs, rn > 0 ? static_cast<size_t>(rn) : 0);

        // pc AND lr, each as <soname> + 0x<offset> (<sym>): the lr is what names
        // the CALLER when the fault lands in a leaf that no .eh_frame row covers
        // (a hand-written assembly stub, a JIT'd method, a corrupted chain).
        report_address(fd, "pc", reinterpret_cast<const void *>(uc->uc_mcontext.pc));
        report_address(fd, "lr", reinterpret_cast<const void *>(uc->uc_mcontext.regs[30]));
        if (info != nullptr && info->si_addr != nullptr) {
            report_address(fd, "addr", info->si_addr);
        }

        BtState st{fd, 0};
        append_str(fd, "  backtrace (eh_frame, resolve against the loader's images):\n");
        _Unwind_Backtrace(bt_callback, &st);
        fp_backtrace(fd, static_cast<const ucontext_t *>(uctx));
    }

    append_str(fd, "*** end of report ***\n");
    log_crash_line("*** end of crash report (see crash.txt for the full dump) ***");
    if (fd != 2) {
        close(fd);
    }

    // Re-raise so the platform fault logger still produces its own dump.
    signal(sig, SIG_DFL);
    raise(sig);
}

void rotate(const char *name) {
    char cur[600], prev[600];
    snprintf(cur, sizeof(cur), "%s/%s", g_files_dir, name);
    snprintf(prev, sizeof(prev), "%s/%s.prev", g_files_dir, name);
    if (access(cur, F_OK) == 0) {
        unlink(prev);
        rename(cur, prev);
    }
}

void redirect_fd(const char *name, int target) {
    char path[600];
    snprintf(path, sizeof(path), "%s/%s", g_files_dir, name);
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) {
        OH_LOG_WARN(LOG_APP, "open %{public}s failed: %{public}d", path, errno);
        return;
    }
    if (dup2(fd, target) < 0) {
        OH_LOG_WARN(LOG_APP, "dup2 %{public}s -> %{public}d failed", path, target);
        close(fd);
        return;
    }
    if (fd != target) {
        close(fd);
    }
}

} // namespace

// --------------------------------------------------------------- game settings
//
// The game's dev console is gated by `full_console` in settings.save (the
// desktop recipe is to add that key by hand while the game is closed). On
// OpenHarmony the file lives inside the sandbox, and by the time Godot autoloads
// run the game has already read it -- so the flag has to be in place before
// godot_init(). This runs from hsts_host_boot() and edits the file textually:
// re-serialising it (godot's JSON.stringify) makes the game treat it as corrupt
// and rename it to *.UNR.corrupt, so the original bytes must be preserved.
// The flag also makes the game switch its save root from `default/` to
// `modded/` (per the official docs), so both roots are patched: whichever one
// the current profile lives in gets the key.
bool patch_settings_file(const std::string &path)
{
    FILE *f = fopen(path.c_str(), "rb");
    if (!f) {
        return false;
    }
    std::string text;
    char buf[4096];
    size_t n = 0;
    while ((n = fread(buf, 1, sizeof(buf), f)) > 0) {
        text.append(buf, n);
    }
    fclose(f);

    if (text.find("\"full_console\"") != std::string::npos) {
        return false;
    }
    const size_t brace = text.find('{');
    if (brace == std::string::npos) {
        OH_LOG_WARN(LOG_APP, "dev console: %{public}s has no object", path.c_str());
        return false;
    }

    text.insert(brace + 1, "\n  \"full_console\": true,");

    // Atomic replace: the game may rewrite settings.save while we patch, and a
    // half-written file would be treated as corrupt.
    const std::string tmp = path + ".hsl-tmp";
    FILE *w = fopen(tmp.c_str(), "wb");
    if (!w) {
        return false;
    }
    const bool ok = fwrite(text.data(), 1, text.size(), w) == text.size();
    fclose(w);
    if (!ok || rename(tmp.c_str(), path.c_str()) != 0) {
        unlink(tmp.c_str());
        return false;
    }
    OH_LOG_INFO(LOG_APP, "dev console enabled in %{public}s", path.c_str());
    return true;
}

void enable_dev_console(bool verbose)
{
    // Every save root, whatever its shape: `default/<n>/`, `modded/<n>/`, and
    // once Steam is available `steam/<steamid>/profile1/`. Enabling Steam moved
    // the live settings file out of `default/`, and a fixed list of roots
    // silently stopped patching the one the game actually reads.
    int patched = 0;
    std::function<void(const std::string &, int)> walk = [&](const std::string &dir, int depth) {
        if (depth > 3) {
            return;
        }
        DIR *d = opendir(dir.c_str());
        if (!d) {
            return;
        }
        while (dirent *ent = readdir(d)) {
            if (ent->d_name[0] == '.') {
                continue;
            }
            const std::string path = dir + "/" + ent->d_name;
            struct stat st {};
            if (stat(path.c_str(), &st) != 0) {
                continue;
            }
            if (S_ISDIR(st.st_mode)) {
                walk(path, depth + 1);
            } else if (ent->d_name == std::string("settings.save")) {
                if (patch_settings_file(path)) {
                    patched++;
                }
            }
        }
        closedir(d);
    };

    // Only the save roots; g_files_dir also holds gigabytes of game data.
    walk(std::string(g_files_dir) + "/default", 0);
    walk(std::string(g_files_dir) + "/modded", 0);
    walk(std::string(g_files_dir) + "/steam", 0);
    if (verbose || patched > 0) {
        OH_LOG_INFO(LOG_APP, "dev console: %{public}d settings file(s) patched", patched);
    }
}

// Steam acquisition can create `steam/<id>/profile1/settings.save` after boot
// and the game then reloads settings from it, dropping full_console. Keep
// re-applying it in the background; the file is tiny and the walk is shallow.
void *console_keeper(void *)
{
    for (;;) {
        sleep(1);
        enable_dev_console(false);
    }
    return nullptr;
}

void start_console_keeper()
{
    pthread_t tid;
    if (pthread_create(&tid, nullptr, console_keeper, nullptr) == 0) {
        pthread_detach(tid);
    }
}

// --------------------------------------------------------------- LAN multiplayer
//
// The game's LAN join path builds an ENet client to a hardcoded 127.0.0.1:33771.
// LanMultiplayerPatches.cs reads HSTS_MP_HOST from the environment instead, and
// this exports it from <filesDir>/mp_host.txt so the address can be changed on
// the device (hdc file send) without rebuilding anything.
#ifndef HSTS_DEFAULT_MP_HOST
// Baked in by scripts/patch_host.py from HSTS_MP_HOST at HAP build time, so a
// dev build works on the first launch without any file staging.
#define HSTS_DEFAULT_MP_HOST ""
#endif

void export_lan_host()
{
    // <filesDir>/mp_host.txt is the final location; /data/local/tmp/hsts_mp.txt
    // is a development fallback because hdc cannot write into the app sandbox
    // from the shell user (the app can read /data/local/tmp).
    std::string path = std::string(g_files_dir) + "/mp_host.txt";
    FILE *f = fopen(path.c_str(), "rb");
    if (!f) {
        path = "/data/local/tmp/hsts_mp.txt";
        f = fopen(path.c_str(), "rb");
    }
    if (!f && HSTS_DEFAULT_MP_HOST[0] != '\0') {
        setenv("HSTS_MP_HOST", HSTS_DEFAULT_MP_HOST, 1);
        OH_LOG_INFO(LOG_APP, "lan multiplayer host=%{public}s (baked in)", HSTS_DEFAULT_MP_HOST);
        return;
    }
    if (!f) {
        return;
    }
    char buf[128] = {0};
    const size_t n = fread(buf, 1, sizeof(buf) - 1, f);
    fclose(f);
    std::string value(buf, n);
    while (!value.empty() && (value.back() == '\n' || value.back() == '\r' ||
                              value.back() == ' ' || value.back() == '\t')) {
        value.pop_back();
    }
    const size_t first = value.find_first_not_of(" \t");
    if (first == std::string::npos) {
        return;
    }
    value = value.substr(first);
    if (value.empty()) {
        return;
    }
    setenv("HSTS_MP_HOST", value.c_str(), 1);
    OH_LOG_INFO(LOG_APP, "lan multiplayer host=%{public}s (from %{public}s)",
                value.c_str(), path.c_str());
}

extern "C" void hsts_host_boot() {
    // The OHOS app sandbox rejects the 256 GB virtual-address reservation the
    // region GC makes by default (max(256 GB, 2*physical_mem)); mmap returns
    // ENOMEM and GC init fails with E_OUTOFMEMORY before managed code runs.
    // RhConfig parses these as HEX WITHOUT a 0x prefix. 4 GiB is plenty for
    // StS2 and keeps the reservation inside the sandbox limit.
    setenv("DOTNET_GCHeapHardLimit", "100000000", 1);
    setenv("DOTNET_GCRegionRange", "100000000", 1);

    int32_t written = 0;
    if (OH_AbilityRuntime_ApplicationContextGetFilesDir(g_files_dir, sizeof(g_files_dir),
                                                        &written) != 0 ||
        written <= 0) {
        OH_LOG_WARN(LOG_APP, "filesDir query failed, falling back to %{public}s", g_files_dir);
    }
    snprintf(g_crash_path, sizeof(g_crash_path), "%s/crash.txt", g_files_dir);

    // Managed code cannot discover the sandbox on its own, and the Steam shim
    // wants somewhere durable to explain itself.
    setenv("HSTS_FILES_DIR", g_files_dir, 1);

    // Settings are read by the game before any autoload runs (see enable_dev_console).
    enable_dev_console(true);
    start_console_keeper();
    export_lan_host();

    // Keep the previous run's evidence before truncating anything.
    rotate("crash.txt");
    redirect_fd("stdout.log", 1);
    redirect_fd("stderr.log", 2);

    // Alternate stack so a stack overflow still gets a report.
    static char alt_stack[64 * 1024];
    stack_t ss{};
    ss.ss_sp = alt_stack;
    ss.ss_size = sizeof(alt_stack);
    sigaltstack(&ss, nullptr);

    struct sigaction sa{};
    sa.sa_sigaction = on_fatal_signal;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_RESTART;
    sigemptyset(&sa.sa_mask);
    static const int kFatalSignals[] = {SIGSEGV, SIGBUS, SIGILL, SIGFPE,
                                        SIGABRT, SIGSYS, SIGTRAP};
    for (size_t i = 0; i < sizeof(kFatalSignals) / sizeof(kFatalSignals[0]); i++) {
        int sig = kFatalSignals[i];
        if (sigaction(sig, &sa, nullptr) != 0) {
            OH_LOG_WARN(LOG_APP, "sigaction(%{public}d) failed", sig);
        }
    }

    Dl_info self{};
    dladdr(reinterpret_cast<void *>(&hsts_host_boot), &self);
    start_mem_sampler();
    OH_LOG_INFO(LOG_APP, "host boot: filesDir=%{public}s", g_files_dir);
    OH_LOG_INFO(LOG_APP, "host boot: libentry=%{public}s", self.dli_fname ? self.dli_fname : "?");
    OH_LOG_INFO(LOG_APP, "host boot: DOTNET_GCHeapHardLimit=100000000 (4 GiB, hex)");

    char banner[768];
    time_t now = time(nullptr);
    struct tm tmv{};
    localtime_r(&now, &tmv);
    char stamp[32];
    strftime(stamp, sizeof(stamp), "%Y-%m-%d %H:%M:%S", &tmv);
    snprintf(banner, sizeof(banner),
             "\n=== Hsts1 host boot %s (pid %ld) ===\n  filesDir=%s\n  crash.txt=%s\n  libentry=%s\n",
             stamp, static_cast<long>(getpid()), g_files_dir, g_crash_path,
             self.dli_fname ? self.dli_fname : "?");
    append_str(1, banner);
    append_str(2, banner);

    // Verify the log files really exist where hdc will pull them from.
    static const char *kEvidence[] = {"stdout.log", "stderr.log"};
    for (size_t i = 0; i < sizeof(kEvidence) / sizeof(kEvidence[0]); i++) {
        const char *name = kEvidence[i];
        char p[600];
        snprintf(p, sizeof(p), "%s/%s", g_files_dir, name);
        struct stat st{};
        OH_LOG_INFO(LOG_APP, "host boot: %{public}s %{public}s (%{public}lld bytes)", p,
                    stat(p, &st) == 0 ? "ok" : "MISSING",
                    stat(p, &st) == 0 ? static_cast<long long>(st.st_size) : 0LL);
    }

    // The official FMOD OpenHarmony build NEEDs libohaudio.so, which only
    // exists in the system ndk directory that app namespaces do not inherit.
    // Loading it by path before Godot initialises GDExtensions makes the
    // NEEDED lookup resolve when libGodotFmod*.so is dlopen()ed later.
    //
    // Soname first: on HarmonyOS 6.x the system libs ARE in the default
    // namespace, so `libohaudio.so` resolves cleanly, whereas the absolute ndk
    // path trips the MUSL-LDSO "namespace" warning for a library the app is
    // perfectly allowed to use. The path stays as the fallback for builds where
    // the namespace really does not export it.
    void *ohaudio = dlopen("libohaudio.so", RTLD_NOW | RTLD_GLOBAL);
    if (ohaudio != nullptr) {
        OH_LOG_INFO(LOG_APP, "host boot: libohaudio %{public}s", "ok (soname)");
    } else {
        ohaudio = dlopen("/system/lib64/ndk/libohaudio.so", RTLD_NOW | RTLD_GLOBAL);
        OH_LOG_INFO(LOG_APP, "host boot: libohaudio %{public}s (soname lookup failed, used ndk path)",
                    ohaudio ? "ok" : dlerror());
    }
}
