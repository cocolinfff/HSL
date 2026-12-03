# 架构

HSL 由**一个启动器**和**若干独立运行时 App**组成。引擎、.NET 运行时和游戏载荷都在运行时
App 里，启动器只负责数据与启动参数；游戏 PCK 始终原样使用，不复制、不修改。

```
                    ┌──────────────────────────────────────────┐
  用户 ────────────▶│ 启动器 HAP   com.x.hsl                    │
                    │ ArkTS/ArkUI + GameAbility(:game, 遗留)     │
                    │ loader/elf (hsl_elf) + 本地运行时管理       │
                    └───────────────┬──────────────────────────┘
                                    │ startAbility(bundle, parameters)
                ┌───────────────────┴───────────────────┐
                ▼                                       ▼
  ┌──────────────────────────────┐        ┌──────────────────────────────┐
  │ 稳定版（AOT）                 │        │ 测试版（CoreCLR）             │
  │ com.x.hsl.runtime.aot        │        │ com.x.hsl.runtime.coreclr    │
  │ libgodot + sts2.so(NativeAOT)│        │ libgodot + libcoreclr + BCL  │
  │ 仅资源 Mod，启动快            │        │ 支持 C#/Harmony DLL Mod      │
  └──────────────────────────────┘        └──────────────────────────────┘
                └──────────── 共用 ─────────────┘
       Download/HSL/instances/<id>/{mods,save,logs}  +  游戏 PCK（零拷贝）
```

## 1. 三个 HAP，一份数据

| HAP | bundle | 内容 | 更新频率 |
|---|---|---|---|
| 启动器 | `com.x.hsl` | ArkTS UI、通道管理、mod 导入、`hsl_elf` loader、遗留 `:game` 通道 | 频繁（3.4 MB） |
| 运行时 AOT | `com.x.hsl.runtime.aot` | `libgodot.so` + FMOD/Spine + NativeAOT 载荷 `sts2.so` | 换引擎时（~220 MB） |
| 运行时 CoreCLR | `com.x.hsl.runtime.coreclr` | 上面 + .NET 9 自包含载荷（托管 DLL + 原生 CoreCLR 同处 `libs/arm64`） | 换引擎/换 .NET 时（~348 MB） |

- 每个运行时 App 自带引擎，由**系统链接器**直接 `dlopen` HAP `libs/arm64` 里的 `.so`，
  不经过自研 ELF loader（没有 CFI shadow 与 TLS 移植负担）。
- 启动器与运行时 App 是**不同 bundle**，沙箱互不可见，因此一切共享数据放在公共
  `Download/HSL`（见 §4）。
- 通道由启动器切换（`launcher/.../common/Runtimes.ets`），切换不影响已装 App、
  存档与 mod。

状态：AOT 通道与 CoreCLR 通道均已在 MateBook Pro S（MOR-M1，OpenHarmony PC / arm64）
上跑通原版与 diet PCK，60 FPS；CoreCLR 通道额外验证了 BaseLib / RitsuLib /
RandomForeseer 等 DLL mod（见 `modding.md`）。

## 2. Want Protocol v1

启动器通过 `startAbility({ bundleName, abilityName: 'GameAbility', parameters })`
拉起运行时，`parameters` 是唯一的控制面：

| 参数 | 含义 |
|---|---|
| `instanceId` | 实例 id（日志/诊断用） |
| `pckPath` | 游戏 PCK 绝对路径（公共目录，零拷贝直读） |
| `modsDir` | `<instance>/mods`，运行时把 `HSL_MODS_DIR` 指向它 |
| `saveDir` | `<instance>/save`，`user://` 落在这里 |
| `logDir` | `<instance>/logs`，引擎与 hostfxr 日志 |
| `channel` | `aot` / `coreclr`（运行时据此决定 .NET 环境变量与预加载） |
| `mpHost` | 联机中转地址 `host:port`（见 `multiplayer.md`） |
| `windowMode` / `resWidth` / `resHeight` / `keepScreenOn` | 窗口与渲染设置 |

运行时侧 `runtime-host/.../gameability/GameAbility.ets` 把参数写成
`<module files>/launch.json`，`napi_init.cpp` 读取后设置 `HSL_*` 环境变量再进引擎：

| 环境变量 | 作用 |
|---|---|
| `HSL_CL_ARGS_FILE` | 引擎命令行来源（`--main-pack <pck>`、`--print-fps`、`--force-steam=off`） |
| `HSL_MODS_DIR` | mod 目录（`<instance>/mods`） |
| `HSL_USER_DATA_DIR` | `user://` 根（`<instance>/save`） |
| `HSL_EXEC_PATH` | 伪造可执行路径，游戏据此推导 mods / 存档目录 |
| `HSL_LOG_DIR` | 日志目录 |
| `HSL_MANAGED_DIR` / `HSL_DOTNET_LIBS` | 托管目录与 .NET 原生库目录（同一个 `libs/arm64`） |
| `HSL_FORCE_DOTNET` | 强制进入 `GDMono::initialize()`（CoreCLR 通道） |
| `HSL_DOTNET_TRACE` | `=1` 打开 hostfxr trace（写到 `<logDir>/hostfxr.log`） |

## 3. 零拷贝 PCK 与 mod 目录

游戏数据只有一份：`Download/HSL/games/<versionId>/game.pck`（或用户放在公共目录的
任意 PCK）。启动器把路径直接交给运行时，**不做沙箱复制**——`hsl_elf` 时代为 `:game`
进程准备的 `games/dev/game.pck` 缓存仍保留在 `Store.resolveVersionPck()` 的回退分支里，
仅用于旧布局。

实例目录（公共、启动器与运行时都能读写）：

```
Download/HSL/instances/<id>/
  instance.json        名称、版本、渲染设置、mpHost、控制台开关
  mods/                启用的 mod（目录型 mod 保留内部结构）
  mods-disabled/       禁用的 mod（运行时只扫 mods/，这就是开关）
  save/                user:// 数据（存档、vulkan/、shader_cache/）
  logs/                stderr.log / stdout.log / crash.txt / hostfxr.log
  release_info.json    游戏版本信息（mod 校验与版本号显示依赖它）
```

启动器 → 运行时的数据流是单向的：启动器写 Want 参数与实例目录，运行时只读参数、
读写实例目录。

## 4. 为什么数据必须在公共目录

| 位置 | 启动器 | 运行时 HAP | 说明 |
|---|---|---|---|
| 各自沙箱（`/data/storage/el2/base/...`） | ✅ | ❌ | 不同 bundle，互相不可见 |
| `Download/HSL`（`Environment.getUserDownloadDir()`） | ✅ | ✅ | 需要 `ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY` |

因此 `Store.instancesDir()` 指向公共树的 `instances/`，而不是启动器沙箱。
唯一例外是 PCK 本身：ArkTS 的 `fs.statSync` 对 ≥1 GiB 文件返回错误（见
`ohos-quirks.md`），所以"文件是否存在"用原生 `stat`（`libentry.hslPathSize`）判断。

## 5. dlopen 边界：HAP `libs/arm64`

OpenHarmony 只允许从 HAP 的 `libs/<abi>` 或系统目录 `dlopen`；从数据目录
`/data/storage/el2/base/...` 打开 `.so` 会得到 `No such file or directory`（即使
`FileAccess::exists()` 为真，内核 MAP_XPM 校验代码签名）。

由此决定了两件事：

1. **CoreCLR 通道的托管 DLL 与原生 .NET 库同处 `libs/arm64`**：hostfxr 要求托管程序集
   与运行时同目录，而 `libcoreclr.so`/`libSystem.*.so` 又只能从 `libs` 加载。
   `build/hsl/dotnet/` 是唯一暂存源，`build_runtime_hap.py` 整目录拷进
   `entry/libs/arm64-v8a`。
2. **原生库的 `DT_NEEDED` 必须能在 OHOS 解析**：musl 的
   `libc.musl-aarch64.so.1` 被改写为 `libc.so`（见 `building.md`）。

`loader/elf`（`hsl_elf`）是一条遗留路径：把 runtime pack 里的 `.so` 映射进匿名内存，
给"引擎不进 HAP"的打包方案用（`--packed-engine`）。它需要处理 TLS/TLSDESC/IFUNC 与
CFI 回调墙（见 `ohos-quirks.md`），当前主线不再依赖它。

## 6. `HSL_GameThread`：8 MB 专用游戏线程

ArkUI 的 `OS_VSyncThread` 栈很小。CoreCLR 在 FMOD/Spine 就绪后做一次较大的
`alloca`（JIT/EE 初始化）会直接踩 guard page：

```
*** FATAL SIGNAL 11 ... si_code=2 addr == sp  libcoreclr+0x63077c
```

`engine/patches/hsl_ohos_runtime.py` 在 `platform/openharmony/bridge_openharmony.cpp`
里把整个 `godot_step` 循环搬到一条 8 MB 栈的 `HSL_GameThread`
（`pthread_setname_np(..., "HSL_GameThread")`），ArkUI 线程只负责投递窗口/输入事件。
这条修复同时消除了 AOT 通道偶发的栈溢出，是 CoreCLR 能跑长局的必要条件。

## 7. 运行时内部结构

### 7.1 AOT 通道

`libgodot.so`（引擎）在 `libs/arm64`；游戏逻辑是 `sts2.so`，一个 **NativeAOT** 镜像：
没有 `AssemblyLoadContext`、没有 JIT、没有 `Reflection.Emit`。所以 AOT 通道只能跑
资源类 mod（PCK 覆盖 / autoload 脚本），不能跑 DLL mod。

### 7.2 CoreCLR 通道

```
libhostfxr.so → libhostpolicy.so → libcoreclr.so (+ libclrjit / libclrgc)
   ↓  deps.json / runtimeconfig.json（RID = linux-musl-arm64）
libs/arm64/sts2.dll + GodotSharp.dll + BCL（171 个框架程序集）+ mod DLL
```

- 引擎照样是 `libgodot.so`，只是 `GDMono` 走托管分支（`HSL_FORCE_DOTNET=1`）。
- 环境变量（`TMPDIR`/`HOME`、`DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1`、
  `DOTNET_EnableDiagnostics=0`、`DOTNET_EnableWriteXorExecute=0`、workstation GC）
  由 `napi_init.cpp` 注入，理由见 `ohos-quirks.md` 与 `modding.md`。
- 顺序：hostfxr 解析 deps → 加载 coreclr → 托管 `sts2.dll` → `GodotPlugins` →
  `ModManager` 扫描 `<modsDir>` → 各 mod `Harmony.PatchAll`。

### 7.3 `.NET` 载荷的来源

| 来源 | 内容 |
|---|---|
| 官方 `Microsoft.NETCore.App.Runtime.linux-musl-arm64` 9.0.x | 171 个 arm64 框架程序集 + `libSystem.*.so`（`build/hsl/fx-arm64/`） |
| 打过补丁的 CoreCLR（`loader/coreclr/ohos-coreclr.patch`） | `libcoreclr/libclrjit/libclrgc/libhostfxr/libhostpolicy`（`build/hsl/runtime/native/`） |
| Steam `data_sts2_windows_x86_64/` | 游戏与第三方托管 DLL（`build/managed-game/`，IL 与架构无关） |
| Alpine crossrootfs | `libstdc++.so.6`、`libgcc_s.so.1`、`libcrypto.so.3`、`libssl.so.3` |

三者在 `scripts/stage_dotnet.py` 里合成一个自包含目录，由 `fix_deps.py` 改写成
`linux-musl-arm64` 的 deps，再由 `build_runtime_hap.py` 打包（详见 `building.md`）。
