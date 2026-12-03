#!/usr/bin/env python3
"""HSL runtime-host hooks for the OpenHarmony engine build.

These are the patches the standalone runtime HAPs (AOT + CoreCLR) depend on. They
are *not* part of the upstream OpenHarmony port, and they are what makes the
engine loadable from a runtime pack:

  * `HSL_CL_ARGS_FILE`   the runtime app cannot rewrite the HAP's `_cl_` rawfile,
                         so the host writes the command line to a file instead.
  * 8 MB `HSL_GameThread` ArkUI's `OS_VSyncThread` stack is far too small: CoreCLR
                         performs a large dynamic alloca while bringing the runtime
                         up (SIGSEGV `si_code=2`, `addr == sp`, `libcoreclr+0x63077c`
                         right after an aligned `sp -= size` + probe byte) as soon
                         as FMOD/Spine are live. Running the loop on our own thread
                         keeps `Main::setup2`, Vulkan, GDExtensions, CoreCLR and
                         `main_loop_iterate` on one 8 MB stack.
  * `HSL_USER_DATA_DIR`  keep saves/settings inside the instance directory so the
                         AOT and CoreCLR apps share one profile.
  * `HSL_EXEC_PATH`      exported OHOS builds have no real executable; the game
                         derives its mods directory from it.
  * `HSL_MANAGED_DIR`    managed payload lives outside the HAP (runtime pack).
  * `HSL_DOTNET_LIBS`    hostfxr/coreclr natives must be in the HAP libs dir;
                         OHOS' linker namespaces refuse dlopen() on app data dirs.
  * `HSL_FORCE_DOTNET`   exported feature lists carry "C#" but not "dotnet".
  * `[hsldbg]` gating    the per-frame step log is behind HSL_DEBUG=1.

Idempotent: every patch skips when its marker is already present, and asserts
its anchor occurs exactly once. Run via `scripts/patch_engine.py`.
"""
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parent.parent.parent
ENGINE = Path(__import__("os").environ.get("HSL_ENGINE_SRC", ROOT / "build" / "engine-src"))

changes: list[str] = []


def patch(rel: str, old: str, new: str, label: str, count: int = 1, marker: str = "") -> None:
    p = ENGINE / rel
    if not p.is_file():
        sys.exit(f"!! {p} missing")
    s = p.read_text(encoding="utf-8", errors="surrogateescape")
    look = marker or new
    if look in s:
        print(f"  ==   {label}: already applied, skip")
        return
    n = s.count(old)
    if n != count:
        sys.exit(f"!! {rel}: anchor for [{label}] found {n}x, expected {count}")
    p.write_text(s.replace(old, new, count), encoding="utf-8", errors="surrogateescape")
    changes.append(label)
    print(f"  ++   {label}")


# --------------------------------------------------------------------------- #
# A. os_openharmony: user data dir + executable path come from the host
# --------------------------------------------------------------------------- #

patch("platform/openharmony/os_openharmory.cpp",
      "String OS_OpenHarmony::get_user_data_dir(const String &p_user_dir) const {\n"
      "\treturn OS_OpenHarmony::USER_DATA_DIR;\n"
      "}",
      "String OS_OpenHarmony::get_user_data_dir(const String &p_user_dir) const {\n"
      "\t// HSL: keep saves/config inside the instance directory so switching between\n"
      "\t// runtime apps (AOT / CoreCLR) shares the same profile.\n"
      "\tconst String hsl_dir = OS::get_singleton()->get_environment(\"HSL_USER_DATA_DIR\");\n"
      "\tif (!hsl_dir.is_empty()) {\n"
      "\t\treturn hsl_dir;\n"
      "\t}\n"
      "\treturn OS_OpenHarmony::USER_DATA_DIR;\n"
      "}",
      "A1 get_user_data_dir <- HSL_USER_DATA_DIR")

patch("platform/openharmony/os_openharmory.cpp",
      "String OS_OpenHarmony::get_executable_path() const {\n"
      "\treturn OS_OpenHarmony::EXEC_PATH;\n"
      "}",
      "String OS_OpenHarmony::get_executable_path() const {\n"
      "\t// HSL: exported builds have no real executable, so the engine reports a stub\n"
      "\t// path inside the (read-only) HAP. The C# game derives its mods directory\n"
      "\t// from this, so let the host point it at the instance directory instead.\n"
      "\tconst char *hsl_exec = getenv(\"HSL_EXEC_PATH\");\n"
      "\tif (hsl_exec != nullptr && hsl_exec[0] != '\\0') {\n"
      "\t\treturn String::utf8(hsl_exec);\n"
      "\t}\n"
      "\treturn OS_OpenHarmony::EXEC_PATH;\n"
      "}",
      "A2 get_executable_path <- HSL_EXEC_PATH")

# --------------------------------------------------------------------------- #
# B. modules/mono: runtime-pack locations
# --------------------------------------------------------------------------- #

patch("modules/mono/godotsharp_dirs.cpp",
      "String get_api_assemblies_dir() {\n"
      "\treturn _GodotSharpDirs::get_singleton().api_assemblies_dir;\n"
      "}",
      "String get_api_assemblies_dir() {\n"
      "\t// HSL: runtime-pack builds keep the managed payload outside the HAP.\n"
      "\tconst String hsl_managed = OS::get_singleton()->get_environment(\"HSL_MANAGED_DIR\");\n"
      "\tif (!hsl_managed.is_empty() && DirAccess::dir_exists_absolute(hsl_managed)) {\n"
      "\t\treturn hsl_managed;\n"
      "\t}\n"
      "\treturn _GodotSharpDirs::get_singleton().api_assemblies_dir;\n"
      "}",
      "B1 get_api_assemblies_dir <- HSL_MANAGED_DIR")

patch("modules/mono/mono_gd/gd_mono.cpp",
      "String find_hostfxr() {\n"
      "#ifdef TOOLS_ENABLED",
      "String find_hostfxr() {\n"
      "#if !defined(TOOLS_ENABLED) && defined(OPENHARMONY_ENABLED)\n"
      "\t// HSL: OHOS' linker namespaces refuse dlopen() from the app data directory,\n"
      "\t// so the .NET natives must live in the HAP libs directory. The host exports\n"
      "\t// its path; managed assemblies still come from HSL_MANAGED_DIR.\n"
      "\tconst String hsl_libs = OS::get_singleton()->get_environment(\"HSL_DOTNET_LIBS\");\n"
      "\tif (!hsl_libs.is_empty()) {\n"
      "\t\tconst String hsl_fxr = hsl_libs.path_join(\"libhostfxr.so\");\n"
      "\t\tif (FileAccess::exists(hsl_fxr)) {\n"
      "\t\t\treturn hsl_fxr;\n"
      "\t\t}\n"
      "\t}\n"
      "#endif\n"
      "#ifdef TOOLS_ENABLED",
      "B2 find_hostfxr <- HSL_DOTNET_LIBS")

patch("modules/mono/mono_gd/gd_mono.cpp",
      "\treturn OS::get_singleton()->has_feature(\"dotnet\");",
      "\t// HSL: the exported project's feature list carries \"C#\" but not \"dotnet\", so\n"
      "\t// the module would skip initialization and C# autoloads would run against an\n"
      "\t// uninitialized runtime. The host forces it when a runtime pack is in use.\n"
      "\tif (OS::get_singleton()->get_environment(\"HSL_FORCE_DOTNET\") == \"1\") {\n"
      "\t\treturn true;\n"
      "\t}\n"
      "\treturn OS::get_singleton()->has_feature(\"dotnet\");",
      "B3 should_initialize <- HSL_FORCE_DOTNET")

# Error-only diagnostics: this used to be an unconditional print, which buried the
# log under per-frame noise once the runtime came up.
patch("modules/mono/mono_gd/gd_mono.cpp",
      "\t\t\t(void **)&godot_plugins_initialize);\n"
      "\tERR_FAIL_COND_V_MSG(rc != 0, nullptr, \".NET: Failed to get GodotPlugins initialization function pointer\");",
      "\t\t\t(void **)&godot_plugins_initialize);\n"
      "\tif (rc != 0) {\n"
      "\t\tfprintf(stderr, \"[hsldbg] .NET load_assembly_and_get_function_pointer rc=0x%x asm=%s\\n\",\n"
      "\t\t\t\trc, assembly_name.utf8().get_data());\n"
      "\t\tfflush(stderr);\n"
      "\t}\n"
      "\tERR_FAIL_COND_V_MSG(rc != 0, nullptr, \".NET: Failed to get GodotPlugins initialization function pointer\");",
      "B4 load_assembly rc log (tools + non-tools)", count=2, marker="rc=0x%x asm=%s")

# --------------------------------------------------------------------------- #
# C. bridge_openharmony: command line from a file + the 8 MB game thread
# --------------------------------------------------------------------------- #

patch("platform/openharmony/bridge_openharmony.cpp",
      "#include <native_vsync/native_vsync.h>",
      "#include <native_vsync/native_vsync.h>\n"
      "\n"
      "#include <atomic>\n"
      "#include <errno.h>\n"
      "#include <pthread.h>\n"
      "#include <semaphore.h>",
      "C1 bridge includes (atomic/pthread/semaphore)", marker="#include <pthread.h>")

patch("platform/openharmony/bridge_openharmony.cpp",
      "\tVector<String> args;\n"
      "\tString content;\n"
      "\tFileAccessOpenHarmony::get_rawfile_content(\"_cl_\", content);",
      "\tVector<String> args;\n"
      "\tString content;\n"
      "\t// HSL: a runtime host (separate app) passes the engine command line through a\n"
      "\t// file, since the HAP's rawfile cannot be rewritten at runtime.\n"
      "\t// Plain getenv: OS::get_singleton() may not be ready this early.\n"
      "\tconst char *hsl_cl_env = getenv(\"HSL_CL_ARGS_FILE\");\n"
      "\tconst String hsl_cl_file = hsl_cl_env != nullptr ? String(hsl_cl_env) : String();\n"
      "\tif (!hsl_cl_file.is_empty()) {\n"
      "\t\t// Read with plain stdio: Godot's FileAccess factory is not registered yet\n"
      "\t\t// at this point of the startup sequence.\n"
      "\t\tFILE *hsl_f = fopen(hsl_cl_file.utf8().get_data(), \"rb\");\n"
      "\t\tif (hsl_f != nullptr) {\n"
      "\t\t\tchar hsl_buf[4096];\n"
      "\t\t\tsize_t hsl_n;\n"
      "\t\t\tstd::string hsl_all;\n"
      "\t\t\twhile ((hsl_n = fread(hsl_buf, 1, sizeof(hsl_buf), hsl_f)) > 0) {\n"
      "\t\t\t\thsl_all.append(hsl_buf, hsl_n);\n"
      "\t\t\t}\n"
      "\t\t\tfclose(hsl_f);\n"
      "\t\t\tcontent = String::utf8(hsl_all.c_str(), (int)hsl_all.size());\n"
      "\t\t}\n"
      "\t}\n"
      "\tif (content.is_empty()) {\n"
      "\t\tFileAccessOpenHarmony::get_rawfile_content(\"_cl_\", content);\n"
      "\t}",
      "C2 command line <- HSL_CL_ARGS_FILE", marker="HSL_CL_ARGS_FILE")

patch("platform/openharmony/bridge_openharmony.cpp",
      "void godot_finalize() {\n"
      "\tif (step == STEP_TERMINATED) {\n"
      "\t\treturn;\n"
      "\t}\n"
      "\tstep = STEP_TERMINATED;",
      "void godot_step(long long timestamp, void *data);\n"
      "\n"
      "// HSL: run the whole engine on our own thread.\n"
      "//\n"
      "// OH_NativeVSync delivers its callback on ArkUI's \"OS_VSyncThread\", whose stack\n"
      "// is far too small for this engine: CoreCLR performs a large dynamic alloca\n"
      "// (a 16-byte aligned `sp = sp - size` followed by a probe byte, right before\n"
      "// `__stack_chk_fail`) and SIGSEGVs on the guard page (si_code=2, addr == sp,\n"
      "// libcoreclr+0x63077c) as soon as FMOD/Spine are live. Taking over the loop\n"
      "// puts Main::setup2, Vulkan, FMOD, Spine, CoreCLR and main_loop_iterate on one\n"
      "// thread with a stack size we choose.\n"
      "static constexpr size_t GAME_THREAD_STACK = 8u * 1024u * 1024u;\n"
      "static sem_t vsync_sem;\n"
      "static std::atomic<bool> game_thread_running{ false };\n"
      "static pthread_t game_thread;\n"
      "static bool game_thread_started = false;\n"
      "\n"
      "static void game_thread_wake(long long timestamp, void *data) {\n"
      "\t// Runs on OS_VSyncThread: do nothing but hand the tick over.\n"
      "\tsem_post(&vsync_sem);\n"
      "}\n"
      "\n"
      "static void *game_thread_main(void *data) {\n"
      "\tpthread_setname_np(pthread_self(), \"HSL_GameThread\");\n"
      "\twhile (game_thread_running.load()) {\n"
      "\t\twhile (sem_wait(&vsync_sem) == -1 && errno == EINTR) {\n"
      "\t\t}\n"
      "\t\tif (!game_thread_running.load() || step == STEP_TERMINATED) {\n"
      "\t\t\tbreak;\n"
      "\t\t}\n"
      "\t\tgodot_step(0, nullptr);\n"
      "\t}\n"
      "\treturn nullptr;\n"
      "}\n"
      "\n"
      "void godot_finalize() {\n"
      "\tif (step == STEP_TERMINATED) {\n"
      "\t\treturn;\n"
      "\t}\n"
      "\tstep = STEP_TERMINATED;\n"
      "\n"
      "\t// Stop the game thread first. When finalize is called from the game thread\n"
      "\t// itself (main_loop_iterate() said \"exit\") joining would deadlock, and the\n"
      "\t// cleanup below must keep running on that same thread anyway.\n"
      "\tgame_thread_running.store(false);\n"
      "\tsem_post(&vsync_sem);\n"
      "\tif (game_thread_started && !pthread_equal(pthread_self(), game_thread)) {\n"
      "\t\tpthread_join(game_thread, nullptr);\n"
      "\t\tgame_thread_started = false;\n"
      "\t}",
      "C3 8 MB HSL_GameThread (+ finalize stop)", marker="HSL_GameThread")

patch("platform/openharmony/bridge_openharmony.cpp",
      "\tnative_vsync = OH_NativeVSync_Create(connection_name, strlen(connection_name));\n"
      "\treturn OH_NativeVSync_RequestFrame(native_vsync, godot_step, nullptr);",
      "\tnative_vsync = OH_NativeVSync_Create(connection_name, strlen(connection_name));\n"
      "\n"
      "\t// Start the 8 MB game thread before the first tick can arrive.\n"
      "\tgame_thread_running.store(true);\n"
      "\tif (sem_init(&vsync_sem, 0, 0) != 0) {\n"
      "\t\tERR_PRINT(vformat(\"HSL: sem_init failed (errno %d)\", errno));\n"
      "\t}\n"
      "\tpthread_attr_t game_attr;\n"
      "\tpthread_attr_init(&game_attr);\n"
      "\tpthread_attr_setstacksize(&game_attr, GAME_THREAD_STACK);\n"
      "\tconst int game_rc = pthread_create(&game_thread, &game_attr, game_thread_main, nullptr);\n"
      "\tpthread_attr_destroy(&game_attr);\n"
      "\tif (game_rc != 0) {\n"
      "\t\t// Keep the old (small-stack) behaviour rather than dying outright.\n"
      "\t\tERR_PRINT(vformat(\"HSL: game thread creation failed (rc %d), using the vsync thread\", game_rc));\n"
      "\t\tgame_thread_running.store(false);\n"
      "\t\treturn OH_NativeVSync_RequestFrame(native_vsync, godot_step, nullptr);\n"
      "\t}\n"
      "\tgame_thread_started = true;\n"
      "\treturn OH_NativeVSync_RequestFrame(native_vsync, game_thread_wake, nullptr);",
      "C4 start the game thread in godot_init", marker="game_thread_started = true;")

patch("platform/openharmony/bridge_openharmony.cpp",
      "\t// Request the next frame\n"
      "\tOH_NativeVSync_RequestFrame(native_vsync, godot_step, nullptr);",
      "\t// Request the next frame\n"
      "\tOH_NativeVSync_RequestFrame(native_vsync, game_thread_started ? game_thread_wake : godot_step, nullptr);",
      "C5 request the next frame via the wakeup", marker="game_thread_wake : godot_step")

# Per-frame log spam: opt-in with HSL_DEBUG=1.
patch("platform/openharmony/bridge_openharmony.cpp",
      "\tfprintf(stderr, \"[hsldbg] godot_step step=%d\\n\", (int)step);\n"
      "\tfflush(stderr);\n",
      "\tif (getenv(\"HSL_DEBUG\") != nullptr) {\n"
      "\t\tfprintf(stderr, \"[hsldbg] godot_step step=%d\\n\", (int)step);\n"
      "\t\tfflush(stderr);\n"
      "\t}\n",
      "C6 [hsldbg] per-frame log behind HSL_DEBUG", marker='getenv("HSL_DEBUG")')

print(f"\n  {len(changes)} hsl_ohos_runtime patches applied to {ENGINE}")
if changes:
    print("  " + ", ".join(changes))
