# Mod 支持

HSL 支持两类 mod，由运行时频道决定能力边界：

| 类型 | 形态 | AOT 稳定版 | CoreCLR 测试版 |
|---|---|---|---|
| 资源 mod | `.pck`（+ 可选 `autoload` 脚本） | ✅ | ✅ |
| C# / Harmony mod | `.dll`（+ `.json` 清单，可带 `.pck`） | ❌ | ✅ |

判定依据是清单里的 `has_dll`。启动器会把 DLL mod 标成 `DLL`（当前频道支持）或
`DLL·需 CoreCLR`（当前频道是 AOT，并用一条非阻塞提示引导切换到测试版）。

## 1. mod 目录布局

游戏在一处扫描 mod：实例的 `mods/` 目录（由 Want 参数 `modsDir` 传入，运行时导出为
`HSL_MODS_DIR`，同时 `HSL_EXEC_PATH` 让游戏推导出同一路径）。

```
Download/HSL/instances/<id>/
  mods/<Mod>/            ← 目录型 mod（推荐；loader mod 必须这样）
    <id>.json            清单
    <id>.pck             资源（可选）
    <id>.dll             托管程序集（可选）
    lib/0.17.1/…         mod 自己的子目录，原样保留
    compat/ shared/ …    同上
  mods/<id>.pck + <id>.json   ← 扁平资源 mod（AOT 引擎按 basename 挂载）
  mods-disabled/<Mod>/   ← 停用区（运行时完全不扫，这是开关的实现方式）
```

- 启停就是把条目在 `mods/` 与 `mods-disabled/` 之间移动，**目录内容不变**，
  所以不会因为开关打乱 loader mod 的内部结构。
- 目录型与扁平型可以共存；`Store.listInstanceMods()` 两种都会列出。

## 2. 引擎侧契约（资源 mod）

在 `Main::start()` 实例化 autoload 之前，`engine/patches/mod_loader.py` 会：

1. 读 `HSL_MODS_DIR`（回退 `HSTS_FILES_DIR/mods`、`user://mods`…）；
2. 对目录里每个 `*.pck` 调 `ProjectSettings::load_resource_pack(pck, true, 0)`；
3. 读同名 `<stem>.json`，把 `autoload` / `script` 注册成 autoload；
4. 只挂载未注册脚本的 pack 打一行 `HSL mod: content pack mounted <path>`。

清单字段：

| 字段 | 含义 |
|---|---|
| `id` | mod 标识（= 文件名主干） |
| `name` / `version` / `author` | 展示用 |
| `has_pck` / `has_dll` | 载荷类型（缺失时由实际文件推断） |
| `autoload` / `script` | Godot autoload 名与脚本路径（引擎 mod 用） |
| `affects_gameplay` / `dependencies` | 联机与 mod 一致性用（见 `multiplayer.md`） |

**为什么不用改 PCK**：autoload 只在启动时读 `project.godot`，脚本侧没有"挂载额外 pack"
的 API。挂载 + `add_autoload()` 即可，Steam 的 `SlayTheSpire2.pck` 保持字节不变。

### 2.1 资源覆盖为什么有效：`.remap` 优先

`ResourceLoader::_path_remap()` 在打开 `path` **之前**检查 `path + ".remap"` 是否存在。
mod pack 只带 remap 边车就能把已有资源重定向到新的 `.scn`/`.ctex`，而
`load_resource_pack(pck, replace_files=true)` 让边车可见。实测（diet PCK + 劣人TV）：

| 检查 | 结果 |
|---|---|
| 挂载前 `res://scenes/creature_visuals/silent.tscn.remap` | 不存在 |
| 挂载后 | 存在，指向 `res://.godot/exported/…-silent.scn` |
| 5 个被 remap 的场景 `ResourceLoader.load()` | 全部成功 |
| 挂载后基础 UID 仍可解析 | ✅ |

### 2.2 已知坑（已处理）

| mod pack 里的文件 | 影响 |
|---|---|
| `.godot/global_script_class_cache.cfg` | 会**覆盖**基础全局类表（实测 72 → 0）。`mod_loader.py` 在挂载前快照、挂载后 `restore_global_class_list()` |
| `.godot/uid_cache.bin` | 无害：`load_from_cache(false)` 是合并语义 |
| `project.binary` / `project.godot` | 惰性：`_load_resource_pack()` 不会重读项目设置 |

## 3. `ModManager`：C# mod 的发现与门控

C# mod（含 Harmony 补丁）由游戏自己的 `ModManager` 管理，与引擎 mod loader 无关：

1. 递归扫描 `<modsDir>`，对每个目录里的 `*.json` 清单做 `TryLoadMod`；
2. 清单里的 `id` / `version` / `has_dll` / `dependencies` 决定加载顺序与依赖检查；
3. **门控**：`settings.save` 里 `mod_settings.mods_enabled` 与每个 mod 的 `is_enabled`
   必须为真，否则 `PlayerAgreedToModLoading == false` 时整体跳过（PC 上同样如此，
   首次进"模组"界面同意后才会写盘）；
4. 加载 `has_dll` 的 mod 需要真实托管运行时（`Assembly.LoadFrom` + JIT + Harmony）；
5. 版本校验依赖实例根目录的 `release_info.json`（游戏版本 `v0.114.0 / 2026-11.25`）。

AOT 通道里 `ModManager` 枚举到 `has_dll` 的 mod 也无法加载（NativeAOT 镜像里既没有
`Assembly.LoadFrom`，也没有 JIT / `Reflection.Emit`），所以只有 CoreCLR 频道有完整
DLL mod 能力。

## 4. 智能导入规则

启动器的导入入口接受**任意混合**的 `.zip` / 文件夹 / 裸 `.pck` / `.dll` / `.json`
（拖拽或 `+ 导入 zip` / `+ 文件夹`）。实现见 `launcher/.../common/ModImport.ets`：

| 情况 | 处理 |
|---|---|
| 多层套壳（`SomeMod.zip → SomeMod/BaseLib/BaseLib.json`） | 递归找"直接含清单或含 `.pck`/`.dll`"的目录作为 mod 根，套壳目录自动跳过 |
| 一个压缩包含多个 mod | 每个 mod 根各自安装；扁平目录里并排的多个 mod（`BaseLib.json` + `BaseLibCompatibilityHelper.json`）按文件主干拆分 |
| loader mod（`3747602295/mod_manifest.json` + `compat/` + `shared/`、`3747531952/RandomForeseer.json` + `lib/0.17.1/`） | 安装成 `mods/<id>/`，**内部子目录逐字节保留**，绝不拍平 |
| 清单缺 `id` | 依次回退：`pck_name` → `.dll` 主干 → `.pck` 主干 → `name` → 目录名 |
| 清单缺 `has_pck` / `has_dll` / `name` / `version` | 按实际存在的 `.pck`/`.dll` 推断，`name` 回退 id |
| 裸 `.pck` / `.dll`，完全没有清单 | 自动生成 `<id>.json`（`id`/`name`/`version`/`has_pck`/`has_dll`） |
| 根级 `.pck`/`.dll` 文件名与 `id` 不一致 | 重命名为 `<id>.pck` / `<id>.dll`；嵌套文件不动 |
| 同一目录多份清单 | 只保留一份（有原名保留原名，否则写 `<id>.json`），避免重复注册 |
| 扁平资源 mod（只有 `.pck` + `.json`） | 装成扁平 `mods/<id>.pck` + `mods/<id>.json`，AOT 引擎可直接挂载 |
| 有 `.dll` 或有子目录 | 装成目录 `mods/<id>/`，结构原样 |
| 单独选了 `.json` 但没带 `.pck`/`.dll` | 跳过并提示"缺少对应的 .pck/.dll"，不生成无效 mod |

安装完成后 UI 会列出每个 mod 的类型（`资源` / `脚本` / `目录` / `DLL`）和所有自动修复项
（例如 `BaseLib（id ← pck_name）`）。

## 5. CoreCLR / Harmony 的 ARM64 兼容层

DLL mod 走向是 `hostfxr → coreclr → sts2.dll → GodotPlugins → ModManager →
Harmony.PatchAll`。这条链上有四处平台差异，全部在**暂存副本**上修补，Steam 目录与 mod
本体都不改：

### 5.1 PE 机器字 `0x8664 → 0xAA64`

`sts2.dll` / `Steamworks.NET.dll` 是 PE32+ + `ILONLY` + `Machine=0x8664`。CoreCLR 的
binder 对 PE32+ 图像**只按机器字判架构**（即使 ILONLY），arm64 进程会以
`ERROR_BAD_FORMAT` 拒绝，表现为 `GodotPlugins` 初始化失败。`scripts/_hslbin.py` 的
`patch_pe_x64_il_to_arm64()` 只对"PE32+ + ILONLY + 无 R2R/ILLIBRARY + 非强名称签名"的
DLL 翻转这两个字节并清零 `CheckSum`。

### 5.2 musl soname → `libc.so`

所有原生 `.so` 的 `DT_NEEDED` 是 `libc.musl-aarch64.so.1`，OHOS 只有 `libc.so`。
`patch_musl_libc()` 在 `.dynstr` 里原地改写（同长度 NUL 补齐，文件大小与偏移不变），
改完重新解析断言零残留，并打印 `DT_NEEDED` 汇总。

### 5.3 `0Harmony` 的两处 IL 补丁

| 位置 | 改动 | 原因 |
|---|---|---|
| `PlatformDetection.OSKind` 判定 | Posix → Linux（2 字节） | Harmony 按 `OSKind` 选择 POSIX 实现，OHOS 上报 Posix 但缺少部分 Linux 语义 |
| `PlatformDetection.DropLibrary` | 直接返回 `MONOMOD_HelperDropPath`（3 字节） | MonoMod 会 `dlclose` 自己抽出的 helper；OHOS 沙箱既没有 `/tmp` 也不允许从数据目录 `dlopen` |

### 5.4 `libmm_exhelper.so`（MonoMod 的 unwind 辅助库）

MonoMod 在运行期把 `libmm_exhelper` 写到临时目录再 `dlopen`——这条路径在 OHOS 上不可用。
构建时从 `0Harmony.dll` 里把它抽出来（`exhelper_linux_arm64.so`，约 4 KB），用
`patchelf --add-needed libgcc_s.so.1 --add-needed libc.so` 补上依赖，随 HAP 的
`libs/arm64` 一起分发；`napi_init.cpp` 通过

```
MONOMOD_HelperDropPath=/data/storage/el1/bundle/libs/arm64/libmm_exhelper.so
```

告诉 MonoMod 直接用这个文件。缺这两条 `NEEDED` 会得到
`_Unwind_RaiseException: symbol not found`，Harmony 的每个包装器都会失败。

### 5.5 .NET 运行环境

由 `crash_guard.cpp` 的 `hsts_host_boot()` 与 `napi_init.cpp` 在进入引擎前注入（与 `loader/probe`
的验证配置一致）。两者的是调用顺序：`crash_guard.cpp` 先跑（它负责重定向 stdout/stderr、信号处理），
`napi_init.cpp` 后跑；GC 的两个保留值在**前一个**里设，所以被后一个覆盖不掉。

| 变量 | 值 | 原因 |
|---|---|---|
| `TMPDIR` / `TMP` / `TEMP` / `HOME` | `<module files>/tmp` | 沙箱默认没有可写临时目录；CoreCLR/hostfxr 会写临时文件 |
| `DOTNET_SYSTEM_GLOBALIZATION_INVARIANT` | `1` | OHOS 没有 ICU |
| `DOTNET_EnableDiagnostics` | `0` | 没有 EventPipe/IPC socket |
| `DOTNET_EnableWriteXorExecute` | `0` | 双映射/memfd 路径被内核拒绝 |
| `DOTNET_gcServer` / `gcConcurrent` / `GCNoAffinitize` / `GCHeapCount` | `0` / `0` / `1` / `1` | workstation GC，避免 OHOS 上的线程亲和与大保留问题 |
| `DOTNET_GCHeapHardLimit` / `DOTNET_GCRegionRange` | `100000000`（hex，**4 GiB**）| **是设了值的，不是"不设置"**（旧文档在这里写错）。region GC 默认按 `max(256 GB, 2×物理内存)` 保留虚拟地址，OHOS 沙箱直接 `ENOMEM`，GC 初始化会在托管代码跑起来之前就以 `E_OUTOFMEMORY` 失败。这两个值由 `crash_guard.cpp:489` 在 `napi_init.cpp` 之前 `setenv`；RhConfig 按**无 `0x` 前缀的十六进制**解析，所以字面量是 `100000000` 而不是 `0x100000000` |
| 预加载顺序 | `libcrypto.so.3` → `libssl.so.3` → `libSystem.Security.Cryptography.Native.OpenSsl.so` | 缺 OpenSSL 3 会 `SIGABRT`（`No usable version of libssl was found`） |
| `COREHOST_TRACE` | 仅 `HSL_DOTNET_TRACE=1` 时开 | trace 写到 `<logDir>/hostfxr.log`，默认关闭以加快启动 |

> 历史注：`loader/probe/entry/src/main/cpp/probe.cpp` 里的 `DOTNET_GCHeapHardLimit=20000000`
> （512 MiB）是**探针专用**的小堆，游戏进程不用这个值；`napi_init.cpp:389` 那句
> "no DOTNET_GCHeapHardLimit" 的注释只描述它自己那一层，别把它当成全局事实。

## 6. 已验证的 mod

真机（MateBook Pro S，OpenHarmony PC，arm64）实测：4 个 mod 同时加载、60 FPS、零崩溃。

| mod | 类型 | 结果 |
|---|---|---|
| `BaseLib` | DLL | `[BaseLib] Applied 287 patches successfully, 0 failed`，主菜单出现「模组配置」 |
| `BaseLibCompatibilityHelper` | DLL | 正常加载 |
| `RitsuLib`（`STS2-RitsuLib`） | DLL + 内部 `compat/`、`shared/` | 正常加载（目录结构必须原样保留） |
| 随机数预测（`RandomForeseer`） | DLL + 内部 `lib/<ver>/` | 正常加载 |
| `HslLanMultiplayer`（本仓库 `mods/hsl-lan-mp/`） | DLL | 联机重写 ENet 目标，见 `multiplayer.md` |
| 劣人TV（Workshop PCK） | 资源覆盖 | AOT 通道可用（469 新增 / 218 覆盖 / 112 remap） |

启动日志的判据：

```
Found mod manifest file …
Loading assembly DLL …
Finished mod initialization for 'BaseLib'
[BaseLib] Applied 287 patches successfully, 0 failed
--- RUNNING MODDED! --- Loaded 4 mods (4 total)
```

## 7. 自己写一个 mod

**资源 / 脚本 mod**（仓库自带 `mods/hsts_tuning/`：渲染倍率 + 特效密度）：

```
mods/<id>/mod.json   {"id":"…","name":"…","version":"1.0","autoload":"Name","script":"res://mods/<id>/main.gd"}
mods/<id>/main.gd    作为 autoload 单例加载的 Node 脚本
mods/<id>/…          任意资源（贴图/场景），路径前缀 mods/<id>/
```

```bash
py -3 -I scripts/build_mod_pck.py --src mods/<id> --out build/mods
# 产出 <id>.pck（内部路径前缀 mods/<id>/）与 <id>.json（引擎读的边车清单）
```

**C# mod**：按游戏 mod 的习惯写一个 `.csproj`（`net9.0`），清单 `has_dll: true`，
把编译产物重命名为 `<id>.dll` 与清单放在同一目录即可（参考 `mods/hsl-lan-mp/`）。
注意游戏版本（`min_game_version`）、依赖声明，以及 `affects_gameplay` 对联机的影响。

## 8. 兼容性矩阵

| mod 形态 | AOT | CoreCLR |
|---|---|---|
| 贴图 / 字体 / 本地化 PCK（覆盖已有路径） | ✅ | ✅ |
| autoload 脚本 PCK | ✅ | ✅ |
| 新增角色/卡牌/遗物（需要 `ModManager` 注册） | ❌ | ✅（走 C# mod） |
| 任意 `.dll`（Harmony / 纯 IL） | ❌ | ✅ |
| `.pck` + `.dll` 混合 | ❌ | ✅ |
| 带 `lib/`、`compat/` 子目录的 loader mod | ❌ | ✅ |

AOT 通道的限制来自 NativeAOT 本身（无 `Assembly.LoadFrom` / JIT / `Reflection.Emit`），
不是打包问题；模拟器/解释器方案也不可行（mod 类型必须与游戏的类型同一，AOT 镜像不提供
运行期类型系统），结论见 `architecture.md` §7.1。
