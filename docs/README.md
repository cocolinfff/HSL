# HSL 文档索引

HSL 把《杀戮尖塔 2》跑在 HarmonyOS PC 上：一个 ArkTS 启动器 HAP + 可安装的运行时 HAP
（AOT 稳定版 / CoreCLR 测试版），游戏 PCK 原样零拷贝使用。

文档按主题划分，只描述**当前**实现；迁移过程中的调研与交接记录已删除（历史见 git log）。

| 文档 | 内容 |
|---|---|
| [`architecture.md`](architecture.md) | 方案 2 架构：三层 HAP、Want Protocol、零拷贝 PCK、`libs/arm64` dlopen 边界、`HSL_GameThread` |
| [`building.md`](building.md) | 从零构建：引擎 / AOT 载荷 / patched CoreCLR 交叉编译 / 载荷整形 / HAP 打包与 HOKIT 签名 |
| [`modding.md`](modding.md) | mod 的两种类型、`ModManager` 发现规则、智能导入、CoreCLR/Harmony ARM64 兼容层、已验证 mod |
| [`multiplayer.md`](multiplayer.md) | 局域网与 `HstsRelay` 中转联机、`--force-steam=off`、`release_info.json`、双端 mod 一致性 |
| [`ohos-quirks.md`](ohos-quirks.md) | HarmonyOS PC 平台坑与排错：dlopen 命名空间、≥1 GiB、路径、seccomp、CFI、错误码 |

仓库其它文档：

| 文件 | 内容 |
|---|---|
| [`../README.md`](../README.md) | 项目概览、能力矩阵、快速上手、合法边界 |
| [`../CONTRIBUTING.md`](../CONTRIBUTING.md) | 贡献流程、代码风格、提单要求 |
| [`../THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md) | 第三方组件与许可 |
| [`../loader/coreclr/README.md`](../loader/coreclr/README.md) | CoreCLR 补丁的逐 hunk 说明与产物校验值 |
| [`../launcher/README.md`](../launcher/README.md) | 启动器模块结构 |

## 常见问题速查

| 现象 | 先看 |
|---|---|
| 装完没有引擎 / 点启动没反应 | `architecture.md` → 运行时频道与安装；`ohos-quirks.md` → `bm install` |
| 游戏说“游戏本体缺失” | `ohos-quirks.md` → 公共 Download 与 ≥1 GiB 限制 |
| mod 放进去没反应 | `modding.md` → 兼容性矩阵与 `mods_enabled` 门控 |
| DLL mod 不生效 | `modding.md` → CoreCLR 频道与 Harmony 兼容层 |
| 联机加入失败 | `multiplayer.md` → 端口、`mpHost`、双端 mod 一致性 |
| CoreCLR 相关崩溃 / 错误码 | `ohos-quirks.md` → 错误码表；`building.md` → patched CoreCLR |
