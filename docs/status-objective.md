# 客观状态陈述（只列测量值，不含推断）

本文只写"测到了什么、怎么测的、哪些数据不可用"。凡是推断/假设一律不写；无法测量的写"未测"。

## A. 设备与构建

| 项 | 值（来源） |
|---|---|
| 设备 | MateBook Pro S，HarmonyOS PC，`Cpus_allowed_list` = 0–13（`/proc/self/status`） |
| `/sys/devices/system/cpu/cpuN/cpu_capacity` | 读不到（空） |
| `/sys/devices/system/cpu/cpuN/cpufreq/cpuinfo_max_freq` | 读不到（空） |
| 游戏 | Slay the Spire 2（`sts2-diet` pck），CoreCLR `.NET 9.0.17` |
| 引擎 | 自建 Godot 4.5.1 fork，Vulkan，`thread_model` 未设（=1） |
| 图形设置 | `render_scale=0.50` |
| 预设 | `particleDensity=minimal`（`disable_turbulence=true`、`cheap_turbulence_noise=false`）、`fastMode=fast` |
| 额外 mod | `HslVfxPrewarm`（`interval=1 budget_ms=8 draw=1 draw_frames=1`）、`HslGcTune`、`HslPerfProbe`、`HslAutoSlay` |
| override.cfg 中 | 无 `qos_main`、无 `uclamp_min`、无 `[threading]`（测量后已清理） |

## B. 计数器定义（代码位置与含义）

| 名称 | 读取点 | 含义 |
|---|---|---|
| `dt` | `HSLPerf::frame_end`，`now_us() - cur_t0`（`Main::iteration` 尾部调用） | 本帧墙钟，从 `frame_begin` 到帧末 |
| `cpu` | `CLOCK_THREAD_CPUTIME_ID` 差值，同一次 `frame_end` | 本帧主线程实际占用 CPU 的时间 |
| `sched` | `/proc/self/schedstat` 第 2 字段的差值 | 主线程在 runqueue 上等待被调度的时间 |
| `proc` | `process_ticks`（引擎自算，`process_begin` → draw 之后） | 包含 draw |
| `draw` | `Main::iteration` 里 draw 分支前后 | 渲染线程提交 + present |
| `present` | `RendererCompositorRD::end_frame` 包 `RD::swap_buffers` | submit + `vkQueuePresentKHR` + fence |
| `vksubmit` / `vkpresent` / `vkfence` / `vkacquire` | 驱动层四个调用点各自包夹 | 见 `rendering_device_driver_vulkan.cpp`、`rendering_device.cpp` |
| `vsyncwait` | bridge 里 `sem_wait(&vsync_sem)` | 等 vsync 信号量 |
| `scene` | `SceneTree::process` 整体 | 节点 `_process`、信号、transform 等 |
| `pf_signal` | `SceneTree::process` 里 `emit_signal("process_frame")` | 该信号的发射 |
| `timers` | 同函数内 `process_timers(p_time,false)` | SceneTreeTimer 到期回调 |
| `mqflush` | `CallQueue::flush()` 最外层 | `MessageQueue` 延迟调用排空 |
| `scriptframe` | `ScriptServer::frame()` 循环（C# 续体泵） | 托管续体执行 |
| `tail` | 上次 `frame_end` 到本次 `frame_begin` | 循环尾部（含 vsyncwait、scriptframe、audio 等） |
| `prt` / `pso` / `tex` / `ld` | 追踪器计数 | 粒子管线数、canvas 管线数、纹理字节、ResourceLoader 次数 |
| `CPUS` | 每帧读 `/proc/self/task/<tid>/stat` 第 39 字段 | 主线程当帧所在 CPU 的直方图（每窗口 600 次采样） |
| `MQTOP` | `MessageQueue::flush` 内按 `(class, method)` 聚合 | 每 600 帧窗口的总微秒与次数 |

## C. 稳态实测（`WINDOW` 聚合，每行一次独立运行）

| 日志 | 帧数 | 墙钟 | avg | >16ms | >33ms | >50ms | cpu/帧 | sched/帧 |
|---|---|---|---|---|---|---|---|---|
| `perfFINAL.log` | 10200 | 155.1 s | 15.21 ms | 24.7% | 6.8% | 2.6% | 13.50 ms | 未采集 |
| `mqFix.log` | 1800 | 24.1 s | 13.38 ms | 14.6% | 4.5% | 2.1% | 11.65 ms | 未采集 |
| `perfSCHED.log` | 3000 | 50.9 s | 16.96 ms | 21.3% | 8.2% | 4.3% | 13.17 ms | 4.45 ms |
| `perfUCLAMP.log` | 3000 | 46.9 s | 15.62 ms | 15.4% | 4.1% | 2.3% | 12.52 ms | 4.00 ms |
| `perfWP6.log` | 2400 | 41.2 s | 17.16 ms | 25.1% | 7.5% | 3.2% | 13.75 ms | 3.88 ms |
| `perfQOS2.log` | 2400 | 36.1 s | 15.06 ms | 18.9% | 7.5% | 4.7% | 12.37 ms | 4.12 ms |

`perfFINAL.log` 的分段（每帧，600 帧窗口聚合）：`proc 12.91`、`scene 6.98`、`draw 5.79`（含 `present 2.74`）、`mqflush 3.49`、`scriptframe 1.68`、`vsyncwait 7.89`、`tail 8.02`、`phys 0.53`。分段有嵌套（`proc ⊇ draw`、`tail ⊇ vsyncwait`），**不能相加**。

`mqFix.log`（加 `pf_signal`/`timers`、Spine 去重后）：`scene 5.00`、`draw 4.77`（`present 2.30`）、`scriptframe 2.54`、`mqflush 2.40`、`pf_signal 1.22`、`vsyncwait 9.01`、`tail 9.48`。

## D. 长帧清单（只列 `dt` 与 `cpu`，不附分段）

`perfFINAL.log` 中 `dt ≥ 250 ms` 的 8 帧：

```
f=462   1264.5 ms   cpu=1113.1
f=763    501.3 ms   cpu= 181.1
f=762    325.5 ms   cpu= 240.6
f=204    308.5 ms   cpu= 300.5
f=755    289.3 ms   cpu= 285.7
f=7099   270.0 ms   cpu= 266.3
f=6788   269.0 ms   cpu= 262.2
f=3507   254.6 ms   cpu= 253.4
```

`mqFix.log` 中 `dt ≥ 250 ms` 的 8 帧：

```
f=515   1177.4 ms  cpu=1069.0
f=1921   652.9 ms  cpu= 652.3
f=783    594.1 ms  cpu= 585.6
f=794    451.9 ms  cpu= 212.5
f=862    418.0 ms  cpu= 413.7
f=1333   360.2 ms  cpu= 358.4
f=793    359.7 ms  cpu= 256.4
f=1922   256.7 ms  cpu=  46.6
```

`perfVK.log`（含四段驱动埋点）中 `dt ≥ 200 ms` 的 21 帧，取最大三帧的 SPIKE 字段原文：

```
f=896  dt=531.8 cpu=106.2 work=492.7 proc=481.1 draw=389.7 ... note=13 wait=374.4ms
f=859  dt=688.4 cpu=237.6 work=602.6 proc=599.5 draw=562.8 ... note=6  wait=239.1ms
f=516  dt=454.1 cpu=281.4 work=396.1 proc=391.4 draw=168.6 ... note=3  wait=162.0ms
```

`wait` 是 `pipeline_hash_map.get_pipeline(wait_for_compilation=true)` 的阻塞时间；同批日志里 `§vkpresent`、`§vksubmit` 均 < 1 ms（未达 `section()` 的 1 ms 记录阈值，因此未出现在输出中）。

## E. 调度实测

| 日志 | 主线程落核直方图（600 采样/窗口，取最后一个窗口） |
|---|---|
| `perfSCHED.log` | `c0=66 c1=73 c2=74 c3=84 c4=207 c5=3 c7=78 c8=9 c10=3 c12=3` |
| `perfUCLAMP.log` | `c0=73 c1=128 c2=132 c3=94 c4=111 c5=4 c7=43 c8=7 c10=3 c12=5` |
| `perfWP6.log` | `c0=80 c1=119 c2=119 c3=94 c4=119 c5=5 c7=52 c8=10 c10=2` |
| `perfQOS2.log` | `c0=121 c1=127 c2=106 c3=104 c4=102 c5=1 c7=26 c8=7 c12=6` |

A/B 的改动与测量值（每组为独立一次运行，帧数见 C 表）：

| 配置 | 改动点 | sched/帧 | cpu/帧 |
|---|---|---|---|
| 基线 | 无 | 4.45 ms | 13.17 ms |
| `hsl/uclamp_min=1024` | `sched_setattr(SCHED_FLAG_UTIL_CLAMP_MIN)`，第 300 帧后调用一次 | 4.00 ms | 12.52 ms |
| `threading/worker_pool/max_threads=6` | override.cfg | 3.88 ms | 13.75 ms |
| `hsl/qos_main=true` | `OH_QoS_SetThreadQoS(QOS_USER_INTERACTIVE)`，第 300 帧后调用一次（`dlopen` 解析） | 4.12 ms | 12.37 ms |

`qos_main` 未修改任何落核直方图；未记录到 `QOS` 事件行（事件缓冲未触发输出）。

## F. 已做的改动（只列可与本节 C/E 表对照的项）

| 改动 | 可对照的测量 |
|---|---|
| 粒子管线：裁掉 `particles.glsl` 中 3D 吸引子/碰撞体（`HSL_NO_ATTRACTORS`/`HSL_NO_COLLIDERS`） | `[psocache] CREATE compute`：1093–1197 ms → 2.5–5.0 ms（同一设备，`stderr.log`） |
| 极简档 `disable_turbulence=true` | 单条 `PSC_PIPE`：≤138.5 ms（`perfAT.log` 249 条中最大值），此前同类为 1093–1197 ms |
| VFX 预热（`Instantiate` + `Free`，不进树） | `AUTO-CYCLE` 冷扫 vfx 总和：75499.7 ms → 5829.3 ms；>100 ms 步数 92 → 7（`auto2.log` vs `auto6.log`） |
| Spine 延迟调用按帧去重 | `MQTOP SpineMesh2D`：6–9 万次/窗口(1.8 s) → 5433 次/窗口(61.5 ms)；`mqflush` 3.5–4.2 → 2.40 ms/帧 |
| `HslGcTune`（删 `PreloadManager` 内 3 处 `GC.Collect()`） | `user://hsl_gctune.log`: `removed 3 GC.Collect() call(s)`；探针 `pause_frame_ms` 峰值 104 ms → 88 ms（两次不同长度会话，帧数 2190 vs 2561） |

## G. 测量缺陷与不可用数据（重要）

1. **逐帧分段归属不可靠**：`section()` 只记录 ≥1 ms 的调用，且 `vsyncwait`/`tail` 发生在 `frame_end` **之后**；
   实测反例：`perfFINAL.log` 的 `f=462 dt=1264.5` 后紧跟的分段合计 2785 ms（`scene 1310 + vsyncwait 861 + …`），
   超过 `dt` 本身。**因此本文 D 节不附分段，C 节只用窗口聚合。**
2. **探针日志之间不可直接比较**：`probeUSER/probeGC/probeCPU` 的会话长度（2190 / 2561 / 2586 帧）与配置各不相同，
   `gc2` 计数未做归一化，不能用于计算"减少多少"。
3. **`mqflush` 曾重复计时**：`note_mq` 在 `flush()` 重入时重复累加，已修（只统计最外层）；
   修复前的 `MQTOP` 单项之和大于 `mqflush` 总值（Spine 3747.5 ms vs 窗口 `mqflush` 约 2.1 s）。
4. **`QoS` 实验第一次失败是我方死锁**：`frame_begin()` 持 `HSLPerf` 互斥量后调用 `note_event()` 二次加锁。
   已改为 `event_locked()`，重测不再卡死；但上表最后一次 `qos_main` 运行未输出 `QOS` 事件行。
5. **`CPUS` 是每帧一次的采样直方图**，不能证明某线程"占用率"；`c0–c4` 对应物理角色未在设备上取得
   （`cpu_capacity`/`cpufreq` 均不可读）。
6. **未测**：`present` 四段（`vksubmit`/`vkpresent`/`vkfence`/`vkacquire`）在长帧中的具体拆分值（均 <1 ms，
   低于记录阈值，因此没有数值）；GPU 侧实际耗时（无 `vkCmdWriteTimestamp`）；swapchain image 数（未打印）。
