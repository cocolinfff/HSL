// Minimal in-process syscall tracer.
//
// The prebuilt linux-musl CoreCLR fails coreclr_initialize with 0x800701E7
// (PAL "invalid address"), its own PAL ERROR() lines are compiled out of
// release builds, and CoreCLR's file logging config is debug-only. There is no
// strace on the device, so the probe traces its own child: ptrace is legal for
// a process to use on a child it forked, and the child only has to run the
// CoreCLR phase.
//
// Enable with HSL_TRACE_SYSCALL=<log path>. Only memory/thread relevant
// syscalls are logged, with arguments and return value.

#include <elf.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ptrace.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <unistd.h>

#if defined(__aarch64__)
struct arm64_regs {
    uint64_t regs[31];
    uint64_t sp;
    uint64_t pc;
    uint64_t pstate;
};
#endif

static const char *interesting(long nr) {
    switch (nr) {
        case 215: return "munmap";
        case 222: return "mmap";
        case 226: return "mprotect";
        case 233: return "madvise";
        case 235: return "mbind";
        case 236: return "get_mempolicy";
        case 237: return "set_mempolicy";
        case 239: return "migrate_pages";
        case 235 + 15: return "?";
        case 283: return "membarrier";
        case 167: return "prctl";
        case 279: return "memfd_create";
        case 220: return "clone";
        case 221: return "execve";
        case 270: return "process_vm_readv";
        case 56: return "openat";
        case 57: return "close";
        case 63: return "read";
        case 78: return "readlinkat";
        case 160: return "uname";
        case 123: return "sched_getaffinity";
        case 293: return "rseq";
        case 98: return "futex";
        case 90: return "chmod";
        case 88: return "utimensat";
        default: return nullptr;
    }
}

static long read_reg(pid_t pid, int index) {
#if defined(__aarch64__)
    struct arm64_regs r;
    struct iovec io = {&r, sizeof(r)};
    if (ptrace(PTRACE_GETREGSET, pid, (void *)NT_PRSTATUS, &io) != 0) {
        return -1;
    }
    return (long)r.regs[index];
#else
    return -1;
#endif
}

static void read_args(pid_t pid, long out[7]) {
#if defined(__aarch64__)
    struct arm64_regs r;
    struct iovec io = {&r, sizeof(r)};
    if (ptrace(PTRACE_GETREGSET, pid, (void *)NT_PRSTATUS, &io) != 0) {
        return;
    }
    for (int i = 0; i < 6; i++) {
        out[i] = (long)r.regs[i];  // x0..x5 = syscall arguments
    }
    out[6] = (long)r.regs[8];  // x8 = syscall number
#else
    (void)pid;
    (void)out;
#endif
}

// Runs `body` in a ptraced child and writes the filtered syscall trace to `log`.
// Returns the child's exit code, or -1 if tracing itself failed.
extern "C" int hsl_traced_run(const char *log, int (*body)(void *), void *arg) {
    FILE *out = fopen(log, "a");
    if (out == nullptr) {
        return body(arg);
    }
    fprintf(out, "\n===== syscall trace =====\n");
    fflush(out);

    pid_t pid = fork();
    if (pid < 0) {
        fclose(out);
        return body(arg);
    }
    if (pid == 0) {
        if (ptrace(PTRACE_TRACEME, 0, nullptr, nullptr) != 0) {
            _exit(200);
        }
        raise(SIGSTOP);
        int rc = body(arg);
        _exit(rc & 0xff);
    }

    int status = 0;
    if (waitpid(pid, &status, 0) < 0) {
        fclose(out);
        return -1;
    }
    if (!WIFSTOPPED(status)) {
        fclose(out);
        return -1;
    }
    if (ptrace(PTRACE_SETOPTIONS, pid, nullptr, (void *)PTRACE_O_TRACESYSGOOD) != 0) {
        fprintf(out, "SETOPTIONS failed errno=%d\n", errno);
        fflush(out);
        fclose(out);
        return -1;
    }

    long args[7] = {0};
    long entry_nr = -1;
    int in_syscall = 0;
    long lines = 0;
    int exit_code = -1;

    for (;;) {
        if (ptrace(PTRACE_SYSCALL, pid, nullptr, nullptr) != 0) {
            break;
        }
        if (waitpid(pid, &status, 0) < 0) {
            break;
        }
        if (WIFEXITED(status)) {
            exit_code = WEXITSTATUS(status);
            break;
        }
        if (WIFSIGNALED(status)) {
            fprintf(out, "child killed by signal %d\n", WTERMSIG(status));
            break;
        }
        if (!WIFSTOPPED(status)) {
            continue;
        }
        const int sig = WSTOPSIG(status);
        if (sig != (SIGTRAP | 0x80)) {
            // Deliver unexpected signal (e.g. SIGCHLD) back and keep going.
            if (ptrace(PTRACE_SYSCALL, pid, nullptr, (void *)(long)sig) != 0) {
                break;
            }
            continue;
        }
        if (!in_syscall) {
            entry_nr = read_reg(pid, 8);
            read_args(pid, args);
            in_syscall = 1;
            continue;
        }
        in_syscall = 0;
        const char *name = interesting(entry_nr);
        if (name != nullptr && lines < 40000) {
            long ret = read_reg(pid, 0);  // x0 holds the return value at exit
            fprintf(out, "%s a0=%lx a1=%lx a2=%lx a3=%lx a4=%lx a5=%lx ret=%lx%s\n", name,
                    (unsigned long)args[0], (unsigned long)args[1], (unsigned long)args[2],
                    (unsigned long)args[3], (unsigned long)args[4], (unsigned long)args[5],
                    (unsigned long)ret, ((long)ret < 0 && (long)ret > -4096) ? " (errno)" : "");
            lines++;
            if ((lines & 31) == 0) {
                fflush(out);
            }
        }
    }
    fprintf(out, "child exit=%d\n", exit_code);
    fflush(out);
    fclose(out);
    return exit_code;
}
