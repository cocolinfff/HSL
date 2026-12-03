# HSL 文档索引

按“要用的时候找得到”排列。全部为本仓库当前状态，历史迁移记录单独放在最后。

## 使用者 / 发布

| 文档 | 内容 |
|---|---|
| `12-project-state.md` | **状态对齐**：单 HAP + 稳定/beta 两个 zip 运行时 + diet 游戏包、验证清单、开源计划 |
| `10-release-1.0.md` | 1.0 发布清单、可复现的组装命令、安装与验收步骤 |
| `11-runtime-pack-engine.md` | 方案 B 收尾：引擎从 runtime pack 启动（2.4 MB 运行时模块 + 74.8 MB pack）、三阶段装载、设备验证步骤 |
| `06-release-channels.md` | 稳定/ beta 两条构建通道；为什么壳与运行时模块必须成对安装、怎么省流量 |
| `04-pck-diet.md` | 游戏 PCK 瘦身：ASTC 重编码规则、字体/本地化裁剪、验证方式 |

## Mod

| 文档 | 内容 |
|---|---|
| `02-mods.md` | 引擎侧 mod 加载契约、Workshop 目录格式、`pck_mod_check.py` 用法、兼容性矩阵 |
| `05-runtime-hybrid.md` | 为什么 NativeAOT 跑不了 DLL mod；R2R/混合模式的可行性分析 |

## CoreCLR（DLL mod 的前置）

| 文档 | 内容 |
|---|---|
| `00-feasibility.md` | 阶段 0 可行性结论（历史，仍可作为背景） |
| `07-coreclr-probe.md` | 探针 App 的构建/运行、`probe.cfg` 与 `--ps probeEnv` 参数通道、日志判读 |
| `08-coreclr-blocker.md` | 真机实测的映射能力矩阵、两个错误码的成因、`get_mempolicy`/`membarrier` 结论 |
| `09-coreclr-build-handoff.md` | 给 Linux 侧 agent 的交接：WSL 环境、已踩的坑、PAL 补丁方案、验收标准（**已完成**） |
| `13-coreclr-integration.md` | 补丁版 CoreCLR 已就绪；从“能初始化”到“DLL mod 可用”的剩余五个阶段 |

## 其它

| 文档 | 内容 |
|---|---|
| `03-relay.md` | 联机中转（PC 端 HstsRelay + 设备侧 `mp_host.txt`） |
| `PLAN.md` | 早期迁移计划与调研记录（路径前缀 `HSL/` 已去掉） |

## 快速定位

- 找不到游戏数据 / 本体显示“缺失” → `06-release-channels.md`、`10-release-1.0.md`
  里关于“公共 Download 对 app 隐藏 ≥1 GiB 文件”的说明。
- mod 放进去没反应 → `02-mods.md` 的兼容性矩阵（资源覆盖 vs 需要 `ModManager`）。
- DLL mod → `05-runtime-hybrid.md` 与 `08-coreclr-blocker.md`（结论：需要打补丁的
  CoreCLR，`09-coreclr-build-handoff.md` 是施工单）。
