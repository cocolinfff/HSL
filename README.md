<div align="center">

<img src="launcher/AppScope/resources/base/media/app_icon.png" alt="HSL Logo" width="112" />

# HSL

**《杀戮尖塔 2》（Slay the Spire 2）HarmonyOS 手机 / 平板 / PC 原生启动器与运行时**

[![HarmonyOS](https://img.shields.io/badge/HarmonyOS%20Phone%20%7C%20Tablet%20%7C%20PC-ARM64%20%7C%20API%2023%2B-0A59F7?style=flat-square)](https://github.com/cocolinfff/HSL)
[![GitHub Release](https://img.shields.io/github/v/release/cocolinfff/HSL?style=flat-square&label=Releases)](https://github.com/cocolinfff/HSL/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-2EA043?style=flat-square)](LICENSE)

非模拟器、非云串流，在 HarmonyOS 手机 / 平板 / PC 上原生 60 FPS 畅玩《杀戮尖塔 2》，一个 HAP 三设备通用，完整支持 Spine 动画、FMOD 音频、C# / Harmony 模组与 Steam 好友联机。

[实机画面](#实机画面) · [HSL 3.1](#hsl-31手机--平板--pc单-hap--zip-运行时) · [快速上手](#快速上手) · [联机与-mod](#联机与-mod) · [开发者文档](#开发者文档)

<br />

<img src="docs/assets/launcher.jpg" alt="HSL 启动器主界面" width="880" />

<sub>HSL 启动器：一键安装、游戏包管理、渲染倍率调节与 Mod 一键启停</sub>

</div>

---

## 实机画面

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/assets/mod-showcase.jpg" alt="MateBook Pro S HarmonyOS 7.0 实机运行 LexNinja2 模组" width="100%" />
      <br />
      <sub><b>华为 MateBook Pro S（HarmonyOS 7.0）实机拍摄</b><br />CoreCLR 运行时同时加载 BaseLib / RitsuLib / LexNinja2 等角色模组</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/assets/main-menu.jpg" alt="Slay the Spire 2 中文主菜单" width="100%" />
      <br />
      <sub><b>原生中文主菜单（60 FPS）</b><br />Spine 骨骼动画、FMOD 音频与多个模组协同运行正常</sub>
    </td>
  </tr>
</table>

---

## HSL 3.1：手机 / 平板 / PC（单 HAP + ZIP 运行时）

3.1 只有**两个下载物**，没有运行时 HAP、没有 AOT 通道、没有外挂运行时包，
**也没有按设备区分的第二个包**：

| 产物 | 体积 | 内容 |
| :--- | :--- | :--- |
| `hsl-launcher.hap`（`com.sts2ohos.hsl`） | **~3.7 MiB** | ArkTS 启动器 UI + `GameAbility`（独立 `:game` 进程）。`deviceTypes: ["phone","tablet","2in1"]`，`libs/` 里**只有** `libentry.so` |
| `hsl-runtime-coreclr.zip` | **~66.6 MiB** | 引擎（`libgodot.so`）、CoreCLR、FMOD、Spine、187 个托管程序集（三设备共用一份） |

**同一份 HAP 原生支持三设备**（HarmonyOS SDK **26.0.1** 编译，`targetSdkVersion` 23 /
`compatibleSdkVersion` 20）：

| 设备形态 | 实测机型 | 存储根目录 |
| :--- | :--- | :--- |
| 手机 `phone` | Huawei Mate 90 Pro | `<filesDir>/HSL`（**零权限沙盒**，不弹授权框） |
| 平板 `tablet` | Huawei MatePad Mini | `<Download>/HSL`（紧凑横屏布局） |
| PC `2in1` | Huawei MateBook Pro S | `<Download>/HSL` |

- **进程内 ELF 加载器**：HarmonyOS 的内核 `MAP_XPM` 校验拒绝 `dlopen()` 任何不属于已签名
  HAP 的 `.so`，所以 zip 里的原生库由 `libentry.so` 内的 `hsl_elf_loader` 映射进匿名内存
  （`mmap(MAP_ANONYMOUS)` + `pread` + `mprotect(PROT_EXEC)`），系统链接器全程不参与。
  首次启动解包一次，之后每次启动两次 `stat()` + 一次小文件读直接进入引擎，**每次启动的
  ELF 加载约 212 ms，稳态开销 ~0%**。
- **`OHAudio` CFI trampoline**：`libohaudio` 是 CFI 加固库，回调指针落进匿名映射会被
  `__cfi_slowpath` 判死（`SEGV_ACCERR`）。所有音频回调注册在 `libentry.so`（正常的
  链接器加载 DSO）里再转发给引擎，`audio_cfi_shim` 就干这件事。
- **一键装**：启动器内「一键安装」直接下载并解包 zip 到 `filesDir/runtimes/coreclr`，
  原子落盘（`.unpack` → rename）+ `.ready` 戳记，中断不会留下半个运行时。
- **手机适配**：HarmonyOS 手机 SELinux 在 `el2` 沙盒里同时禁 `link()` / `symlink()`，
  `.NET` 的 `NATIVE_DLL_SEARCH_DIRECTORIES` 因此由 `hsl_runtime.cpp` 用**原子拷贝回退**
  （`.tmp` → `chmod 0644` → `rename`，同尺寸即跳过）补齐；并预加载 `librawfile.z.so`
  修掉 `OH_ResourceManager_*` 未解析符号。手机用零权限沙盒存储，平板 / PC 不变。
- **可诊断的失败**：`setup()` 返回错误字符串而非 `null`，缺 JIT ACL
  （`ALLOW_WRITABLE_CODE_MEMORY`）时设置页直接显示；引导日志 `runtime_boot.log` 与
  `crash.txt` 的每一帧都经 `hsl_elf_loader` 的 `dladdr` **符号化成「模块 + 偏移」**，
  手机 39 位地址空间下也能走出完整帧链。

### 核心亮点

- **原生 60 FPS**：自建 Godot 4.5.1 + OpenHarmony Vulkan 后端，真机满帧，不走模拟器。
- **引擎/运行时优化已默认编译**：粒子管线裁剪、Canvas 异步 PSO + RD 空管线保护、
  原生 VSync 120 Hz 期望帧率、VFX 预热、去掉游戏强制的 `GC.Collect()`。90 秒 AutoSlay
  受控 A/B：帧均值 **15.2–16.2 ms → 11.15 ms**，`dt95` **43–44 → 19.69 ms**，
  `>33ms` **8.2% → 2.2%**（明细见 [docs/performance.md](docs/performance.md)）。
- **Mod**：C# / Harmony `.dll` mod、资源覆盖 `.pck` mod、带 `lib/`+`compat/` 子目录的
  loader mod 全部原生运行；支持拖拽导入、拖动/箭头排序、一键全开全关。
- **联机**：游戏自带 LAN / ENet 路径 + `HstsRelay` 中继回 Steam 好友大厅
  （见 [docs/multiplayer.md](docs/multiplayer.md)）。
- **零拷贝游戏包**：`SlayTheSpire2.pck` / Diet 包原样读取，不改写 Steam 原版文件。

---

## 快速上手

### 1. 安装启动器

从 [GitHub Releases](https://github.com/cocolinfff/HSL/releases) 下载 `hsl-launcher.hap`
（**一个** HAP 就够了）。

> [!NOTE]
> 受 HarmonyOS 签名机制限制，Releases 里的 `.hap` 是未签名版。装到本机前请用
> **[HoKit](https://github.com/yabi-zzh/HoKit)** 或个人开发者证书自签名，命令见
> [docs/building.md](docs/building.md#8-签名与安装)。

### 2. 一键安装运行时与游戏包

打开 HSL 启动器 → 右上角 **「一键安装」**，它会按顺序做两件事：

1. 下载 `hsl-runtime-coreclr.zip`（~66.6 MiB）并解包到应用沙箱
   `filesDir/runtimes/coreclr`；
2. 下载 Diet 游戏包 `SlayTheSpire2.diet.zip` 并导入。

下载源默认 CDN 加速、失败自动回退 GitHub Releases；也可以手动填镜像地址。想离线装的话，
把 zip 放进 `Download/HSL/coreclr/` 或直接拖进启动器窗口即可。

**Diet 游戏包**（固定在 `2.0` Release，不随版本重传）：

| 通道 | 地址 |
| :--- | :--- |
| CDN 直链 | <https://h-sts2-launcher.bond/SlayTheSpire2.diet.zip> |
| GitHub `2.0` | <https://github.com/cocolinfff/HSL/releases/download/2.0/SlayTheSpire2.diet.zip> |
| 夸克网盘（备用） | <https://pan.quark.cn/s/32c3d01e413f> 提取码 `r5aj` |

有正版 Steam 副本也可以自己导入：把 `SlayTheSpire2.pck` 拖进启动器，或用
`scripts/pck_diet.py` 生成瘦身包。

### 3. 启动

选择显示模式（全屏 / 窗口化 / 无边框）与渲染倍率，勾选要启用的 Mod，点 **「启动游戏」**。

---

## 联机与 Mod

- **联机**：在一台登录了正版 Steam 账号的 Windows 电脑上运行 Releases 里的
  `HstsRelay-win-x64.zip`，在启动器「联机中继」里填 `PC局域网IP:33772`，游戏内走
  「多人模式 → 加入好友」。同一网段也可以直连（默认 `33771`）。规则见
  [docs/multiplayer.md](docs/multiplayer.md)。
- **Mod**：把 mod 的 `.zip` 或解压后的文件夹拖进启动器窗口即可；目录型 mod 的内部结构
  原样保留。`.pck`（资源覆盖）与 `.dll`（C# / Harmony）都直接生效，不再需要切换运行时。
  规则与已验证 mod 列表见 [docs/modding.md](docs/modding.md)。

---

## 已验证环境与模组

- **真机平台（三设备）**：华为 MateBook Pro S（PC / `2in1`）、MatePad Mini（`tablet`）、
  Mate 90 Pro（`phone`）—— 原版与 Diet 包均能原生启动，PC 稳定 60 FPS。
- **已验证 mod**：`BaseLib`、`RitsuLib`、`RandomForeseer`、`LexNinja2`、`LieRenTVmod`、
  `HslLanMultiplayer`（本仓库）。
- **存档兼容**：`Download/HSL/saves/` 下的存档在 2.x → 3.0 → 3.1 升级后继续可用
  （手机沙盒模式为 `<filesDir>/HSL/saves/`）。

---

## 开发者文档

| 文档 | 内容 |
| :--- | :--- |
| [RELEASE.md](RELEASE.md) | HSL 3.1.0 发布说明（三设备支持）、资产清单、升级注意事项 |
| [docs/README.md](docs/README.md) | 文档索引与常见问题速查 |
| [docs/architecture.md](docs/architecture.md) | 单 HAP + `:game` 进程、`hsl_elf_loader`、`audio_cfi_shim`、运行时解包与目录布局 |
| [docs/building.md](docs/building.md) | 构建 `hsl-runtime-coreclr.zip` / 启动器 HAP / 发布包，引擎同步与签名 |
| [docs/performance.md](docs/performance.md) | 已验证的收益与被否决/回退的方案（别重复踩） |
| [docs/measurement.md](docs/measurement.md) | `scripts/hsl_device_test.py` 的测点契约、正确性闸门与 A/B 纪律 |
| [docs/modding.md](docs/modding.md) | PCK / C# Harmony mod 的加载机制、导入规则与兼容层 |
| [docs/multiplayer.md](docs/multiplayer.md) | 局域网、`HstsRelay` 中转与双端 mod 一致性 |
| [docs/ohos-quirks.md](docs/ohos-quirks.md) | HarmonyOS 平台坑：`MAP_XPM`、CFI shadow、权限时序、错误码 |
| [CONTRIBUTING.md](CONTRIBUTING.md) | 贡献流程与代码规范 |
| [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) | 第三方组件与许可 |

---

## 致谢与友链

- **[sts2-ohos](https://github.com/cocolinfff/sts2-ohos)** — 本项目作者的早期移植实验与引擎构建仓库
- **[AMCL](https://github.com/LZZLHY/amcl)** — 鸿蒙原生《我的世界》Java 版启动器（`Download/HSL`
  公共目录管理思路与启动器架构设计的启发来源）
- **[HoKit](https://github.com/yabi-zzh/HoKit)** — HarmonyOS PC 一站式调试与可视化重签名工具
- **[kdada/godot](https://github.com/kdada/godot)**（`openharmony` 分支）— Godot OpenHarmony
  平台后端（Vulkan / OHAudio / 窗口与 NAPI 桥接）
- **[ChanseyIsTheBest/sts2_nx](https://github.com/ChanseyIsTheBest/sts2_nx)**、
  **[jhaizhou-ops/sts2-ios](https://github.com/jhaizhou-ops/sts2-ios)**、
  **[Ekyso/StS2-Launcher](https://github.com/Ekyso/StS2-Launcher)** — 其它平台的移植与启动器参考
- 感谢 **Godot Engine**、**.NET Runtime**、**MonoMod / Harmony** 以及 **BaseLib**、**RitsuLib**
  等社区模组作者

---

## 版权声明与协议

- **合法边界**：本仓库只包含开源的启动器、运行时宿主、引擎补丁与构建脚本，**不包含任何
  《杀戮尖塔 2》版权文件、美术/音频素材或 FMOD / Spine 商业二进制**。请支持 Mega Crit 正版。
- **开源协议**：本项目源代码基于 [MIT License](LICENSE) 开源。
