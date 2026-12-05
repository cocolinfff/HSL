# 大卡顿消除计划（目标：对局内没有 ≥250 ms 的帧）

目标明确：**不是把 30 fps 改成 60 fps**，而是消灭"突然卡半秒以上"。稳态 20–25 ms 可以接受。

KPI 与判据（都用自动化探针，无人值守）：

| 项 | 判据 |
|---|---|
| 主 KPI | 自动对局中 `dt ≥ 250 ms` 的帧数 = 0；`≥ 500 ms` = 0 |
| 采样 | `mods/hsl-autoslay`（游戏自带 AutoSlayer，真出牌）+ 引擎追踪器（`user://hsl_perf.on`） |
| 分类 | `scripts/perf_hitches.py <log> 250`：按主导段落归类，不再靠猜 |

## 1. 当前基线（自动对局 3.5 分钟，极简档）

```
20 帧 ≥ 250 ms：
  transition/C# continuations   13 帧   max 1238 ms   sum 6221 ms   ← 主要矛盾
  unclassified                   6 帧   max 3197 ms   sum 5925 ms   ← 启动/加载
  first-use particle material    1 帧   max  818 ms   sum  818 ms
```

逐帧细节（`perf_hitches.py` 输出）：

- `f=427 1238 ms  scriptframe=1226` —— 主菜单 → 开局，**一帧里跑了 1.2 s 的 C# 异步续体**
- `f=878  768 ms  scriptframe=764` + `INSTANTIATE regent_energy_counter 295` + `…energy_vfx_front 196`
- `f=243  818 ms  scene=807` + `INSTANTIATE hit_spark 289 / vfx_attack_blunt 288 / big_slash_impact 192`
- `f=1   3197 ms` 启动（可接受，属加载）

结论：**卡顿的主体是"游戏自己的 C# 工作在一帧里一次做完"**（转场、战斗开场、首次 VFX 实例化），
不是着色器编译，也不是渲染。粒子编译在极简档已封顶 ~100–300 ms（只贡献 f=243 里的 0.28 s）。

## 2. 分类与对策

### A. 转场（C# 续体泵，13/20 帧，最大 1.2 s）

**成因**：`ScriptServer::frame()` → `Godot.Bridge.ScriptManagerBridge.FrameCallback`，
一帧内把队列里的 managed 续体全部执行完。主菜单→开局要建 RunState、地图、音频、加载 UI，
这些 `await` 链在同一帧内连续恢复，于是 1.2 s。

**可行的三条路**（按风险从低到高）：

1. **提前把工作做掉**（不改游戏代码）：在加载界面里预实例化即将用到的界面/资源。
   我们已有 `HslWarmup`（加载期跑，带预算），可以把"关卡界面 + 常用 VFX"放进它的预算里。
   转场时这些资源已在 `ResourceCache` 里，续体链的耗时随之下降（需要实测验证）。
2. **给续体泵限流**：每帧只跑 N ms 的续体，剩下的推到下一帧。
   语义上安全（这些本来就是异步续体），但实现点在 godotsharp 内部，
   `FrameCallback` 是 `[UnmanagedCallersOnly]`，Harmony 打不了（实测 SIGABRT）。
   需要找到它所 drain 的托管队列（`Godot.TaskExtensions` / `GodotSignalAwaiter` 一类），在托管侧限流。
3. 接受转场停顿（如果有全屏淡入淡出遮挡）。

**下一步**：先用 1（加载期预热目标界面 + VFX）量一次，看 `scriptframe` 是否下降；不降再做 2。

### B. 首次 VFX 实例化（1/20 帧，818 ms）

**成因**：`INSTANTIATE` 三个 VFX 各 ~200–290 ms，全部落在同一帧，因为游戏在出牌/命中时同时生成多个特效；
每个实例化内部含粒子材质编译（极简档 ~100 ms 级）+ 纹理/节点构建。

**对策**：
1. 极简档已把编译封顶；剩余是游戏自己的实例化成本。
2. **提前实例化一次并释放**：在战斗开场（已有发牌动画遮挡）把本场怪物/卡组的 VFX 各实例化一遍，
   让首次成本落在转场里。需要"卡牌 → VFX 场景"的映射；VFX 是代码生成的（`OnEnqueuePlayVfx`），
   所以只能按"本局卡池/怪物类型"挑，或直接对当前 act 的 VFX 全量子集预热。
3. 若映射不可得：退化为"加载期按场景路径预热全部 `res://scenes/vfx/**`"——实测冷扫 463 个场景共 9 s，
   可以按预算分帧做（每帧 ≤ 4 ms），总代价摊到加载。

### C. 启动（3.2 s）

属加载阶段，不进 KPI（只要没有"进游戏后突然卡"）。若要缩短：加载期预热已经是现状，
可把 `HslWarmup` 的预算与优先级重排（先界面后 VFX）。

### D. 已被我们消掉的（记录，防止回退）

| 曾经 | 现在 |
|---|---|
| 粒子 compute 管线 1.09–1.45 s × 50 条 | trim + 极简档 turbulence 关闭 → ≤300 ms，多数 <10 ms |
| 每 120 帧 1.3 s（`fixed_fps` 重设触发缓冲重建） | 只在值变化时写 → 0 |
| canvas 异步/粒子异步/线程编译 | 全部回滚，原因见 `docs/performance.md` §8 |

## 3. 执行顺序

1. **先做 A-1**（加载期预热目标界面 + VFX）——只动 `hsl_warmup.gd` 与预算，风险低，可量化。
2. 用探针复测：`perf_hitches.py <new log> 250`，看 `transition` 类的 n/max 是否下降。
3. 若 A-1 不足，再做 **A-2**（托管侧续体限流）：先定位队列实现，再小步改，必须能一键关闭。
4. **B-2**（战斗开场预热）与 A 并行推进，判据同上。

每一步都必须给出：改动点、开关、`perf_hitches.py` 前后对比、以及"是否能一键回退"。

## 4. 已落地：空闲帧 VFX 预热（B-2）

`mods/hsl-vfxprewarm` + 启动器默认启用（`user://hsl_vfxprewarm.on`，`budget_ms=8`）。

做法：在**上一帧 `TIME_PROCESS` ≤ 8 ms** 的帧里（这台机器每帧有 ~7 ms vsyncwait 空闲），
逐条 `ResourceLoader.Load` + `Instantiate` 再 `Free`，不进场景树（所以不跑 `_Ready`，无副作用），
顺序按"战斗反馈优先"（`/vfx/` 根目录 → orbs → ui → events → backgrounds）。

实测（AutoSlayer 自动对局，`perf_hitches.py 250`）：

| 轮次 | ≥250ms 帧 | VFX 实例化类 | 该类 max | 稳态 avg |
|---|---|---|---|---|
| 基线（无预热） | 20 | 10 帧 / 4612 ms | 818 ms | 25.8 ms |
| 预热 v1（按墙钟判据，几乎不跑） | 13 | 5 帧 / 1473 ms | 336 ms | 26.0 ms |
| 预热 v2（TIME_PROCESS 判据 + 战斗优先 + 8 ms） | **7** | **1 帧 / 285 ms** | **285 ms** | 26.6 ms |

结论：这一类（玩家出牌时最明显的那类）基本消除，且不增加稳态开销。
剩下的 ≥250 ms 只剩 **转场（3 帧，max 1005 ms）** 与 **启动（3 帧，max 3119 ms）**。

## 5. 下一步

1. **转场**（A-2）：`scriptframe` 1000 ms 级，需要给 C# 续体泵限流；`FrameCallback` 是
   `[UnmanagedCallersOnly]` 不能 Harmony，必须找到它 drain 的托管队列（`GodotSynchronizationContext`
   一类）后小步改，且必须能一键关。风险最高，放最后。
2. 预热覆盖面继续扩：把常用**界面**也纳入（需确认 `Instantiate` 不开树对 Screen 无副作用），
   观察转场 `scriptframe` 是否下降。
3. 验收：`over_max`（autoprobe）+ `perf_hitches.py 250`（真实对局）双判据，目标对局内 0 帧 ≥250 ms。

## 6. 按专家意见补的测量（已落地）

1. **墙钟 vs 线程 CPU 时间二分**（`SPIKE`/`WINDOW` 新增 `cpu=`，用 `CLOCK_THREAD_CPUTIME_ID`）。
   第一次实测就能直接判"阻塞 vs 计算"：
   ```
   f=242  dt=907.9  cpu=903.4   → CPU 计算
   f=883  dt=934.6  cpu=490.5   → 阻塞（I/O / futex / fence / 调度）
   ```
2. **修掉 `mqflush` 埋点不可达的 bug**（子代理发现：`section()` 写在了 `return OK;` 之后）。
   修好后它立刻成为**每帧 3.9 ms 的第三条 CPU 开销**（600 帧共 2346 ms），此前完全不可见。
3. **存档 fsync 计时**（`MegaCrit.Sts2.Core.Saves.GodotFileIo.FsyncFile`，最终走
   `FileStream.Flush(flushToDisk: true)`）：实测单次 31 ms，是长帧的贡献者之一但不足以解释 450 ms。

当前 600 帧窗口（快速动画 + 极简粒子 + VFX 预热，对局中段）：

```
avg 16.46 ms   >16ms 29%   >33ms 7%   >50ms 3.5%
proc 13.8 = scene 7.8 + mqflush 3.9 + draw 5.9（含 present 2.8）
tail  7.8 = vsyncwait 7.7 + scriptframe 2.2（两者部分重叠）
cpu  14.8 ms/帧（= 墙钟的 90%，说明主要瓶颈是 CPU 而不是等待）
```

下一步（按收益）：
- `scene 7.8` + `mqflush 3.9` 是最大的两块 CPU，合计 11.7 ms/帧；
- 长帧里"cpu≈dt"的那一类，需要在 `mqflush` 之外再补 `RenderingServer::sync`、
  `WorkerThreadPool` 等待、`PhysicsServer` 的埋点，才能定位剩余 400 ms 级 CPU 黑洞；
- 按专家建议的 `/proc/<tid>/syscall` 看门狗（不用信号）可一次性抓出"阻塞型"长帧的落点。

## 7. 已落地：删掉游戏强制的 `GC.Collect()`（专家 Q3 的根因）

`PreloadManager` 里每个房间/幕/存档预载结束都会调一次零参 `GC.Collect()`
（阻塞、全堆、通常压缩），实测 4 MB/s 的分配率却出现 13 次 Gen2、单次 64–104 ms。

`mods/hsl-gctune`（Harmony transpiler，从 `PreloadManager` 的编译器状态机里删掉
`call void System.GC::Collect()`）：

```
user://hsl_gctune.log  →  "armed: removed 3 GC.Collect() call(s) from PreloadManager"
gc2:   44→57（13 次）  →  2→8（6 次，同长度会话）
长帧 pause_frame_ms:   64–104 ms  →  多数为 0（最大值降到 88 ms，且只剩 1 次）
```

启动器已默认写入 `user://hsl_gctune.on`，所以这项默认生效。

## 8. 两个子代理的结论（已并入计划）

- **Q1**：那 12 条 key 其实是**12 个不同 shader 的首条管线**，收敛 PipelineKey 收益≈0
  （fb 分裂只值 2.2%）；82% 的时间在"第一条管线"（50–175 ms）。方向改为**转场预热**或
  把管线创建彻底移出主线程（后者需要先证明驱动线程安全）。
  另一个关键修正：专家建议的 `modulate.a=0.004` 会被 `renderer_canvas_cull.cpp:318`
  的 0.007 阈值剔除，预热必须挂**主 viewport** 且 alpha ≥ 0.01。
- **Q4**：`sts2.dll` 没有 R2R，且 CPU 侧首次 JIT 只占小头 → **不做 R2R**。
- **Q2**：`present` 的 2.8 ms = submit + present + fence 三者之和；`SET_USAGE` 在 fork 里零调用
  （该项作废）；`render_scale` 只影响 3D，不能用它做 present 归因。present 辅助线程的
  唯一硬障碍是信号量按 image 索引分配。
- **Q5**：`mqflush` 埋点不可达（已修，修好后每帧 3.9 ms）；存档 `fsync` 实测 31 ms（次要）。

## 9. mqflush 热点定位（专家 Q4）与第一刀

新增 `MQTOP` 输出（每窗口 600 帧按 `(class, method)` 聚合总微秒/次数，Top-10），
以及 `scene` 的三个子段：`pf_signal`（`process_frame` 信号发射，**0.99 ms/帧**）、`timers`、`delq`。

第一次 Top-10：

```
MQTOP 3747.5ms n=89789  SpineMesh2D::      ← 每 600 帧 6–9 万次、单窗口最高 3.7 s
MQTOP  131.7ms n=55     RichTextLabel::AdjustFontSize
MQTOP  499.9ms n=9      NoiseTexture2D::
```

结论：`mqflush` 的大头是**预编译的 Spine GDExtension**（`libspine_godot`，内部 `call_deferred`/`set_deferred`），
每帧 100–150 次无参 mesh 更新。按专家"做法 B"，在 `CallQueue::push_callablep` 里对
`SpineMesh2D` 的**无参**调用做同帧 `(object_id, method)` 去重（其他类完全不受影响）。

效果：`SpineMesh2D` 调用数 6–9 万 → **1.4 万**、单窗口耗时 1.8 s → **0.22 s**；
但 `mqflush` 每帧仍在 3.5–3.8 ms，说明时间分散在其它延迟调用上（且 `note_mq` 在
`flush()` 重入时会重复计时，需要修正标签与嵌套计数）。

下一步：
1. `note_mq` 只统计最外层 flush（重入深度==1），否则会高估；
2. 空方法名的条目补充 `String(p_callable)` 标签，才能看到真实热点；
3. 然后按 Top-3 逐个决定"去重（B）/ 改直调（A）/ 分帧（C）"。

## 10. CPU 调度：QoS 不可用，落核采样显示已在大核上

- **硬绑核已放弃**：`sched_setaffinity` 在鸿蒙上会被 QoS 调度器/hmmac 惩罚（越界可能收缩 cpuset），
  按官方建议改用 Kernel Enhance Kit 的 `OH_QoS_SetThreadQoS`。
- **实测 QoS 会卡死进程**：把调用放在第 300 帧（`user://` 配置 `[hsl] qos_main=true`）后，
  日志停在 `§pf_signal 300.31ms / §scene 300.67ms` 那一帧，主线程不再前进（黑屏）。
  说明该设备上 `libqos.so` 的这一调用会阻塞（大概率是 SA/binder 等待），**不可用**，已回退。
- **落核采样（新增 `CPUS` 行，`/proc/self/task/<tid>/stat` 第 39 字段）**：
  ```
  CPUS f=1800 n=600 c0=95 c1=84 c2=130 c3=94 c4=140 c7=40 c8=7 c9..c13=少量
  ```
  主线程 90% 时间已经在 c0–c4（大核簇）上，系统默认调度本身没有跑偏；
  `Cpus_allowed_list` 为 0–13（14 个逻辑核），没有容量/频率节点可读（`cpu_capacity`、`cpufreq` 均未暴露）。
  → 结论：**没有可榨取的绑核收益**，除非游戏侧接入 Game Service Kit 的 `gamePerformance`
  （上报 render/logic keyThread），那是另一个层面的工程。

## 11. Spine 延迟调用去重（第二次修正后生效）

第一版去重集在每次 `flush()` 结束时清空，而一帧内 `flush()` 会调 3–4 次，所以几乎没生效。
改为**按帧**（用追踪器的帧号）滚动清空后：

```
SpineMesh2D 延迟调用   6–9 万次/窗口 → 5,433 次/窗口
mqflush               3.5–4.2 ms/帧 → 2.40 ms/帧
avg frame             16.7–17.3 ms  → 13.38 ms   (>33ms 4.5%, >50ms 2.1%)
cpu                   14.9 ms/帧    → 11.65 ms/帧
```

新的 MQTOP 头部变成 `NoiseTexture2D:: 1143.6ms n=17`（一次性噪声纹理生成）与
`RichTextLabel::AdjustFontSize 120ms n=51`，Spine 已降到 61.5 ms/窗口。

## 12. present 归因（专家 Q2）与"绘制式预热"

四段埋点（`vksubmit` / `vkpresent` / `vkfence` / `vkacquire`，各自墙钟）+ 每帧 `cpu=` 后，
结论推翻了"present 是元凶"：

```
f=896  dt=531.8 cpu=106.2  draw=389.7  wait=374.4ms note=13   ← 等 13 条新管线
f=859  dt=688.4 cpu=237.6  draw=562.8  wait=239.1ms note=6
f=516  dt=454.1 cpu=281.4  draw=168.6  wait=162.0ms note=3
```

`vkpresent`/`vksubmit` 全部 <1 ms；长帧里 70–100% 是 **`wait=`（canvas 管线编译等待）**。
即：阻塞点不是合成器，是"首次绘制要等驱动编译"。

于是把预热从"只实例化"升级为"**真画一帧**"（`draw=1`，主 viewport、`scale=0.001`、
`modulate.a=0.01` 避开 0.007 剔除阈值、画 1 帧后释放）：

```
SOVEREIGN_BLADE 首次出牌：wait 147.7 → 69.4 ms，该帧 dt 674.8 → 254.3 ms
预热期间稳态 avg +1.4 ms（扫完即回落：最后一个窗口 12.94 ms）
```

启动器已默认写入 `draw=1 draw_frames=1`。

## 13. CPU 调度结论（子代理调研 + 三组 A/B 实测）

子代理发现两件关键事实：

1. **QoS "卡死"是我们自己的死锁**：`frame_begin()` 已持 `HSLPerf` 互斥量，我的 QoS 分支里又调
   `note_event()`（内部再次 `lock_guard` 同一把非递归锁）→ 主线程自锁。改成 `event_locked()`
   后重测：**进程正常，不再黑屏**。
2. **落核分布可能读反了**：`c0–c3` 更可能是能效核（14 逻辑核 = 4+8+2 自洽），
   67% 采样在小核、超大核从未出现；形状符合 EAS"最便宜可容纳核"。

三组 A/B（每组 600 帧窗口，`sched=` 是 `/proc/self/schedstat` 的 runqueue 等待）：

| 配置 | sched ms/帧 | 备注 |
|---|---|---|
| 基线 | **4.5** | cpu 9.9 ms/帧 |
| `hsl/uclamp_min=1024`（`sched_setattr`，无 cap 需求） | 4.0 | 落核分布不变 |
| `threading/worker_pool/max_threads=6` | 3.9 | 与上者接近 |
| `hsl/qos_main=true`（修好死锁后重测） | 4.1 | 不再卡死，但无可见收益 |

结论：**调度侧最多只能拿回 ~0.6 ms/帧（13%），且都不改变落核**；主线程 40% 的墙钟花在
"runnable 但排队"上是这台机器 + 合成器/系统进程竞争的结果，不是我们能通过 API 调好的。
**下一步重心回到减少 CPU 工作本身**（`scene 7.0`、`mqflush 2.4–3.5`、`draw 5.8`）。
