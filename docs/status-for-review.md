# HSL（StS2 on HarmonyOS PC）卡顿问题完整现状

用于外部专家评审。所有数字都是同一台设备、同一套构建上实测；每条都给了可复核的工具与判据。

## 0. 平台与构建

| 项 | 值 |
|---|---|
| 设备 | MateBook Pro S，Maleoon 935（华为自研 GPU），HarmonyOS PC，60 Hz |
| 游戏 | Slay the Spire 2（PC 版，`sts2-diet` 重打包，ASTC） |
| 引擎 | 自建 Godot 4.5.1 fork（Vulkan，`thread_model=1`），带若干补丁 |
| 运行时 | CoreCLR（.NET 9.0.17），mod 走 Harmony |
| 图形设置 | `render_scale=0.5`，粒子=极简，动画=快速 |
| 目标 | **不追求 30→60 fps，只要求"没有突然 ≥250 ms 的卡顿"** |

## 1. 稳态（不是主要矛盾，但已闭合归因）

600 帧窗口平均（自动对局，`scripts/perf_report.py`）：

```
avg 26.6 ms   >16ms 99%   >33ms 25%   >50ms 7%
proc   14.5 ms/帧   其中 scene 7.9（SceneTree::process + 托管 _Process）+ draw 6.5（含 present 2.8）
tail    9.1 ms/帧   其中 vsyncwait 7.0（空闲）+ scriptframe 1.9（C# 续体泵）
physics 0.7（在 proc 内）
```

即主线程每帧真正干活 ≈16.8 ms，正好压在 16.7 ms 预算线上，所以一多半帧被 vsync 量化到 33 ms。
这部分不是本次要解决的，但它是"感觉不流畅"的背景。

## 2. 剩余卡顿分类（按实测频次/幅度）

### A. 单张卡首次出牌：409 ms / 288 ms（**已定位，未解决**）

定向测试（`mods/hsl-cardtest`，走游戏控制台 `card <ID>` 注入后 `CardCmd.AutoPlay`）：

```
play SOVEREIGN_BLADE  409.5 ms   （首次）
play NIGHTMARE        287.9 ms   （首次）
```

同帧引擎侧：

```
SPIKE f=891 dt=320.3 work=211.8 proc=200.4 draw=73.6  pso=C12  wait=59.0ms
```

`pso=C12` = 该帧新建 **12 条 canvas 图形管线**（`RENDERING_INFO_PIPELINE_COMPILATIONS_CANVAS` 的增量），
`wait=59 ms` 是主线程在等这些管线。**与"第几场战斗"无关，只与"该卡的渲染组合第一次出现"有关**
（用户观察到的"夜魇"现象与此吻合）。

我们已做的"空闲帧预热"只做 `Instantiate()`，**不画**，因此对 canvas 管线无效。

### B. VFX 首次实例化：818 ms → 285 ms（**已改善**）

`INSTANTIATE res://scenes/vfx/sovereign_blade.tscn 392 ms`、`tablet_of_truth_vfx 461 ms` 等。
用 `mods/hsl-vfxprewarm`（上一帧 `TIME_PROCESS ≤ 8 ms` 时实例化一个 VFX 场景再 `Free()`，不进树）：
该类 ≥250 ms 帧 10 帧/4.6 s（max 818 ms）→ 1 帧/0.29 s（max 285 ms），稳态不变。

### C. 转场：单帧 1000–1238 ms（**未解决，机制清楚**）

主菜单→开局：`scriptframe=1226 ms`；战斗开场：`764 ms`。
成因：`ScriptServer::frame()` → `Godot.Bridge.ScriptManagerBridge.FrameCallback`，
一帧内把队列里的托管续体全部跑完（建 RunState、地图、音频、界面实例化）。

- 该回调是 `[UnmanagedCallersOnly]`，Harmony 直接 patch 会让运行时 `SIGABRT`（已实测）；
- 要限流必须找到它 drain 的托管队列（`GodotSynchronizationContext` 一类）在托管侧小步改。

### D. GC 暂停：64–104 ms/次，合计占 ≥150 ms 帧的 17%

C# 探针（`mods/hsl-perf-probe`，Stopwatch + `GC.GetTotalPauseDuration`）：

```
dt>=150ms 的帧 18 个 / 4.55 s，其中 pause_frame_ms 合计 791 ms
alloc_frame_b 峰值 6.7 MB/帧，alloc_1s_b ≈ 4 MB/s，gc2 计数 44→57
```

### E. 无归因停顿：450–570 ms（**未知**）

用户会话中 `f=11844 dt=525.8`，`proc=46.2 draw=6.6`，`§` 段合计 ≈100 ms：
无 GC 暂停、无分配、无加载、无纹理、无管线、无 shader wait。
同类还有 `dt=454 / pause=0 / alloc=0.19MB`。需要在 `gpuwait`（fence/acquire）、OS 抢占、
日志写入（hilog/stderr）上补埋点。

### F. 启动：3.1–3.2 s（加载阶段，暂不计入 KPI）

### G. 粒子 compute 管线（**已基本解决，作为对照**）

- 原始：每个 turbulence 粒子材质 `vkCreateComputePipelines` **1093–1197 ms**，冷扫 50 条共 56 s；
- 已修：裁掉引擎生成代码里未使用的 3D 吸引子/碰撞体（`engine/patches/particles_attractor_trim.py`）
  → 2–5 ms；再用 `rendering/particles/disable_turbulence` 跳过 turbulence 生成 → 单条 ≤138 ms（多数 <10 ms）。
- 残留：1 个 **手写** 34 KB 粒子着色器（`res://shaders/vfx/particles_floor_collision.gdshader`），
  内含 288 次梯度噪声（其 9 个材质 `turbulence_enabled` 全为 false，属死代码），单次 **1.4 s**；
  但日志证明它发生在**加载线程**（不在任何一帧的耗时里），只拖加载时间。

## 3. 已证伪/已回滚的方案（避免专家重复建议）

| 方案 | 结果 |
|---|---|
| 管线创建放 WorkerThreadPool / 专用线程 | 功能有效（冷扫 32 s→5.8 s），但 **RD 的 `compute_pipeline_create` 非线程安全**，写坏 RID 记账，随机 `SIGSEGV`（两次，堆损坏） |
| `rendering/driver/threads/thread_model=2`（独立渲染线程） | 启动即 `SIGSEGV` |
| 依赖 `VkPipelineCache` 减少管线创建 | 驱动**接受**缓存（6.6 MB）但 compute/graphics 管线耗时不变 |
| 把 turbulence 噪声写小（标量 hash 值噪声） | 1.09 s→0.53 s，驱动耗时随指令数近似线性、斜率极差，到不了毫秒级 |
| 预热只 `Instantiate`（不画） | 对 canvas 管线无效（见 A） |

## 4. 需要专家意见的具体问题

1. **canvas 管线爆发**：一帧内新建 12 条 graphics pipeline，单条 5–20 ms（Maleoon 935）。
   可选方向：`VK_EXT_graphics_pipeline_library`（是否可用未知）、把多材质收敛到更少的
   `PipelineKey`（vertex format/shader version/LCD 组合）、specialization constants 替代多份管线、
   或把首次绘制延后到可见性确认之后（跳过不可见卡牌/特效的首帧绘制）。哪种在本驱动上现实？
2. **能否在 OpenHarmony 上把 present 做成不阻塞**（当前 2.8 ms/帧，`vkQueuePresentKHR` 内）：
   交换链缓冲数、`VK_PRESENT_MODE_MAILBOX`、`OH_NativeWindow` 配置，有没有已知正确姿势？
3. **.NET 9 CoreCLR 在移动/嵌入式上的 GC 调优**：64–104 ms 的 pause，`Server GC` /
   `Concurrent` / gen0 budget / `DOTNET_GCgen0size` 哪些组合能显著降低 pause？是否有
   "低延迟"配置样板（游戏场景）？
4. **ReadyToRun / crossgen2 是否值得**：现在证据指向 GPU 管线与 GC，CPU 首次 JIT 只占小头；
   是否还有必要为托管程序集做 R2R？
5. **无归因的 450–570 ms**：除了 `vkWaitForFences` / `vkAcquireNextImageKHR` / OS 抢占，
   在一个 Godot+Vulkan+OHOS 的进程里还有哪些"不在任何一帧分段内"的阻塞点值得埋点？

## 5. 可复核的工具与产物

| 工具 | 作用 |
|---|---|
| `scripts/hsl_perf_trace.py` | 引擎侧追踪器：帧分段（proc/draw/present/vsyncwait/scriptframe/events/tail/scene/mqflush）、管线/纹理/加载计数、每 600 帧 `WINDOW` 汇总、每帧超阈值 `SPIKE` |
| `scripts/perf_report.py` | 稳态归因（ms/帧、占比） |
| `scripts/perf_hitches.py` | 卡顿分类器（按主导段落归类） |
| `mods/hsl-perf-probe` | C# 侧：每帧 dt、GC 次数/分配/暂停、Harmony 方法计时 |
| `mods/hsl-autoslay` | 调游戏自带 `AutoSlayer` 做无人值守真实对局 |
| `mods/hsl-cardtest` | 走控制台 `card <ID>` 注入并自动打出指定卡牌，逐次记录耗时 |
| `mods/hsl-vfxprewarm` | 空闲帧预热 VFX（实例化+释放，不进树） |
| 文档 | `docs/performance.md`、`docs/hitch-plan.md`、`docs/vfx-heavy-shaders.md`、`docs/analysis-stalls.md` |
