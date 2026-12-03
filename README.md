# HSL — Slay the Spire 2 for HarmonyOS PC

在 HarmonyOS PC（ARM64，已实测 MateBook Pro S / Maleoon 935）上运行《杀戮尖塔 2》：
一个 **3.3 MB** 的 ArkTS 启动器 HAP + **可导入的运行时 HAP**（引擎 + .NET 9 + 游戏载荷），
游戏 PCK 原样零拷贝使用。仓库只放 HSL 自己的代码；游戏数据、引擎二进制、SDK 与签名
材料都不入库。

**当前状态：可玩。** 原版 / diet PCK 进主菜单进局稳定 60 FPS，Spine 动画与 FMOD 音频
正常，**C# / Harmony DLL mod 已真机验证**（BaseLib `287/287` 补丁成功、RitsuLib、
随机数预测 RandomForeseer 四个 mod 同时加载）。

---

## 1. 架构（方案 2：启动器 + 独立运行时 App）

```
                 ┌──────────────────────────────┐
  用户点击 ──────▶│  hsl 启动器 HAP (3.3 MB)      │  ArkTS 壳 + :game 进程
                 │  loader/elf (hsl_elf)         │  下载 / 导入 / 局域网推送 pack
                 └───────────┬──────────────────┘
                             │ 启动（bundle + aa start 参数）
             ┌───────────────┴────────────────┐
             ▼                                ▼
  ┌───────────────────────┐        ┌──────────────────────────────┐
  │ AOT 运行时 HAP         │        │ CoreCLR 运行时 HAP (beta)     │
  │ sts2.so (NativeAOT)    │        │ libcoreclr + libhostfxr + BCL │
  │ 稳定、体积小、启动快    │        │ 可加载 sts2.dll + C#/DLL mod  │
  └───────────────────────┘        └──────────────────────────────┘
             └──────────── 共用 ─────────────┘
                    游戏 PCK（零拷贝、原样）
                    mods/*.pck, mods/*/*.dll
```

- **引擎是补丁后的 Godot 4.5.1**（`engine/patches/`，`scripts/patch_engine.py` 一键打全）。
- **游戏数据零修改**：Steam 的 `SlayTheSpire2.pck` 直接使用。原版 PCK 的 `.gdextension`
  里没有 `openharmony.*` 条目，引擎回退到 Android arm64 库并解析成 HAP libs 的绝对路径
  （`engine/patches/compat_gdextension.py`）。
- **运行时是数据**：pack = zip + 逐文件 sha256 的 `runtime.json`，装到
  `个人/下载/HSL`，不进系统安装流程；换引擎不重装 App。
- **mod 是外挂**：PCK mod 启动时挂载 `<files>/mods/*.pck`；DLL mod 由游戏的
  `ModManager` 扫描 `<instance>/mods/<Mod>/*.json` 清单，CoreCLR 运行时加载程序集。
- **引擎跑在自己的线程上**：`platform/openharmony/bridge_openharmony.cpp` 把整个
  `godot_step` 移到 8 MB 的 `HSL_GameThread`。ArkUI 的 `OS_VSyncThread` 栈太小，
  CoreCLR 在 FMOD/Spine 就绪后做一次大 `alloca` 会直接踩到 guard page
  （`SIGSEGV si_code=2`、`addr == sp`、`libcoreclr+0x63077c`）。

## 2. 已验证能力（真机，HarmonyOS PC / ARM64）

| 能力 | 状态 | 说明 |
|---|---|---|
| 原版 / diet PCK 启动、进局 | ✅ | 60 FPS 稳定（`Project FPS: 60 (16.66 mspf)`） |
| Spine 骨骼动画 | ✅ | 主菜单背景、角色、卡面特效全部渲染 |
| FMOD / FMOD Studio 音频 | ✅ | `FMOD Sound System: Successfully initialized` |
| 资源覆盖型 PCK mod | ✅ | 「劣人TV」等 Workshop PCK mod |
| **C# / Harmony DLL mod** | ✅ | BaseLib **287/287** 补丁成功；RitsuLib、随机数预测同时装载 |
| .NET 9 CoreCLR 自包含运行时 | ✅ | hostfxr → coreclr → 托管 `sts2.dll` → `GodotPlugins` |
| 局域网 / 中转联机 | ✅ | `LanMultiplayerPatches` + PC 端 `HstsRelay.exe`（链路已打通） |
| 官方 ReleaseInfo（版本校验） | ✅ | `release_info.json` 放到实例根目录即可 |

已知非阻塞项：`dxgi.dll`（Windows 显卡探测）在 OHOS 上缺失只是日志噪音；
`text_server_adv` 动态字体会刷 `_ensure_cache_for_size` 警告（不影响游戏）。

## 3. 从零构建（Build from zero）

### 3.1 依赖

| 组件 | 版本 / 来源 | 用途 |
|---|---|---|
| OpenHarmony SDK | API 23（`hvigor` + `hdc` + native toolchain） | 编译 HAP |
| JDK | 21 | hvigor |
| Node.js | 18+ | hvigor |
| Python | 3.11+ | 全部脚本 |
| Godot 源码 | 4.5.1-stable + OpenHarmony 平台层 | 引擎 |
| .NET SDK / runtime pack | 9.x，**`linux-musl-arm64`** 自包含包 | CoreCLR 频道 |
| Steam 游戏 | 《Slay the Spire 2》（用户自购） | PCK + 游戏二进制 + Workshop mod |
| HOKIT 调试签名 | 华为开发者证书 + profile | 装到本机 |

另外需要 Alpine `crossrootfs` 里的 `libcrypto.so.3` / `libssl.so.3`（.NET 加密模块用；
没有它们 `libSystem.Security.Cryptography.Native.OpenSsl.so` 会 abort）。

### 3.2 步骤

```bash
cp hsl.env.example hsl.env              # SDK / JDK / 游戏目录 / 设备地址
py -3 scripts/bootstrap_host.py --from <已有 hvigor 工程>   # 一次性 node_modules

# 1) 引擎：把 Godot 4.5.1 源码解到 build/engine-src，然后
HSL_ENGINE_SRC=build/engine-src py -3 scripts/patch_engine.py   # 幂等，可重复跑
cd build/engine-src && uv run --with scons==4.11.1 scons platform=openharmony arch=arm64 \
  target=template_release module_mono_enabled=yes vulkan=yes opengl3=no use_volk=yes \
  OPENHARMONY_SDK_PATH=<SDK>/23 generate_bundle=no -j6
cp bin/libgodot.openharmony.template_release.arm64.so ../hap-payload/libgodot.so

# 2) 游戏载荷 + .NET 运行时
py -3 -I scripts/stage_dotnet.py         # 程序集整形、PE 机器字、musl→libc、0Harmony 补丁
py -3 -I scripts/fix_deps.py             # 重写 sts2.deps.json 的目标 RID
HSL_HOST_TEMPLATE=<hvigor 模板> py -3 -I scripts/build_runtime_hap.py --channel coreclr

# 3) 上机前最后一道闸：必须 0 problems
py -3 -I scripts/check_runtime_pack.py \
  --hap build/hsl/runtime-app/coreclr/hsl-runtime-coreclr-unsigned.hap \
  --channel coreclr --allow-unversioned-coreclr

# 4) 签名 → 安装
HOKIT_P12_PWD=*** py -3 scripts/sign_hap_hokit.py --hap <unsigned.hap> --bundle <bundle> --profile <p7b>
hdc install -r -g -p <signed.hap>

# 5) PCK 瘦身（可选）与 mod 体检
py -3 -I scripts/pck_diet.py --pck "<Steam>/SlayTheSpire2.pck"
py -3 -I scripts/pck_mod_check.py --base <pck> --mod <mod.pck>
```

`scripts/stage_dotnet.py` 会做四件容易被忽略的事，缺一件 CoreCLR 就起不来：

1. **PE 机器字**：`sts2.dll` / `Steamworks.NET.dll` 是 PE32+ + ILONLY + `Machine=0x8664`。
   CoreCLR 的 binder 对 PE32+ 图像**只按机器字判架构**（即使 ILONLY），arm64 进程会以
   `ERROR_BAD_FORMAT` 拒绝 —— 必须在**暂存副本**上改成 `0xAA64`（游戏目录原文件不动）。
2. **musl soname**：`.so` 的 `DT_NEEDED libc.musl-aarch64.so.1` 改写成 `libc.so`。
3. **0Harmony**：两处 2~3 字节的 IL 补丁 —— 平台判定 `Posix→Linux`；`DropLibrary`
   直接返回 `MONOMOD_HelperDropPath`（OHOS 沙箱没有 `/tmp`，也不允许从数据目录 `dlopen`）。
4. **异常辅助库**：从 `0Harmony.dll` 抽出 `exhelper_linux_arm64.so`（4312 字节），用
   `patchelf --add-needed libgcc_s.so.1 --add-needed libc.so` 补上依赖。musl 只按对象自己的
   `DT_NEEDED` 解析未定义符号，缺这两条就会 `_Unwind_RaiseException: symbol not found`，
   Harmony 的每个包装器都会失败。

## 4. 目录

```
launcher/            ArkTS 启动器（entry）+ 游戏进程（runtime），同一 bundle
runtime-host/        独立运行时 App 工程（coreclr / aot 频道）
loader/              ELF loader / shim / probe：hsl_elf、CoreCLR 探针
engine/patches/      引擎补丁（patch_engine.py 自动调用，全部幂等）
  compat_gdextension.py  原版 PCK 的 GDExtension 回退 + 绝对路径解析
  mod_loader.py          mods/*.pck 挂载、autoload、全局类表保护
  elf_loader.py          hsl_elf 钩子（从 pack 里加载引擎 .so）
  audio_dummy.py         无 FMOD 时的音频占位
  hsl_ohos_runtime.py    HSL_CL_ARGS_FILE / 8MB HSL_GameThread / 目录与 .NET 环境钩子
scripts/             构建、打包、签名、推送、PCK 工具、载荷整形
host-template/       hvigor 模板
mods/hsts_tuning/    渲染倍率 / 特效密度 mod 源
docs/                架构、构建、mod、联机、平台坑（索引见 docs/README.md）
tools/godot_diet/    headless Godot 工程（PCK 瘦身宿主）
```

## 5. 合法边界（重要）

HSL 只发布**它自己的源代码**：启动器、运行时宿主、loader、引擎补丁与构建脚本。

- **不包含**《杀戮尖塔 2》的任何游戏数据（PCK、`.so`、`sts2.dll`、美术 / 音频），
  也不包含 FMOD / Spine 的二进制 —— 这些都由**用户自己的 Steam 副本**在本地构建。
- **不包含**签名证书、私钥、profile 或设备信息。
- FHSL 不鼓励也不协助绕过游戏授权：CoreCLR 频道使用游戏自身在 `--force-steam=off`
  下的单机路径（游戏官方支持的离线/编辑器模式），不伪造 Steam 身份。
- 引擎（Godot 4.5.1）为 MIT；第三方组件见 `THIRD_PARTY_NOTICES.md`。
- 发布构建产物（HAP）前请自行确认 FMOD / Spine / 游戏素材的再分发许可；推荐的公开
  产物是 **源码 + 启动器 HAP**，引擎与载荷由用户本地生成。

## 6. 文档

[`docs/`](docs/README.md) 是文档索引：

- [`docs/architecture.md`](docs/architecture.md) — 方案 2 架构：三层 HAP、Want Protocol、零拷贝 PCK、dlopen 边界、`HSL_GameThread`
- [`docs/building.md`](docs/building.md) — 从零构建：引擎、diet PCK、patched CoreCLR 交叉编译、载荷整形、HAP 打包与签名
- [`docs/modding.md`](docs/modding.md) — PCK / C# Harmony mod、`ModManager` 规则、智能导入、ARM64 兼容层、已验证 mod
- [`docs/multiplayer.md`](docs/multiplayer.md) — 局域网与 `HstsRelay` 联机、`release_info.json`、双端 mod 一致性
- [`docs/ohos-quirks.md`](docs/ohos-quirks.md) — HarmonyOS PC 平台坑与错误码排错

贡献方式见 `CONTRIBUTING.md`，第三方组件与许可见 `THIRD_PARTY_NOTICES.md`。

## 7. 许可

MIT，见 `LICENSE`。
