# HSL 文档索引

HSL 把《杀戮尖塔 2》跑在 HarmonyOS PC 上：**一个启动器 HAP + 一个运行时 ZIP**。
`libs/` 里只有 `libentry.so`，引擎与 .NET 载荷以 `hsl-runtime-coreclr.zip` 的形式解包到
应用沙箱，再由进程内 ELF 加载器映射。

文档只描述**当前（3.0）实现**。调研、状态快照与一次性分析记录已删除（历史见 git log）。

| 文档 | 内容 |
|---|---|
| [`architecture.md`](architecture.md) | 单 HAP + `:game` 进程、`hsl_elf_loader`、`audio_cfi_shim`、运行时解包与 `.ready`、`Download/HSL` 布局 |
| [`building.md`](building.md) | 构建 `hsl-runtime-coreclr.zip`、启动器 HAP、发布包；引擎同步、载荷整形、签名与安装 |
| [`performance.md`](performance.md) | 已验证的收益、被否决/回退的方案与原因（防止重复踩坑） |
| [`measurement.md`](measurement.md) | `scripts/hsl_device_test.py` 的测点契约、正确性闸门、`schema: 2` 报告字段与 A/B 纪律 |
| [`modding.md`](modding.md) | 资源 mod 与 C# Harmony mod 的加载机制、智能导入、ARM64 兼容层 |
| [`multiplayer.md`](multiplayer.md) | 局域网直连、`HstsRelay` 中转、`release_info.json` 与双端 mod 一致性 |
| [`ohos-quirks.md`](ohos-quirks.md) | HarmonyOS 平台坑与排错：`MAP_XPM`、CFI shadow、权限时序、错误码 |

仓库其它文档：

| 文件 | 内容 |
|---|---|
| [`../README.md`](../README.md) | 项目概览、快速上手、合法边界 |
| [`../RELEASE.md`](../RELEASE.md) | HSL 3.0 发布说明、资产清单与升级注意事项 |
| [`../CONTRIBUTING.md`](../CONTRIBUTING.md) | 贡献流程、mod 兼容性、提 issue 要求 |
| [`../THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md) | 第三方组件与许可 |

## 常见问题速查

| 现象 | 先看 |
|---|---|
| 装完启动器，点启动没反应 / 提示未安装运行时 | `architecture.md` §3（运行时目录与 `.ready`）、`ohos-quirks.md` §6（解包与权限） |
| 游戏说"游戏本体缺失" | `ohos-quirks.md` §5.1（ArkTS `fs` 看不到 ≥1 GiB 文件，必须走原生 `stat`） |
| 崩溃在 `__cfi_slowpath` / `OS_AudioWriteCB` | `ohos-quirks.md` §3、`architecture.md` §2.3（`audio_cfi_shim`） |
| `dlopen` 返回 `No such file or directory` | `ohos-quirks.md` §1（`MAP_XPM` 只认 HAP `libs/`） |
| mod 放进去没反应 | `modding.md` §3（`ModManager` 门控）与 §4（导入规则） |
| DLL mod 不生效 | `modding.md` §5（兼容层与 `0Harmony` 补丁） |
| 联机加入失败 / `ModMismatch` | `multiplayer.md` §1、§4 |
| 数字对不上 / 不知道该信哪次测量 | `measurement.md` §1（闸门）与 §5（报告字段） |
| 想再"优化"一遍已知无效的方向 | `performance.md` §4（已否决清单） |
