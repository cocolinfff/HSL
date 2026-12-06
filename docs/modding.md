# Mod 支持

3.0 只有 CoreCLR 运行时，所以两类 mod 都是原生支持：

| 类型 | 形态 | 加载者 |
|---|---|---|
| 资源 mod | `.pck`（+ 可选 autoload 脚本） | HSL 引擎 fork（`engine/godot` 的 `HSL_MODS_DIR` 挂载） |
| C# / Harmony mod | `.dll` + `.json` 清单（可带 `.pck`） | 游戏自己的 `ModManager`（CoreCLR + JIT + Harmony） |

判定依据是清单里的 `has_dll`。启动器会在列表里标出类型（`资源` / `脚本` / `目录` / `DLL`），
并支持拖动或箭头排序、一键全开/全关。

---

## 1. mod 目录布局

游戏只扫一个地方：实例的 `mods/`（由 `launch.json` 的 `modsDir` 传入，运行时导出为
`HSL_MODS_DIR`，同时 `HSL_EXEC_PATH` 让游戏推导出同一路径）。

```
Download/HSL/instances/<id>/
  mods/<Mod>/               ← 目录型 mod（推荐；loader mod 必须这样）
    <id>.json               清单
    <id>.pck                资源（可选）
    <id>.dll                托管程序集（可选）
    lib/0.17.1/…            mod 自己的子目录，原样保留
    compat/ shared/ …       同上
  mods/<id>.pck + <id>.json  ← 扁平资源 mod（引擎按 basename 挂载）
  mods-disabled/<Mod>/      ← 停用区（运行时完全不扫，这就是开关的实现方式）
```

- 启停就是在 `mods/` 与 `mods-disabled/` 之间移动条目，**目录内容不变**，所以不会打乱 loader
  mod 的内部结构。
- 目录型与扁平型可以共存，`Store.listInstanceMods()` 两种都列。
- 全局 mod 池在 `Download/HSL/mods/`，导入到实例时复制进去。

## 2. 引擎侧契约（资源 mod）

在 `Main::start()` 实例化 autoload 之前，引擎 fork（`engine/godot` 的 `main/main.cpp`）会：

1. 读 `HSL_MODS_DIR`（回退 `HSTS_FILES_DIR/mods`、`user://mods`…）；
2. 对每个 `*.pck` 调 `ProjectSettings::load_resource_pack(pck, true, 0)`；
3. 读同名 `<stem>.json`，把 `autoload` / `script` 注册成 autoload；
4. 对没有注册脚本的 pack 打一行 `HSL mod: content pack mounted <path>`。

清单字段：

| 字段 | 含义 |
|---|---|
| `id` | mod 标识（= 文件名主干） |
| `name` / `version` / `author` | 展示用 |
| `has_pck` / `has_dll` | 载荷类型（缺失时由实际文件推断） |
| `autoload` / `script` | Godot autoload 名与脚本路径 |
| `affects_gameplay` / `dependencies` | 联机与 mod 一致性用（见 `multiplayer.md`） |

**为什么不用改 PCK**：autoload 只在启动时读 `project.godot`，脚本侧没有"挂载额外 pack"的
API。挂载 + `add_autoload()` 即可，Steam 的 `SlayTheSpire2.pck` 保持字节不变。

### 2.1 资源覆盖为什么有效：`.remap` 优先

`ResourceLoader::_path_remap()` 在打开 `path` **之前**检查 `path + ".remap"` 是否存在。mod
pack 只带 remap 边车就能把已有资源重定向到新的 `.scn`/`.ctex`，而
`load_resource_pack(pck, replace_files=true)` 让边车可见。实测（Diet 包 + 劣人TV）：

| 检查 | 结果 |
|---|---|
| 挂载前 `res://scenes/creature_visuals/silent.tscn.remap` | 不存在 |
| 挂载后 | 存在，指向 `res://.godot/exported/…-silent.scn` |
| 5 个被 remap 的场景 `ResourceLoader.load()` | 全部成功 |
| 挂载后基础 UID 仍可解析 | ✅ |

### 2.2 已知坑（已处理）

| mod pack 里的文件 | 影响 |
|---|---|
| `.godot/global_script_class_cache.cfg` | 会**覆盖**基础全局类表（实测 72 → 0）。引擎侧挂载前快照、挂载后 `restore_global_class_list()` |
| `.godot/uid_cache.bin` | 无害：`load_from_cache(false)` 是合并语义 |
| `project.binary` / `project.godot` | 惰性：`_load_resource_pack()` 不会重读项目设置 |

## 3. `ModManager`：C# mod 的发现与门控

1. 递归扫描 `<modsDir>`，对每个目录里的 `*.json` 清单做 `TryLoadMod`；
2. 清单里的 `id` / `version` / `has_dll` / `dependencies` 决定加载顺序与依赖检查；
3. **门控**：`settings.save` 里 `mod_settings.mods_enabled` 与每个 mod 的 `is_enabled` 必须
   为真，否则 `PlayerAgreedToModLoading == false` 时整体跳过（首次进「模组」界面同意后才会
   写盘）；
4. `has_dll` 的 mod 需要真实托管运行时（`Assembly.LoadFrom` + JIT + Harmony）；
5. 版本校验依赖实例根目录的 `release_info.json`（游戏版本由它给出）。

## 4. 智能导入规则

启动器的导入入口接受**任意混合**的 `.zip` / 文件夹 / 裸 `.pck` / `.dll` / `.json`
（拖拽走 `DropImport.ets`，手动入口走 `ModImport.ets` 的 `importModsInto()`）：

| 情况 | 处理 |
|---|---|
| 多层套壳（`SomeMod.zip → SomeMod/BaseLib/BaseLib.json`） | 递归找"直接含清单或含 `.pck`/`.dll`"的目录作为 mod 根，套壳目录自动跳过 |
| 一个压缩包含多个 mod | 每个 mod 根各自安装；扁平目录里并排的多个 mod（`BaseLib.json` + `BaseLibCompatibilityHelper.json`）按文件主干拆分 |
| loader mod（`3747602295/mod_manifest.json` + `compat/` + `shared/`） | 安装成 `mods/<id>/`，**内部子目录逐字节保留**，绝不拍平 |
| 清单缺 `id` | 依次回退：`pck_name` → `.dll` 主干 → `.pck` 主干 → `name` → 目录名 |
| 清单缺 `has_pck` / `has_dll` / `name` / `version` | 按实际文件推断，`name` 回退 id |
| 裸 `.pck` / `.dll`，没有清单 | 自动生成 `<id>.json` |
| 根级 `.pck`/`.dll` 文件名与 `id` 不一致 | 重命名为 `<id>.pck` / `<id>.dll`；嵌套文件不动 |
| 同一目录多份清单 | 只保留一份（有原名保留原名，否则写 `<id>.json`） |
| 扁平资源 mod（只有 `.pck` + `.json`） | 装成扁平 `mods/<id>.pck` + `mods/<id>.json` |
| 有 `.dll` 或有子目录 | 装成目录 `mods/<id>/`，结构原样 |
| 单独选了 `.json` 但没带 `.pck`/`.dll` | 跳过并提示"缺少对应的 .pck/.dll" |

安装完成后 UI 会列出每个 mod 的类型与所有自动修复项（例如 `BaseLib（id ← pck_name）`）。

## 5. ARM64 兼容层

DLL mod 的链路是 `hostfxr → coreclr → sts2.dll → GodotPlugins → ModManager →
Harmony.PatchAll`。这条链上有四处平台差异，全部在**暂存副本**上修补，Steam 目录与 mod 本体
都不改（实现见 `scripts/_hslbin.py` / `stage_dotnet.py`）。

### 5.1 PE 机器字 `0x8664 → 0xAA64`

`sts2.dll` / `Steamworks.NET.dll` 是 PE32+ + `ILONLY` + `Machine=0x8664`。CoreCLR 的 binder
对 PE32+ 图像**只按机器字判架构**（即使 ILONLY），arm64 进程会以 `ERROR_BAD_FORMAT` 拒绝，
表现为 `GodotPlugins` 初始化失败。`patch_pe_x64_il_to_arm64()` 只对"PE32+ + ILONLY + 无
R2R/ILLIBRARY + 非强名称签名"的 DLL 翻转这两个字节并清零 `CheckSum`。

### 5.2 musl soname → `libc.so`

所有原生 `.so` 的 `DT_NEEDED` 是 `libc.musl-aarch64.so.1`，OHOS 只有 `libc.so`。
`patch_musl_libc()` 在 `.dynstr` 里原地改写（同长度 NUL 补齐，文件大小与偏移不变），改完重新
解析断言零残留。

### 5.3 `0Harmony` 的两处 IL 补丁

| 位置 | 改动 | 原因 |
|---|---|---|
| `PlatformDetection.OSKind` 判定 | Posix → Linux（2 字节） | Harmony 按 `OSKind` 选 POSIX 实现，OHOS 上报 Posix 但缺少部分 Linux 语义 |
| `PlatformDetection.DropLibrary` | 直接返回 `MONOMOD_HelperDropPath`（3 字节） | MonoMod 会 `dlclose` 自己抽出的 helper；OHOS 沙箱没有 `/tmp`，也不允许从数据目录 `dlopen` |

### 5.4 `libmm_exhelper.so`

MonoMod 运行期会把 `libmm_exhelper` 写到临时目录再 `dlopen`——这条路径在 OHOS 上不可用。
构建时从 `0Harmony.dll` 里把它抽出来（`exhelper_linux_arm64.so`，约 4 KB），用
`patchelf --add-needed libgcc_s.so.1 --add-needed libc.so` 补上依赖，然后**随运行时 zip 的
`libs/` 一起分发**（3.0 不再放进 HAP）。`hsl_runtime.cpp` 通过

```
MONOMOD_HelperDropPath=<filesDir>/runtimes/coreclr/libs/libmm_exhelper.so
```

告诉 MonoMod 直接用这个文件。缺这两条 `NEEDED` 会得到
`_Unwind_RaiseException: symbol not found`，Harmony 的每个包装器都会失败。

### 5.5 .NET 运行环境

由 `crash_guard.cpp`（`hsts_host_boot()`）与 `napi_init.cpp` / `hsl_runtime.cpp`
（`apply_runtime_env()`）在进入引擎前注入。顺序有意义：`crash_guard.cpp` 最先跑（重定向
stdout/stderr、装信号处理、设 GC 上限），后面两层不会覆盖 GC 的两个保留值。

| 变量 | 值 | 原因 |
|---|---|---|
| `DOTNET_GCHeapHardLimit` / `DOTNET_GCRegionRange` | `100000000`（hex，**4 GiB**） | **是设了值的，不是"不设置"**。region GC 默认按 `max(256 GB, 2×物理内存)` 预留虚拟地址，OHOS 沙箱直接 `ENOMEM`，GC 在托管代码跑起来之前就 `E_OUTOFMEMORY`。RhConfig 按**无 `0x` 前缀的十六进制**解析 |
| `TMPDIR` / `TMP` / `TEMP` | `<filesDir>/tmp` | 沙箱默认没有可写临时目录 |
| `HOME` | `<files>/` | CoreCLR/hostfxr 会往 `HOME` 写东西 |
| `DOTNET_SYSTEM_GLOBALIZATION_INVARIANT` | `1` | OHOS 没有 ICU |
| `DOTNET_EnableDiagnostics` | `0` | 没有 EventPipe/IPC socket |
| `DOTNET_EnableWriteXorExecute` | `0` | 双映射/memfd 路径被内核拒绝 |
| `DOTNET_gcServer` / `gcConcurrent` / `GCNoAffinitize` / `GCHeapCount` | `0` / `0` / `1` / `1` | workstation GC，避免线程亲和与大保留 |
| `HSL_MANAGED_DIR` / `HSL_DOTNET_LIBS` / `HSL_PACK_LIBS` | `runtimes/coreclr/managed` / `…/libs` | hostfxr 自包含模式（`find_hostfxr()` 与 API 程序集目录） |
| `COREHOST_TRACE` | 仅 `HSL_DOTNET_TRACE=1` 时开 | trace 写 `<logDir>/hostfxr.log`，默认关闭以加快启动 |

> 这些 `DOTNET_*` 是"让 CoreCLR 能起来"的必需值，**不是性能旋钮**。
> `gcConcurrent=1` / `TieredCompilation=0` 之类的调优全部实测更差或崩溃，
> 见 `performance.md` §4.4。

## 6. 内置辅助 mod

启动器的「性能优化」选项会写 `user://` marker，从而开关这几个随包内置的 mod
（`Store.BUILTIN_MOD_KEYS`，不算用户 mod、不出现在可删除列表里）：

| mod | 作用 | marker | 默认 |
|---|---|---|---|
| `HslGcTune` | 从 `PreloadManager` 的编译器状态机里删掉 3 处 `GC.Collect()` | `user://hsl_gctune.on` | 开 |
| `HslVfxPrewarm` | 空闲帧把 VFX 场景实例化并真画一帧 | `user://hsl_vfxprewarm.on` | 开 |
| `HslPerfProbe` | C# 探针：帧间隔/GC/alloc/pause、Harmony 计时、`BENCH` | `HSL_PERF_PROBE=0` 关 | 跟随性能选项 |

## 7. 已验证的 mod

真机（MateBook Pro S，HarmonyOS PC，arm64）实测：多个 mod 同时加载、60 FPS、零崩溃。

| mod | 类型 | 结果 |
|---|---|---|
| `BaseLib` | DLL | `[BaseLib] Applied 287 patches successfully, 0 failed`，主菜单出现「模组配置」 |
| `BaseLibCompatibilityHelper` | DLL | 正常加载 |
| `RitsuLib`（`STS2-RitsuLib`） | DLL + `compat/`、`shared/` | 正常加载（目录结构必须原样保留） |
| `RandomForeseer` | DLL + `lib/<ver>/` | 正常加载 |
| `LexNinja2` / `LieRenTVmod` | 角色 / 资源 | 正常 |
| `HslLanMultiplayer`（本仓库 `mods/hsl-lan-mp/`） | DLL | 改写 ENet join 目标，见 `multiplayer.md` |

启动日志的判据：

```
Found mod manifest file …
Loading assembly DLL …
Finished mod initialization for 'BaseLib'
[BaseLib] Applied 287 patches successfully, 0 failed
--- RUNNING MODDED! --- Loaded 4 mods (4 total)
```

## 8. 自己写一个 mod

**资源 / 脚本 mod**（仓库自带 `mods/hsts_tuning/`：渲染倍率 + 特效密度）：

```
mods/<id>/mod.json   {"id":"…","name":"…","version":"1.0","autoload":"Name","script":"res://mods/<id>/main.gd"}
mods/<id>/main.gd    作为 autoload 单例加载的 Node 脚本
mods/<id>/…          任意资源（贴图/场景），路径前缀 mods/<id>/
```

```bash
py -3 -I scripts/build_mod_pck.py --src mods/<id> --out build/mods
# 产出 <id>.pck（内部路径前缀 mods/<id>/）与 <id>.json（引擎读的边车清单）
py -3 -I scripts/pck_mod_check.py --base <game.pck> --mod build/mods/<id>.pck
```

**C# mod**：按游戏习惯写一个 `.csproj`（`net9.0`），清单 `has_dll: true`，把编译产物命名为
`<id>.dll` 与清单放在同一目录即可（参考 `mods/hsl-lan-mp/`）。注意 `min_game_version`、
依赖声明，以及 `affects_gameplay` 对联机的影响。

## 9. 兼容性矩阵

| mod 形态 | 3.0（CoreCLR） |
|---|---|
| 贴图 / 字体 / 本地化 PCK（覆盖已有路径） | ✅ |
| autoload 脚本 PCK | ✅ |
| 新增角色/卡牌/遗物（需要 `ModManager` 注册） | ✅（走 C# mod） |
| 任意 `.dll`（Harmony / 纯 IL） | ✅ |
| `.pck` + `.dll` 混合 | ✅ |
| 带 `lib/`、`compat/` 子目录的 loader mod | ✅ |
| x64 非 ILONLY（ReadyToRun）程序集 | ❌ 需要 arm64 版本 |

`x64-IL`（PE32+ 且 ILONLY）不是问题：暂存时会翻转机器字，见 §5.1。
