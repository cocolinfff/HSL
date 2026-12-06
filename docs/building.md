# 从零构建

目标：一台干净的机器上，从源码与自己的 Steam 副本产出可安装的启动器 HAP、两个运行时
HAP 和可选的 diet 游戏包。所有产物落在 `build/`（git 忽略），仓库只含 HSL 自己的代码。

## 1. 依赖

| 组件 | 版本 / 来源 | 用途 |
|---|---|---|
| OpenHarmony SDK | API 23（`hvigor` + `hdc` + native toolchain） | 编译 HAP |
| JDK | 21 | hvigor |
| Node.js | 18+ | hvigor |
| Python | 3.11+ | 全部脚本（`py -3 -I` 方式调用） |
| Godot 源码 | 4.5.1-stable + OpenHarmony 平台层 | 引擎 |
| .NET | 9.x `linux-musl-arm64` 自包含 runtime pack | CoreCLR 频道的框架程序集 |
| 交叉编译工具链 | clang/lld 18、ninja、Alpine aarch64 crossrootfs（musl-dev、zlib-dev、libgcc/libstdc++） | 编译 patched CoreCLR |
| Steam 游戏 | 《Slay the Spire 2》（用户自购） | PCK、游戏 DLL、Workshop mod |
| HOKIT 调试签名 | 华为开发者证书 + `.p7b` profile | 装到本机 |

Alpine `crossrootfs` 里的 `libcrypto.so.3` / `libssl.so.3` 是必需的：缺少它们
`libSystem.Security.Cryptography.Native.OpenSsl.so` 会直接 `SIGABRT`
（`No usable version of libssl was found`）。

## 2. 准备

```bash
cp hsl.env.example hsl.env      # SDK / JDK / 游戏目录 / 设备地址（不入库）
py -3 scripts/bootstrap_host.py --from <已有 hvigor 工程>   # 一次性 node_modules
```

`hsl.env` 里可覆盖的路径：`HSL_BUILD`（默认 `build`）、`HSL_ENGINE_SRC`、
`HSL_PAYLOAD`、`OHOS_SDK`、`HOST_JDK`、`STS2_DIR`、`HSL_HOST_TEMPLATE`。

## 3. 一条命令产出可安装的 HAP（推荐）

```bash
HOKIT_P12_PWD=... py -3 -I scripts/build_release.py --label 20261206-a
```

它会依次：校验引擎构建树与引擎仓库**逐字节一致**、两边工作区干净 → 检查
`HSL_ENGINE_SRC/bin/libgodot.openharmony.template_release.arm64.so` **比所有引擎源码都新**
（否则直接报错，不允许打包过期引擎）→ 把它 stage 进 `HSL_PAYLOAD` → 构建并签名运行时
HAP 与启动器 HAP → **打开 HAP 校验里面真的装着刚构建的引擎** → 写
`build/release/<label>/manifest.json`（两个仓库 commit、引擎 md5、HAP 的 strip 后 md5、
versionCode）。

为什么需要第 5 步：`build_runtime_hap.py` 是从 `HSL_PAYLOAD` 取 `libgodot.so` 的，而
**没有任何脚本把新构建的引擎放进 payload**。hvigor 打包时还会 `llvm-strip --strip-all`，
所以 HAP 里的 md5 和磁盘上任何文件都不相等 —— 曾经因此把一个旧引擎的 HAP 当成"方案 A"
签名、装机、测量，两轮数据完全相同。现在这种错配会在构建时直接失败。

`--skip-sign` 只构建不签名；`--allow-dirty` 允许脏工作区（仅实验用）。

## 4. 引擎（Godot 4.5.1 + OHOS 平台层）


```bash
# 1) 打 HSL 的引擎补丁（幂等，可重复跑）
HSL_ENGINE_SRC=build/engine-src py -3 scripts/patch_engine.py

# 2) 编译
cd build/engine-src
uv run --with scons==4.11.1 scons platform=openharmony arch=arm64 \
  target=template_release module_mono_enabled=yes vulkan=yes opengl3=no \
  use_volk=yes OPENHARMONY_SDK_PATH=<SDK>/23 generate_bundle=no -j6
cp bin/libgodot.openharmony.template_release.arm64.so ../../build/hap-payload/libgodot.so
```

`engine/patches/` 下的补丁全部幂等，`patch_engine.py` 一次全打：

| 补丁 | 作用 |
|---|---|
| `compat_gdextension.py` | 原版 PCK 没有 `openharmony.*` 条目时回退到 `android.release.arm64` 的文件名，并解析成 HAP libs 的**绝对路径**（`HSL_PACK_LIBS` 或 `/data/storage/el1/bundle/libs/arm64`） |
| `mod_loader.py` | 挂载 `<mods>/*.pck` + 注册 autoload；挂载前后快照/恢复全局类表 |
| `elf_loader.py` | `OS_Unix::open_dynamic_library` 等改走 `hsl_elf_*`（仅 `HSL_ELF_LOADER=1` 时） |
| `hsl_ohos_runtime.py` | `HSL_CL_ARGS_FILE`、`HSL_MODS_DIR`、`HSL_USER_DATA_DIR`、`HSL_EXEC_PATH`、8 MB `HSL_GameThread`、.NET 模块门控 |
| `audio_dummy.py` | 无 FMOD 时的音频占位（可选） |

## 5. 游戏 PCK 瘦身（可选）

```bash
py -3 -I scripts/pck_diet.py --pck "<Steam>/SlayTheSpire2.pck"
# 只重打包（纹理已编码在 build/diet/out）：
py -3 -I scripts/pck_diet.py --pck "<Steam>/SlayTheSpire2.pck" --skip-encode
```

规则（只改 `.ctex` 内部格式，文件名与 `.import` 不变，因此资源引用无需改动）：

| 内容 | 处理 |
|---|---|
| `.ctex` 长边 ≥ 3000 px | 缩到 2560，ASTC 8x8 |
| `.ctex` < 256 px | ASTC 4x4（图标保持锐利） |
| 其它 `.ctex` | ASTC 8x8 |
| 字体 | 只留简中 + 拉丁（删 `CJKjp`/`CJKtc`/`Gyeonggi`/`SourceHanSerifTC`） |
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

条目 17392 → 16376，md5 全部校验通过。已知取舍：日/韩/繁中 UI 回退到简中字体；
大图 8x8 会有轻微软化。

## 5. patched CoreCLR 交叉编译（CoreCLR 频道的前置）

原版 `linux-musl-arm64` CoreCLR 在 OHOS 上起不来，原因全部是 **PAL/GC 的假设**，不是内核
能力（内核允许匿名 RWX 与 RW↔RX，只拒绝文件页可执行）。`loader/coreclr/ohos-coreclr.patch`
是唯一需要的源码改动（逐 hunk 说明与产物 sha256 见
[`loader/coreclr/README.md`](../loader/coreclr/README.md)）：

| 文件 | 改动 | 原因 |
|---|---|---|
| `src/coreclr/gc/unix/numasupport.cpp` | musl 下跳过 NUMA 探测 | OHOS seccomp 对 `get_mempolicy` 抛 SIGSYS，且探测早于任何 handler 安装 |
| `src/coreclr/minipal/Unix/doublemapping.cpp` | `CreateDoubleMemoryMapper()` 在 musl 返回 false | 双映射需要 memfd 上的 `PROT_EXEC`，OHOS 返回 `EACCES` |
| `src/coreclr/vm/threads.h` | `IsWriteBarrierCopyEnabled()` 在 musl 返回 true | 让写屏障被拷进 `ExecutableAllocator` 的匿名内存，而不是对 libcoreclr 自己的 `r-xp` 段做 `mprotect(RWX)`（`EINVAL`，即最初的 `0x800701E7`） |
| `src/coreclr/pal/src/map/virtual.cpp` | commit/protect 失败时 `fprintf` | release 版 PAL 把 `ERROR()` 编译掉了，否则失败静默 |

```bash
# 无 root 的 WSL/Linux：clang+lld 18 解到 ~/llvmroot，ninja 放 ~/bin，
# python 3.12 用 uv 安装，Alpine aarch64 minirootfs 解到 ~/crossrootfs
export PATH=$HOME/.local/bin:$HOME/bin:$HOME/llvmbin:$PATH
export LD_LIBRARY_PATH=$HOME/llvmroot/usr/lib/x86_64-linux-gnu:$LD_LIBRARY_PATH
export ROOTFS_DIR=$HOME/crossrootfs
export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1   # 机器上没有 libicu

cd runtime                     # git clone --branch release/9.0 https://github.com/dotnet/runtime
git apply /path/to/loader/coreclr/ohos-coreclr.patch
./build.sh --subset clr.runtime --configuration Release -arch arm64 --cross \
    --os linux-musl /m:6
# 产物：artifacts/bin/coreclr/linux-musl.arm64.Release/{dlls/mscoree/coreclr/libcoreclr.so,
#       jit/libclrjit.so, gc/libclrgc*.so, ...}
```

把 `libcoreclr.so`、`libclrjit.so`、`libclrgc.so`、`libclrgcexp.so`、`libhostfxr.so`、
`libhostpolicy.so` 拷到 `build/hsl/runtime/native/`（与官方 pack 的原生库同目录，
`stage_dotnet.py` 会让它覆盖同名文件）。

常见构建坑：

| 症状 | 处理 |
|---|---|
| `Couldn't find a valid ICU package` | `export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1` |
| `Switch: -j` 错误 | 并行度用 `/m:6`，或 `NINJAFLAGS=-j6` |
| `…xharness.cli…nupkg … being used by another process` | 有残留进程：`pkill -9 -f dotnet`，删 `~/.nuget/packages` 下对应版本后重跑 |
| CMake 4 拒绝 `cmake_minimum_required(<3.5)` | 装 CMake 3.29 到 `~/bin` |

## 6. .NET 载荷整形（CoreCLR 频道）

```bash
py -3 -I scripts/stage_dotnet.py     # 三源合并 + 四道整形 + 两道闸门
py -3 -I scripts/fix_deps.py         # sts2.deps.json / runtimeconfig.json 改写成 linux-musl-arm64
```

`stage_dotnet.py` 把下面三个来源合成 `build/hsl/dotnet/`，**顺序是语义的一部分**：

1. `build/managed-game/`（Steam 的 win-x64 自包含载荷）——**先拷**，并且只取真正带 CLI
   头的托管 DLL，`*.exe` 与 win 原生 DLL（`coreclr.dll`、`steam_api64.dll`…）一律跳过；
2. `build/hsl/fx-arm64/managed/`（官方 arm64 运行时包）——**后拷覆盖**，否则游戏的 x64
   ReadyToRun 版 BCL 会盖掉 arm64 框架程序集，CoreCLR 加载 `System.Private.CoreLib.dll`
   直接 `0x8007000B`；
3. 原生库：先 `fx-arm64/native`，再 `build/hsl/runtime/native`（patched CoreCLR 赢）。

随后做四件事（细节见 `modding.md` 的“兼容层”）：

| 整形 | 作用 |
|---|---|
| PE 机器字 `0x8664 → 0xAA64` | `sts2.dll` / `Steamworks.NET.dll` 是 PE32+ + ILONLY，CoreCLR 的 binder 只按机器字判架构 |
| `.so` 的 `DT_NEEDED` `libc.musl-aarch64.so.1 → libc.so` | OHOS 只有 `libc.so`（纯 Python 原地改写，文件大小与偏移不变） |
| `0Harmony` 两处 IL 补丁 + 抽出 `libmm_exhelper.so` | 见 `modding.md` |
| 闸门 | 任何 `.dll` 无 CLI 头、或 x64 非 ILONLY，脚本直接失败 |

`fix_deps.py` 把 `sts2.deps.json` 从 `win-x64` 改写成 `linux-musl-arm64`，同步
`sts2.runtimeconfig.json` 的框架版本，并从 native 资产里去掉 OHOS 上不可能存在的
`libcoreclrtraceptprovider.so`（需要 `liblttng-ust.so.0`）与 `createdump`。

## 7. 打包 HAP

```bash
# 稳定版（AOT）
HSL_HOST_TEMPLATE=<hvigor 模板> py -3 -I scripts/build_runtime_hap.py --channel aot

# 测试版（CoreCLR / DLL Mod）
HSL_HOST_TEMPLATE=<hvigor 模板> py -3 -I scripts/build_runtime_hap.py --channel coreclr

# 启动器（3.4 MB，不含引擎）
py -3 -I scripts/build_launcher.py
```

产物：

| 路径 | 大小 |
|---|---|
| `build/hsl/runtime-app/aot/hsl-runtime-aot-unsigned.hap` | ~220 MB |
| `build/hsl/runtime-app/coreclr/hsl-runtime-coreclr-unsigned.hap` | ~348 MB |
| `build/hsl/launcher/hsl-shell-unsigned.hap` | ~3.4 MB |

要点：

- `build_runtime_hap.py` 每个频道一个 bundle（`com.x.hsl.runtime.<channel>`）并各自
  bump `versionCode`（`build/hsl/versions-runtime.json`）；`build/hsl/dotnet/` 是
  CoreCLR 频道原生库唯一的暂存源，打完包前还会对 `entry/libs/arm64-v8a/*.so*` 再跑一次
  `DT_NEEDED` 检查，发现 musl 直接失败。
- `copy_if_different()` 比 SHA-256 而不是大小：原地改写 `.dynstr` 不改文件大小。

## 8. 上机前自检

```bash
# CoreCLR 频道：必须 0 problems
py -3 -I scripts/check_runtime_pack.py \
  --hap build/hsl/runtime-app/coreclr/hsl-runtime-coreclr-unsigned.hap --channel coreclr

# mod PCK 体检（可选）
py -3 -I scripts/pck_mod_check.py --base <game.pck> --mod <mod.pck>
```

`check_runtime_pack.py --hap … --channel coreclr` 会验证：必需文件齐全、每个 `.dll` 都是
CLI 程序集且不是 x64 ReadyToRun、没有 `.so` 还带 musl/越界 RPATH、`sts2.deps.json` 的
RID / 框架版本 / 资产与实装一致、`libcoreclr.so` 带版本戳（自发构建通常是
`Version N/A`，可加 `--allow-unversioned-coreclr`）。它也接受解包目录
（`libs/arm64-v8a/`）与 `.hap`（`libs/arm64/`）两种布局。

`pck_mod_check.py` 把 mod PCK 与游戏索引对比，输出新增/覆盖条目与 remap，退出码 `0`
表示可直接挂载、`2` 表示需要 C# 注册。

## 9. HOKIT 签名与安装

签名材料不入库：证书 `.p12`、profile `.p7b`、口令都在环境变量或 `hsl.env`(git-ignore) 里。

```bash
# 首次：给一个新 bundle 申请/复用 debug profile（会联网访问 AGC）
export HOKIT_P12_PWD=***          # 只在本机 shell 里导出，绝不写进仓库
py -3 scripts/sign_hap_hokit.py \
  --hap build/hsl/launcher/hsl-shell-unsigned.hap \
  --bundle com.x.hsl \
  --profile build/hokit-provision/com.x.hsl.p7b
# 之后（profile 已缓存，可离线）
py -3 scripts/sign_hap_hokit.py --hap <unsigned.hap> --bundle com.x.hsl \
  --profile build/hokit-provision/com.x.hsl.p7b
```

安装：

```bash
hdc file send <signed.hap> /data/local/tmp/hsl/
hdc shell "bm install -r -g -p /data/local/tmp/hsl/<signed.hap>"
```

`versionCode` 规则（同一 bundle 内必须单调递增，`bm` 拒绝降级）：

- 启动器与运行时是**不同 bundle**，各自的 `versionCode` 互不影响，可独立升级；
- 运行时频道每次打包自动 bump，重装同版本会被拒（错误 `9568263 install version
  downgrade`）——重新打包即可；
- 换引擎/换 .NET 载荷才需要重发 ~348 MB；只改启动器只传 3.4 MB。

## 10. 验收清单

1. 装启动器 + 一个运行时 HAP，桌面只有启动器一个图标。
2. 导入 `SlayTheSpire2.diet.zip` 或选公共目录里的 PCK → 新建实例 → 启动到主菜单，
   `Project FPS: 60`，Spine 动画与 FMOD 正常（`FMOD Sound System: Successfully
   initialized`）。
3. AOT 通道：放一个资源覆盖型 PCK mod，日志出现 `HSL mod: content pack mounted`。
4. CoreCLR 通道：放 BaseLib，日志出现 `[BaseLib] Applied 287 patches successfully,
   0 failed`，主菜单出现 BaseLib 的「模组配置」按钮。
5. 联机：见 `multiplayer.md`。
6. 已知无害噪声：Sentry GDExtension 缺失、`text_server_adv` 动态字体缓存警告、
   `dxgi.dll` 缺失。
