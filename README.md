<div align="center">

<img src="launcher/AppScope/resources/base/media/app_icon.png" alt="HSL Logo" width="112" />

# HSL

**《杀戮尖塔 2》（Slay the Spire 2）HarmonyOS PC 原生启动器与运行时**

[![HarmonyOS PC](https://img.shields.io/badge/HarmonyOS%20PC-ARM64%20%7C%20API%2023%2B-0A59F7?style=flat-square)](https://github.com/cocolinfff/HSL)
[![GitHub Release](https://img.shields.io/github/v/release/cocolinfff/HSL?include_prereleases&style=flat-square&label=Releases)](https://github.com/cocolinfff/HSL/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-2EA043?style=flat-square)](LICENSE)

非模拟器、非云串流，在 HarmonyOS PC 上原生 60 FPS 畅玩《杀戮尖塔 2》，完整支持 Spine 动画、FMOD 音频、C# / Harmony 模组与 Steam 好友联机。

[实机画面](#实机画面) · [核心亮点](#核心亮点) · [三步开玩](#快速上手三步开玩) · [联机与 Mod](#联机与-mod-使用提示) · [开发者文档](#开发者与进阶文档)

<br />

<img src="docs/assets/launcher.jpg" alt="HSL 启动器主界面" width="880" />

<sub>HSL 启动器：双运行时频道切换、游戏包管理、渲染倍率调节与 Mod 一键启停</sub>

</div>

---

## 实机画面

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/assets/mod-showcase.jpg" alt="MateBook Pro S HarmonyOS 7.0 实机运行 LexNinja2 模组" width="100%" />
      <br />
      <sub><b>华为 MateBook Pro S（HarmonyOS 7.0）实机拍摄</b><br />CoreCLR 通道同时加载 BaseLib / RitsuLib / LexNinja2 等角色模组</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/assets/main-menu.jpg" alt="Slay the Spire 2 中文主菜单与多模组加载" width="100%" />
      <br />
      <sub><b>原生中文主菜单（60 FPS）</b><br />Spine 骨骼动画、FMOD 音频与 5 个模组协同运行正常</sub>
    </td>
  </tr>
</table>

---

## 核心亮点

- **原生 60 FPS 满帧运行**：基于原生 ARM64 编译的 Godot 4.5.1 引擎与 Vulkan 渲染管线，不走模拟器也不靠串流，在鸿蒙 PC 上直接获得满帧体验。
- **双运行时自由切换**：提供**稳定版（AOT）**与**测试版（CoreCLR）**两套独立运行时。AOT 轻快省心、启动迅速；CoreCLR 内置 .NET 9 自包含环境，原生跑通 C# `.dll` 与 Harmony 模组。两套运行时共用游戏包与存档，随时一键切换。
- **拖拽即装的 Mod 与游戏包管理**：把 `.zip`、Mod 文件夹、`.pck` 资源包或游戏本体直接拖进启动器窗口即可自动识别归类；支持多实例隔离，不同周目、不同 Mod 组合互不打架。
- **Steam 好友联机中继**：搭配 Windows 端轻量中继工具 `HstsRelay`，无论是稳定版还是测试版，都能在 HarmonyOS PC 上连回 Steam 好友大厅一起组队爬塔。
- **一键拉取与零拷贝启动**：内置 GitHub / CDN 加速拉取能力；游戏数据直接存放在公共 `Download/HSL` 目录，引擎零拷贝原样读取，不改写 Steam 原版 `SlayTheSpire2.pck`。

---

## 快速上手（三步开玩）

### 1. 下载并安装启动器与运行时

前往 [GitHub Releases](https://github.com/cocolinfff/HSL/releases) 下载启动器 `hsl-launcher-unsigned.hap`，以及至少一个运行时 `.hap`：

| 通道 | 安装包标识 | 图标 | 适用场景 |
| :---: | :--- | :---: | :--- |
| **稳定版（AOT）** | `HSL 运行时 AOT` | <img src="runtime-host/channel-assets/aot/app_icon.png" alt="AOT 图标" width="40" /> | 启动最快、体积更小，支持原版游戏、资源覆盖型 `.pck` Mod 与好友联机 |
| **测试版（CoreCLR）** | `HSL 运行时 CoreCLR` | <img src="runtime-host/channel-assets/coreclr/app_icon.png" alt="CoreCLR 图标" width="40" /> | 内置 .NET 9 与 Harmony 兼容层，原生运行 C# `.dll` 模组与大型扩展内容 |

> [!NOTE]
> 由于 HarmonyOS 应用签名机制限制，Releases 中公开发布的 `.hap` 均为**未签名版**。安装到本机前，请使用 **[HoKit](https://github.com/yabi-zzh/HoKit)** 或个人开发者证书进行自签名后再安装（具体签名命令见 [从零构建与签名指南](docs/building.md)）。

### 2. 导入游戏本体

打开安装好的 **HSL 启动器**，任选一种方式准备游戏数据：

- **一键拉取**：点击右上角 **「一键安装」**，按提示从 Releases / CDN 加速通道拉取运行时与配套游戏包。
- **本地导入**：将你自己 Steam 正版目录中的 `SlayTheSpire2.pck`（或通过瘦身脚本生成的 Diet 瘦身包）**直接拖进启动器窗口**，或点击左侧「游戏包 → 导入」。

### 3. 调整配置并启动

在中间栏按需选择显示模式（全屏 / 窗口化 / 无边框）与渲染倍率（如 `0.50x` ~ `1.25x`），右侧勾选你想启用的 Mod，点击右下角 **「启动游戏」** 即可开玩。

---

## 联机与 Mod 使用提示

- **Steam 好友联机中继**：
  1. 在一台已登录正版 Steam 账号的 Windows 电脑上，解压并运行 Releases 提供的 `HstsRelay-win-x64.zip`。
  2. 在 HSL 启动器「联机中继」输入框中填入 `PC局域网IP:33772`（例如 `192.168.1.10:33772`）。
  3. 启动游戏后进入「多人模式 → 加入好友」即可接入好友的 Steam 大厅（若开启了影响玩法的 Mod，需确保联机双方的玩法 Mod 列表与版本一致）。
- **加载创意工坊 Mod**：
  - 纯资源覆盖类 `.pck` Mod 在 **AOT** 与 **CoreCLR** 通道下均可运行。
  - 包含 `.dll` 的 C# / Harmony Mod 请在启动器左上角切换到 **测试版（CoreCLR）** 运行时，然后将 Mod 的 `.zip` 压缩包或解压后的文件夹直接拖入窗口右侧列表，打开开关即可生效。

---

## 已验证环境与模组

- **真机测试平台**：华为 MateBook Pro S（`Kirin XE90` / `HarmonyOS 7.0` / `OpenHarmony 7.0`），原版及 Diet 瘦身包实测稳定 **60 FPS**。
- **已验证可运行模组**：
  - `BaseLib`（核心前置库）
  - `RitsuLib`（框架前置库）
  - `RandomForeseer`（随机数预测）
  - `LexNinja2`（新增角色 Mod）
  - `LieRenTVmod`（劣人 TV 资源 Mod）
  - `HslLanMultiplayer`（局域网 / 中继联机补丁）

---

## 开发者与进阶文档

如果你想了解底层原理、自行从源码编译引擎与 CoreCLR，或适配更多 HarmonyOS PC 特性，可以查阅 `docs/` 目录：

| 文档 | 内容说明 |
| :--- | :--- |
| [docs/README.md](docs/README.md) | 完整文档索引与常见问题速查 |
| [docs/architecture.md](docs/architecture.md) | 独立运行时架构、Want 协议、零拷贝 PCK 与线程模型 |
| [docs/building.md](docs/building.md) | 从零构建：Godot 4.5.1 引擎、CoreCLR 交叉编译、载荷整形与 HOKIT 签名 |
| [docs/modding.md](docs/modding.md) | PCK / C# Harmony Mod 加载机制、兼容层与适配指南 |
| [docs/multiplayer.md](docs/multiplayer.md) | 局域网直连、`HstsRelay` 中转联机与双端 Mod 一致性规则 |
| [docs/ohos-quirks.md](docs/ohos-quirks.md) | HarmonyOS PC 平台限制、`dlopen` 边界与错误码排查 |
| [CONTRIBUTING.md](CONTRIBUTING.md) | 参与贡献指南与代码规范 |
| [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) | 第三方开源组件与许可声明 |

---

## 致谢与友链

### 相关仓库与友链

- **[sts2-ohos](https://github.com/cocolinfff/sts2-ohos)** — 本项目作者的《杀戮尖塔 2》鸿蒙 PC 早期移植实验与引擎构建仓库
- **[AMCL](https://github.com/LZZLHY/amcl)** — 鸿蒙原生《我的世界》Java 版启动器（HSL 的 `Download/HSL` 公共目录管理思路与启动器架构设计均深受其启发）
- **[HoKit](https://github.com/yabi-zzh/HoKit)** — HarmonyOS NEXT / PC 一站式调试与可视化重签名安装工具（推荐配合本项目发布的未签名 `.hap` 使用）

### 学习参考的移植与运行时项目（致谢）

- **[kdada/godot](https://github.com/kdada/godot)**（`openharmony` 分支）— Godot OpenHarmony 平台后端（Vulkan / OHAudio / 窗口与 NAPI 桥接）
- **[ChanseyIsTheBest/sts2_nx](https://github.com/ChanseyIsTheBest/sts2_nx)** — Switch 端《杀戮尖塔 2》移植项目（Mono.Cecil 静态织入与 NativeAOT 链路参考）
- **[jhaizhou-ops/sts2-ios](https://github.com/jhaizhou-ops/sts2-ios)** — iOS 端《杀戮尖塔 2》移植项目（织入器与原生库适配参考）
- **[Ekyso/StS2-Launcher](https://github.com/Ekyso/StS2-Launcher)** & **[ModinMobileSTS/Sts2MobileLauncher](https://github.com/ModinMobileSTS/Sts2MobileLauncher)** — 移动端《杀戮尖塔 2》启动器与平台补丁参考
- **[OpenHarmony-NET/runtime](https://github.com/OpenHarmony-NET/runtime)** & **[CeSun/OpenHarmonyRuntime.Net](https://github.com/CeSun/OpenHarmonyRuntime.Net)** — OpenHarmony 平台 .NET / NativeAOT 运行时适配参考
- 感谢 **Godot Engine**、**.NET Runtime**、**MonoMod / Harmony** 以及 **BaseLib**、**RitsuLib** 等社区模组与工具作者。

---

## 版权声明与协议

- **合法边界**：本仓库仅包含开源的启动器、运行时适配宿主、引擎补丁与构建脚本，**不包含任何《杀戮尖塔 2》版权游戏文件、美术/音频素材或 FMOD / Spine 商业二进制**。请支持 Mega Crit 正版游戏，并在拥有正版的前提下于本地使用相关游戏资源。
- **开源协议**：本项目源代码基于 [MIT License](LICENSE) 开源。
