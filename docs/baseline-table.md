# 基线数据表（in-run，60 秒窗口）

数据来源：`scripts/hsl_device_test.py`（每条 = 一次**点击启动 → 进对局 → 跳过 120 帧 → 60 秒窗口 → 优雅退出**的完整运行）。
判定口径见 `docs/measurement.md`。

## 环境（固定不变）

| 项 | 值 |
|---|---|
| 设备 | MateBook Pro S / Maleoon 935 / HarmonyOS PC |
| 引擎 | `libgodot.so` md5 `dc11bc013f45f4155f7006b11bea38c6`（仓库 `22296c9`） |
| 运行时 | `com.sts2ohos.hsl.runtime.coreclr` versionCode 1000129 |
| 设置 | 全屏 · 快速动画 · 粒子极简 · 渲染倍率 0.50 · 4 个诊断 mod |
| 起点 | 热缓存（`userdata/shader_cache` + `vulkan/pipelines*.cache` 已存在并被读取：日志有 `[psocache] accepted`） |

## 表

| label | 变量 | avg | >33ms | >50ms | cpu | sched | scene | **mqflush** | draw | present | scriptframe | vsyncwait | tail | hitch≥250ms | 闸门 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| `ac-base` | 基线（追踪器开，C 全关） | **15.28** | 6.9% | 3.96% | 12.91 | 0.42 | 7.14 | **3.90** | 5.10 | 2.23 | 1.68 | 7.88 | 8.65 | 3（max 263） | pass（中途无崩溃） |
| `ac-pinbig` | + `hsl_pin_big=1`（绑核 4–7） | **15.16** | 6.6% | 3.71% | 13.00 | 0.39 | 7.12 | **3.88** | 5.05 | 2.31 | 1.63 | 7.70 | 8.48 | 0 | pass |
| `ac-no-vsync` | + `hsl_no_vsync_wait=1` | 待测 | | | | | | | | | | | | | |
| `ac-notracer` | 追踪器关（测仪器自身开销） | 待测 | | | | | | | | | | | | | |

单位均为 ms/帧（`avg` 为帧均值，其余为按帧摊的段均值，段之间有嵌套不可相加）。

## 目前能得出的结论

1. **`hsl_pin_big`（绑核 4–7）看起来没有收益**：`avg` 15.28 → 15.16、`sched` 0.42 → 0.39，都在单次运行的噪声范围内（同配置多次运行 `avg` 波动就有 1–2 ms）。它绑的是"能效核"（`c0–c3`），与之前 13 次落核采样一致。**建议删除**，但按你的规矩，删不删由你决定。
2. `mqflush` 稳定在 **3.88–3.90 ms/帧**，是 `scene`(7.1) 与 `draw`(5.1) 之外第三大 CPU 项 —— 这正是之前那个（已被删除的）Spine 去重想优化的地方，而它在**没有**去重的情况下也是这个数，说明去重的收益本来就不成立。
3. `tail`(8.5) 里 `vsyncwait`(7.8) 占绝大部分，是空闲等待，不是开销。

## 未完成项（每条约 2 分钟）

- `ac-no-vsync`：关掉 vsync 等待，预期会改变 `tail`/`vsyncwait`，但也会改变呈现节奏（可能撕裂/掉帧），必须看 `o33/o50` 而不是只看 `avg`。
- `ac-notracer`：判断引擎追踪器自身开销（用 C# 探针 `user://hsl_perf_probe.log` 的 HEARTBEAT 作为独立帧时来源，因为追踪器关掉后没有 `WINDOW`）。

## 已落地的优化：canvas 重绘合并（引擎 `77160ea`）

同 seed（424242）、同为 60 s 窗口：

| 指标 | 改前 | 改后 | 变化 |
|---|---|---|---|
| `avg` | 14.87 ms | **12.96 ms** | −13% |
| `>33 ms` | 6.6% | **2.7%** | −59% |
| `>50 ms` | 4.29% | **1.3%** | −70% |
| `mqflush` | 4.08 | **2.50** | −39% |
| `scene` | 6.88 | **4.55** | −34% |
| `MQTOP SpineMesh2D::` | 74,321 次 / 1094 ms | **0**（从报表消失） | — |

尾部结构随之变化：`scene` 63%→25%、`mqflush` 45%→27%、`scriptframe` 35%→58%（成为新的主要矛盾）。
证明该热点的重绘请求来自**原生侧**（`mods/hsl-redrawcount` 的 Harmony 计数补丁拦截到 0 次托管 `QueueRedraw`），所以只能改引擎。

## 尝试并否决：续体泵时间预算（`hsl_pumpbudget`，未保留）

`GodotSynchronizationContext.ExecutePendingContinuations()` 是无界 `while (TryTake) run(item)`，
用 Harmony 换成 6 ms 预算后：`≥250 ms` 帧从 2 降到 **0**，但 `avg` 12.96→13.42、`>50 ms` 1.3%→1.67%
（跨帧摊还的代价），且单条续体本身就有百毫秒级、预算切不开。**结论：不保留。**

慢续体的实名（来自该实验的 `SLOW` 日志）：

```
174 / 228 / 313 ms  PreloadManager+<LoadActAssets>d__12 / <LoadRoomAssets>d__19::MoveNext
 51 / 64 ms         AutoSlay.Helpers.WaitHelper+<Until> / AutoSlayer+<PlayRunAsync>
```

- 房间/幕资产预载是单个同步 `MoveNext`，属**加载类卡顿**，按产品决定**不处理**。
- `AutoSlay.*` 是测试机器人自身的开销，会污染尾部读数（真实玩家没有），评估玩家体感时应排除。

## 已知的、与本表无关的缺陷

- **退出路径崩溃**：`SceneTree.quit()` 之后主线程在 musl 里 SIGSEGV（`addr=0x130`），所以进程可能不退出。PSO 缓存（800 KB）与 `user://shader_cache` 在那之前已落盘，因此上表的"热缓存"前提仍然成立；harness 判"优雅退出"看的是 `hsl_quit.log` 里出现 `trigger seen` + 缓存落盘，不是进程消失。
- 上一版引擎（`78ff207f`）的 Spine 去重已删除；`ac-base` 的 150 条 `draw` 全部 `v=4 i=6`，Spine 正常。
