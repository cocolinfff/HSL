// HSL executable-memory strategy matrix.
//
// Every strategy a HarmonyOS app could use to run generated/loaded code is
// attempted in order and reported line by line. The point is to find a path that
// still works when the signing profile is a release profile on a phone, where
// anonymous writable-to-executable memory is refused with EINVAL.
//
// Nothing here is destructive: pages hold a tiny "mov w0,#42; ret" stub, files
// are only read, and every mapping is unmapped again.

#include <napi/native_api.h>

#include <cerrno>
#include <cstdint>
#include <cstring>
#include <string>

#include <dlfcn.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

extern "C" int OH_AbilityRuntime_ApplicationContextGetFilesDir(char *buf, int32_t cap, int32_t *written);

namespace {

constexpr uint32_t kStubCode[] = {0x52800540u, 0xd65f03c0u};  // mov w0, #42 ; ret
constexpr int kStubExpected = 42;

std::string g_report;

void line(const std::string &name, bool ok, int err = 0) {
    g_report += name + (ok ? " = OK\n" : " = FAIL errno=" + std::to_string(err) + "\n");
}

bool write_stub(void *page, size_t len) {
    if (len < sizeof(kStubCode)) {
        return false;
    }
    std::memcpy(page, kStubCode, sizeof(kStubCode));
    __builtin___clear_cache(reinterpret_cast<char *>(page),
                            reinterpret_cast<char *>(page) + sizeof(kStubCode));
    return true;
}

int call_stub(void *page) {
    using Stub = int (*)();
    return reinterpret_cast<Stub>(page)();
}

std::string dir_name(const std::string &path) {
    const size_t slash = path.rfind('/');
    return slash == std::string::npos ? std::string(".") : path.substr(0, slash);
}

bool files_dir(std::string *out) {
    char buf[512] = {0};
    int32_t written = 0;
    if (OH_AbilityRuntime_ApplicationContextGetFilesDir(buf, sizeof(buf), &written) != 0 || written <= 0) {
        return false;
    }
    *out = buf;
    return true;
}

bool copy_file(const std::string &from, const std::string &to) {
    int in = open(from.c_str(), O_RDONLY);
    if (in < 0) {
        return false;
    }
    int out_fd = open(to.c_str(), O_CREAT | O_WRONLY | O_TRUNC, 0644);
    if (out_fd < 0) {
        close(in);
        return false;
    }
    char buf[1 << 16];
    ssize_t got = 0;
    bool ok = true;
    while ((got = read(in, buf, sizeof(buf))) > 0) {
        if (write(out_fd, buf, static_cast<size_t>(got)) != got) {
            ok = false;
            break;
        }
    }
    close(in);
    close(out_fd);
    return ok;
}

int dlopen_value(const char *what, const std::string &path) {
    dlerror();
    void *handle = dlopen(path.c_str(), RTLD_NOW | RTLD_LOCAL);
    if (handle == nullptr) {
        const char *error = dlerror();
        line(std::string(what) + " (" + path + ")", false, 0);
        if (error != nullptr) {
            g_report += std::string("    -> ") + error + "\n";
        }
        return -1;
    }
    auto fn = reinterpret_cast<int (*)()>(dlsym(handle, "hsl_helper_value"));
    if (fn == nullptr) {
        line(std::string(what) + " dlsym", false, 0);
        dlclose(handle);
        return -1;
    }
    const int value = fn();
    line(std::string(what) + " -> " + std::to_string(value), value == kStubExpected);
    // Keep the handle: closing it is irrelevant for a diagnostic run and avoids
    // any chance of tearing down a library another test still points at.
    return value == kStubExpected ? 0 : -2;
}

// One "map writable, flip executable, then run it" attempt.
void anonymous_flip(const std::string &name, int initial, int final_prot, bool execute,
                    size_t page) {
    errno = 0;
    void *mem = mmap(nullptr, page, initial, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (mem == MAP_FAILED) {
        line(name, false, errno);
        return;
    }
    // Only touch the page when the initial protection lets us: writing to a
    // PROT_NONE mapping would SIGSEGV the whole app instead of reporting a result.
    const bool writable = (initial & PROT_WRITE) != 0;
    const bool stub_ok = writable ? write_stub(mem, page) : true;
    errno = 0;
    const int rc = mprotect(mem, page, final_prot);
    const int err = errno;
    if (!stub_ok || rc != 0) {
        line(name, false, stub_ok ? err : EINVAL);
        munmap(mem, page);
        return;
    }
    if (!execute || !writable) {
        line(name, true);
        munmap(mem, page);
        return;
    }
    const int value = call_stub(mem);
    line(name + " -> " + std::to_string(value), value == kStubExpected);
    munmap(mem, page);
}

void memfd_tests(size_t page) {
#ifdef __NR_memfd_create
    errno = 0;
    const int fd = static_cast<int>(syscall(__NR_memfd_create, "hslprobe", 0u));
    if (fd < 0) {
        line("memfd_create", false, errno);
        return;
    }
    if (ftruncate(fd, static_cast<off_t>(page)) != 0) {
        line("memfd_ftruncate", false, errno);
        close(fd);
        return;
    }
    {
        void *map = mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (map == MAP_FAILED) {
            line("memfd_rw_map", false, errno);
        } else {
            write_stub(map, page);
            errno = 0;
            const int rc = mprotect(map, page, PROT_READ | PROT_EXEC);
            line("memfd_rw_then_rx", rc == 0, errno);
            munmap(map, page);
        }
    }
    {
        // Executable permission requested at mmap() time instead of via mprotect.
        errno = 0;
        void *map = mmap(nullptr, page, PROT_READ | PROT_EXEC, MAP_SHARED, fd, 0);
        if (map == MAP_FAILED) {
            line("memfd_map_rx_direct", false, errno);
        } else {
            line("memfd_map_rx_direct", true);
            munmap(map, page);
        }
    }
    {
        // Replace a writable view with an executable one of the same memfd.
        void *rw = mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (rw == MAP_FAILED) {
            line("memfd_fixed_remap_rx", false, errno);
        } else {
            write_stub(rw, page);
            errno = 0;
            void *again = mmap(rw, page, PROT_READ | PROT_EXEC,
                               MAP_SHARED | MAP_FIXED, fd, 0);
            const int err = errno;
            line("memfd_fixed_remap_rx", again == rw, err);
            munmap(rw, page);
        }
    }
    {
        // Private copy of the memfd, then flip.
        void *map = mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
        if (map == MAP_FAILED) {
            line("memfd_private_rw_then_rx", false, errno);
        } else {
            errno = 0;
            const int rc = mprotect(map, page, PROT_READ | PROT_EXEC);
            line("memfd_private_rw_then_rx", rc == 0, errno);
            munmap(map, page);
        }
    }
    close(fd);
#else
    line("memfd_create", false, ENOSYS);
#endif
}

// Execute / map a shared object that shipped inside the HAP and is therefore
// covered by the HAP signature.
void hap_library_tests(const std::string &lib_dir, size_t page, const std::string &files) {
    const std::string helper_path = lib_dir + "/libhsl_helper.so";
    struct stat st {};
    if (stat(helper_path.c_str(), &st) != 0) {
        line("hap_helper_present", false, errno);
        return;
    }
    line("hap_helper_present", true);

    dlopen_value("dlopen_hap_soname", "libhsl_helper.so");
    dlopen_value("dlopen_hap_path", helper_path);

    const int fd = open(helper_path.c_str(), O_RDONLY);
    if (fd < 0) {
        line("hap_file_open", false, errno);
        return;
    }
    {
        errno = 0;
        void *map = mmap(nullptr, page, PROT_READ | PROT_EXEC, MAP_PRIVATE, fd, 0);
        line("hap_file_map_rx_direct", map != MAP_FAILED, errno);
        if (map != MAP_FAILED) {
            munmap(map, page);
        }
    }
    {
        errno = 0;
        void *map = mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
        if (map == MAP_FAILED) {
            line("hap_file_rw_then_rx", false, errno);
        } else {
            errno = 0;
            const int rc = mprotect(map, page, PROT_READ | PROT_EXEC);
            line("hap_file_rw_then_rx", rc == 0, errno);
            munmap(map, page);
        }
    }
    close(fd);

    // Same bytes, but copied into the app sandbox: the kernel no longer sees a
    // signed HAP member. This is the case the in-tree ELF loader exists for.
    if (files.empty()) {
        line("copied_lib_copy", false, ENOENT);
        return;
    }
    const std::string copy_dir = files + "/dl";
    mkdir(copy_dir.c_str(), 0755);
    const std::string copy_path = copy_dir + "/libhsl_helper.so";
    if (!copy_file(helper_path, copy_path)) {
        line("copied_lib_copy", false, errno);
        return;
    }
    line("copied_lib_copy", true);

    const int cfd = open(copy_path.c_str(), O_RDONLY);
    if (cfd >= 0) {
        errno = 0;
        void *map = mmap(nullptr, page, PROT_READ | PROT_EXEC, MAP_PRIVATE, cfd, 0);
        line("copied_file_map_rx_direct", map != MAP_FAILED, errno);
        if (map != MAP_FAILED) {
            munmap(map, page);
        }
        errno = 0;
        void *rw = mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_PRIVATE, cfd, 0);
        if (rw == MAP_FAILED) {
            line("copied_file_rw_then_rx", false, errno);
        } else {
            errno = 0;
            const int rc = mprotect(rw, page, PROT_READ | PROT_EXEC);
            line("copied_file_rw_then_rx", rc == 0, errno);
            munmap(rw, page);
        }
        close(cfd);
    }
    dlopen_value("dlopen_copied_lib", copy_path);
}

napi_value Run(napi_env env, napi_callback_info) {
    g_report.clear();

    const long page_size = sysconf(_SC_PAGESIZE);
    const size_t page = page_size > 0 ? static_cast<size_t>(page_size) : 4096;
    g_report += "pid=" + std::to_string(getpid()) + " page=" + std::to_string(page) + "\n";

    Dl_info self {};
    std::string lib_dir;
    if (dladdr(reinterpret_cast<void *>(&Run), &self) != 0 && self.dli_fname != nullptr) {
        lib_dir = dir_name(self.dli_fname);
    }

    std::string files;
    if (!files_dir(&files)) {
        files.clear();
    }

    // --- anonymous memory ---------------------------------------------------
    anonymous_flip("anon_rw_then_rx", PROT_READ | PROT_WRITE, PROT_READ | PROT_EXEC, false, page);
    anonymous_flip("anon_rw_then_rx_call", PROT_READ | PROT_WRITE, PROT_READ | PROT_EXEC, true, page);
    anonymous_flip("anon_rw_then_rwx", PROT_READ | PROT_WRITE,
                   PROT_READ | PROT_WRITE | PROT_EXEC, false, page);
    anonymous_flip("anon_none_then_rwx", PROT_NONE,
                   PROT_READ | PROT_WRITE | PROT_EXEC, false, page);
    {
        errno = 0;
        void *rwx = mmap(nullptr, page, PROT_READ | PROT_WRITE | PROT_EXEC,
                         MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        line("anon_mmap_rwx_direct", rwx != MAP_FAILED, errno);
        if (rwx != MAP_FAILED) {
            munmap(rwx, page);
        }
    }

    memfd_tests(page);

    if (!lib_dir.empty()) {
        hap_library_tests(lib_dir, page, files);
    } else {
        line("hap_library_tests", false, ENOENT);
    }

    // --- verdict ------------------------------------------------------------
    const bool anon_ok = g_report.find("anon_rw_then_rx_call -> 42 = OK") != std::string::npos;
    const bool hap_ok = g_report.find("dlopen_hap_soname -> 42 = OK") != std::string::npos;
    g_report += "\n";
    g_report += std::string("JIT_NEEDS_ANON_EXEC=") + (anon_ok ? "AVAILABLE" : "BLOCKED") + "\n";
    g_report += std::string("SHIPPED_LIB_FROM_HAP=") + (hap_ok ? "RUNS" : "UNAVAILABLE") + "\n";

    napi_value result = nullptr;
    napi_create_string_utf8(env, g_report.c_str(), g_report.size(), &result);
    return result;
}

napi_value Init(napi_env env, napi_value exports) {
    const napi_property_descriptor method = {
        "run", nullptr, Run, nullptr, nullptr, nullptr, napi_default, nullptr,
    };
    napi_define_properties(env, exports, 1, &method);
    return exports;
}

napi_module module = {
    1, 0, nullptr, Init, "hsl_exec_probe", nullptr, {},
};

} // namespace

extern "C" __attribute__((constructor)) void RegisterModule() {
    napi_module_register(&module);
}
