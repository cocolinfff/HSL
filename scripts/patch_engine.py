#!/usr/bin/env python3
"""Apply the 4.4.1->4.5.1 OpenHarmony platform port patches to build/engine-src.

Idempotent-ish: every replacement asserts its anchor is present exactly once
and that the patch has not already been applied. Run once after copying the
4.5.1-stable source + fork's platform/openharmony tree into build/engine-src.

See docs/ENGINE_PORT.md for the full checklist and rationale.
"""
import os
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parent.parent
# HSL_ENGINE_SRC lets the same script drive an out-of-tree engine checkout.
ENGINE = Path(os.environ.get("HSL_ENGINE_SRC", ROOT / "build" / "engine-src"))
FORK = ROOT / "third_party" / "reference" / "godot-openharmony"

if not ENGINE.is_dir():
    sys.exit(f"!! {ENGINE} missing -- copy 4.5.1-stable source there first")

changes = []


def patch(rel, old, new, label, count=1):
    """Replace `old` with `new` in ENGINE/rel, asserting anchor uniqueness."""
    p = ENGINE / rel
    s = p.read_text(encoding="utf-8")
    if new in s:
        print(f"  ==   {label}: already applied, skip")
        return
    n = s.count(old)
    if n != count:
        sys.exit(f"!! {rel}: anchor for [{label}] found {n} times, expected {count}")
    p.write_text(s.replace(old, new, count), encoding="utf-8")
    changes.append(label)
    print(f"  ++   {label}")


# ---- A. platform layer -----------------------------------------------------

# A1: 4.5.1 redirects build objects by default; android/SCsub opts out.
patch("platform/openharmony/SCsub",
      "lib = env_openharmony.add_shared_library(lib_name, [openharmony_objects])",
      "lib = env_openharmony.add_shared_library(lib_name, [openharmony_objects], redirect_build_objects=False)",
      "A1 SCsub redirect_build_objects=False")

for rel, label in [
    ("platform/openharmony/export/export.cpp", "A2 export.cpp"),
    ("platform/openharmony/export/export_plugin.cpp", "A3a export_plugin.cpp"),
]:
    patch(rel, '#include "editor/editor_paths.h"',
          '#include "editor/file_system/editor_paths.h"', label + " editor_paths")
    patch(rel, '#include "editor/editor_settings.h"',
          '#include "editor/settings/editor_settings.h"', label + " editor_settings")

patch("platform/openharmony/export/export_plugin.h",
      '#include "editor/editor_settings.h"',
      '#include "editor/settings/editor_settings.h"',
      "A4 export_plugin.h editor_settings")

# A3b: guard regex header (4.5.1 android guards it).
patch("platform/openharmony/export/export_plugin.cpp",
      '#include "modules/regex/regex.h"',
      '#ifdef MODULE_REGEX_ENABLED\n#include "modules/regex/regex.h"\n#endif',
      "A3b guard modules/regex/regex.h")

# ---- B. Vulkan OHOS surface ------------------------------------------------

# B7: vulkan.h include
patch("thirdparty/vulkan/include/vulkan/vulkan.h",
      '#ifdef VK_ENABLE_BETA_EXTENSIONS\n#include "vulkan_beta.h"\n#endif\n\n#endif // VULKAN_H_',
      '#ifdef VK_ENABLE_BETA_EXTENSIONS\n#include "vulkan_beta.h"\n#endif\n\n'
      '#ifdef VK_USE_PLATFORM_OHOS\n#include "vulkan_ohos.h"\n#endif\n\n#endif // VULKAN_H_',
      "B7 vulkan.h include vulkan_ohos.h")

# B10: drivers/vulkan/SCsub define VK_USE_PLATFORM_OHOS
patch("drivers/vulkan/SCsub",
      'elif env["platform"] == "windows":\n    env.AppendUnique(CPPDEFINES=["VK_USE_PLATFORM_WIN32_KHR"])',
      'elif env["platform"] == "windows":\n    env.AppendUnique(CPPDEFINES=["VK_USE_PLATFORM_WIN32_KHR"])\n'
      'elif env["platform"] == "openharmony":\n    env.AppendUnique(CPPDEFINES=["VK_USE_PLATFORM_OHOS"])',
      "B10 drivers/vulkan/SCsub OHOS define")

# ---- C. core/config/project_settings.cpp -----------------------------------

# C11a: bundle-PCK discovery. Match the #ifdef plus its unique following
# `if (!found)` line so we hit the PCK block, not the project.godot one.
patch("core/config/project_settings.cpp",
      '#ifdef MACOS_ENABLED\n\t\tif (!found) {\n\t\t\t// Attempt to load PCK from macOS .app bundle resources.',
      '#if defined(MACOS_ENABLED) || defined(OPENHARMONY_ENABLED)\n'
      '\t\tif (!found) {\n\t\t\t// Attempt to load PCK from macOS .app bundle resources (or OHOS HAP rawfile).',
      "C11a bundle PCK discovery", count=1)
# C11b: project.godot from bundle resources (fork forgot this one)
patch("core/config/project_settings.cpp",
      '#ifdef MACOS_ENABLED\n\t// Attempt to load project file from macOS .app bundle resources.',
      '#if defined(MACOS_ENABLED) || defined(OPENHARMONY_ENABLED)\n'
      '\t// Attempt to load project file from macOS .app bundle resources (or OHOS HAP rawfile).',
      "C11b project.godot from bundle", count=1)

# ---- D. modules/mono -------------------------------------------------------

# D12a: platform_name_map
patch("modules/mono/godotsharp_dirs.cpp",
      '\t{ "Android", "android" },\n\t{ "iOS", "ios" },',
      '\t{ "Android", "android" },\n\t{ "OpenHarmony", "openharmony" },\n\t{ "iOS", "ios" },',
      "D12a platform_name_map OpenHarmony")

# D12b: force api_assemblies_dir = exe_dir on OHOS, bypassing all the
# packed/publish/data_* branch logic (more robust than the fork's tail-only patch).
patch("modules/mono/godotsharp_dirs.cpp",
      '#else // TOOLS_ENABLED\n\t\tString platform = _get_platform_name();',
      '#else // TOOLS_ENABLED\n'
      '#ifdef OPENHARMONY_ENABLED\n'
      '\t\t// NativeAOT payload (sts2.so) lives next to libgodot.so in the HAP.\n'
      '\t\tapi_assemblies_dir = exe_dir;\n'
      '#else\n'
      '\t\tString platform = _get_platform_name();',
      "D12b OHOS api_assemblies_dir=exe_dir (open)")
patch("modules/mono/godotsharp_dirs.cpp",
      '\t\t}\n#endif // ANDROID_ENABLED\n#endif\n\t}',
      '\t\t}\n#endif // ANDROID_ENABLED\n'
      '#endif // OPENHARMONY_ENABLED\n'
      '#endif\n\t}',
      "D12b OHOS api_assemblies_dir=exe_dir (close)")

# D13: OS.cs
patch("modules/mono/editor/GodotTools/GodotTools/Utils/OS.cs",
      '            public const string Web = "Web";\n        }',
      '            public const string Web = "Web";\n            public const string OpenHarmony = "OpenHarmony";\n        }',
      "D13a Names.OpenHarmony")
patch("modules/mono/editor/GodotTools/GodotTools/Utils/OS.cs",
      '            public const string Web = "web";\n        }',
      '            public const string Web = "web";\n            public const string OpenHarmony = "openharmony";\n        }',
      "D13b Platforms.OpenHarmony")
patch("modules/mono/editor/GodotTools/GodotTools/Utils/OS.cs",
      '            public const string Browser = "browser";\n        }',
      '            public const string Browser = "browser";\n            public const string OpenHarmony = "openharmony";\n        }',
      "D13c DotNetOS.OpenHarmony")
patch("modules/mono/editor/GodotTools/GodotTools/Utils/OS.cs",
      '            ["Web"] = Platforms.Web\n        };',
      '            ["Web"] = Platforms.Web,\n            ["OpenHarmony"] = Platforms.OpenHarmony\n        };',
      "D13d PlatformFeatureMap")
patch("modules/mono/editor/GodotTools/GodotTools/Utils/OS.cs",
      '            [Names.Web] = Platforms.Web\n        };',
      '            [Names.Web] = Platforms.Web,\n            [Names.OpenHarmony] = Platforms.OpenHarmony\n        };',
      "D13e PlatformNameMap")
patch("modules/mono/editor/GodotTools/GodotTools/Utils/OS.cs",
      '            [Platforms.Web] = DotNetOS.Browser\n        };',
      '            [Platforms.Web] = DotNetOS.Browser,\n            [Platforms.OpenHarmony] = DotNetOS.OpenHarmony\n        };',
      "D13f DotNetOSPlatformMap")
patch("modules/mono/editor/GodotTools/GodotTools/Utils/OS.cs",
      '            new[] { Names.MacOS, Names.Android, Names.iOS }',
      '            new[] { Names.MacOS, Names.Android, Names.iOS, Names.OpenHarmony }',
      "D13g UnixLikePlatforms")
patch("modules/mono/editor/GodotTools/GodotTools/Utils/OS.cs",
      '        private static readonly Lazy<bool> _isWeb = new(() => IsOS(Names.Web));',
      '        private static readonly Lazy<bool> _isWeb = new(() => IsOS(Names.Web));\n'
      '        private static readonly Lazy<bool> _isOpenHarmony = new(() => IsOS(Names.OpenHarmony));',
      "D13h _isOpenHarmony Lazy")
patch("modules/mono/editor/GodotTools/GodotTools/Utils/OS.cs",
      '        [SupportedOSPlatformGuard("browser")] public static bool IsWeb => _isWeb.Value;',
      '        [SupportedOSPlatformGuard("browser")] public static bool IsWeb => _isWeb.Value;\n\n'
      '        [SupportedOSPlatformGuard("openharmony")] public static bool IsOpenHarmony => _isOpenHarmony.Value;',
      "D13i IsOpenHarmony guard")

# D14: ExportPlugin.cs
patch("modules/mono/editor/GodotTools/GodotTools/Export/ExportPlugin.cs",
      'if (!new[] { OS.Platforms.Windows, OS.Platforms.LinuxBSD, OS.Platforms.MacOS, OS.Platforms.Android, OS.Platforms.iOS }',
      'if (!new[] { OS.Platforms.Windows, OS.Platforms.LinuxBSD, OS.Platforms.MacOS, OS.Platforms.Android, OS.Platforms.iOS, OS.Platforms.OpenHarmony }',
      "D14a supported platform whitelist")
# D14b: DetermineRuntimeIdentifierOS returns linux-musl for OHOS, so config.RidOS
# -> "linux-musl" and the eventual RID becomes linux-musl-arm64.
patch("modules/mono/editor/GodotTools/GodotTools/Export/ExportPlugin.cs",
      '        private string DetermineRuntimeIdentifierOS(string platform, bool useAndroidLinuxBionic)\n        {',
      '        private string DetermineRuntimeIdentifierOS(string platform, bool useAndroidLinuxBionic)\n        {\n'
      '            if (platform == OS.Platforms.OpenHarmony)\n                return "linux-musl";',
      "D14b DetermineRuntimeIdentifierOS -> linux-musl")

# ---- E. 4.4.1 -> 4.5.1 C++ API fixes found by compiling -------------------
# These are the "not verified, iterate after compiling" items from the port
# report. They apply to the copied platform/openharmony sources only.

# E1: BitField<MouseButtonMask> no longer implicitly constructs from int.
patch("platform/openharmony/display_server_openharmony.h",
      "virtual BitField<MouseButtonMask> mouse_get_button_state() const override { return 0; }",
      "virtual BitField<MouseButtonMask> mouse_get_button_state() const override { return MouseButtonMask::NONE; }",
      "E1 BitField mouse_get_button_state")

# E2/E3: String::parse_utf8 / parse_utf16 were removed; use the static
# String::utf8 / String::utf16 factories (4.5.1 ustring.h).
patch("platform/openharmony/display_server_openharmony.cpp",
      "\t\t\tcontent.parse_utf8(OH_UdsPlainText_GetContent(plainText));",
      "\t\t\tcontent = String::utf8(OH_UdsPlainText_GetContent(plainText));",
      "E2 String::utf8 clipboard")
patch("platform/openharmony/display_server_openharmony.cpp",
      "\tcharacters.parse_utf16(text, length);",
      "\tcharacters = String::utf16(text, (int)length);",
      "E3 String::utf16 IME")

# ---- F. thirdparty/embree: OHOS musl has no pthread_*affinity_np -----------
# 2D card game never uses raycast, but embree is compiled by default. Route
# OHOS through the Android-style sched_setaffinity / sysconf paths instead.
patch("thirdparty/embree/common/sys/sysinfo.cpp",
      "#if defined(__MACOSX__) || defined(__ANDROID__)\n    nThreads = sysconf(_SC_NPROCESSORS_ONLN);",
      "#if defined(__MACOSX__) || defined(__ANDROID__) || defined(__OPEN_HARMONY__)\n    nThreads = sysconf(_SC_NPROCESSORS_ONLN);",
      "F1 embree sysinfo OHOS -> sysconf")
patch("thirdparty/embree/common/sys/thread.cpp",
      "#if defined(__LINUX__) && !defined(__ANDROID__)",
      "#if defined(__LINUX__) && !defined(__ANDROID__) && !defined(__OPEN_HARMONY__)",
      "F2 embree exclude OHOS from Linux affinity block", count=2)
patch("thirdparty/embree/common/sys/thread.cpp",
      "/// Android Platform\n////////////////////////////////////////////////////////////////////////////////\n\n"
      "#if defined(__ANDROID__)\n\nnamespace embree\n{\n  /*! set affinity of the calling thread */",
      "/// Android Platform\n////////////////////////////////////////////////////////////////////////////////\n\n"
      "#if defined(__ANDROID__) || defined(__OPEN_HARMONY__)\n\nnamespace embree\n{\n  /*! set affinity of the calling thread */",
      "F3 embree OHOS -> Android sched_setaffinity block")
# OHOS musl (like bionic) has no pthread_cancel.
patch("thirdparty/embree/common/sys/thread.cpp",
      "  void destroyThread(thread_t tid) {\n#if defined(__ANDROID__)\n    FATAL(\"Can't destroy threads on Android.\"); // pthread_cancel not implemented.",
      "  void destroyThread(thread_t tid) {\n#if defined(__ANDROID__) || defined(__OPEN_HARMONY__)\n    FATAL(\"Can't destroy threads on Android/OHOS.\"); // pthread_cancel not implemented.",
      "F4 embree destroyThread OHOS -> no pthread_cancel")

# ---- G. render scale --------------------------------------------------------
# The project uses `canvas_items` stretch: the root viewport is allocated at
# the full window size (3120x2080 on MateBook Pro S) while the UI is laid out
# at 1920x1280. A 2D card game with 119 VFX shaders saturates the mobile GPU
# and drops frames during card animations. Allocate the root viewport at
# `screen_size * render_scale` instead and let the compositor upscale; give
# `window_transform` the inverse scale so mouse/touch mapping (screen ->
# logical) stays exactly screen/logical as before.
patch("scene/main/window.h",
      "\treal_t content_scale_factor = 1.0;",
      "\treal_t content_scale_factor = 1.0;\n\tfloat render_scale = 1.0f;",
      "G1 Window::render_scale member")
patch("scene/main/window.h",
      "\tvoid set_content_scale_factor(real_t p_factor);\n\treal_t get_content_scale_factor() const;",
      "\tvoid set_content_scale_factor(real_t p_factor);\n\treal_t get_content_scale_factor() const;\n"
      "\tvoid set_render_scale(float p_scale);\n\tfloat get_render_scale() const;",
      "G2 Window::render_scale declarations")
patch("scene/main/window.cpp",
      "\t\t\tcase CONTENT_SCALE_MODE_CANVAS_ITEMS: {\n"
      "\t\t\t\tfinal_size = screen_size;\n"
      "\t\t\t\tfinal_size_override = viewport_size / content_scale_factor;\n"
      "\t\t\t\tattach_to_screen_rect = Rect2(margin, screen_size);\n\n"
      "\t\t\t\twindow_transform.translate_local(margin);\n"
      "\t\t\t} break;",
      "\t\t\tcase CONTENT_SCALE_MODE_CANVAS_ITEMS: {\n"
      "\t\t\t\tfinal_size = (screen_size * render_scale).floor();\n"
      "\t\t\t\tfinal_size_override = viewport_size / content_scale_factor;\n"
      "\t\t\t\tattach_to_screen_rect = Rect2(margin, screen_size);\n\n"
      "\t\t\t\twindow_transform.translate_local(margin);\n"
      "\t\t\t\tif (!Math::is_equal_approx(render_scale, 1.0f)) {\n"
      "\t\t\t\t\tTransform2D scale_transform;\n"
      "\t\t\t\t\tscale_transform.scale(Vector2(screen_size) / Vector2(final_size));\n"
      "\t\t\t\t\twindow_transform *= scale_transform;\n"
      "\t\t\t\t}\n"
      "\t\t\t} break;",
      "G3 canvas_items render at screen*scale")
patch("scene/main/window.cpp",
      "real_t Window::get_content_scale_factor() const {\n"
      "\tERR_READ_THREAD_GUARD_V(0);\n"
      "\treturn content_scale_factor;\n"
      "}",
      "real_t Window::get_content_scale_factor() const {\n"
      "\tERR_READ_THREAD_GUARD_V(0);\n"
      "\treturn content_scale_factor;\n"
      "}\n\n"
      "void Window::set_render_scale(float p_scale) {\n"
      "\tERR_MAIN_THREAD_GUARD;\n"
      "\tERR_FAIL_COND(p_scale <= 0.0f);\n"
      "\trender_scale = CLAMP(p_scale, 0.1f, 1.0f);\n"
      "\t_update_viewport_size();\n"
      "}\n\n"
      "float Window::get_render_scale() const {\n"
      "\tERR_READ_THREAD_GUARD_V(1.0f);\n"
      "\treturn render_scale;\n"
      "}",
      "G4 Window::render_scale setter/getter")
patch("scene/main/window.cpp",
      "\tClassDB::bind_method(D_METHOD(\"get_content_scale_factor\"), &Window::get_content_scale_factor);",
      "\tClassDB::bind_method(D_METHOD(\"get_content_scale_factor\"), &Window::get_content_scale_factor);\n"
      "\tClassDB::bind_method(D_METHOD(\"set_render_scale\", \"scale\"), &Window::set_render_scale);\n"
      "\tClassDB::bind_method(D_METHOD(\"get_render_scale\"), &Window::get_render_scale);",
      "G5 bind render_scale methods")
patch("scene/main/window.cpp",
      "\tADD_PROPERTY(PropertyInfo(Variant::FLOAT, \"content_scale_factor\", PROPERTY_HINT_RANGE, \"0.5,8.0,0.01\"), \"set_content_scale_factor\", \"get_content_scale_factor\");",
      "\tADD_PROPERTY(PropertyInfo(Variant::FLOAT, \"content_scale_factor\", PROPERTY_HINT_RANGE, \"0.5,8.0,0.01\"), \"set_content_scale_factor\", \"get_content_scale_factor\");\n"
      "\tADD_PROPERTY(PropertyInfo(Variant::FLOAT, \"render_scale\", PROPERTY_HINT_RANGE, \"0.1,1.0,0.01\"), \"set_render_scale\", \"get_render_scale\");",
      "G6 render_scale property")
patch("main/main.cpp",
      "\t\t\treal_t stretch_scale = GLOBAL_GET(\"display/window/stretch/scale\");",
      "\t\t\treal_t stretch_scale = GLOBAL_GET(\"display/window/stretch/scale\");\n"
      "\t\t\treal_t render_scale = GLOBAL_GET(\"display/window/stretch/render_scale\");",
      "G7 read render_scale setting")
patch("main/main.cpp",
      "\t\t\tsml->get_root()->set_content_scale_mode(cs_sm);",
      "\t\t\tsml->get_root()->set_render_scale(render_scale);\n"
      "\t\t\tsml->get_root()->set_content_scale_mode(cs_sm);",
      "G8 apply render_scale to root")
patch("core/config/project_settings.cpp",
      "\tGLOBAL_DEF_BASIC(PropertyInfo(Variant::FLOAT, \"display/window/stretch/scale\", PROPERTY_HINT_RANGE, \"0.5,8.0,0.01\"), 1.0);",
      "\tGLOBAL_DEF_BASIC(PropertyInfo(Variant::FLOAT, \"display/window/stretch/scale\", PROPERTY_HINT_RANGE, \"0.5,8.0,0.01\"), 1.0);\n"
      "\tGLOBAL_DEF_BASIC(PropertyInfo(Variant::FLOAT, \"display/window/stretch/render_scale\", PROPERTY_HINT_RANGE, \"0.1,1.0,0.01\"), 1.0);",
      "G9 default render_scale setting")

# ---- H. mouse button mask ---------------------------------------------------
# The OHOS host supplies ArkUI's pressedButtons mask. Godot uses
# MouseButtonMask (1 << (button - 1)) and needs it on motion too, otherwise
# drag-style UI (potions/cards) never sees a held button.
patch("platform/openharmony/bridge_openharmony.cpp",
      "\t\t\tev->set_button_index(MouseButton(event.button));\n"
      "\t\t\tInput::get_singleton()->parse_input_event(ev);\n"
      "\t\t} break;\n"
      "\t\tcase 2: { // Mouse move",
      "\t\t\tev->set_button_index(MouseButton(event.button));\n"
      "\t\t\tev->set_button_mask(BitField<MouseButtonMask>(event.mask));\n"
      "\t\t\tInput::get_singleton()->parse_input_event(ev);\n"
      "\t\t} break;\n"
      "\t\tcase 2: { // Mouse move",
      "H1 mouse-up button mask")
patch("platform/openharmony/bridge_openharmony.cpp",
      "\t\t\tev->set_position(Vector2(event.x, event.y));\n"
      "\t\t\tev->set_global_position(ev->get_position());\n"
      "\t\t\tev->set_relative(Vector2(event.x - last_mouse_event.x, event.y - last_mouse_event.y));",
      "\t\t\tev->set_position(Vector2(event.x, event.y));\n"
      "\t\t\tev->set_global_position(ev->get_position());\n"
      "\t\t\tev->set_button_mask(BitField<MouseButtonMask>(event.mask));\n"
      "\t\t\tev->set_relative(Vector2(event.x - last_mouse_event.x, event.y - last_mouse_event.y));",
      "H2 mouse-motion button mask")
patch("platform/openharmony/bridge_openharmony.cpp",
      "\t\tcase 0: { // Mouse down\n"
      "\t\t\tRef<InputEventMouseButton> ev;\n"
      "\t\t\tev.instantiate();\n"
      "\t\t\tev->set_pressed(true);",
      "\t\tcase 0: { // Mouse down\n"
      "\t\t\t// Touch emulation sends a motion before the press; a physical\n"
      "\t\t\t// mouse can press a control that appeared under a stationary\n"
      "\t\t\t// cursor without a hover event. NClickableControl (potions,\n"
      "\t\t\t// cards) gates HandleMousePress on IsFocused, which only\n"
      "\t\t\t// mouse_entered/RefreshFocus sets. Synthesize the motion first.\n"
      "\t\t\t{\n"
      "\t\t\t\tRef<InputEventMouseMotion> mm;\n"
      "\t\t\t\tmm.instantiate();\n"
      "\t\t\t\tmm->set_position(Vector2(event.x, event.y));\n"
      "\t\t\t\tmm->set_global_position(mm->get_position());\n"
      "\t\t\t\tmm->set_relative(Vector2());\n"
      "\t\t\t\tmm->set_button_mask(BitField<MouseButtonMask>(0));\n"
      "\t\t\t\tInput::get_singleton()->parse_input_event(mm);\n"
      "\t\t\t}\n"
      "\t\t\tRef<InputEventMouseButton> ev;\n"
      "\t\t\tev.instantiate();\n"
      "\t\t\tev->set_pressed(true);",
      "H3 synthesize hover motion on mouse press")

print(f"\n  {len(changes)} patches applied to {ENGINE}")
if changes:
    print("  " + ", ".join(changes))

# ---- engine/patches/*.py ---------------------------------------------------
# The larger, self-contained hooks live in engine/patches/ so they can be
# reviewed on their own. Each one is idempotent and asserts its own anchors, so
# running this script on an already-patched tree is a no-op. Order matters only
# for readability; every patch touches a different span.
import importlib.util  # noqa: E402  (kept next to its use)

for _patch_file in sorted((ROOT / "engine" / "patches").glob("*.py")):
    print(f"\n  -- {_patch_file.name}")
    _spec = importlib.util.spec_from_file_location(f"hsl_patch_{_patch_file.stem}", _patch_file)
    _mod = importlib.util.module_from_spec(_spec)
    _spec.loader.exec_module(_mod)
    if hasattr(_mod, "main"):
        _rc = _mod.main()
        if isinstance(_rc, int) and _rc != 0:
            sys.exit(f"!! {_patch_file.name} failed with rc={_rc}")
