# Runtime contract（`runtime_manifest.json`）

HSL 3.0 的 HAP 里**没有引擎、没有 .NET、没有 FMOD/Spine**。游戏需要的整份原生载荷
（可选的托管程序集）以**一个普通 zip** 交付，解包到 `<filesDir>/runtimes/<channel>/`，
再由进程内 ELF 加载器映射（见 `architecture.md` §2）。频道名 `channel` 只决定
**放哪里 / 找哪个 zip**；这份 `runtime_manifest.json` 才描述**载荷是什么**。

```
runtimes/<channel>/
  libs/                     .so（entry lib 必须是其中之一）
  managed/                  可选：.NET 程序集（仅 monoEnabled=true）
  runtime_manifest.json     本文件的契约
  .ready                    解包戳记（zip size+mtime、条目数、entry 大小）
```

## 1. 字段

除 `format` 外全部可选；缺省值就是 2.x/3.0 的 CoreCLR 行为。

| 字段 | 类型 | 默认 | 谁读 | 含义 |
|---|---|---|---|---|
| `format` | string | — | 脚本 | 契约版本，当前 `hsl-runtime-zip-v1` |
| `channel` | string | `coreclr` | launcher | 频道名，决定目录与 `<filesDir>/hsl-runtime-<channel>.zip` |
| `runtimeKind` | string | `godot4` | `hsl_runtime.cpp` | 运行时**家族**：`sts2` / `godot4` / `godot3` /（未来）`renpy` / `rpgmaker`。只用于诊断与 argv 决策 |
| `displayName` | string | — | launcher UI | 长名称，如 `CoreCLR (.NET 9 + Godot 4.5)` |
| `shortLabel` | string | — | launcher UI | 短标签，如 `CoreCLR` |
| `entryLib` | string | `libs/libgodot.so` | loader | **入口库**（相对运行时根）。既决定"运行时是否存在"，也决定最后映射哪一个 `.so`；basename 参与所有跳过判断 |
| `preloadSystemLibs` | string[] | 内置清单 | `hsl_runtime.cpp` | 映射前用 `dlopen(RTLD_GLOBAL)` 拉进全局作用域的系统库（FMOD/Vulkan/rawfile…）。带 `/` 的按路径加载 |
| `loadOrder` | string[] | 内置清单 | `hsl_runtime.cpp` | `libs/` 内 `.so` basename 的**映射顺序**（entry lib 恒在最后）。非空时**完全取代**内置顺序 |
| `monoEnabled` | bool | 见下 | loader + launcher | 是否带托管侧。缺省时推断：`channel == "coreclr"` 或 `<root>/managed` 存在 → `true`，否则 `false` |
| `capabilities` | object | 全 false | launcher | `{dotnet, gdscript, fmod, spine, vulkan, opengl3}`，用于兼容性拦截 |
| `supportedEngines` | string[] | — | launcher/工具 | 该运行时**能跑的引擎**，如 `["sts2","godot4"]` |
| `supportedGames` | string[] | `["*"]` | launcher | 可运行的游戏 id 白名单 |
| `excludedGames` | string[] | `[]` | launcher | 明确不支持的游戏 id（如 universal 的 `["sts2"]`） |
| `defaultClArgs` | string[] | `[]` | `hsl_runtime.cpp` | 运行时**必需**的引擎参数（如 `--rendering-method mobile`）。合并进 `HSL_CL_ARGS_FILE`，已存在的 flag 不重复 |
| `env` | object | `{}` | `hsl_runtime.cpp` | 额外环境变量（`KEY: "value"`），在映射完成后 `setenv` |
| `version` / `created`（或 `builtAt`） | — | — | launcher/脚本 | 展示与校验用 |
| `engine_md5_stripped`（或 `engineMd5Stripped`） | string | — | `check_runtime_pack.py` | 剥离符号后的入口库 md5 |
| `files` | object/array | — | `check_runtime_pack.py` | 每文件 `{bytes|size, md5}`，解包后完整性校验 |
| `counts` / `zip` / `payload_origin` | — | — | 工具 | 构建统计，全部可选 |

### 两个消费者，同一份契约

- **`hsl_runtime.cpp`（C++，权威）**：先读 manifest，再判断"运行时是否存在"、映射顺序、
  `monoEnabled` 门控、`defaultClArgs`/`env` 合并。manifest 文件非空但缺失 `{`/`}`，或存在
  却读不出来时，打一条 `OH_LOG_WARN`（`HSLRuntime`）后回退到内置默认值——不再静默。
- **`scripts/check_runtime_pack.py`（构建期）**：`--runtime-zip` 读取同一份 manifest，按
  `entryLib`/`monoEnabled` 选择校验路径。

## 2. 兼容性矩阵

| `runtimeKind` | `monoEnabled` | 携带 `managed/` | 支持的引擎 | 状态 |
|---|---|---|---|---|
| `sts2` | `true` | 是（`sts2.dll` + BCL + 0Harmony） | STS2（CoreCLR/.NET 9 + Godot 4.5） | 出货 |
| `godot4` | `true` | 是 | STS2 / 任意 Godot 4 C# 游戏 | 出货（`coreclr` 频道） |
| `godot4` | `false` | 否 | 任意 Godot 4 GDScript 游戏 | 出货（`universal` 频道） |
| `godot3` | 任意 | 视载荷 | Godot 3 GDScript/C# | 规划，`entryLib: libs/libgodot3.so` |
| `renpy` / `rpgmaker` | `false` | 否 | Ren'Py / RPG Maker | 规划，需要自己的 NAPI 桥（见 §5） |

launcher 侧的判定顺序：`excludedGames` → `capabilities` → `supportedGames`。
`.so` 家族复用同一套 ELF 加载器，所以新运行时**只需要一个新的 entryLib + manifest**。

## 3. `HSL-universal-runtime`（Godot 4.5 GDScript）如何接入

`D:\py\HSL-universal-runtime\build_universal_runtime.py` 独立编译 Godot 4.5.1
（`module_mono_enabled=no`），产出 `dist/hsl-runtime-universal.zip`：

- `channel: "universal"`，`monoEnabled: false`，`entryLib: "libs/libgodot.so"`；
- `libs/` 只有 `libgodot.so` + `libc++_shared.so`；
- `defaultClArgs: ["--rendering-method","mobile","--rendering-driver","vulkan"]`；
- `excludedGames: ["sts2"]`，`capabilities.dotnet/fmod/spine = false`；
- 没有 `loadOrder`：走内置顺序，且因为 `monoEnabled=false` 会额外扫描 `libs/*.so` 里
  未列出的库（永远跳过 `libmm_exhelper.so` 与 entry lib）。

运行时侧由此得到的行为差异（全部来自 `monoEnabled` 门控）：

- 不设置 `HSL_MANAGED_DIR` / `HSL_DOTNET_LIBS` / `MONOMOD_HelperDropPath`；
- 不执行 `link_natives_into_managed()`（没有 `managed/` 需要 parity）；
- 不执行 hostfxr/Spine 自检；
- 解包后 `managed/` 缺失不是错误。

`napi_init.cpp` 侧：launcher 用 `extraArgs = "generic-godot"` 启动非 STS2 实例，于是
`HSL_FORCE_DOTNET` 不设置，STS2 的 Steam 中继参数（`--force-steam=off`、relay 探测）不发，
`--print-fps` 仍发（Godot 家族）。

## 4. 加载顺序与 STS2 的 `libmm_exhelper.so`

1. `preloadSystemLibs`（`dlopen(RTLD_GLOBAL)`），再 `link_natives_into_managed()`（仅 mono）。
2. `loadOrder` 非空 → 严格按它映射（跳过 entry basename），entry lib 最后。
   否则 → 内置 `kLoadOrder`（同样跳过 entry basename）。
3. **额外扫描**只在 `monoEnabled == false` 时进行，且永远跳过 `libmm_exhelper.so` 与 entry
   lib：那是 0Harmony/MonoMod 的**按需** helper（`MONOMOD_HelperDropPath` 指向它），
   提前 `dlopen` 会让 Harmony 补丁失效。

`runtimeKind` 与 entry basename 一起出现在错误信息里，所以"换了引擎但没换 NAPI 桥"会得到
一条可执行的报错，而不是 `symbol not found`。

## 5. 未来运行时（Godot 3 / Ren'Py / RPG Maker）

新增一个运行时的最小集合：

```
libs/lib<engine>.so        入口库（导出 godot_* 桥，或自带新桥）
runtime_manifest.json      entryLib / runtimeKind / loadOrder / monoEnabled / capabilities
```

- **Godot 3**：`runtimeKind: "godot3"`、`entryLib: "libs/libgodot3.so"`、`monoEnabled: false`
  （GDScript 载荷）；argv 方言与 Godot 4 相同，故 `--print-fps` 照发。
- **Ren'Py / RPG Maker**：`monoEnabled: false`、`runtimeKind: "renpy"/"rpgmaker"`，
  `defaultClArgs` 用来说明解释器参数，`env` 传 `RENPY_*` 之类。二者**没有** `godot_*`
  ABI：`hsl_runtime.cpp` 会以 `runtime kind '<kind>' from <path> does not export
  godot_init/godot_resize` 明确失败，直到 `napi_init.cpp` 增加对应桥（把 `godot_init`
  换成就绪入口即可，NAPI 函数名与签名保持不变）。
- **Godot 4 C#（非 STS2）**：`monoEnabled: true`，`capabilities.dotnet: true`，
  `entryLib: libs/libgodot.so`，`defaultClArgs` 指向自己的 `--main-pack`。

launcher 侧的运行时 UI（`Runtimes.ets`）只读 `monoEnabled` / `capabilities` /
`supportedGames` / `excludedGames` / `version|versionName`，所以新频道不需要改 ArkTS。

## 6. 校验

```bash
# 构建期：通用运行时（monoEnabled=false）
py -3 -I scripts/check_runtime_pack.py --runtime-zip D:/py/HSL-universal-runtime/dist/hsl-runtime-universal.zip

# 构建期：CoreCLR 运行时（libs/ + managed/ + hostfxr/coreclr 全量校验）
py -3 -I scripts/check_runtime_pack.py --runtime-zip build/release/v3.1.0/hsl-runtime-coreclr.zip

# 语法
py -3 -I -m py_compile scripts/build_runtime_zip.py scripts/check_runtime_pack.py
```

`--runtime-zip` 现在按 manifest 分流：`monoEnabled` 显式为 `false` → 跳过 `managed/` DLL 与
CoreCLR host 检查，只验证 `entryLib` 存在、`libs/*.so` 是 ELF64 AArch64、以及 manifest 的
每文件大小/md5。`engine_md5_stripped` 与 `engineMd5Stripped`、`created` 与 `builtAt`、
`bytes` 与 `size` 三种拼写都接受。

设备侧的运行时诊断在 `<filesDir>/runtime_boot.log`：

```
[hsl-rt] channel=<ch> runtimeDir=...
[hsl-rt] manifest entry=libs/libgodot.so kind=godot4 mono=1 loaded=1
[hsl-rt] lib libgodot.so mapped in ... ms span=... unresolved=0
[hsl-rt] manifest merged N defaultClArgs into .../cl_args.txt
[hsl-rt] engine ready: godot_init=0x... total_boot_ms=...
```
