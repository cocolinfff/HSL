> 独立仓库说明（2026-12-03）：本文档记录迁移过程，路径中的 `HSL/` 前缀在本仓库里
> 已去掉；引擎/AOT 流水线仍在上游移植树，其余脚本均为仓库内相对路径。

# HSL 迁移：前期调研与修订计划

> 目标（来自根目录 `HSL.md`）：把 Hsts1 从 **NativeAOT 单体构建** 重构为
> **ArkTS 启动器壳 + CoreCLR 动态运行时 + 外置游戏/Mod 数据包** 三层架构。
>
> 本文是动手前的调研结论。所有 HSL 相关内容只写入 `HSL/`，不改动现有可玩链路
> （`build/dist/sts2.so` + `build/hap-payload/` + `scripts/*` 属于现网 AOT 分支，
> 迁移期间保持可用，作为回退）。

## 决策（2026-12-02）：走方案 B —— 壳 + 外部 runtime pack

- **壳 HAP**：纯 ArkTS/ArkUI + NAPI 桥 + 自研 ELF loader，目标 ~10 MB，不含引擎/运行时。
- **runtime pack**：libgodot / coreclr / BCL / FMOD / Spine 作为数据，通过网络下载、
  文件导入或局域网传输到 `files/runtime/<id>/`，带 manifest + SHA-256；和启动器更新解耦。
- **加载**：OHOS MAP_XPM 使 `dlopen(filesDir)` 不可用（已实测），必须用自研 ELF
  loader（匿名 mmap + mprotect RX + 重定位）。真机已用最小 loader 成功加载数据目录
  的 .so 并调用其导出函数（见 `docs/00-feasibility.md`）。
- 代价：loader 需要补 TLS/TLSDESC/IFUNC/异常注册；`libgodot.so` 有 582 条 TLS 重定位。
- 许可证：amcl 的 loader 是 GPL-3.0-only，**只参考约束、不拷贝代码**。

## 执行记录（联机中转 + mod，2026-12-03）

- 启动器：修复 `exists()` 自递归（导致实例/版本列表恒为空），现在能看到实例、
  `运行时 sts2-dev`，`启动` 走 `prepareLaunch` → 写 `mp_host.txt`、镜像 mods、启动 `GameAbility`。
- 联机中转：换用带补丁的 AOT 载荷 `build/dist/sts2.stripped.so`（含
  `LanMultiplayerPatches`），宿主日志确认
  `lan multiplayer host=... (from /data/storage/el2/base/files/mp_host.txt)`。
  PC 侧 `build/relay/HstsRelay-win-x64.zip`。
- Mod：引擎 mod loader（`HSL/phase3-mods/patch_mod_loader.py`）挂载
  `<base>/mods/*.pck` 并注册 autoload；`hsts_tuning` 实测加载，
  `render scale 0.50 / vfx density 1.00`。
- 注意：runtime 模块里的 `crash_guard.cpp` 之前是旧副本（没有 `export_lan_host`），
  `build_launcher.py` 现在每次从 `build/host` 同步宿主源码。

## 执行记录（原版 PCK 已跑起来，2026-12-02 夜）

- 数据根统一到 **个人/下载/HSL**（`Environment.getUserDownloadDir()/HSL`），
  游戏、runtime pack、实例、Mod 都在这里；壳仅在启动时把 PCK 缓存到
  `el2/base/files/games/dev/game.pck` 供 `:game` 进程读取（Download 映射在游戏进程不可见）。
- 引擎兼容补丁（`HSL/phase2-engine/patch_compat_extensions.py`）：原版 PCK 没有
  `openharmony.*` GDExtension 条目时回退到 `android.release.arm64` 的文件名，
  由 `OS_Unix::open_dynamic_library` 的 exe_dir 回退在 HAP libs 中找到 .so。
  真机：原版 PCK + `FMOD Sound System: Successfully initialized`，无 Spine 类错误，
  不再需要 patched PCK（渲染倍率等改动随之消失）。
- 壳 HAP 1.4 MB；runtime HAP 207.9 MB（Godot + AOT 载荷，仍作为独立 HAP 安装）。
- 仍缺：`libentry` 去 `libgodot` NEEDED + ELF loader 的 TLS/TLSDESC，才能让引擎也变成
  外部 runtime pack（零安装）。

## 执行记录（B 步骤 1+2 已落地）

- **runtime pack 规范与构建**：`HSL/scripts/build_runtime_pack.py`
  - zip 内 `runtime.json`（id/version/abi/entry/payload/digest + 每文件 size+sha256）、
    `libs/`、`payload/`、可选 `managed/`。
  - 当前 pack（`--id sts2-dev`）：6 文件 225.5 MB，zip 71.0 MB。
- **壳的运行时管理**（纯 ArkTS）：`entry/src/main/ets/common/Runtime.ets`、`pages/Runtime.ets`
  - URL 流式下载（`requestInStream` + `dataReceive`）、`DocumentViewPicker` 导入 zip、
    逐文件 SHA-256 校验、staging → `runtime/<id>/` 原子发布、`active.json`、删除/切换。
- **调试 LAN 通道（无 UI）**：`common/LanInbox.ets` + `HSL/scripts/push_runtime.py`
  - TCP 48700，`HSL1 <name> <size>
` + 数据，按 1 MB 背压 ack，收完自动解压/校验/安装。
  - 真机实测：71 MB/1.3 s，解压+6 文件校验 ~2 s，安装成功并落到
    `haps/entry/files/runtime/sts2-dev`（215 MB）。
- **发现（影响后续）**：多 HAP bundle 里 `context.filesDir` 是 **per-HAP** 的
  （`el2/base/haps/entry/files`），不是共享目录。因此 game ability 必须和壳在同一个
  HAP 里，才能用同一份 runtime pack。后续把 `GameAbility` 迁回 `entry`，引擎不再链接进
  HAP，改由 loader 从 runtime pack 启动。
- 壳 HAP 仍为 **1.3 MB**；默认构建只产壳，Godot 开发宿主 HAP 需
  `build_launcher.py --with-devhost`（临时，loader 接通后删除）。
- 还差：ELF loader 的 TLS/TLSDESC/IFUNC/异常注册；libentry 去 `libgodot` NEEDED；
  引擎从 `entry` 的 files dir 启动。

## 执行记录（阶段 0 + P4 已落地，P2 暂缓）

- **阶段 0 探针已产出**：`HSL/phase1-coreclr/`
  - 官方 `linux-musl-arm64` runtime pack 解包（`HSL/scripts/fetch_runtime.py`）。
  - 三个 shim（`HSL/scripts/build_shims.py`）：`libc.musl-aarch64.so.1`（空 DSO 满足
    NEEDED，libc 符号由 OHOS 全局 libc 解析）、Alpine `libstdc++.so.6`/`libgcc_s.so.1`、
    `libhslshim.so`（syscall 拦截 NUMA/membarrier、`secure_getenv`、
    `pthread_getaffinity_np`、abort 现场）。
  - `probe.cpp`：rawfile 解包 TPA → dlopen coreclr → `coreclr_initialize` →
    `coreclr_create_delegate` → 托管 `HslProbe.Entry.Run()`（Harmony PatchAll +
    `Target(21)==42`）。
  - 产物 `build/hsl/probe/hsl-probe-unsigned.hap`（93.6 MB，versionCode 7000002）。
  - **待真机**：需要 HoKit 签名密钥口令，或用户在 HoKit UI 重签。
- **P4 启动器已产出**：`HSL/phase4-launcher/`
  - 纯 ArkTS/ArkUI（无 Web、无三方 UI 库）；`EntryAbility` 启动器 + `GameAbility`
    （`process: ":game"`）双进程；启动器进程不加载 `libentry.so`/`libgodot.so`。
  - 页面：实例列表、导入（文件夹 / zip / 手输路径）、实例设置（版本、缩放、联机
    IP、Mod 文件）、日志（crash/stderr/stdout 及 `.prev`）、游戏页（沿用已验证的
    XComponent + 输入桥）。
  - 数据布局：`versions/<vid>/{meta.json,game.pck,data/}`、
    `instances/<iid>/{instance.json,mods/}`、`active/game.pck`（启动时 symlink 到所选
    版本，`_cl_` 固定指向它）。
  - 产物 `build/hsl/launcher/hsl-launcher-unsigned.hap`（228.5 MB，**不含 1.9 GB PCK**，
    versionCode 7000003）。
  - 构建：`py -3 -I HSL/scripts/build_launcher.py`。

---

---

## 一、现状盘点（有证据的事实）

### 1.1 已跑通的（远超 `HSL.md` 的起点假设）

| 能力 | 证据 | 对 HSL 的意义 |
|---|---|---|
| 设备 JIT/RWX 可用 | `README.md`、`docs/DEVICE.md`：MOR-M1 上 `Hunciv` 的 `ALLOW_WRITABLE_CODE_MEMORY` 已授予（state 0） | HSL 的 CoreCLR 路线在设备能力上成立 |
| 4.5.1 引擎 OHOS 移植完成 | `build/engine-src/`、`build/hap-payload/libgodot.so`(97 MB)、`scripts/patch_engine.py`(27 补丁) | HSL Phase 2 的引擎主体工作已完成 |
| 引擎已有 **hostfxr → coreclr → AOT** 三级回退 | `build/engine-src/modules/mono/mono_gd/gd_mono.cpp:641-665`（`load_hostfxr` / `load_coreclr` / `try_load_native_aot_library`）；`initialize_coreclr_and_godot_plugins()` 已存在 | **HSL Phase 2 的“动态引导”分支不用新写**，只需供上运行时可执行文件并让路径可见 |
| HAP 构建/签名/安装/启动/日志/回捞 | `scripts/build_hap.py`、`sign_hap.py`、`sign_hap_hokit.py`、`run_device.py`、`build/device/*.hap` | Phase 1/4 的工程链现成 |
| 真机可玩、已进战斗 | `build/device/shot17.jpeg`（玩家回合/出牌）、`build/device/hilog-20261202-012928.txt`（`NRun`、`Preloading 'characters=IRONCLAD'`）、`release/unsigned/sts2-ohos-port-1.0.0-stable-arm64-unsigned.hap`(2.1 GB) | HSL 的验收基线已存在，迁移可用“行为对拍”而不是重建 |
| FMOD 出声 | `docs/GDEXTENSIONS.md` §6；`build/hap-payload/libGodotFmod.android...so` + `libfmod*.so`；官方 OHOS 2.03.06 包 | Phase 3/4 不需要再碰音频库 |
| Spine 已加载 | 最新 hilog 里 `Spine*` 错误为 0（`hilog-20261202-012928.txt`），payload 内 `libspine_godot.android...so` | 同上 |
| PCK 只在 build 里改 | `build/pck/SlayTheSpire2.ohos.pck`(1.9 GB)、`_cl_` 的 `--main-pack` 指向 rawfile、`scripts/stage_payload.py` | Phase 3 的 compat 包策略要从“改主 PCK”换成“叠加/运行时装” |
| 三通道证据层 | `host/overrides/entry/src/main/cpp/crash_guard.cpp`、`patch_host.py`、`stdout.log/stderr.log/crash.txt` | CoreCLR 静默死亡时同样靠它 |
| NativeAOT 静态织入 | `patches/STS2Ohos/*.cs`(20 补丁，1548 行)、`tools/StS2Patcher`、`scripts/weave-and-aot.sh`、`aot/` | Phase 3 要迁移/替换的知识都在这里 |
| 运行时包已在本机 | `downloads/microsoft.netcore.app.runtime.linux-musl-arm64.9.0.17.nupkg` 内含 `libcoreclr.so`(7.1 MB)、`libclrjit.so`、`libhostfxr.so`、`libhostpolicy.so`、`libSystem.Native.so` 与 BCL | **HSL Phase 1 的“自编 coreclr”不一定是必要前置** |

### 1.2 现存问题（与 HSL 相关）

- 音乐 bank 加载失败：`res://banks/desktop/act1_a2.bank`（3 次重试后放弃）。
  当前是 `libGodotFmod.android...so`，bank 路径含 `desktop`，属路径/平台分支问题，
  HSL 迁移不应继承。
- `BPTC_RGBA` 逐张转 RGBA8（GPU 不支持 BCn），影响加载时间，非阻塞。
- `Custom cursor shape not supported`（DisplayServer 限制），非阻塞。
- Steamworks 未初始化 → 走离线降级日志（`Cannot initialize Steam Input...`）。
- `runtime/` 目录当前为空；`release/` 只有 1.0.0 未签名 HAP；无 git 仓库。

---

## 二、`HSL.md` 五阶段 vs 现状

| HSL 阶段 | 现状 | 判断 |
|---|---|---|
| P1 `libcoreclr.so` + 0Harmony 真机 PoC（HSL 称“生死线”） | **未做**。仓库只有 ILCompiler/AOT 经验；无 coreclr 验证工程。但官方 `linux-musl-arm64` runtime pack 已在本机，含 coreclr/jit/hostfxr/BCL | 仍是生死线，但**不必先自编 runtime**：先用官方包验证，失败再按 `dotnet/runtime#132866` 打补丁 |
| P2 引擎宿主改为动态引导 coreclr | 引擎移植完成；`gd_mono.cpp` 已有 hostfxr/coreclr 分支；当前走 AOT 是因为 HAP 里只有 `sts2.so` | **只剩“供文件 + 路径/环境适配 + 信号链”**，不是重写 `gd_mono.cpp` |
| P3 Cecil 织入 → 运行时 `STS2OhosCompat.dll`（Harmony）+ ModLoader + `port_compat.pck` | 20 个 `[Switch*]` 补丁 + 静态织入器；mod 为零；PCK 是整包改写 | **最重的活**：20 个补丁逐个 Harmony 化（ModelDb 718 行最险）；mod 加载要从零做；PCK 叠加机制需实验确认 |
| P4 ArkTS 双进程启动器（`:game`）+ 导入/实例/Mod/图形 UI + HAP 瘦身 | 宿主是模板改的**单 Ability**（`EntryAbility` + `XComponent`）；payload 2 GB 塞 HAP；无 UI | 从零做 UI/进程拆分，但签名、hdc、HoKit 侧载已通，卡点少 |
| 构建脚本收敛 | `build_hap.py` 要求本地有 2 GB PCK 与 `STS2_DIR` | 需改成“通用 HAP + 用户导入” |

**结论**：`HSL.md` 的分阶段依赖判断基本正确，但对 P2 的工程量估计过高（引擎侧已具备），
对 P1 的路径可以更省（官方 runtime pack），对 P3/P4 的隐藏成本（PCK 叠加、ACL 重签、
实例目录可读性、双进程）估计不足。

---

## 三、动手前必须验证的 6 个未知数（按风险排序）

1. **CoreCLR 能否在 OHOS 沙箱初始化**（P1）
   - 首选：`downloads/*runtime.linux-musl-arm64.9.0.17.nupkg` 的 coreclr/hostfxr/BCL
     直接跑（OHOS libc 是 musl 系）。已知需处理：`TMPDIR`（沙箱无 `/tmp`）、
     `get_mempolicy`/`mbind`/`membarrier`（`scripts/native/syscall_shim.cpp` 已有现成实现）、
     pthread mutex 差异。
   - 备选：`third_party/reference/OpenHarmonyRuntime.Net`（预编译 9.0.0 sdk/native）、
     `CeSun/dotnet-runtime-openharmony`、自编 `dotnet/runtime` 9。
   - 验收：hilog 打出 `CoreCLR initialized` + 托管 `Console.WriteLine`，无 SIGSYS。
2. **本 bundle 的 ACL**（P1 的隐性阻塞）
   - 现有 `com.hsts1.sts2` 是 AOT 包，profile 里**未必**含
     `ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY`。JIT/MM detour 需要它。
   - 必须先确认：HoKit 重签能否给新 bundle/新 profile 加 ACL；申请不到就退回
     “AOT 内核 + 运行时 Mod（无 detour）”的降级方案。
3. **0Harmony/MonoMod 在 ARM64 musl 上生成 detour**
   - `0Harmony.dll` 2.4.2 已在 Steam 目录（哈希锁定），需确认 `MonoMod.Core`
     的 ARM64 backend 在 OHOS 下可用（`PlatformTriple`/reloc 支持）。
   - 若不可用，替代：`HarmonyLib` 老入口 → `MethodReplacement` 编译期？会推回 Cecil 路线。
4. **JIT 路线下的 GodotSharp 绑定**
   - 现 AOT 把 GodotSharp IL 静态编入，JIT 路线要**运行时**加载 Steam 的
     `GodotSharp.dll`(4.5.1.0) 与 `sts2.dll`，并与自编引擎的 225 个
     `godotsharp_*` 入口对齐。`docs/ENGINE_PORT.md` 的 ABI 核对是静态字符串比对，
     JIT 会真正解析每个 `NativeCalls`，可能出现名字/签名不一致。
   - 首个里程碑应是“原版 DLL 起菜单”，而不是先做补丁迁移。
5. **外置 2 GB PCK 的可读性**
   - 现链路：`--main-pack` 指向 `/data/storage/el1/bundle/resources/rawfile/`，
     由 `FileAccessOpenHarmony` 走 `OH_ResourceManager`。
   - HSL 要改成用户目录 `files/versions/<ver>/SlayTheSpire2.pck`：需确认
     `FileAccessUnix` 在沙箱内能 seek 读 2 GB（应该是，但没见过实测），以及
     `_cl_`/启动参数如何指向可变路径。
6. **`port_compat.pck` 的叠加机制**
   - Godot 的 main pack 只有一个；真正可行的“叠加”是
     `ProjectSettings.LoadResourcePack(path, replace_files=false)`（运行时挂载）。
     需要在引擎初始化早期（托管入口前）挂载，否则 `extension_list.cfg` 来不及生效。
   - 备选：仍生成 patched 主 PCK，但只改 4 个文本条目（现状），成本是导入时要
     复制/追加 6 KB，不可接受“改 2 GB”则必须回到 LoadResourcePack。
   - 该点决定 P3 的架构，需先做 1 天实验。

---

## 四、修订后的计划（HSL/ 目录内实施）

### 目录约定

```
HSL/
  README.md            入口：目标、状态、目录说明
  PLAN.md              本文件（调研 + 计划）
  phase1-coreclr/      最小 CoreCLR + Harmony 验证工程（独立 HAP，复用 poc/host 的 hvigor 链）
  phase2-engine/       引擎补丁 delta（相对 build/engine-src）、gd_mono 路径/env 适配说明
  phase3-compat/       Harmony 补丁集、ModLoader、port_compat 资源生成
  phase4-launcher/     ArkTS 启动器 + GameAbility(:game) + 导入/实例/Mod UI
  scripts/             HSL 专用脚本（构建/上机/导出），不修改根 scripts/
  docs/                阶段报告、实验记录、决策记录
```

原则：
- **不改现网分支**：根 `scripts/`、`build/dist/sts2.so`、`build/hap-payload/` 保持可出可玩 HAP；
  HSL 产物一律进 `HSL/` 与 `build/hsl-*`（大二进制不进版本控制）。
- 每个阶段有“可回退开关”：引擎保持三级回退，AOT 分支保留到 P3 验收通过。
- 大文件（PCK/so/签名材料）放 `build/hsl-*`，`HSL/` 只放代码/脚本/文档。

### 阶段 0（0.5 天）：实验清单，先证伪

- 解包 runtime pack，量 `libcoreclr.so` 的 NEEDED 与 OHOS 系统库交集。
- 写 `HSL/phase1-coreclr/probe/`：NAPI 里 `dlopen(libcoreclr.so)` +
  `coreclr_initialize`，只打日志，先确认“能 dlopen、能初始化、能 JIT 一条方法”。
- 同时验证 ACL：`run_device.py` 读 `bm dump -n com.hsts1.sts2` 的已授权限；
  若缺 `ALLOW_WRITABLE_CODE_MEMORY`，先走 HoKit 重签实验。
- 产出：`HSL/docs/00-feasibility.md`，明确“官方包可用 / 需自编 / ACL 卡死”三选一。

### 阶段 1（P1，核心）：独立 CoreCLR + Harmony HAP

- 最小 C++ 壳（签名带 ACL），`TMPDIR=<files>/tmp`、`DOTNET_GCHeapHardLimit`、
  导出 `syscall_shim`（复用 `scripts/native/syscall_shim.cpp`）。
- 加载顺序：`libhostfxr.so` → `coreclr_initialize` → 测试 DLL（Hello + 反射）
  → `0Harmony.PatchAll` 拦截一个静态方法，日志确认 Prefix/Postfix。
- 用官方 runtime pack 先跑；不通过再逐项加 `#132866` 补丁（TMPDIR、NUMA、pthread）
  或换 `OpenHarmonyRuntime.Net` 预编译。
- 验收（写进 `HSL/docs/01-coreclr.md`）：真机无 SIGSYS/W^X 闪退；hilog 同时出现
  `CoreCLR initialized`、`Harmony prefix/postfix hit`；进程可正常退出。

### 阶段 2（P2）：引擎走动态运行时，原版 DLL 起菜单

- 引擎侧只做“可见性/环境”改动（全部落 `HSL/phase2-engine/` 的 patch 脚本，
  不改根 `patch_engine.py` 的既有 27 条）：
  1. `GodotSharpDirs::api_assemblies_dir` 指向实例目录（或 `exe_dir` 下软链）；
  2. hostfxr 搜索路径：`DOTNET_ROOT`/`exe_dir`/`files/runtime/` 优先级；
  3. `TMPDIR`、`HOME`、`XDG_*` 进沙箱；
  4. `crash_guard` 信号链：CoreCLR 装自己的 SIGSEGV/SIGABRT handler，
     我们的 handler 必须在之前装并链式转发，或在托管启动后卸载；
  5. FMOD bank 路径按 `openharmony` 分支（避免 `banks/desktop`）。
- 宿主侧：`sts2.dll` + `GodotSharp.dll` + `0Harmony.dll` + 原版 PCK 放实例目录，
  用 `--main-pack <files>/versions/<ver>/SlayTheSpire2.pck` 启动；
  `stderr.log`/`crash.txt` 判读。
- 验收：未修改的 Steam `sts2.dll`/`GodotSharp.dll`/PCK 起菜单并进一局；
  `sts2.so` 从 HAP 移除，HAP 体积开始下降。

### 阶段 3（P3）：Harmony 补丁集 + ModLoader + compat 包

- 逐文件迁移 `patches/STS2Ohos/` → `HSL/phase3-compat/Patches/`：
  `Platform`、`Save`、`Plural`、`Culture`、`Lan`、`Branch`、`Crypto`、`ReleaseInfo`
  先做（机械替换 `[SwitchPrefix]` → `[HarmonyPatch]` + `[HarmonyPrefix]`，
  `SwitchCulture.Ensure()` 保留）；**`ModelDbPatches`(718 行) 最后做**，
  逐条对应现网 AOT 行为，避免回归。
- ModLoader：`ModManager`/`AssemblyLoadContext` 扫描实例 `mods_manifest.json`；
  `<Mod>.pck` 用 `ProjectSettings.LoadResourcePack`；`mods.lock.json` 语义从
  “构建期静态织入”改为“运行期启用列表”（保留旧字段只读兼容）。
- `port_compat.pck`：`ohos_render_scale.gd`、OHOS `.gdextension` 映射、管线缓存
  配置打包成小包；主 PCK 恢复为**用户原版零改动**。
- 验收：原版 DLL+PCK 一局通过；放 1 个测试 Mod 可加载并在游戏内生效；
  `tools/patch_pck.py` 在 HSL 流程里不再被调用。

### 阶段 4（P4）：ArkTS 启动器 + 双进程 + 通用 HAP

- `EntryAbility`：实例列表、导入（`DocumentViewPicker` + native `libarchive`）、
  版本选择、Mod 开关、图形参数、崩溃日志面板。
- `GameAbility`（`:game` 进程）：只做 `XComponent` + `libgodot.so`；
  通过 `want.parameters` 收 `pckPath/gameDir/modsManifest/saveDir`。
  进程隔离与 `crash.txt` 采集沿用 `crash_guard`。
- 构建：`HSL/scripts/build_hap.py` 只打包引擎 + 运行时 + compat + compat DLL，
  目标 < 100 MB；`STS2_DIR` 不再是构建前置。
- 验收：干净设备 “导入 → 建实例 → 勾 Mod → 启动 → 崩溃日志” 全闭环。

---

## 五、需要你拍板的点

1. **P1 运行时来源**：先用官方 `linux-musl-arm64` runtime pack 快速验证（推荐），
   还是直接按 HSL 原计划自编 `dotnet/runtime`（更可控、更慢）？
2. **ACL/签名**：允许换新 bundle（需新 profile）还是钉死 `com.hsts1.sts2`？
   若 ACL 申请不到，是否接受“CoreCLR 只跑非 detour 的 Mod”降级？
3. **Mod 目标**：有无明确要兼容的 Mod 列表/版本？决定 `ModelDbPatches` 迁移优先级
   与 `mods_manifest` 规范。
4. **双进程**：坚持 `:game` 独立进程（crash 隔离，复杂度高），还是先单进程出启动器
   UI（更快看到闭环）？
5. **现网 AOT 分支**：迁移期间是否继续保持可出包（我建议保持，直到 P3 验收）。

## 六、建议的第一步（等你确认后执行）

在 `HSL/phase1-coreclr/` 落地阶段 0 探针：解包 runtime pack、`dlopen`+`coreclr_initialize`
最小 NAPI 壳、复用 `poc/host` 的 hvigor 与 HoKit 签名链，打一个独立实验 HAP。
这一步只花半天到两天，却能一次性证伪/证实 HSL 最关键的三个假设（coreclr 可跑、ACL 可签、
Harmony 可 detour）。
