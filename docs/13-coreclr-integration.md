# CoreCLR 接入：还剩什么

`docs/09`（WSL 交接）已经完成：补丁版 CoreCLR 已构建并落在
`build/hsl/runtime/native/`，源码改动归档在 `loader/coreclr/ohos-coreclr.patch`。
下面是**从“能初始化”到“DLL mod 真正可用”**之间剩下的全部工作，按依赖顺序。

## 阶段 1：确认 CoreCLR 能在设备上初始化（阻塞：设备离线）

探针已用新库重新打包（`build/hsl/probe/hsl-probe-unsigned.hap`，132 MB，含引擎
用于 loader 自测）。设备回来后：

```bash
py -3 scripts/sign_hap_hokit.py --hap build/hsl/probe/hsl-probe-unsigned.hap \
  --bundle com.sts2ohos.hslprobe --connect <ip>:<port>
hdc file send build/hsl/probe/hsl-probe-unsigned-hokit-signed.hap /data/local/tmp/probe
hdc shell "bm install -r -g -p /data/local/tmp/probe/hsl-probe-unsigned-hokit-signed.hap"
hdc shell "aa start -a ProbeAbility -b com.sts2ohos.hslprobe"
hdc file recv /data/app/el2/100/base/com.sts2ohos.hslprobe/files/probe.log build/probe.log
```

判据：

- ✅ `coreclr_initialize rc=0x0` + `managed Run() returned 49`（Harmony prefix/postfix 命中）
- ❌ 仍 `0x8007000E`：读 `stderr.log` 里的 `[pal-ohos]` 行——补丁已经打开了失败点诊断
  （`VIRTUALCommitMemory` / `VirtualProtect` 的 addr/size/nProtect/flags/errno）

这一关不过，下面全部无意义。

## 阶段 2：把游戏切到托管运行时

现在引擎走的是 AOT 回退（`sts2.so`）。切到 `hostfxr → coreclr → 加载 sts2.dll`
需要：

1. **pack 里补齐托管载荷**（新增 `managed/`）：
   - 来自 Steam `data_sts2_windows_x86_64/` 的 `sts2.dll`、`GodotSharp.dll`、
     `0Harmony.dll`、`*.deps.json`/`*.runtimeconfig.json` 以及 BCL（IL 与架构无关，
     arm64 上可 JIT）；
   - 逐步替换：先用完整 BCL 跑通，再按需裁剪。
2. **告诉引擎去哪找**：`GodotSharpDirs::get_api_assemblies_dir()` 指向
   `<pack>/managed/`；`libhostfxr.so` 的搜索路径含 `<pack>/libs/`。现有钩子
   （`HSL_ELF_LOADER` / `HSL_PACK_LIBS`）已能覆盖动态库，托管目录再加一个
   `HSL_MANAGED_DIR` 即可（`engine/patches/` 里加一个 hunk）。
3. **强制托管路径**：`modules/mono/mono_gd/gd_mono.cpp` 的三级回退
   （hostfxr → coreclr → AOT）在 `HSL_FORCE_MANAGED=1` 时跳过 AOT 分支。
4. **让 `ModManager` 能看到本地 mod**：它扫 `<exe_dir>/mods`，而 exe_dir 在只读的
   HAP 里。两条路：给引擎补丁加 `HSL_MODS_DIR`（我们自己的 loader 已在用同名变量）
   并复用现有扫描代码；或让 `OS::get_executable_path()` 返回沙箱路径。
5. **打开 mod 加载开关**：`settings.save` 的 `mod_settings.mods_enabled` 与每个 mod 的
   `is_enabled` 必须为真，否则 `PlayerAgreedToModLoading == false` 时全部跳过
   （PC 上实测过）。

## 阶段 3：启动器侧放开 `.dll`

- `GameStorage.publishMods()` 目前只镜像 `.pck` / `.json`，需要带上 `.dll`（以及
  ModManager 需要的其它文件，如依赖库）；
- `Store.listInstanceMods()` 已有 `kind: 'dll'` 标记与“DLL 不支持”徽章——切换后要
  改成“需要托管运行时（beta）”并按当前实例所选 pack 决定是否可启用；
- 导入面板的提示文案同步更新。

## 阶段 4：验证与回归

1. 用一个已知可用的 DLL mod（PC 上验证过能加载的那种，注意 `min_game_version` 与
   依赖）跑通 `Harmony.PatchAll`；
2. 确认 AOT/托管两条路径可切换（`sts2-stable` 用 AOT，`sts2-beta` 用 CoreCLR），
   互不影响；
3. 回归：PCK 资源覆盖 mod（劣人 TV）、联机中转、diet PCK 性能。

## 阶段 5：收尾

- 把 `HSL_FORCE_MANAGED` / `HSL_MANAGED_DIR` / `HSL_MODS_DIR` 三个开关写进
  `docs/11`，并把 `engine/patches/` 的补丁清单固化成可复现脚本；
- 更新 `docs/02-mods.md` 的兼容性矩阵（DLL 从 ❌ 变 ✅，并注明需要 beta pack）；
- 发布：`sts2-beta` 提升为正式 pack 之前，保持两个 pack 并存，由用户选择。

## 现在就能做的（不依赖设备）

- [x] 补丁归档到 `loader/coreclr/`（含构建配方与产物 sha256）
- [x] beta pack 补上 `libclrgc/libclrgcexp/libhostfxr/libhostpolicy`
- [ ] 写 `scripts/stage_managed.py`：从 Steam 目录 + BCL 生成 `<pack>/managed/`，
      产出 manifest 条目（下一步要做）
- [ ] 引擎补丁增加 `HSL_MANAGED_DIR` / `HSL_FORCE_MANAGED` / `HSL_MODS_DIR` 三个钩子
      （可以在拿到设备验证前先写完并编译通过）

---

## 2026-12-03 设备测试记录（引擎从 pack 启动）

逐步定位的结果，按发现顺序：

| 现象 | 原因 | 处理 |
|---|---|---|
| 首帧前闪退，`crash.txt` 显示 `libentry+0x203bc`，`stderr` 里 95 个 `OH_ResourceManager_*` 等未解析 | 平台库是 `libentry` 的 `DT_NEEDED`，只在它的局部作用域，`dlsym(RTLD_DEFAULT)` 看不到 | `engine_loader.cpp` 在映射引擎前把 `librawfile.z.so` 等 14 个平台库 `dlopen(..., RTLD_GLOBAL)` 提升到全局 |
| `SIGTRAP` 于 `__cfi_slowpath_diag`（`OS_AudioWriteCB`） | OHOS 系统库对“引擎里的回调”做 CFI 校验，而 pack 里映射的代码不在 CFI shadow 中 | 临时 `HSL_AUDIO_DUMMY=1`（`engine/patches/audio_dummy.py`）；正解见下 |
| `pc=0`（`OS_VSyncThread`） | 同上，系统回调进入未注册代码 | 待做回调中转（下） |
| GDExtension 仍走原生 `dlopen`，`Xpm check failed`/`Permission denied` | 引擎补丁用 `dlsym(RTLD_DEFAULT)` 找 `hsl_elf_*`，但 `libentry.so` 是 NAPI 模块，符号不在全局作用域 | 补丁改为先 `dlopen("libentry.so")`，再退回绝对路径 `/data/storage/el1/bundle/libs/arm64/libentry.so`（`engine/patches/elf_loader.py` 已同步） |

验证到的最新状态：扩展（FMOD/Spine）已通过 `hsl_elf` 加载（`[hsl] open_dynamic_library …`
出现、`weak-null` 日志正常），日志里只剩 Sentry 的“无 openharmony 条目”旧噪声；
崩溃点推进到 autoload 阶段，`SIGSEGV addr=0x746f646f67357e`（看着像把字符串当指针用）。

### 下一步（按优先级）

1. **定位 autoload 阶段的 `addr=0x746f…`**：给 `Main::start()` 的 autoload 实例化循环加标记，
   确认是哪一个 autoload（FMOD 的 GDScript / Sentry 的 C# 脚本）。
2. **系统回调中转**：在 `libentry` 里提供 trampoline（它是 HAP 内正常注册的 DSO），
   引擎通过宿主登记回调，`OH_NativeVSync_RequestFrame` / 音频写回调都指向 trampoline，
   由它转发到 pack 里的引擎。这样 CFI 墙一次性解决，也能恢复真实音频。
3. **C# AOT 载荷**：日志里 `Can't open dynamic library: …/sts2.so` 已改成走 loader 的路径，
   但仍需确认 `try_load_native_aot_library()` 取到的是 pack 里的 `sts2.so`（`HSL_PACK_LIBS`
   候选已覆盖 `libs/`、`libs/../payload/` 与去 `lib` 前缀的别名）。

---

## 2026-12-03 追加：C# 模块没有被初始化

在扩展加载、mod 挂载都正常之后，崩溃点定位到 `Main::start()` 的 autoload 常量遍历：

```
[hsldbg] Main::start begin
[hsldbg] M1 arg-parse done
[hsldbg] M2 before add_custom_loaders
[hsldbg] M3 after add_custom_loaders
[hsldbg] M5 mods mounted
[hsldbg] M4 before autoloads
*** FATAL SIGNAL 11 ... thread=OS_VSyncThread addr=0x746f646f67357e
```

关键事实：

1. 游戏 PCK 的 `application/config/features` 只有 **`4.5` / `C#` / `Mobile`**，没有 `dotnet`
   （从 `project.binary` 里直接解析出来的）。
2. `GDMono::should_initialize()` 判定的是 `OS::has_feature("dotnet")`，于是 .NET 模块**跳过初始化**；
   但 `CSharpLanguage` 仍然被注册，`ScriptServer::init_languages()` 之后 C# 语言处于未初始化状态。
3. autoload 第一趟“注册全局常量”就会调用 `CSharpLanguage::add_global_constant()` →
   进入未初始化的 GDMono → 空指针/野指针（`addr=0x746f646f67357e` 看起来是把字符串当指针）。
4. 我加过 `HSL_FORCE_DOTNET=1`（引擎侧 env 门控）强制进入 `GDMono::initialize()`，
   结果崩溃提前到 `Main::setup2()` 内部（`GDMono::initialize()` 打印之前），说明
   **hostfxr / coreclr / AOT 三条路都没走通**，需要先把 `.NET` 载荷真正装起来：

   - `libhostfxr.so` / `libhostpolicy.so` 目前只在 **beta** pack 里（稳定 pack 没有）；
   - AOT 载荷 `sts2.so` 已经在 pack 的 `payload/` 下，且 `HSL_PACK_LIBS` 候选覆盖了它，
     但 `try_load_native_aot_library()` 是否被调用、`GodotSharpDirs::get_api_assemblies_dir()`
     指向哪里，还没有打印确认（下一步就是在 `GDMono::initialize()` 里把这三条分支的
     结果和路径全部打出来）。

因此下一步是把 **beta pack（含 coreclr/hostfxr + 完整托管程序集）** 作为引擎来源：
`active.json` 指向 `sts2-beta`，用 `HSL_PACK_LIBS` 让它加载 `libhostfxr.so`，
再打开 `HSL_FORCE_DOTNET=1`，观察 `GDMono::initialize()` 的三段日志。
这也是 `docs/12` 里把 beta pack 定位为“DLL mod 试验载体”的原因。

---

## 2026-12-03 追加 2：loader 的 ABS64 少了 addend

`R_AARCH64_ABS64` 必须是 `S + A`，我们之前和 `GLOB_DAT`/`JUMP_SLOT` 共用了一个分支、丢掉了
addend。症状很有辨识度：崩溃地址像 ASCII 字符串（`0x746f646f67357e`），因为被指向了
符号名/字符串表附近。修掉之后：

```
[hsldbg] .NET assemblies_dir=/data/storage/el1/bundle/libs/arm64
[hsldbg] .NET aot attempt
```

说明 `GDMono::initialize()` 终于跑起来了（此前连第一行日志都到不了）。同时暴露了三个新问题：

1. `HSL_MANAGED_DIR` 没生效：`assemblies_dir` 仍是 `HAP/libs/arm64`。需要确认
   `engine_loader.cpp` 里的 `file_exists(<pack>/../managed/sts2.dll)` 判定，以及
   `DirAccess::dir_exists_absolute()` 对公共目录（下载目录 ACL）的结果。
2. `load_hostfxr()` 用的是直接 `dlopen("libhostfxr.so")`，不走我们的
   `open_dynamic_library` 钩子，所以 pack 里的 `libhostfxr.so` 找不到；要把 hostfxr
   也接到 loader 上（或在 hostfxr 搜索路径里加 `<pack>/libs`）。
3. 音频写回调再次撞上 **CFI 墙**（`SIGTRAP @ __cfi_slowpath_diag`），说明
   `HSL_AUDIO_DUMMY=1` 没让引擎切到 Dummy —— 这是当前唯一挡住后续观察的问题。

下一步顺序：先让音频真正 Dummy（查 `audio_driver` 是否被 cmdline/`AudioDriverManager`
抢先决定），再修 hostfxr 与 managed 目录，然后观察 AOT/hostfxr 两条路的完整日志。
