# 构建（HSL 3.0）

目标：在一台干净的机器上，从源码和自己的 Steam 副本产出**两个**可发布文件：

| 产物 | 体积 | 怎么来 |
| :--- | ---: | :--- |
| `hsl-runtime-coreclr.zip` | ~66.6 MiB | `scripts/build_runtime_zip.py` |
| `hsl-launcher.hap` | ~5.5 MiB | `scripts/build_launcher.py --sign` |

所有产物落在 `build/`（git 忽略），仓库只含 HSL 自己的代码。**没有 AOT 通道，也没有要一起
安装的运行时 HAP。**

---

## 1. 依赖

| 组件 | 版本 / 来源 | 用途 |
|---|---|---|
| OpenHarmony SDK | API 23（`hvigor` + `hdc` + native toolchain） | 编译 HAP |
| JDK / Node.js | 21 / 18+（建议用 DevEco 自带 Node，见下） | hvigor |
| Python | 3.11+ | 全部脚本（统一用 `py -3 -I` 调用） |
| Godot 源码 | 4.5.1-stable + OpenHarmony 平台层 | 引擎 |
| .NET | 9.x `linux-musl-arm64` 自包含 runtime pack | CoreCLR 框架程序集 |
| 交叉编译工具链 | clang/lld 18、ninja、Alpine aarch64 crossrootfs | 编译打过补丁的 CoreCLR |
| Steam 游戏 | 《Slay the Spire 2》（用户自购） | PCK、游戏 DLL、Workshop mod |
| HoKit 调试签名 | 华为开发者证书 + `.p7b` profile | 装到本机 |

> hvigor 会调 `fs.rmdirSync(dir, {recursive:true})`，Node ≥ 26 直接拒绝
> （`ERR_INVALID_ARG_VALUE`）。`scripts/_hsl_env.py` 默认用 DevEco Studio 自带的
> Node 24；可用 `HSL_NODE=/path/to/node` 覆盖。

## 2. 准备

```bash
cp hsl.env.example hsl.env        # SDK / JDK / 游戏目录（不入库）
py -3 scripts/bootstrap_host.py --from <已有 hvigor 工程>   # 一次性 node_modules
```

`hsl.env` 可覆盖：`HSL_BUILD`（默认 `build`）、`HSL_ENGINE_SRC`、`HSL_PAYLOAD`、
`OHOS_SDK`、`HOST_JDK`、`STS2_DIR`、`HSL_HOST_TEMPLATE`、`HSL_NODE`。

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
`--allow-dirty`。

为什么这些断言是必须的：旧流水线没有任何机制保证打包进去的引擎是刚构建的那个，于是
"发布"过一份几周前的 `libgodot.so`，两轮测量数字完全相同。现在任何错配都会在构建时失败。

## 4. 引擎（Godot 4.5.1 + OpenHarmony 平台层）

```bash
# 1) 打 HSL 的引擎补丁（幂等，可重复跑）
HSL_ENGINE_SRC=build/engine-src py -3 scripts/patch_engine.py

# 2) 编译
cd build/engine-src
uv run --with scons==4.11.1 scons platform=openharmony arch=arm64 \
  target=template_release module_mono_enabled=yes vulkan=yes opengl3=no \
  use_volk=yes OPENHARMONY_SDK_PATH=<SDK>/23 generate_bundle=no -j6
cp bin/libgodot.openharmony.template_release.arm64.so ../../build/hap-payload/libgodot.so

# 3) 证明构建树没有偏离引擎仓库（build_release.py 也会跑）
py -3 scripts/engine_sync.py            # --quiet 只看退出码
```

`engine/patches/` 下的补丁全部幂等，`patch_engine.py` 一次全打：

| 补丁 | 作用 |
|---|---|
| `hsl_ohos_runtime.py` | `HSL_CL_ARGS_FILE`、`HSL_MODS_DIR`、`HSL_USER_DATA_DIR`、`HSL_EXEC_PATH`、8 MB `HSL_GameThread`、.NET 模块门控 |
| `elf_loader.py` | `OS_Unix::open_dynamic_library` / 符号查找 / close 改走 `hsl_elf_*`（`HSL_ELF_LOADER=1` 时） |
| `mod_loader.py` | 挂载 `<mods>/*.pck` + 注册 autoload；挂载前后快照/恢复全局类表 |
| `compat_gdextension.py` | 原版 PCK 没有 `openharmony.*` 条目时回退到 `android.release.arm64` 文件名，并解析成运行时 `libs/` 的绝对路径 |
| `particles_attractor_trim.py` | 粒子 shader 的 3D 吸引子/碰撞体按 defines 裁剪（默认关） |
| `cheap_turbulence_noise.py` | 轻量 turbulence 变体（默认关） |
| `audio_dummy.py` | 无 FMOD 时的音频占位（可选） |
| `pso_cache_probe.py` | `[psocache]` 诊断（`HSL_PSO_PROBE=1` 才做 FAIL_ON 探测） |

`build_runtime_zip.py` 会拒绝打包"比源码旧"的引擎（`--allow-stale-engine` 可跳过），也会跑
一次 `engine_sync.py`。它还会断言 strip 后的 md5 等于
`EXPECT_ENGINE_MD5_STRIPPED`——换了引擎就必须先在设备上验证，然后更新
`scripts/build_runtime_zip.py` 里的常量（或临时 `--no-expect-md5`）。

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

### 5.3 内部载荷载体 HAP

`build_runtime_zip.py` 取文件集的来源是 `build/hsl/runtime-app/coreclr/` 里的一个
**载荷载体 HAP**（`build_runtime_hap.py --channel coreclr`）。它只是"已验证能启动的那套
文件组合"的容器，**3.0 从不发布它**：

```bash
HSL_HOST_TEMPLATE=<hvigor 模板> py -3 -I scripts/build_runtime_hap.py --channel coreclr
```

它把 `build/hsl/dotnet/` 整目录拷进 `entry/libs/arm64-v8a/`（托管 DLL 与已改写 soname 的
原生库同处一个目录），并在 hvigor 之前再查一次每个 `.so` 的 `DT_NEEDED`。

也可以完全跳过载体 HAP，直接给 zip 脚本一个解包好的目录：

```bash
py -3 -I scripts/build_runtime_zip.py --payload-dir <有 libs/ 和 managed/ 的目录>
```

### 5.4 打运行时 ZIP

```bash
py -3 -I scripts/build_runtime_zip.py
# 可选：--engine <libgodot…so>  --no-strip  --allow-stale-engine  --no-expect-md5
```

产出（都在 `build/`，git 忽略）：

```
build/hsl/runtime-zip/hsl-runtime-coreclr.zip
build/hsl/runtime-zip/hsl-runtime-coreclr.zip.sha256
build/hsl/runtime-zip/runtime_manifest.json
build/hsl/runtime-zip/payload/{libs,managed}/        # 暂存，下次复用
```

规则：

- `libs/` = strip 过的引擎 + 22 个 CoreCLR/FMOD/Spine/C++/OpenSSL/exhelper 库；
  `managed/` = 187 `.dll` + 4 `.json`；
- **`sts2.so`（123 MiB 的 AOT 复合镜像）永不入包**，`libentry.so` 也不入包（它在 HAP 里）——
  少了前者，zip 才是 ~66 MiB 而不是 ~190 MiB；
- `llvm-strip --strip-all` 省下 ~19 MiB 未压缩体积（约 30–50 MiB 的页缓存/RSS 压力），
  与 hvigor 打包时做的事一致，因此设备上的既有行为不变；
- 每个文件的 md5 + 引擎 md5 + zip 的 sha256 写进 `runtime_manifest.json`（包内也有一份）。

## 6. 打启动器 HAP

```bash
py -3 -I scripts/build_launcher.py                 # debug，未签名
py -3 -I scripts/build_launcher.py --release        # release
py -3 -I scripts/build_launcher.py --release --sign  # 发布用
```

它会：

1. `ensure_headers()`：从引擎树补 `include/bridge_openharmony.h`（引擎胶水，不随仓库走）；
2. 写 `build-profile.json5`、复用 `host-template/` 的 `node_modules`、同步 `libentry.so` 的
   ArkTS 类型；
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
  --hap build/hsl/runtime-app/coreclr/hsl-runtime-coreclr-unsigned.hap --channel coreclr
```

它验证：必需文件齐全、每个 `.dll` 都是 CLI 程序集且不是 x64 ReadyToRun、没有 `.so` 还带
musl soname 或越界 RPATH、`sts2.deps.json` 的 RID/框架版本/资产与实装一致、
`libcoreclr.so` 带版本戳（自发构建常是 `Version N/A`，可加 `--allow-unversioned-coreclr`）。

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
