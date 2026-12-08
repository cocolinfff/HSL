<div align="center">

<img src="launcher/AppScope/resources/base/media/app_icon.png" alt="HSL Logo" width="112" />

# HSL

**《杀戮尖塔 2》（Slay the Spire 2）HarmonyOS 手机 / 平板 / PC 原生启动器与运行时**

[![HarmonyOS](https://img.shields.io/badge/HarmonyOS%20Phone%20%7C%20Tablet%20%7C%20PC-ARM64%20%7C%20API%2023%2B-0A59F7?style=flat-square)](https://github.com/cocolinfff/HSL)
[![GitHub Release](https://img.shields.io/github/v/release/cocolinfff/HSL?style=flat-square&label=Releases)](https://github.com/cocolinfff/HSL/releases/tag/3.1)
[![License: MIT](https://img.shields.io/badge/License-MIT-2EA043?style=flat-square)](LICENSE)

基于 Godot 4.5.1 + OpenHarmony Vulkan 后端与 CoreCLR 运行时，通过单 HAP 与进程内 ELF 加载器，在 HarmonyOS 手机\*（部分）、平板与 PC 上原生运行《杀戮尖塔 2》，支持原版模组与好友联机。

> ⚠️ **兼容性警告（先读这条）**
>
> 手机端只有**部分较新设备**允许应用申请**可执行匿名内存**——JIT 与进程内 ELF 装载器都依赖它。在 release 签名下，
> 实测的多款手机都被内核拒绝（`mprotect(RW→RX)` 返回 `EINVAL`），**平板与二合一不受影响**。
>
> - `deviceTypes` 仍保留 `phone`：部分设备可正常运行，其余设备至少能安装并启动启动器；
> - 因限制来自系统策略而非本应用，**后续暂不把手机兼容作为发布承诺**，也不再为手机单独适配；
> - 逐机型实测与失败证据见 **[docs/device-matrix.md](docs/device-matrix.md)**。

[实机画面](#实机画面) · [HSL 3.1 与测试矩阵](#hsl-31与测试矩阵) · [快速上手](#快速上手) · [联机与原版模组](#联机与原版模组) · [路线规划](#路线规划) · [开发者文档](#开发者文档)

<br />

<img src="docs/assets/launcher.jpg" alt="HSL 3.1 启动器主界面" width="880" />

<sub>HSL 3.1 启动器主界面</sub>

</div>

---

## 实机画面

<table width="100%">
  <tr>
    <td align="center" valign="top" width="43%">
      <img src="docs/assets/mod-showcase.jpg" alt="MateBook Pro S 实机运行 LexNinja2 模组" width="100%" />
      <br />
      <sub><b>MateBook Pro S</b> 蕾忍</sub>
    </td>
    <td align="center" valign="top" width="57%">
      <img src="docs/assets/phone-mate90pro.jpg" alt="Mate 90 Pro 手机实机测试画面" width="100%" />
      <br />
      <sub><b>Mate 90 Pro</b></sub>
    </td>
  </tr>
</table>

---

## HSL 3.1 与测试矩阵

单 HAP + 共享运行时 ZIP 架构，三端共用安装包与运行时（底层细节见 [RELEASE.md](RELEASE.md) 与 [docs/architecture.md](docs/architecture.md)）：

| 资产 | 体积 | 说明 |
| :--- | ---: | :--- |
| `hsl-launcher-unsigned.hap`（`com.sts2ohos.hsl`） | **~3.7 MiB** | 启动器 + `GameAbility`（`phone / tablet / 2in1`），内置 ELF 加载器与 `OHAudio` 桥接 |
| `hsl-runtime-coreclr.zip` | **~66.6 MiB** | Godot 4.5.1 引擎 + CoreCLR + 187 个托管程序集（三端共用，与 3.0 一致） |

- **三端适配与优化**：手机走零权限沙盒（`<filesDir>/HSL`）与紧凑布局，平板 / PC 走 `<Download>/HSL`；默认开启粒子裁剪、异步 PSO、VFX 预热与 GC 优化，支持 JIT ACL 检测与符号化崩溃日志。

### 兼容性与实测矩阵

“可执行内存”两列是能否运行 C# 运行时的**判定项**（`mprotect(匿名页, RW→RX)`）；“运行情况”列记录实际装机结果。
✅ 通过 · ❌ 被拒（`EINVAL`）· ⭕ 未测（按同类别推断）· — 不适用。

| 设备 | 类型 | 系统 | 可执行内存（release） | 可执行内存（debug） | 运行情况 |
| :--- | :--- | :--- | :---: | :---: | :--- |
| MateBook Pro S | PC / 2in1 | API 26 | — | ✅ | 完整游戏 + 4 个 DLL Mod + 好友大厅 |
| MateBook Fold S（SPN-W52） | 2in1 | 7.0.0.109 | ✅ | ⭕ | — |
| MatePad Air（WKI-W10） | 平板 | 7.0.0.111 | ✅ | ⭕ | — |
| MatePad Mini（MLR-AL10） | 平板 | 6.1.0.125 | ✅ | ⭕ | 着色器渲染通过 |
| Mate 90（HLS-AL00） | 手机 | 7.0.0.111 | ❌ | ✅ | debug 签名可进主界面 |
| Mate 90 Air（SUP-AL91） | 手机 | 7.0.0.111 | ❌ | ✅ | — |
| OSTA O1 Pro（ACO-AL00） | 手机 | 7.0.0.111 | ❌ | ✅ | — |
| Mate 90 Pro Max（CMM-AL00） | 手机 | 7.0.0.111 | ❌ | ⭕ | — |
| Pura 90 Pro Max（SCA-AL00） | 手机 | 7.0.0.105 | ❌ | ⭕ | — |
| Pura 90 Plus | 手机 | — | ❌ | ❌ | — |
| 畅享 100 Pro Max | 手机 | — | ❌ | ❌ | — |
| Mate 80 Pro | 手机 | — | ❌ | ❌ | — |
| Mate 80 | 手机 | — | ❌ | ❌ | — |
| nova 16 | 手机 | — | ❌ | ❌ | — |
| x86_64 模拟器 | 模拟器 | — | — | — | 不支持（缺 ARM64 原生库，`9568347`） |

- **系统要求**：最低 API 20（HarmonyOS 6.0），`targetSdkVersion` 23；HarmonyOS 5.x 会被 `bm install` 拒绝；x86_64 模拟器因缺少 ARM64 原生库会报 `9568347`。
- **已验证 Mod（MateBook Pro S）**：`BaseLib`、`BaseLibCompatibilityHelper`、`RitsuLib v0.6.16`、`LexNinja2`（4 个 DLL Mod 同局共存无冲突）、`HslLanMultiplayer`、`LieRenTVmod`（PCK 资源 Mod）。
- **已知无害日志噪声**：`dxgi.dll` 缺失、`text_server_adv` 字体缓存警告及 `Sentry` GDExtension 报错均为非阻塞项，不影响运行。

---

## 快速上手

### 1. 签名与安装

从 [3.1 Release](https://github.com/cocolinfff/HSL/releases/tag/3.1) 下载 `hsl-launcher-unsigned.hap`，使用 **[HoKit](https://github.com/yabi-zzh/HoKit)** 或个人证书自签名（见 [docs/building.md](docs/building.md#8-签名与安装)）。

> [!NOTE]
> 签名 profile **须包含 `ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY`（JIT ACL）**（华为云调试默认签名不含此权限）。从 3.0 升级直接 `hdc install -r` 覆盖安装，存档与运行时保留。

### 2. 一键安装运行时与游戏包

打开启动器点右上角 **「一键安装」**，自动下载并部署 `hsl-runtime-coreclr.zip` 与 `SlayTheSpire2.diet.zip`（CDN 优先，失败回退 GitHub；也支持拖入本地包）。正版用户可直接拖入 `SlayTheSpire2.pck` 或用 `scripts/pck_diet.py` 瘦身。

**Diet 游戏包**（固定于 `2.0` Release）：

| 通道 | 地址 |
| :--- | :--- |
| CDN 直链 | <https://h-sts2-launcher.bond/SlayTheSpire2.diet.zip> |
| GitHub `2.0` | <https://github.com/cocolinfff/HSL/releases/download/2.0/SlayTheSpire2.diet.zip> |
| 夸克网盘（备用） | <https://pan.quark.cn/s/32c3d01e413f> 提取码 `r5aj` |

### 3. 启动

选择显示模式、动画速度、粒子效果与渲染倍率，勾选模组点 **「启动游戏」**。存档位于 `<Download>/HSL/saves/`（手机为 `<filesDir>/HSL/saves/`）。

---

## 联机与原版模组

### 联机（局域网直连 / Steam 好友中继）

通过游戏 **LAN / ENet** 路径配合 `HslLanMultiplayer` 改写连接地址（详见 [docs/multiplayer.md](docs/multiplayer.md)）：

| 方式 | 端口 | 用法 |
| :--- | :--- | :--- |
| 局域网直连 | `33771` | 启动器「联机中继」填房主局域网 IP → 游戏内「多人模式 → 加入好友」 |
| `HstsRelay` 中继 | `33772` | 登录正版 Steam 的 Windows PC 运行 `HstsRelay.exe`，启动器填 `PC局域网IP:33772` → 加入好友大厅 |

- **双端一致**：`release_info.json` 须为同一游戏版本；启用的 gameplay 模组（`affects_gameplay: true`）须一致（`HslLanMultiplayer` 为非 gameplay 模组不影响握手）；变更模组后重启两端进程。
- **v2.0 联机组件下载**（[v2.0 Release](https://github.com/cocolinfff/HSL/releases/tag/2.0)）：
  - `HslLanMultiplayer-1.0.0.zip`：<https://github.com/cocolinfff/HSL/releases/download/2.0/HslLanMultiplayer-1.0.0.zip>
  - `HstsRelay-win-x64.zip`：<https://github.com/cocolinfff/HSL/releases/download/2.0/HstsRelay-win-x64.zip>

### 原版模组（Mod）

同一套 CoreCLR 运行时原生加载原版模组与资源模组（详见 [docs/modding.md](docs/modding.md)）：

- **支持形态**：原版 `.dll` 模组、带 `lib/` / `compat/` / `shared/` 子目录的 Loader 模组、资源 / 脚本 `.pck` 模组。
- **导入与管理**：支持 `.zip`、文件夹或裸 `.pck` / `.dll` 拖拽导入（自动去套壳、拆多包、补清单并保留子目录）；支持排序与一键全开/全关。首次启用需在游戏内「模组配置」确认开关。

---

## 路线规划

以下为后续探索方向，顺序代表当前优先级，不构成版本或时间承诺：

1. **完善手机 / 平板兼容性与测试**：扩大设备覆盖，持续验证安装、运行稳定性与不同屏幕形态下的体验。
2. **拓展 Godot 3 运行时**：探索支持《土豆兄弟》（Brotato），并补充运行效果截图（图 1）。

   <p align="center">
   <img src="docs/assets/roadmap-godot3-brotato.png" alt="HarmonyOS 上使用 Godot 3 运行《土豆兄弟》" width="880" />
   <br />
   <sub>图 1：Godot 3 运行《土豆兄弟》效果</sub>
   </p>

3. **探索 MonoGame / FNA / XNA 系运行时**：评估对 tModLoader、Celeste 等游戏的支持可能。
4. **JVM？已经有人在做啦**：可关注 [AMCL](https://github.com/LZZLHY/amcl) 的相关进展。

---

## 开发者文档

| 文档 | 内容 |
| :--- | :--- |
| [RELEASE.md](RELEASE.md) | HSL 3.1.0 发布说明、资产清单与升级注意事项 |
| [docs/README.md](docs/README.md) | 文档索引与常见问题速查 |
| [docs/architecture.md](docs/architecture.md) | 单 HAP + `:game` 进程、`hsl_elf_loader`、`audio_cfi_shim` 与目录布局 |
| [docs/building.md](docs/building.md) | 构建运行时 ZIP / HAP / 发布包、引擎子模块与同步、签名 |
| [docs/performance.md](docs/performance.md) | 已验证收益与已回退方案记录 |
| [docs/measurement.md](docs/measurement.md) | `scripts/hsl_device_test.py` 测点契约与 A/B 纪律 |
| [docs/modding.md](docs/modding.md) | PCK 与原版模组加载机制、导入规则与 ARM64 兼容层 |
| [docs/multiplayer.md](docs/multiplayer.md) | 局域网、`HstsRelay` 中转与双端模组一致性 |
| [docs/ohos-quirks.md](docs/ohos-quirks.md) | HarmonyOS 平台坑：`MAP_XPM`、CFI shadow、权限时序、错误码 |
| [CONTRIBUTING.md](CONTRIBUTING.md) | 贡献流程与代码规范 |
| [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) | 第三方组件与许可 |

---

## 致谢与友链

- **[sts2-ohos](https://github.com/cocolinfff/sts2-ohos)** — 早期移植实验与引擎构建仓库
- **[AMCL](https://github.com/LZZLHY/amcl)** — 鸿蒙《我的世界》Java 版启动器（目录管理与启动器设计参考）
- **[HoKit](https://github.com/yabi-zzh/HoKit)** — HarmonyOS PC 调试与可视化重签名工具
- **[kdada/godot](https://github.com/kdada/godot)**（`openharmony` 分支）— Godot OpenHarmony 平台后端
- **[sts2_nx](https://github.com/ChanseyIsTheBest/sts2_nx)** · **[sts2-ios](https://github.com/jhaizhou-ops/sts2-ios)** · **[StS2-Launcher](https://github.com/Ekyso/StS2-Launcher)** — 其它平台移植与启动器参考
- 感谢 **Godot Engine**、**.NET Runtime**、**MonoMod / Harmony** 及 **BaseLib**、**RitsuLib** 等模组作者

---

## 版权声明与协议

- **合法边界**：本仓库仅含开源启动器、运行时宿主、OpenHarmony 引擎 fork（子模块 `engine/godot`）与构建脚本，**不包含《杀戮尖塔 2》版权文件、美术/音频素材或 FMOD / Spine 商业二进制**。请支持 Mega Crit 正版。
- **开源协议**：基于 [MIT License](LICENSE) 开源。
