<div align="center">

<img src="launcher/AppScope/resources/base/media/app_icon.png" alt="HSL Logo" width="112" />

# HSL

**《杀戮尖塔 2》（Slay the Spire 2）HarmonyOS 原生启动器与运行时**

[![HarmonyOS ARM64](https://img.shields.io/badge/HarmonyOS-ARM64%20%7C%20API%2020%2B-0A59F7?style=flat-square)](https://github.com/cocolinfff/HSL)
[![GitHub Release](https://img.shields.io/github/v/release/cocolinfff/HSL?include_prereleases&style=flat-square&label=Releases)](https://github.com/cocolinfff/HSL/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-2EA043?style=flat-square)](LICENSE)

在 HarmonyOS（ARM64：PC、平板、手机）上原生运行《杀戮尖塔 2》，无需模拟器或串流，支持 Spine 动画、FMOD 音频、C# / Harmony Mod 与 Steam 好友联机。

[实机画面](#实机画面) · [主要特性](#主要特性) · [快速上手](#快速上手) · [联机与 Mod](#联机与-mod) · [后续计划](#后续计划) · [开发者文档](#开发者文档)

<br />

<img src="docs/assets/launcher.jpg" alt="HSL 启动器主界面" width="880" />

<sub>HSL 启动器：运行时切换、游戏包管理、渲染倍率与 Mod 开关</sub>

</div>

---

## 实机画面

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/assets/mod-showcase.jpg" alt="MateBook Pro S HarmonyOS 7.0 实机运行 LexNinja2 模组" width="100%" />
      <br />
      <sub><b>华为 MateBook Pro S（HarmonyOS 7.0）实机拍摄</b><br />CoreCLR 通道同时加载 BaseLib / RitsuLib / LexNinja2 等 Mod</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/assets/main-menu.jpg" alt="Slay the Spire 2 中文主菜单与多模组加载" width="100%" />
      <br />
      <sub><b>原生中文主菜单（60 FPS）</b><br />Spine 动画、FMOD 音频与多个 Mod 运行正常</sub>
    </td>
  </tr>
</table>

---

## 主要特性

- **原生 ARM64 运行**：基于 Godot 4.5.1 与 Vulkan 渲染管线原生编译，多数场景稳定 60 FPS。最低支持 **HarmonyOS 6.0（API 20）**，安装包已开放 PC、平板与手机设备类型。
- **AOT / CoreCLR 双运行时**：**稳定版（AOT）** 体积小、启动快，适合原版与 `.pck` 资源 Mod；**测试版（CoreCLR）** 内置 .NET 9 与 Harmony 兼容层，支持加载 C# `.dll` Mod。
- **跨版本统一存档**：采用全局三槽位存档管理，切换游戏版本、切换 AOT / CoreCLR、增减 Mod 或切换联机状态均共享同一份进度。两阶段同步机制避免强杀进程（如 Alt+F4）导致丢档或覆写。
- **着色器预热与纹理优化**：首次启动内置 v4 着色器与 VFX 场景预热（含可选的 Mod PCK 预热），配合 Vulkan PSO 缓存增量落盘与 Maleoon 935 预热缓存减少首局卡顿；导入游戏包时自动识别 `ASTC 优化`（Diet 瘦身包）与 `原版纹理` 并给出提示。
- **拖拽管理与零拷贝读取**：支持将游戏包、`.zip` 或 Mod 文件夹直接拖入启动器安装；游戏数据统一放在 `Download/HSL` 目录，运行时零拷贝直读，不修改原版 `SlayTheSpire2.pck`。
- **Steam 好友联机**：配合 Windows 端轻量中继 `HstsRelay`，AOT 与 CoreCLR 通道均可在鸿蒙端加入 Steam 好友房间。

---

## 快速上手

### 1. 安装启动器与运行时

前往 [GitHub Releases](https://github.com/cocolinfff/HSL/releases) 下载 `hsl-launcher-unsigned.hap` 以及至少一个运行时 `.hap`：

| 通道 | 名称 | 图标 | 说明 |
| :---: | :--- | :---: | :--- |
| **稳定版（AOT）** | `HSL 运行时 AOT` | <img src="runtime-host/channel-assets/aot/app_icon.png" alt="AOT 图标" width="40" /> | 启动快、体积小，支持原版、`.pck` 资源 Mod 与联机 |
| **测试版（CoreCLR）** | `HSL 运行时 CoreCLR` | <img src="runtime-host/channel-assets/coreclr/app_icon.png" alt="CoreCLR 图标" width="40" /> | 内置 .NET 9 与 Harmony，支持 C# `.dll` Mod 与联机 |

> [!NOTE]
> Releases 中的 `.hap` 均为**未签名版本**（HarmonyOS 调试证书与具体设备 UDID 绑定，无法通用分发）。安装前请使用 [HoKit](https://github.com/yabi-zzh/HoKit) 或 DevEco Studio 以个人开发者证书签名（详见 [构建与签名指南](docs/building.md)）。v2.0 起已改用 Release 模式打包，也支持直接使用发布证书签名。

### 2. 导入游戏数据

打开 **HSL** 启动器，任选一种方式：

- **一键安装**：点击「**一键安装**」，从 Releases（带 `ghfast.top` CDN 回退）自动拉取运行时与瘦身游戏包。
- **手动导入**：将 `SlayTheSpire2.diet.zip` 或 Steam 正版 `SlayTheSpire2.pck` 直接拖入启动器窗口，或通过 `hdc` 推送至 `Download/HSL` 后原地导入。

> 建议优先使用 `SlayTheSpire2.diet.zip`（ASTC 纹理）。Steam 原版桌面纹理在鸿蒙 GPU 上需要 CPU 软解，首局卡顿明显且显存占用约为 4 倍。

### 3. 启动游戏

在启动器中按需调整窗口模式、渲染倍率（如 `0.50x` ~ `1.25x`）与 Mod 开关，点击「**启动游戏**」即可。

---

## 联机与 Mod

- **Steam 好友联机**：
  1. 将 `HslLanMultiplayer` 压缩包拖入启动器安装。
  2. 在登录正版 Steam 的 Windows PC 上解压并运行 `HstsRelay-win-x64.zip`。
  3. 在启动器实例设置中填入中继地址（例如 `192.168.1.10:33772`），进入游戏「多人模式」即可加入好友房间（玩法类 Mod 需保证联机双方版本一致）。
- **Mod 加载**：
  - `.pck` 资源 Mod 在 AOT 和 CoreCLR 下均可用；含 `.dll` 的 C# / Harmony Mod 需切换至 **CoreCLR** 通道。
  - 直接将 Mod 的 `.zip` 或文件夹拖入窗口右侧列表并打开开关即可。若 CoreCLR 通道首局仍有卡顿，可加装可选的 `HslVulkanWarmup` Mod。

---

## 已验证环境

- **实机测试**：华为 MateBook Pro S（HarmonyOS PC，ARM64 / Maleoon 935，API 26），多数场景稳定 **60 FPS**，未缓存动画初次播放时偶有掉帧。
- **设备兼容**：PC（2in1）已实机验证；平板与手机（`tablet` / `default`）已在 v2.0 放开设备类型，但**尚未实机验证**（当前 UI 为横屏大屏布局）。x86_64 模拟器不支持。
- **已验证 Mod**：`BaseLib`、`RitsuLib`、`RandomForeseer`、`LexNinja2`、`LieRenTVmod`、`HslLanMultiplayer`。

---

## 后续计划

- [ ] **性能优化**：进一步排查并缓解少部分未缓存动画与特效初次触发时的掉帧问题（持续跟进 Vulkan 管线预热与 2D 着色器优化）。
- [ ] **多设备适配**：推进平板与手机真机实测，优化小屏布局与触控交互体验。
- [ ] **通用 Godot 鸿蒙运行时**：探索将当前运行时宿主与工具链抽象解耦，演进为可复用的通用 Godot 鸿蒙运行时。

---

## 开发者文档

| 文档 | 说明 |
| :--- | :--- |
| [docs/README.md](docs/README.md) | 文档索引与常见问题 |
| [docs/architecture.md](docs/architecture.md) | 运行时架构、Want 协议、零拷贝 PCK 与线程模型 |
| [docs/building.md](docs/building.md) | 从零编译 Godot 4.5.1、CoreCLR 交叉编译与 HoKit 签名 |
| [docs/modding.md](docs/modding.md) | PCK / C# Harmony Mod 加载机制与适配说明 |
| [docs/multiplayer.md](docs/multiplayer.md) | 局域网与 `HstsRelay` 中继联机机制 |
| [docs/ohos-quirks.md](docs/ohos-quirks.md) | HarmonyOS 平台限制与常见错误排查 |
| [docs/vulkan-2d-ubershader-feasibility.md](docs/vulkan-2d-ubershader-feasibility.md) | Godot 4.5.1 2D Ubershader 可行性调研 |
| [CONTRIBUTING.md](CONTRIBUTING.md) | 贡献指南 |
| [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) | 第三方组件与许可声明 |

---

## 致谢与相关项目

- **[sts2-ohos](https://github.com/cocolinfff/sts2-ohos)**：本项目早期的鸿蒙 PC 移植实验与引擎构建仓库
- **[AMCL](https://github.com/LZZLHY/amcl)**：鸿蒙原生《我的世界》Java 版启动器（参考了其 `Download/` 公共目录管理与启动器设计）
- **[HoKit](https://github.com/yabi-zzh/HoKit)**：HarmonyOS 调试与可视化重签名安装工具
- **[kdada/godot](https://github.com/kdada/godot)**（`openharmony` 分支）：Godot OpenHarmony 平台后端（Vulkan / OHAudio / 窗口与 NAPI 桥接）
- **[ChanseyIsTheBest/sts2_nx](https://github.com/ChanseyIsTheBest/sts2_nx)** & **[jhaizhou-ops/sts2-ios](https://github.com/jhaizhou-ops/sts2-ios)**：Switch / iOS 端《杀戮尖塔 2》移植参考
- **[Ekyso/StS2-Launcher](https://github.com/Ekyso/StS2-Launcher)** & **[ModinMobileSTS/Sts2MobileLauncher](https://github.com/ModinMobileSTS/Sts2MobileLauncher)**：移动端启动器与补丁参考
- **[OpenHarmony-NET/runtime](https://github.com/OpenHarmony-NET/runtime)** & **[CeSun/OpenHarmonyRuntime.Net](https://github.com/CeSun/OpenHarmonyRuntime.Net)**：OpenHarmony 平台 .NET / NativeAOT 运行时适配参考
- 感谢 Godot Engine、.NET Runtime、MonoMod / Harmony 以及 BaseLib、RitsuLib 等社区项目。

---

## 版权与协议

- 本仓库仅包含启动器、运行时宿主、Loader、引擎补丁与构建脚本，**不包含**任何《杀戮尖塔 2》官方游戏数据、美术音频素材或 FMOD / Spine 二进制文件。请在拥有正版游戏的前提下使用本地游戏数据。
- 本项目基于 [MIT License](LICENSE) 开源。
