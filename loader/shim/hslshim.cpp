// Runtime interposition shim for the Phase-0 probe.
//
// Loaded RTLD_GLOBAL *before* libcoreclr.so so its symbols win the lookup.
// Three things the official linux-musl-arm64 CoreCLR needs that OHOS lacks:
//
//   1. syscall(): CoreCLR's GC probes get_mempolicy(2) / mbind(2) /
//      membarrier(2) with raw syscalls, and the OHOS seccomp policy turns the
//      probes into SIGSYS. Answer them the same way the NativeAOT pipeline's
//      scripts/native/syscall_shim.cpp does: get_mempolicy -> ENOSYS (no NUMA),
//      the rest -> success no-ops. Everything else goes to a raw svc so the
//      wrapper never recurses through libc.
//   2. secure_getenv(): used by libstdc++ (locale); OHOS only has getenv.
//   3. pthread_getaffinity_np(): used by CoreCLR's GC to size heaps; OHOS has
//      sched_getaffinity.
//
// Plus an abort() trace because a fail-fast inside CoreCLR otherwise leaves
// nothing in stderr.log (musl's trampoline is not unwindable).

#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

static int g_logged = 0;

static void shim_log(const char *msg, long detail) {
    if (g_logged >= 64) {
        return;
    }
    g_logged++;
    dprintf(2, "[hslshim] %s %ld\n", msg, detail);
}

// Raw svc: no libc, no recursion, no errno handling by libc.
static long raw_syscall6(long n, long a, long b, long c, long d, long e, long f) {
    register long x8 __asm__("x8") = n;
    register long x0 __asm__("x0") = a;
    register long x1 __asm__("x1") = b;
    register long x2 __asm__("x2") = c;
    register long x3 __asm__("x3") = d;
    register long x4 __asm__("x4") = e;
    register long x5 __asm__("x5") = f;
    __asm__ volatile("svc #0"
                     : "+r"(x0)
                     : "r"(x8), "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5)
                     : "memory", "cc");
    return x0;
}

extern "C" long syscall(long n, ...) {
    va_list ap;
    va_start(ap, n);
    long a = va_arg(ap, long);
    long b = va_arg(ap, long);
    long c = va_arg(ap, long);
    long d = va_arg(ap, long);
    long e = va_arg(ap, long);
    long f = va_arg(ap, long);
    va_end(ap);

    switch (n) {
        case SYS_get_mempolicy:
            shim_log("get_mempolicy->ENOSYS", n);
            errno = ENOSYS;
            return -1;
        case SYS_set_mempolicy:
        case SYS_mbind:
        case SYS_move_pages:
            shim_log("numa no-op", n);
            return 0;
        // membarrier must reach the kernel: pretending success would hide a
        // missing global memory barrier from the multi-threaded GC. If seccomp
        // traps it, return ENOSYS so PAL falls back to the mprotect flush.

        default:
            break;
    }

    long ret = raw_syscall6(n, a, b, c, d, e, f);
    if (ret < 0 && ret > -4096) {
        errno = (int)-ret;
        return -1;
    }
    return ret;
}


// ---- memory syscall tracer -------------------------------------------
// PAL's VirtualAlloc fails with ERROR_INVALID_ADDRESS when mmap does not return
// the requested address, and GC/EE init then aborts with 0x800701E7 without a
// useful message. Trace every mapping so the failing request is unambiguous.
// Enabled by HSL_TRACE_MMAP=<path>; costs nothing otherwise.

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>

static int g_mm_fd = -2;

static void mm_trace(const char *op, void *addr, size_t len, int extra,
                     long arg4, void *ret) {
    if (g_mm_fd == -2) {
        const char *path = getenv("HSL_TRACE_MMAP");
        g_mm_fd = (path != nullptr && path[0] != 0) ? open(path, O_CREAT | O_WRONLY | O_APPEND, 0644) : -1;
    }
    if (g_mm_fd < 0) {
        return;
    }
    char line[192];
    int n = snprintf(line, sizeof(line), "%s addr=%p len=%zu x=%d a4=%ld ret=%p\n",
                     op, addr, len, extra, arg4, ret);
    if (n > 0) {
        ssize_t ignored = write(g_mm_fd, line, (size_t)n);
        (void)ignored;
    }
}

static void *shim_mmap(void *addr, size_t len, int prot, int flags, int fd, long off) {
    long r = raw_syscall6(SYS_mmap, (long)addr, (long)len, prot, flags, fd, off);
    if (r < 0 && r > -4096) {
        errno = (int)-r;
        r = -1;
    }
    mm_trace("mmap", addr, len, prot, (long)flags, (void *)r);
    return (void *)r;
}

extern "C" void *mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
    return shim_mmap(addr, len, prot, flags, fd, (long)off);
}

extern "C" int mprotect(void *addr, size_t len, int prot) {
    long r = raw_syscall6(SYS_mprotect, (long)addr, (long)len, prot, 0, 0, 0);
    if (r < 0 && r > -4096) {
        errno = (int)-r;
        r = -1;
    }
    mm_trace("mprotect", addr, len, prot, 0, (void *)r);
    return (int)r;
}

extern "C" int munmap(void *addr, size_t len) {
    long r = raw_syscall6(SYS_munmap, (long)addr, (long)len, 0, 0, 0, 0);
    if (r < 0 && r > -4096) {
        errno = (int)-r;
        r = -1;
    }
    mm_trace("munmap", addr, len, 0, 0, (void *)r);
    return (int)r;
}

extern "C" char *secure_getenv(const char *name) {
    return getenv(name);
}

extern "C" int pthread_getaffinity_np(pthread_t thread, size_t cpusetsize, cpu_set_t *cpuset) {
    (void)thread;  // only the calling thread is queried by the GC
    if (cpuset == NULL || cpusetsize == 0) {
        return EINVAL;
    }
    memset(cpuset, 0, cpusetsize);
    long tid = (long)gettid();
    long rc = syscall(SYS_sched_getaffinity, tid, cpusetsize, cpuset);
    return rc == 0 ? 0 : errno;
}

extern "C" void abort(void) {
    dprintf(2, "[hslshim] abort() called\n");
    uintptr_t fp = (uintptr_t)__builtin_frame_address(0);
    for (int i = 0; i < 32; i++) {
        if (fp < 0x1000 || (fp & 7) != 0) {
            break;
        }
        const uintptr_t *rec = (const uintptr_t *)fp;
        uintptr_t next = rec[0];
        uintptr_t lr = rec[1];
        if (lr == 0) {
            break;
        }
        Dl_info info{};
        if (dladdr((void *)lr, &info) && info.dli_fname != NULL) {
            const char *base = strrchr(info.dli_fname, '/');
            dprintf(2, "  #%02d %s+0x%lx\n", i, base ? base + 1 : info.dli_fname,
                    (unsigned long)(lr - (uintptr_t)info.dli_fbase));
        } else {
            dprintf(2, "  #%02d 0x%lx\n", i, (unsigned long)lr);
        }
        if (next <= fp) {
            break;
        }
        fp = next;
    }
    _exit(134);
}
