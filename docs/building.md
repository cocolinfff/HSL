# 构建（HSL 3.x）

目标：在一台干净的机器上，从源码和自己的 Steam 副本产出**两个**可发布文件：

| 产物 | 体积 | 怎么来 |
| :--- | ---: | :--- |
| `hsl-runtime-coreclr.zip` | ~66.6 MiB | `scripts/build_runtime_zip.py` |
| `hsl-launcher.hap` | ~5.5 MiB | `scripts/build_launcher.py --sign` |

所有产物落在 `build/`（git 忽略），仓库只含 HSL 自己的代码。**没有 AOT 通道，也没有要一起
安装的运行时 HAP。**

---

## 1. 环境清单与 `hsl.env` 变量总表

HSL 找路径只有三个来源，优先级从高到低：

1. `hsl.env`（仓库根目录，git 忽略，模板见 `hsl.env.example`）；
2. 进程环境变量（同名，CI 直接 export 即可，不需要这个文件）；
3. 默认值——要么是仓库相对路径（`engine/godot`、`build/hap-payload`），要么是官方工具的
   标准安装位置（DevEco Studio 自带的 SDK / JBR / Node）。

仓库里没有任何一行指向某个人的机器。缺什么，脚本会打印**变量名 + 去哪一节看**，不猜。

| 组件 | 版本（实测） | 许可 / 来源 | 环境变量 | 必需 |
| --- | --- | --- | --- | :---: |
| HarmonyOS SDK（DevEco Studio） | `26.0.1`（apiVersion 26） | 华为 SDK 许可，DevEco Studio 自带 | `DEVECO_SDK_HOME` | 打包 HAP/`.app` 时 |
| OpenHarmony / HarmonyOS NDK | API 23（native `6.1.0.47`） | Apache-2.0（LLVM/clang 例外条款） | `OHOS_SDK` | 是 |
| JDK | 21（Temurin `21.0.13.1`）；不设则用 DevEco 自带 JBR | GPL-2.0 + CPE | `HOST_JDK`（`bin` 目录） | 打包时 |
| Node.js | 24.x（DevEco 自带 `v24.14.1`） | MIT | `HSL_NODE` | 打包时 |
| `hdc` | 随 NDK toolchains | 华为 SDK 许可 | `HDC` | 装机时 |
| Python | 3.11+ | PSF | — | 是 |
| SCons | `4.11.1` | MIT | — | 编引擎时 |
| Godot 源码 | 4.5.1-stable 基座，子模块 `engine/godot`（fork `cocolinfff/godot-hsl-ohos`，分支 `hsl-4.5.1-ohos`，HEAD `165c52e`） | MIT | `HSL_ENGINE_REPO` / `HSL_ENGINE_SRC` | 编引擎时 |
| .NET runtime pack | `Microsoft.NETCore.App.Runtime.linux-musl-arm64` **9.0.17**（CoreCLR `9.0.1726.26416`） | MIT | `HSL_DOTNET_FX` | 是 |
| 打补丁的 CoreCLR | `dotnet/runtime` `release/9.0` @ `f883accb` + `loader/coreclr/ohos-coreclr.patch` | MIT | `HSL_CORECLR_NATIVE` | 是 |
| Alpine 3.20 aarch64 库 | `libstdc++.so.6` / `libgcc_s.so.1`（GCC 13.2.1）、`libssl.so.3` / `libcrypto.so.3`（OpenSSL 3.3.7） | GPL-3.0 + GCC Runtime Library Exception；Apache-2.0 | —（放进 `HSL_CORECLR_NATIVE`） | 是 |
| `patchelf` | 0.18+ | GPL-3.0 | —（`PATH` 上） | 是 |
| `uv`（可选） | 任意近期版本 | Apache-2.0 / MIT | — | 否 |
| GDExtensions：FMOD | `fmod-gdextension` `6.1.0-4.5.0` + FMOD Engine SDK **2.03.06** for OpenHarmony | FMOD EULA（闭源） | `HSL_PAYLOAD` | 音频 |
| GDExtensions：Spine | `spine-runtimes` 分支 `4.2`（`spine-godot`）+ `godot-cpp` 4.5 | Spine Runtimes License | `HSL_PAYLOAD` | 动画 |
| `Steamworks.NET.dll` shim | `net9.0`，`Version=1.0.0.0` | MIT | `HSL_STEAMWORKS_SHIM` | 联机 |
| 游戏本体 | 用户自购《Slay the Spire 2》 | Mega Crit EULA | `STS2_DIR` | 是 |
| hvigor `node_modules` | `@ohos/hvigor(-ohos-plugin)` `6.26.22` | Apache-2.0 | `HSL_HOST_TEMPLATE`（可选） | 打包时 |
| HoKit 调试签名 | 华为开发者证书 + `.p7b` | 专有（用户自己的账号） | `HOKIT_P12_PWD` | 安装时 |

各变量的完整注释（含默认值与示例）在 `hsl.env.example`。下面是几个容易踩的点。

### 1.1 两个 SDK，角色不同，不要混用

- **`DEVECO_SDK_HOME`**（`.../sdk`，内含 `default/{openharmony,hms}`，此处是 **26.0.1**）：
  hvigor 用它打启动器 HAP，`scripts/build_app.py` 也用它里面的 `hap-sign-tool.jar` /
  `app_packing_tool.jar`。`build_launcher.py` 会把它作为 `DEVECO_SDK_HOME` 传给 hvigor，
  并把生成的 `local.properties`（只有一行 `sdk.dir=`）写到工程里。
- **`OHOS_SDK`**（`<...>/23`，内含 `ets/js/native/previewer/toolchains`，native
  `6.1.0.47`）：引擎 SCons 拿它当 `OPENHARMONY_SDK_PATH`，`llvm-strip`、`clang`（shim）、
  `libc++_shared.so`、`hdc` 都从这里取。

两者内容不同（例如 `libc++_shared.so` 在 23 上是 `5297ec9b…`，在 DevEco 26.0.1 上是
`07e2faba…`），**换 NDK 会让 `libgodot.so` 一个字节都变**，所以用在制品上的组合必须写进
`hsl.env`，不要依赖自动探测。`OHOS_SDK` 未设时 `_hsl_env.py` 会退到 DevEco 自带的 SDK 并在
stderr 打一行提示——那条提示就是提醒你别把两套 NDK 混着用。

### 1.2 .NET：官方 pack + 打过补丁的 CoreCLR

```bash
# 1) 下载（公开，无需账号，约 30 MB），放进 downloads/（git 忽略）
https://www.nuget.org/packages/Microsoft.NETCore.App.Runtime.linux-musl-arm64/9.0.17
Microsoft.NETCore.App.Runtime.linux-musl-arm64.9.0.17.nupkg
# 2) 解出 managed/ 与 native/
py -3 -I scripts/fetch_runtime.py            # -> HSL_DOTNET_FX（默认 build/hsl/fx-arm64）
# 3) 按 §5.1 交叉编译打过补丁的 CoreCLR，产物放进 HSL_CORECLR_NATIVE
```

`fetch_runtime.py --out runtime` 得到的是 probe 用的旧布局（`build/hsl/runtime/`），
`--out <绝对路径>` 可以放到任意位置；换目录后记得同步 `HSL_DOTNET_FX`。

### 1.3 Alpine 3.20 aarch64 库

`libcoreclr.so` 链 `libstdc++`/`libgcc_s`，`libSystem.Security.Cryptography.Native.OpenSsl.so`
要 OpenSSL 3。四个文件都得是 **musl aarch64**、且 `DT_NEEDED` 里的
`libc.musl-aarch64.so.1` 会被 `stage_dotnet.py` 原地改写成 `libc.so`：

```bash
# Alpine 3.20 aarch64 minirootfs / crossrootfs 里取（GCC 13.2.1、OpenSSL 3.3.7）
libstdc++.so.6  libgcc_s.so.1  libssl.so.3  libcrypto.so.3   # -> HSL_CORECLR_NATIVE/
```

### 1.4 `patchelf`

`stage_dotnet.py` 用它给 MonoMod 抽出的 `libmm_exhelper.so` 加 `DT_NEEDED`。
`_hslbin.add_dt_needed()` **先找 `PATH` 上的原生 `patchelf`**（Linux / macOS / WSL / MSYS2
都行），只有在 Windows 上找不到时才会退回 `wsl -e bash -lc patchelf ...`：

```bash
sudo apt install patchelf     # Debian/Ubuntu
brew install patchelf         # macOS
```

### 1.5 hvigor 的 `node_modules`

仓库不带 `node_modules`。两条路，任选：

```bash
# A. 从零（不需要另一个现成的 HarmonyOS 工程）：用 DevEco 自带的 npm
cd host-template
"C:/Program Files/Huawei/DevEco Studio/tools/node/npm.cmd" install
#   package.json 已钉住 @ohos/hvigor 6.26.22 + @ohos/hvigor-ohos-plugin 6.26.22，
#   .npmrc 已指向华为 registry

# B. 从任何已经构建过一次的工程复制（离线、更快）
py -3 -I scripts/bootstrap_host.py --from <那个工程>
py -3 -I scripts/bootstrap_host.py            # 或 HSL_HOST_TEMPLATE
```

`build_launcher.py` / `build_probe.py` 会把 `host-template/node_modules`（或
`HSL_HOST_TEMPLATE` 指向的）复制进各自的工程，所以每次改 hvigor 版本后都要重新来一遍。

> hvigor 会调 `fs.rmdirSync(dir, {recursive:true})`，Node ≥ 26 直接拒绝
> （`ERR_INVALID_ARG_VALUE`）。默认用 DevEco 自带的 Node 24（`HSL_NODE` 可覆盖），
> 别指向系统上的新 Node。

### 1.6 GDExtensions：FMOD 与 Spine

运行时 zip 的 `libs/` 里那四个引擎侧原生库不在本仓库里，也不该进 git（一个是闭源
SDK，两个是交叉编译产物）。它们统一放在 `HSL_PAYLOAD`（默认 `build/hap-payload`），
`build_runtime_zip.py` 直接从那里取；缺任何一个都会在打包时明确报出文件名。

```
$HSL_PAYLOAD/
  libfmod.so                                    FMOD Engine SDK for OpenHarmony（闭源）
  libfmodstudio.so                              同上（FMOD Studio）
  libGodotFmod.android.template_release.arm64.so      fmod-gdextension 交叉编译产物
  libspine_godot.android.template_release.arm64.so          spine-godot 交叉编译产物
```

为什么 GDExtension 叫 `*.android.template_release.arm64.so`：游戏 PCK 里的
`addons/fmod/fmod.gdextension`、`addons/spine/spine_godot_extension.gdextension` 只写了
`android.{debug,release}.arm64` 的文件名，引擎的 `OS_Unix::open_dynamic_library` 回退到
`exe_dir/<basename>`（即 HAP/ZIP 的 `libs/`），所以文件名必须逐字一致——不是 Android 库，
只是名字要对得上。完整步骤见 §5.4。

### 1.7 联机与设备

`HSTS_MP_HOST` 是 `Steamworks.NET` shim 拨的 relay 地址（默认端口 `33772`），
`HSTS1_HDC_ENDPOINT` 是 `device.py` 的默认 `hdc tconn` 目标。两者都只影响开发时连哪台设备，
产物里不含任何设备地址。

## 2. 准备

```bash
cp hsl.env.example hsl.env          # 按 §1 填 OHOS_SDK / DEVECO_SDK_HOME / STS2_DIR …

git submodule update --init --depth 1 engine/godot   # 引擎源码，约 319 MB 工作区

py -3 -I scripts/bootstrap_host.py --from <已有 hvigor 工程>   # 一次性 node_modules（§1.5）
py -3 -I scripts/fetch_runtime.py                            # .NET runtime pack（§1.2）
py -3 -I scripts/stage_managed.py                            # 游戏 DLL -> build/managed-game
dotnet build loader/coreclr/shims/steamworks/Shim.csproj -c Release   # Steamworks.NET shim
```

`stage_managed.py` 只从你自己的 Steam 副本里拷 `sts2.*` / `GodotSharp` / `0Harmony` 等托管
程序集（`STS2_DIR/data_sts2_windows_x86_64/`），不碰 PCK。

引擎在 `engine/godot` 里原地构建（`HSL_ENGINE_SRC` 默认等于 `HSL_ENGINE_REPO`）；想留一份
独立的增量构建树就把它指过去，`engine_sync.py` 会逐字节比对两棵树。

## 3. 一条命令出发布包

```bash
HOKIT_P12_PWD=... py -3 -I scripts/build_release.py --label 20261207-a
```

`build_release.py` 依次做：

1. 两个工作区干净（`--allow-dirty` 可跳过）、引擎构建树与引擎仓库**逐字节一致**
   （`scripts/engine_sync.py`）、引擎 `.so` 比所有引擎源码都新；
2. 用那个引擎打 `hsl-runtime-coreclr.zip`，`llvm-strip --strip-all`，记录原始与 strip 后
   md5，并断言 strip 后的 md5 等于已验证值；
3. 打启动器 HAP，**打开 HAP 检查** `libs/` 里只有 `libentry.so`、没有 `libgodot.so`、
   没有 `.dll`；
4. 两者都用 HoKit 签名（bundle `com.sts2ohos.hsl`），除非 `--skip-sign`；
5. 写 `build/release/<label>/manifest.json`：两个仓库的 commit、引擎 md5（原始 + strip）、
   zip 的 sha256、HAP 的 md5 与 `versionCode`。

常用开关：`--skip-sign`、`--skip-runtime-zip`（复用上一次的 zip）、`--skip-launcher`、
`--allow-dirty`、`--release-name`（写进 `manifest.json` 的 `release`，默认 `HSL <label>`；
不传 `--label` 时是 `HSL 3.1`）、`--no-expect-md5`（见下）。

`manifest.json` 里只记仓库相对路径（`"."`、`"engine/godot"`、`build/…`）和 commit，
不写本机的绝对路径——它是随产物一起给人的。

为什么这些断言是必须的：旧流水线没有任何机制保证打包进去的引擎是刚构建的那个，于是
"发布"过一份几周前的 `libgodot.so`，两轮测量数字完全相同。现在任何错配都会在构建时失败。

## 4. 引擎（Godot 4.5.1 + OpenHarmony 平台层）

引擎源码是 git 子模块 `engine/godot`（fork `cocolinfff/godot-hsl-ohos`，分支
`hsl-4.5.1-ohos`，基于上游 `4.5.1-stable` 的 `f62fdbde`）。OpenHarmony 平台层和所有 HSL
钩子都以**真实提交**存在这个仓库里，构建时不再对源码打补丁——所以打出来的二进制总能
对应到一个 `engine_sync.py` 能验证的 commit，也不会出现"同一棵树被打了两次"的叠补丁。

```bash
# 0) 取引擎源码（浅克隆，只拉 hsl-4.5.1-ohos 一个 commit）
git submodule update --init --depth 1 engine/godot

# 1) 编译（默认就在 engine/godot 里原地构建）
py -3 -m pip install scons==4.11.1
py -3 -I scripts/build_engine.py            # 其余参数原样透传给 scons，如 -j8 / --bundle

# 2) 证明构建树没有偏离引擎仓库（build_release.py 也会跑）
py -3 -I scripts/engine_sync.py             # --quiet 只看退出码
```

`scons` 的目标就是 `HSL_ENGINE_SRC`（默认等于 `engine/godot`）：想保留一个独立的增量构建
树，在 `hsl.env` 里把 `HSL_ENGINE_SRC` 指过去即可，`engine_sync.py` 会对两棵树逐字节比对
（换行符归一化）；两者是同一路径时（干净 clone 的默认情况）退化为"子模块工作区没有未提交
的源码改动"，`bin/`、`*.gen.h`、scons 数据库等构建产物一律忽略。

**主机平台**：`platform/openharmony/detect.py` 目前是 **Windows 主机**专用——它把 SDK 的
`native/llvm/bin` 用 `;` 拼进 `env["ENV"]["PATH"]`，并直接调 `clang` / `ld.lld`
（Windows 上的 `.exe`）。在 Linux/macOS 上编引擎需要先把那行分隔符改成 `os.pathsep`
（引擎仓库里的提交，不改本仓库）。上游 CoreCLR 的交叉编译本身可以在 WSL/Linux 上做（§5.1）。

`build_engine.py` 固化的 scons 参数：`platform=openharmony arch=arm64
target=template_release module_mono_enabled=yes vulkan=yes opengl3=no use_volk=yes`，
`OPENHARMONY_SDK_PATH` 取自 `hsl.env` 的 `OHOS_SDK`。

引擎侧（`engine/godot`）与 HSL 相关的改动：

| 位置 | 作用 |
|---|---|
| `platform/openharmony/` | OpenHarmony 平台层（`audio_driver_*`、`dir_access_*`、`os_openharmory.*`、`thread_*`、`bridge_openharmony.*`） |
| `platform/openharmony/bridge_openharmony.cpp` | `HSL_CL_ARGS_FILE`（.NET 启动参数）、`HSL_PACK_LIBS` |
| `platform/openharmony/os_openharmory.cpp` | `HSL_USER_DATA_DIR`、`HSL_EXEC_PATH`、8 MB `HSL_GameThread` |
| `drivers/unix/os_unix.cpp` | `OS_Unix::open_dynamic_library` / 符号查找 / close 改走 `hsl_elf_*`（`HSL_ELF_LOADER=1` 时） |
| `main/main.cpp` | `HSL_MODS_DIR`、autoload 注册、挂载前后快照/恢复全局类表 |
| `core/extension/gdextension_library_loader.cpp` | 原版 PCK 没有 `openharmony.*` 条目时回退到 `android.release.arm64` 文件名 |
| `servers/rendering/**` | 粒子 3D 吸引子/碰撞体裁剪（`HSL_NO_ATTRACTORS` / `HSL_NO_COLLIDERS`，默认关） |
| `drivers/vulkan/rendering_device_driver_vulkan.cpp` | `[psocache]` 诊断（`HSL_PSO_PROBE`） |

`build_runtime_zip.py` 会拒绝打包"比源码旧"的引擎（`--allow-stale-engine` 可跳过），也会跑
一次 `engine_sync.py`。它还会断言 strip 后的 md5 等于
`EXPECT_ENGINE_MD5_STRIPPED`——那几个常量是**作者在真机上验证过**的引擎，换引擎的人不可能
天然满足，所以：

- 自己编的引擎：`py -3 -I scripts/build_runtime_zip.py --no-expect-md5`，
  或 `py -3 -I scripts/build_release.py --no-expect-md5`（会把开关透传下去）；
- 想在设备上验证后固定下来：更新 `scripts/build_runtime_zip.py` 里的
  `EXPECT_ENGINE_MD5(_STRIPPED)`。

## 5. 运行时载荷（CoreCLR）

这部分只影响 zip 里的 `libs/` 与 `managed/`，**不是要发布的 HAP**。

### 5.1 打过补丁的 CoreCLR

原版 `linux-musl-arm64` CoreCLR 在 OHOS 上起不来，原因全是 PAL/GC 的假设，不是内核能力
（内核允许匿名 RWX 与 RW↔RX，只拒绝文件页可执行）。唯一需要的源码改动是
`loader/coreclr/ohos-coreclr.patch`：

| 文件 | 改动 | 原因 |
|---|---|---|
| `src/coreclr/gc/unix/numasupport.cpp` | musl 下跳过 NUMA 探测 | seccomp 对 `get_mempolicy` 抛 SIGSYS，且探测早于任何 handler |
| `src/coreclr/minipal/Unix/doublemapping.cpp` | musl 返回 false | 双映射需要 memfd 上的 `PROT_EXEC`，OHOS 给 `EACCES` |
| `src/coreclr/vm/threads.h` | `IsWriteBarrierCopyEnabled()` 在 musl 返回 true | 让写屏障落在匿名内存，而不是对 `r-xp` 段做 `mprotect(RWX)`（`EINVAL` / `0x800701E7`） |
| `src/coreclr/pal/src/map/virtual.cpp` | commit/protect 失败时 `fprintf` | release 版把 `ERROR()` 编译掉了，失败会静默 |

```bash
# 无 root 的 WSL/Linux：clang+lld 18、ninja、Alpine aarch64 minirootfs
export PATH=$HOME/.local/bin:$HOME/bin:$HOME/llvmbin:$PATH
export LD_LIBRARY_PATH=$HOME/llvmroot/usr/lib/x86_64-linux-gnu:$LD_LIBRARY_PATH
export ROOTFS_DIR=$HOME/crossrootfs
export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1

cd runtime     # git clone --branch release/9.0 https://github.com/dotnet/runtime
git apply /path/to/loader/coreclr/ohos-coreclr.patch
./build.sh --subset clr.runtime --configuration Release -arch arm64 --cross \
    --os linux-musl /m:6
```

把 `libcoreclr.so`、`libclrjit.so`、`libclrgc.so`、`libclrgcexp.so`、`libhostfxr.so`、
`libhostpolicy.so` 拷到 `build/hsl/runtime/native/`（与官方 pack 的原生库同目录，
`stage_dotnet.py` 会让它覆盖同名文件）。

| 症状 | 处理 |
|---|---|
| `Couldn't find a valid ICU package` | `export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1` |
| `Switch: -j` 错误 | 并行度用 `/m:6`，或 `NINJAFLAGS=-j6` |
| `…xharness.cli…nupkg … being used by another process` | `pkill -9 -f dotnet`，删 `~/.nuget/packages` 对应版本后重跑 |
| CMake 4 拒绝 `cmake_minimum_required(<3.5)` | 装 CMake 3.29 到 `~/bin` |

### 5.2 载荷整形

```bash
py -3 -I scripts/stage_dotnet.py     # 三源合并 + 四道整形 + 三道闸门
py -3 -I scripts/fix_deps.py         # sts2.deps.json / runtimeconfig.json -> linux-musl-arm64
```

`stage_dotnet.py` 的拷贝**顺序是语义的一部分**：

1. `build/managed-game/`（Steam 的 win-x64 自包含载荷）——先拷，并且只取真正有 CLI 头的
   托管 DLL；`*.exe` 与 win 原生 DLL 一律跳过；
2. `build/hsl/fx-arm64/managed/`（官方 arm64 运行时包）——后拷覆盖。否则游戏的 x64
   ReadyToRun 版 BCL 会盖掉 arm64 框架程序集，CoreCLR 加载 `System.Private.CoreLib.dll`
   直接 `0x8007000B`；
3. 原生库：先 `fx-arm64/native`，再 `build/hsl/runtime/native`（打过补丁的 CoreCLR 赢）。

随后整形：

| 整形 | 作用 |
|---|---|
| PE 机器字 `0x8664 → 0xAA64` | `sts2.dll` / `Steamworks.NET.dll` 是 PE32+ + ILONLY，binder 只按机器字判架构 |
| `.so` 的 `DT_NEEDED` `libc.musl-aarch64.so.1 → libc.so` | OHOS 只有 `libc.so`（原地改写，大小与偏移不变） |
| `0Harmony` 两处 IL 补丁 + 抽出 `libmm_exhelper.so` | 见 `modding.md` §5 |
| 闸门 | 任何 `.dll` 无 CLI 头 / 是 x64 非 ILONLY，任何 `.so` 还带 musl soname，直接失败 |

### 5.3 打运行时 ZIP

`build_runtime_zip.py` **直接拼装** `libs/` 与 `managed/`，不再需要任何“载荷载体 HAP”：

| zip 里的目录 | 来源 |
|---|---|
| `libs/libgodot.so` | `HSL_ENGINE_SRC/bin/`，`llvm-strip --strip-all` |
| `libs/` 其余 | `build/hap-payload`（`HSL_PAYLOAD`：FMOD、Spine、GDExtensions）+ `build/hsl/dotnet` 里每个 `.so`（CoreCLR、OpenSSL 3、libstdc++/libgcc、`libmm_exhelper`） |
| `libs/libc++_shared.so` | SDK 的 `native/llvm/lib/aarch64-linux-ohos/libc++_shared.so`（与 3.1.0 发布 zip 里的那份逐字节相同） |
| `managed/` | `build/hsl/dotnet` 里全部 `.dll` / `.json` |

```bash
py -3 -I scripts/build_runtime_zip.py
# 可选：--engine <libgodot…so>  --no-strip  --allow-stale-engine  --no-expect-md5
# 旧流程的两个入口仍然可用（都不是默认）：
#   --payload-dir <有 libs/ 和 managed/ 的目录>
#   --hap <已存在的 runtime HAP>      # 例如复现一份当年在设备上跑过的载荷
```

产出（都在 `build/`，git 忽略）：

```
build/hsl/runtime-zip/hsl-runtime-coreclr.zip
build/hsl/runtime-zip/hsl-runtime-coreclr.zip.sha256
build/hsl/runtime-zip/runtime_manifest.json
build/hsl/runtime-zip/payload/{libs,managed}/        # 暂存，下次复用
```

规则：

- `libs/` = **24** 个原生库：strip 过的引擎 `libgodot.so` + 其它 23 个
  （CoreCLR/FMOD/Spine/libc++_shared/OpenSSL/libstdc++/libgcc/exhelper）；
  `managed/` = 186 `.dll` + 4 `.json`（3.1 发布包里是 187：多出来的那个
  `HslStartupProbe.dll` 是 Phase-0 探针留下的，现在被 `stage_dotnet.py` 的
  `DROP_MANAGED` 挡掉）；
- **`sts2.so`（123 MiB 的 AOT 复合镜像）永不入包**，`libentry.so` 也不入包（它在 HAP 里）——
  少了前者，zip 才是 ~66 MiB 而不是 ~190 MiB；
- `llvm-strip --strip-all` 省下 ~19 MiB 未压缩体积（约 30–50 MiB 的页缓存/RSS 压力），
  与 hvigor 打包时做的事一致，因此设备上的既有行为不变；
- 每个文件的 md5 + 引擎 md5 + zip 的 sha256 写进 `runtime_manifest.json`（包内也有一份）；
- 打包完可以单独验一遍：
  `py -3 -I scripts/check_runtime_pack.py --runtime-zip build/hsl/runtime-zip/hsl-runtime-coreclr.zip`
  （`libcoreclr.so` 是官方未打版本号的构建，需要 `--allow-unversioned-coreclr`）。

### 5.4 FMOD / Spine GDExtension 怎么来

游戏 PCK 里的三个扩展（Sentry / FMOD / Spine）只列了各平台的库路径，没有内嵌 `.so`；
Windows 版只带 x86_64 的 `.dll`，OHOS arm64 一份都没有。Sentry 直接摘除（只做崩溃上报），
FMOD 与 Spine 必须自己产出来，否则一个没有声音、一个在进地图时 NRE。

两者都是「开源绑定层 + 官方运行库」交叉编译到 **aarch64-linux-ohos（musl）**：
用 OHOS SDK 的 clang（`--target=aarch64-linux-ohos --sysroot=<OHOS_SDK>/native/sysroot`）、
`-fuse-ld=lld`，`platform=linux` + `-D__MUSL__` 借道 godot-cpp 的 linux 分支，SCons 参数
`target=template_release use_llvm=yes use_static_cpp=no`。

#### FMOD（闭源 SDK + 开源绑定）

1. 从 <https://www.fmod.com/download> 下载 **FMOD Engine 2.03.06** 的 **OpenHarmony** 包
   （需注册免费账号；文件名形如 `fmodstudioapi20306openharmony.zip`）。它给的是
   `api/{core,studio}/inc` 与 `lib/arm64-v8a/{libfmod.so,libfmodstudio.so}`，也就是
   `HSL_PAYLOAD` 里那两个 `libfmod*.so` 的来源（FMOD EULA，不得再分发）。
2. 绑定层：`utopia-rise/fmod-gdextension`，tag **`6.1.0-4.5.0`**
   （<https://github.com/utopia-rise/fmod-gdextension>），配 `godot-cpp` **4.5** 分支。
3. 把 `godot-cpp` 拷进扩展目录的 `godot-cpp/`，SCons 里把 linux 分支的 `-fuse-ld=gold`
   改成 `lld`（aarch64 用 gold 链不了），`fmod_lib_dir` 指向解包后的 FMOD 目录（其下要能
   找到 `core/{inc,lib/<arch>}` 与 `studio/{inc,lib/<arch>}`：官方包是 `api/core/…`，
   按 `linux` 布局命名时是 `linux/core/…`）。
4. 产物 `…/demo/addons/fmod/libs/linux/libGodotFmod.linux.template_release.arm64.so`
   **改名**为 `libGodotFmod.android.template_release.arm64.so` 放进
   `HSL_PAYLOAD/`（名字必须与 PCK 里 `fmod.gdextension` 的 `android.*` 条目逐字一致，§1.6）。
5. 依赖 `libohaudio.so` 只在 `/system/lib64/ndk/`，应用命名空间不继承它，
   所以宿主 `hsl_runtime.cpp` 先 `dlopen("/system/lib64/ndk/libohaudio.so", RTLD_GLOBAL)`。

#### Spine（开源，Spine Runtimes License）

1. `git clone --depth 1 --branch 4.2 https://github.com/EsotericSoftware/spine-runtimes`
   的 `spine-godot`（GDExtension 形态；仓库里另有一份 Godot **3.x 模块**形态的
   `Spine-main`，**不能用**，它没有 `spine_godot_library_init`）。
2. 把 `godot-cpp` **4.5** 拷进 `spine-godot/godot-cpp/`，把
   `spine-runtimes/spine-cpp/spine-cpp` 拷进 `spine-godot/spine_godot/spine-cpp/`。
3. SCons 同上（`platform=linux arch=arm64 target=template_release use_llvm=yes
   use_static_cpp=no`），产物
   `spine-godot/bin/linux/libspine_godot.linux.template_release.arm64.so`
   **改名**为 `libspine_godot.android.template_release.arm64.so` 放进 `HSL_PAYLOAD/`。
4. Spine 运行库版本必须和游戏 PCK 里的 `spine_godot_extension.gdextension` 对齐（4.2），
   否则入口符号对不上。

两个 `.so` 都 `NEEDED libc++_shared.so`，由 elf 加载器按 soname 从 `libs/` 里解析（§2.5
的全局符号作用域），所以 `libc++_shared.so` 必须一起进 zip——`build_runtime_zip.py`
从 OHOS SDK 里取那一份。

## 6. 打启动器 HAP

```bash
py -3 -I scripts/build_launcher.py                 # debug，未签名
py -3 -I scripts/build_launcher.py --release        # release
py -3 -I scripts/build_launcher.py --release --sign  # 发布用
```

它会：

1. `ensure_headers()`：从引擎树补 `include/bridge_openharmony.h`（引擎胶水，不随仓库走）；
2. 写 `build-profile.json5`、复用 `host-template/` 的 `node_modules`、同步 `libentry.so` 的
   ArkTS 类型；`local.properties` 也在这里**生成**（只有一行 `sdk.dir=`，取自
   `DEVECO_SDK_HOME` / `OHOS_SDK`，不再是从仓库里拷一份带别人路径的文件）；
3. `bump_versions("launcher")` 并改 `AppScope/app.json5` 的 `bundleName` / `versionCode`；
4. **清空 `entry/libs/arm64-v8a/`** 与 `.cxx`：2.x 留下的 `libgodot.so` / `sts2.so` / FMOD
   会被 hvigor 原样塞进 HAP，这正是过去那个 300 MB"启动器"的由来；
5. `hvigor assembleHap -p buildMode=<debug|release>`；
6. 检查 HAP：`libs/` 只有 `libentry.so`、没有 `libgodot.so`、没有任何 `.dll`；
7. `--sign` 时调 `sign_hap_hokit.py --bundle com.sts2ohos.hsl --acl ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY`。

产物：`build/hsl/launcher/hsl-launcher[-release]-unsigned.hap`，
签名后 `<stem>-hokit-signed.hap`。

`CMakeLists.txt` 要点：链接 `-static-libstdc++`（否则工具链会往 `libs/` 塞
`libc++_shared.so`，破坏"只有一个原生库"的性质），并且
`-fno-sanitize=cfi -fno-sanitize=cfi-icall -fno-lto`——`hsl_elf_loader` 的
`_Unwind_*`/emutls/tlsdesc trampoline 必须是普通间接调用。

### 6.1 `.app`（AppGallery Connect 应用包）与上架签名

`hsl-launcher.hap` 是本地安装用的；要上架就得打成 `.app` 并用 AGC 的正式证书签名，
这一步是 `scripts/build_app.py`（先跑一次 `build_launcher.py` 备好工程与 `node_modules`）：

```bash
# 1) 打未签名的 .app（hvigor assembleApp -> app_packing_tool）
py -3 -I scripts/build_app.py --version-name 3.1.0 --bump
# 2) 用 AGC 的 release 材料双签名（证书 + profile + alias）
export HSL_STORE_PWD=***          # keystore 口令，不要写进仓库
export HSL_KEY_PWD=***            # key 口令
py -3 -I scripts/build_app.py     --p12 <release.p12> --cer <release.cer> --p7b <release.p7b> --alias <keyAlias>
```

要点：

- 它**临时**改写 `AppScope/app.json5` 与 `build-profile.json5`（`release` 证书、`bundleName`、
  `versionCode`），退出时把原字节写回，所以不会污染工作区；
- 签名工具是 DevEco SDK 里的 `hap-sign-tool.jar` / `app_packing_tool.jar`，位置通过
  `DEVECO_SDK_HOME` 找；JDK 用 `HOST_JDK`；
- 口令只从 `--store-pwd-env` / `--key-pwd-env`（默认 `HSL_STORE_PWD` / `HSL_KEY_PWD`）读，
  命令行回显会把口令打码；
- `--hvigor-sign` 是另一条路：让 hvigor 自己签（需要 DevEco 加密过的口令文件），一般用不上；
- 材料（`.p12` / `.cer` / `.p7b` / 口令）一律不入库，`.gitignore` 已经挡住扩展名。

### 6.2 预热资源（`rawfile/` 里那两个文件）

`launcher/entry/src/main/resources/rawfile/` 里有两类**由数据生成**的预热资源，说明它们的
来历，免得当成手写资产：

- `hsl_warmup_plan.json` ← `py -3 -I scripts/extract_warmup_plan.py`。它从 PCK 里读出粒子
  `MaterialKey` 元组、每种 `.gdshader`/`.tres` 实际被哪些节点类型使用、哪些 VFX 场景要
  预加载、是否用到 SubViewport/CanvasGroup 等后处理族，把"懒编译"变成"启动时静默编译"。
  只依赖 diet PCK（`build/pck/SlayTheSpire2.diet.pck`，`--pck` 可换）。
- `pipelines.mobile.maleoon_935.cache` 是**引擎/驱动**的 Vulkan PSO 缓存（Godot 按 GPU 名字
  命名，所以只在同名 GPU 上生效，其它设备静默忽略）。这份是从 Maleoon 935 上跑出来的
  预热种子；`Store.ets` 在首次启动时把它放进实例目录，并在 `override.cfg` 里把
  `rendering_device/pipeline_cache/save_chunk_size_mb` 调小，好让缓存能中途异步落盘。

## 7. Diet 游戏包

```bash
py -3 -I scripts/pck_diet.py --pck "<Steam>/SlayTheSpire2.pck"
# 只重打包（纹理已编码在 build/diet/out）：
py -3 -I scripts/pck_diet.py --pck "<Steam>/SlayTheSpire2.pck" --skip-encode
```

规则（只改 `.ctex` 内部格式，文件名与 `.import` 不变，所以资源引用无需改动）：

| 内容 | 处理 |
|---|---|
| `.ctex` 长边 ≥ 3000 px | 缩到 2560，ASTC 8x8 |
| `.ctex` < 256 px | ASTC 4x4（图标保持锐利） |
| 其它 `.ctex` | ASTC 8x8 |
| 字体 | 只留简中 + 拉丁 |
| 本地化 | 只留 `eng` + `zhs` |
| 其它 | 删 `debug_audio/`、`*.md`、`RiderTestRunner`、`character_icon_deprecated*`、`test_subject*`、`boot_sequence.png` |
| 启动 | `project.binary` 里 `application/boot_splash/show_image=false` |

实测（Maleoon 935 上 ASTC 是原生格式，原版 BC7/BC3 会被引擎转 RGBA8）：

| 类别 | 原版 | diet |
|---|---|---|
| 纹理 | 1267 MiB | **404 MiB** |
| 字体 | 380 MiB | **146 MiB** |
| FMOD bank / Spine / 其它 | 351 / 20 / 40 MiB | 351 / 20 / 20 MiB |
| **PCK** | **2058 MiB** | **941 MiB** |
| deflate(6) | — | **652 MiB** |

条目 17392 → 16376，md5 全部校验通过。已知取舍：日/韩/繁中 UI 回退到简中字体；大图 8x8
会有轻微软化。产出压缩成 `SlayTheSpire2.diet.zip` 后上传到**固定的 `2.0` Release**
（不随 HSL 版本重传），并同步到 CDN 与夸克网盘。

## 8. 签名与安装

签名材料不入库：证书 `.p12`、profile `.p7b`、口令都在环境变量或 `hsl.env`（git-ignore）里。

```bash
# 首次：为一个新 bundle 申请/复用 debug profile（会访问 AGC）
export HOKIT_P12_PWD=***
py -3 scripts/sign_hap_hokit.py \
  --hap build/hsl/launcher/hsl-launcher-release-unsigned.hap \
  --bundle com.sts2ohos.hsl \
  --profile build/hokit-provision/com.sts2ohos.hsl.p7b

# 之后（profile 已缓存，可离线）
py -3 scripts/sign_hap_hokit.py --hap <unsigned.hap> --bundle com.sts2ohos.hsl \
  --profile build/hokit-provision/com.sts2ohos.hsl.p7b
```

`--bundle` 必须与 HAP 里的 `bundleName` 一致（profile 是 bundle 绑定的，错了会
`9568257 fail to verify pkcs7 file`）。启动器需要 `--acl` 带上
`ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY`（默认已带）。

安装：

```bash
hdc file send <signed.hap> /data/local/tmp/hsl/
hdc shell "bm install -r -g -p /data/local/tmp/hsl/<signed.hap>"
```

`versionCode` 规则：同一 bundle 内必须单调递增（`bm` 拒绝降级，`9568263`）。
`_hsl_env.bump_versions()` 每次打包自动 +1，`HSL_VERSION_CODE=<n>` 可以钉住（同一载荷
重打包启动器时有用）。

## 9. 上机前自检

```bash
# 运行时载荷：0 problems
py -3 -I scripts/check_runtime_pack.py \
  --runtime-zip build/hsl/runtime-zip/hsl-runtime-coreclr.zip --allow-unversioned-coreclr
```

它验证：必需文件齐全、每个 `.dll` 都是 CLI 程序集且不是 x64 ReadyToRun、没有 `.so` 还带
musl soname 或越界 RPATH、`sts2.deps.json` 的 RID/框架版本/资产与实装一致、
`libcoreclr.so` 带版本戳（自发构建常是 `Version N/A`，可加 `--allow-unversioned-coreclr`），
以及包内 `runtime_manifest.json` 里的引擎 md5 与计数和实际条目对得上。

## 10. 验收清单

1. 装启动器 HAP，桌面只有一个图标；`libs/` 里只有 `libentry.so`。
2. 「一键安装」跑到结束 → `filesDir/runtimes/coreclr/` 里出现 `libs/`、`managed/`、
   `runtime_manifest.json`、`.ready`；再启动一次 `runtime_boot.log` 里是 `cached=1`。
3. 启动到主菜单：`Project FPS: 60`，Spine 动画与 FMOD 正常
   （`FMOD Sound System: Successfully initialized`）。
4. `stderr.log` 里没有 `__cfi_slowpath` / `SEGV_ACCERR`（有的话说明 `audio_cfi_shim`
   没覆盖到某条注册路径）。
5. 放 BaseLib：日志出现 `[BaseLib] Applied 287 patches successfully, 0 failed`。
6. 联机：见 `multiplayer.md`。
7. 已知无害噪声：Sentry GDExtension 缺失、`text_server_adv` 动态字体缓存警告、`dxgi.dll` 缺失。
