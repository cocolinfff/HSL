// Stand-in for `libc.musl-aarch64.so.1`, the SONAME the linux-musl CoreCLR build
// links against. OHOS has no musl, so the real symbols come from the system
// libc through the global namespace -- but CoreCLR's own relocations are
// resolved against *this* DSO first (local scope wins). That makes it the one
// place where the memory-mapping path can be observed and corrected without
// patching libcoreclr.
//
// Why: PAL's VirtualAlloc() calls mmap() with an address hint (GC region
// reservation) and then treats "kernel returned a different address" as
// ERROR_INVALID_ADDRESS. On OHOS that aborts coreclr_initialize with
// 0x800701E7. Here we retry the request with MAP_FIXED_NOREPLACE so the hint is
// honoured when the range is free, which is exactly what PAL expects; otherwise
// the original mapping is returned untouched.
//
// Set HSL_TRACE_MMAP=<path> to log every call.

#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifndef MAP_FIXED
#define MAP_FIXED 0x10
#endif
#ifndef MAP_FIXED_NOREPLACE
#define MAP_FIXED_NOREPLACE 0x100000
#endif
#ifndef SYS_mmap
#define SYS_mmap 222
#endif
#ifndef SYS_munmap
#define SYS_munmap 215
#endif
#ifndef SYS_mprotect
#define SYS_mprotect 226
#endif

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

// Kernel convention: negative in [-4095, -1] is -errno.
static long syscall_ret(long r) {
    if (r < 0 && r > -4096) {
        errno = (int)-r;
        return -1;
    }
    return r;
}

static int g_fd = -2;

static void trace(const char *op, void *addr, size_t len, int a3, long a4, void *ret) {
    if (g_fd == -2) {
        const char *p = getenv("HSL_TRACE_MMAP");
        g_fd = (p != nullptr && p[0] != 0) ? open(p, O_CREAT | O_WRONLY | O_APPEND, 0644) : -1;
    }
    if (g_fd < 0) {
        return;
    }
    char line[192];
    int n = snprintf(line, sizeof(line), "%s addr=%p len=%zu a3=%d a4=%ld ret=%p errno=%d\n",
                     op, addr, len, a3, a4, ret, errno);
    if (n > 0) {
        ssize_t ignored = write(g_fd, line, (size_t)n);
        (void)ignored;
    }
}

static void *map_once(void *addr, size_t len, int prot, int flags, int fd, long off) {
    return (void *)syscall_ret(raw_syscall6(SYS_mmap, (long)addr, (long)len, prot, flags, fd, off));
}

extern "C" void *mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
    void *r = map_once(addr, len, prot, flags, fd, (long)off);
    int saved = errno;

    // PAL asked for a specific address: try to place the mapping there instead
    // of letting the generic allocator pick. MAP_FIXED_NOREPLACE refuses to
    // clobber an existing mapping, so this cannot damage the process.
    if (addr != nullptr && !(flags & (MAP_FIXED | MAP_FIXED_NOREPLACE)) && r != (void *)-1 && r != addr) {
        void *exact = map_once(addr, len, prot, flags | MAP_FIXED_NOREPLACE, fd, (long)off);
        if (exact == addr) {
            (void)syscall_ret(raw_syscall6(SYS_munmap, (long)r, (long)len, 0, 0, 0, 0));
            trace("mmap-fixed", addr, len, prot, (long)flags, exact);
            errno = 0;
            return exact;
        }
    }

    trace("mmap", addr, len, prot, (long)flags, r);
    errno = saved;
    return r;
}

extern "C" int mprotect(void *addr, size_t len, int prot) {
    long r = syscall_ret(raw_syscall6(SYS_mprotect, (long)addr, (long)len, prot, 0, 0, 0));
    trace("mprotect", addr, len, prot, 0, (void *)r);
    return (int)r;
}

extern "C" int munmap(void *addr, size_t len) {
    long r = syscall_ret(raw_syscall6(SYS_munmap, (long)addr, (long)len, 0, 0, 0, 0));
    trace("munmap", addr, len, 0, 0, (void *)r);
    return (int)r;
}
