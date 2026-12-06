# 性能

本文只写**结论 + 可复现的操作**，以及「试过、没用、已回退」的清单。历史追问过程已删除
（git log 里还在）。想再优化之前先读 §4，那里每一条都花过一次真机时间。

设备与口径：MateBook Pro S / Maleoon 935 / HarmonyOS PC / 60 Hz 面板 / Diet 包（ASTC）/
CoreCLR 运行时。**引擎身份不以本文为准**，每次运行看
`build/test-runs/<label>.json` 的 `engine.lib_md5` + `engine.commit`；测量纪律见
`measurement.md`。

---

## 1. 3.0 的发货稳态

`py -3 scripts/hsl_device_test.py --label ab-final-combined --seed 424242 --seconds 90`，
**零 `--override`、零 `--dotnet-env`**（即发货默认值），4800 帧 / 8 个 600 帧窗口：

| 指标 | 值 |
|---|---|
| `passed` / `gameplay_ok` / `new_crash` | `true` / `true` / `false` |
| `avg` | **11.15 ms** |
| `per_avg` / `per99` | 18.67 / 80.39 ms |
| `dt50` / `dt95` / `dt99` / `dtmax` | **8.18** / **19.69** / **76.10** / 1395.0 ms |
| `>33 ms` / `>50 ms` | **2.2%** / **1.4%** |
| `cpu`（`cpu50`/`cpu95`/`cpu99`） | **9.99**（7.33 / 17.25 / 65.33) |
| 分段 | scene 4.94 · mqflush 1.57 · draw 3.60 · present 2.11 · scriptframe 2.10 · vsyncwait 4.02 · tail 7.69 |
| `PTOP` | `pt_nodes` 3.05 · `pt_grp_nodes` 3.04 · `pt_xform` 1.40 |
| 落核 | `c4–11` 78.2% / `c12–13` 21.8%（4800 采样） |
| hitch ≥250 ms | 2（max 688.4 ms） |

对照同设备、同包、同 seed 的 2.x 基线（此刻已被 3.0 的默认值取代）：

| 指标 | 2.x | 3.0 | 变化 |
|---|---:|---:|---|
| 帧均值 | 15.2–16.2 ms | **11.15 ms** | −27~31% |
| 主线程 CPU | 13.7 ms | **9.99 ms** | −27% |
| `dt95` | 43–44 ms | **19.69 ms** | −55% |
| `dt99` | 94–103 ms | **76.10 ms** | −20~26% |
| `>33 ms` | 8.2% | **2.2%** | −73% |
| `>50 ms` | 4.0% | **1.4%** | −65% |

噪声标尺（同配置两次运行）：`avg` 差 0.05 ms、`dt99` 差 23 ms、`cpu` 差 0.30 ms。
**比这个小的一律不算收益**，看尾部（`dt95`/`dt99`/`cpu99`）与 `perf_tail.py` 的逐帧归因，
不要看单次 `avg`。

---

## 2. 已验证收益

### 2.1 粒子 compute 管线：1.1–1.4 s → 5–20 ms

**根因**：`servers/rendering/renderer_rd/shaders/particles.glsl` 无条件包含整套 3D 吸引子
（Sphere/Box/VectorField + `sampler3D`）与整套碰撞体（2D SDF / 3D Box/SDF/HeightField），
两段都是运行期边界循环，没有 `#ifdef`。`ParticlesShaderData::set_code()` 末尾同步调
`compute_pipeline_create`，于是**每个不同的 `ParticleProcessMaterial` 首次出现**都要在出牌
那一帧付 1.1–1.4 s。

```
[psocache] CREATE compute:  1093 / 1102 / 1112 / 1138 / 1196 ms  →  2.5 / 2.9 / 3.4 / 4.9 / 5.0 ms
```

**修法**（`engine/godot`：`servers/rendering/renderer_rd/shaders/particles.glsl` 两段加
`#ifndef HSL_NO_ATTRACTORS/HSL_NO_COLLIDERS`，`…/storage_rd/particles_storage.cpp` 在构造
shader 时注入 defines），受项目设置
`rendering/particles/enable_3d_attractors_colliders`（默认 false）控制。

**必须做在 ShaderRD 层**：按材质加 define 时自定义 `.gdshader` 粒子材质拿不到，实测仍是
`PSC_PIPE … FULL` + 1.1 s。依据是离线扫整份 PCK：1424 个 `ParticleProcessMaterial` 里
`collision_*`/`attractor` 全为 0，`GPUParticlesAttractor*`/`Collision*` 节点 0 个。

### 2.2 Canvas 异步 PSO + RD 空管线保护

首帧绘制新着色器/顶点格式会在 `vkCreateGraphicsPipelines` 上卡 30–140 ms。早期尝试
"异步建管线"直接闪退：管线未就绪时仍有路径绑 push constant →
`SIGSEGV @ command_bind_push_constants`。3.0 的做法是**先在 RenderingDevice 层做空管线保护**
（管线为空就跳过这一批绘制），再开异步创建。默认 `hsl/canvas_async_pso=true`，且受
`RenderingDevice` 可用性保护（RD 不可用时自动不启用）。矩阵里 `dt99` 48.7 vs 基线 83.9。

### 2.3 原生 VSync 期望帧率 120 Hz

`hsl/vsync_expected_fps=120` → `OH_NativeVSync_SetExpectedFrameRateRange({60,120,120})`。
设备是 60 Hz 面板，但把期望区间上下沿都告诉平台后，调度器不再把我们的帧按 60 Hz 量化到
下一个 tick，`dt95`/`cpu` 同时改善（`avg` 11.03 vs 11.70，`dt99` 62.4 vs 84.0）。启动日志
里的证据行是 `[hsl] VSYNC set_expected_fps=120 range=[60,120,120] rc=0`。

### 2.4 VFX draw-warm 预热

首次出现的 VFX 的管线创建（30–100 ms/条，整场冷扫可到 32 s）只能靠"提前用掉"规避，不能靠
线程（见 §4.5）。内置 mod `HslVfxPrewarm` 在空闲帧把 `res://scenes/vfx` 的场景逐个实例化并
**真正画一帧**（只实例化不画不算：`renderer_canvas_cull.cpp` 对 `modulate.a < 0.007` 直接剔除，
预热必须挂主 viewport 且 alpha ≥ 0.01），由启动器的性能选项控制（默认开）。

### 2.5 去掉游戏强制的 `GC.Collect()`

`PreloadManager` 在每个房间/幕/存档预载结束都调一次零参 `GC.Collect()`（阻塞、全堆、通常
压缩）。4 MB/s 的分配率下出现 13 次 Gen2，单次 64–104 ms。内置 mod `HslGcTune`（Harmony
transpiler，从编译器状态机里删掉 3 处 `call void System::GC::Collect()`）：

```
user://hsl_gctune.log  →  "armed: removed 3 GC.Collect() call(s) from PreloadManager"
gc2: 13 次 → 6 次；长帧 pause_frame_ms: 64–104 ms → 多数 0（峰值 88 ms，且只剩 1 次）
```

启动器默认写 `user://hsl_gctune.on`，**默认生效**。

### 2.6 预热收尾按 PSO 缓存 `mtime` 轮询

引擎最多每 20 s 落一次 PSO 缓存，且只在缓存真的变大时才落盘。harness 因此等"缓存文件
`mtime`/大小变化"或"预热进程自己退出"，而不是固定 sleep——否则测量那次启动会拿到一个少了
最后一批 PSO 的"热"缓存，数字全废。

### 2.7 启动器设置真正生效

| 设置 | 原来为什么无效 | 现在 |
|---|---|---|
| 渲染倍率 | 启动器没把 `renderScale` 传给运行时 | 写进 `override.cfg` 的 `[display] window/stretch/render_scale`，引擎有 `Window.render_scale` 补丁（视口按比例分配、合成器放大） |
| 全屏/窗口化/无边框 | ability 只声明 `["fullscreen"]`；游戏启动后又用 `settings.save` 改回去 | 声明 `["fullscreen","split","floating"]`；启动前**文本补丁** `settings.save`（不做 JSON 往返，否则游戏会改名 `*.UNR.corrupt`） |
| 粒子档位 | — | `InstanceMeta.particleDensity` → `user://hsl_particles.cfg` + autoload：完整 1.0 / 轻量 0.35 / 关闭 0。**不改节点类型**（换成 `CPUParticles2D` 会让游戏/mod 的 `GetNode<GpuParticles2D>()` 抛异常），每 120 帧重扫一遍（游戏会自己重新打开 `emitting/visible`） |
| 快速动画 | — | `InstanceMeta.fastMode` → 文本补丁 `prefs.save` 的 `"fast_mode"`（游戏自带的 `FastModeType`） |

---

## 3. 12 臂受控 A/B 矩阵（`seed=424242`，4800 帧）

一次跑完的对照，用来确认"哪些开关值得编进默认值"。每行的"变量"就是该次唯一的变量，
基线是 `ab-armA-upstream`（4800 帧 / `avg` 11.70 / `dt95` 23.20 / `dt99` 83.95 / `cpu` 10.68）。

| label | 变量 | avg | dt95 | dt99 | cpu | 结论 |
|---|---|---:|---:|---:|---:|---|
| `ab-armA-rep2` | 基线重跑（噪声标尺） | 11.75 | 22.24 | 60.85 | 10.98 | 噪声就这么大 |
| `ab-vsync120` | `hsl/vsync_expected_fps=120` | **11.03** | **19.16** | **62.39** | **9.81** | ✅ 采纳为默认 |
| `ab-async-pso-warm` | `hsl/canvas_async_pso=true`（热缓存） | **10.39** | **19.71** | **48.69** | **9.55** | ✅ 采纳为默认 |
| `ab-async-pso-cold` | 同上，冷缓存 | 11.88 | 23.16 | 86.88 | 11.14 | 冷启动仍会编译，符合预期 |
| `ab-armB-drop` | 重绘合并（丢） | 12.03 | 23.11 | 79.16 | 11.26 | ❌ 噪声内 |
| `ab-armC-defer` | 重绘合并（推迟） | 12.77 | 23.49 | 79.42 | 11.95 | ❌ 更差 |
| `ab-vsync60` | `vsync_expected_fps=60` | 12.40 | 22.40 | 65.57 | 11.63 | ❌ |
| `ab-gameperf` | `hsl/game_perf_kit=true` | 12.72 | 22.49 | 64.81 | 11.50 | ❌ 授权失败 + 更差 |
| `ab-dotnet-gcconc` | `DOTNET_gcConcurrent=1` | 12.25 | 21.01 | 70.21 | 11.35 | ❌ 曾 SIGSEGV |
| `ab-dotnet-noquickloop` | `DOTNET_TC_QuickJitForLoops=0` | 12.08 | 24.25 | 78.41 | 11.13 | ❌ 全面变差 |
| `ab-dotnet-notiered` | `DOTNET_TieredCompilation=0` | 12.21 | 23.96 | 77.53 | 11.32 | ❌ |

---

## 4. 已否决 / 已回退（不要再试）

### 4.1 Canvas 重绘合并（`redraw_coalesce`）

曾经在单次运行里做出 `avg` 14.87 → 12.96（−13%）、`MQTOP SpineMesh2D` 归零。后来 12 臂矩阵
用同 md5 / 同 seed / 同缓存重测：三臂（上游 `queue_redraw` / 丢弃式 / 推迟式）差异全部落在
噪声内，推迟式 `avg` 还更差（12.77）。而"Spine 从报表里消失"和后来一次"某些东西不画了"的
回归长得完全一样。**源码里已无该实现，`hsl/redraw_coalesce_mode` 这个键也不存在了**，
旧文档里的 −13% / Spine→0 结论作废。

### 4.2 `GameServiceKit`

`AUTH_FAILED (1010300002)`：`CreateInitParameters` / `SetBundleName` / `SetAppVersion` 全部
`rc=0`，卡在 `Init`，一次成功的采样都没有。日志里出现 `GAMEPERF` 只代表"又试了一次并失败"。

### 4.3 CPU 调度：绑核 / uclamp / QoS

| 尝试 | 结果 |
|---|---|
| `sched_setaffinity`（`hsl_pin_big`，绑 c0–c3 或 c4–7） | `avg` 15.28 → 15.16、`sched` 0.42 → 0.39，噪声内。鸿蒙的 QoS 调度器会惩罚硬绑核（越界可能收缩 cpuset） |
| `hsl/uclamp_min=1024`（`sched_setattr`） | `avg` 4.0 ms 差、落核分布不变 |
| `hsl/qos_main=true`（`OH_QoS_SetThreadQoS`，官方建议的替代） | 第一次"卡死"查出来是**我们自己的死锁**（`frame_begin()` 已持 `HSLPerf` 互斥量，QoS 分支里又进去）。修好死锁后不再卡死，但**无可见收益** |

落核采样显示主线程本来就在大核（`c4–13`），这一维度没有余量。

### 4.4 `.NET 9` 运行时开关

`DOTNET_gcConcurrent=1`（一次 `SIGSEGV`，`HSL_GameThread`，`libcoreclr.so+0x627c1c`，且无收益）、
`DOTNET_TC_QuickJitForLoops=0`、`DOTNET_TieredCompilation=0`：全部更差。现在的 `DOTNET_*`
只有"让 CoreCLR 能起来"的那一组（见 `modding.md` §5.5），不是性能旋钮。

### 4.5 把管线创建移出渲染线程

收益确实大（冷扫 vfx 总耗时 32254 ms → 5829 ms，最慢单步 1346 → 145 ms），但**三次尝试
三次崩**：

```
*** FATAL SIGNAL 11 (addr=0xfffffffffffff008) thread=WorkerThread 1/2
pc in libgodot.so + 0x45849ac -> Callable::Callable(Callable const&)
崩溃前最后一行: [psocache] CREATE compute 664.79ms（来自编译线程）
```

两个 WorkerThread 同时死在**无关的** `Callable` 拷贝上（`0 - 0xff8`，典型堆写坏后在别处显形）。
根因：`RenderingDevice::compute_pipeline_create` **不在**那 39 个 `_THREAD_SAFE_METHOD_` 里，
RD 的 RID owner / 依赖记账不是线程安全的。加锁解决不了（RD 的锁是私有的，粒度也不对），
除非给 RD 加一条专门的"管线创建"线程安全入口。**结论：要么改 RD（上游级改动），要么别走。**

### 4.6 turbulence 噪声改写（未入引擎 fork）

turbulence 有 291/1424 个材质在用，而所有 50 条慢管线的 shader 都含 turbulence。换成标量
hash 值噪声（同 lattice/旋转/curl/值域）能到 0.53–0.62 s，但驱动这一项与指令数近似线性、
砍不到毫秒级且会改外观；重命名 `noise/grad/...` 怀疑撞 GLSL 内建名 —— 无变化。
`engine/godot` 的粒子 shader 里保留为**默认关**的实验项（同一个 `particles.glsl` 里的
标量 hash 噪声变体）；它没有进入发布用构建，只作为记录留在这里，由轻量档 opt-in。

### 4.7 其它已否决

| 项 | 结论 |
|---|---|
| `rendering/driver/threads/thread_model=2`（独立渲染线程） | 该端口启动即 `SIGSEGV`（WorkerThread，`libgodot.so+0x48e7f34`），不要开 |
| 磁盘管线缓存 | `user://vulkan/pipelines.*.cache` 头校验通过（`[psocache] accepted`），但 compute 管线仍要 1.1 s、graphics 也有 300 ms 级条目 —— 此驱动对这类管线基本无效；`VK_EXT_pipeline_creation_cache_control` 的 `FAIL_ON_PIPELINE_COMPILE_REQUIRED` 也没实现 |
| 2D canvas ubershader | 4.5.1 里的 ubershader 通道确实 90% 就位（`ubershader_iterations = 1` 把循环关掉），但整个 canvas shader 只有 `use_lighting` 一个特化位，**没有变体可收敛**；对 102 个自定义 `.gdshader` 也无效。不做 |
| 续体泵时间预算（`hsl_pumpbudget`） | `GodotSynchronizationContext` 的无界循环换成 6 ms 预算后，≥250 ms 帧 2 → 0，但 `avg` 12.96 → 13.42、`>50 ms` 1.3% → 1.67%；单条续体本身就有百毫秒级、预算切不开。不保留 |
| Spine 去重 | 在**没有**去重的情况下 `mqflush` 也是 3.88–3.90 ms（它想优化的对象），收益本来就不成立 |
| `sts2.dll` 做 ReadyToRun | 游戏没有 R2R，CPU 侧首次 JIT 只占小头。不做 |
| `hsl_pin_big` / 关 vsync / 关追踪器 | 前两者见 §4.3；追踪器自身开销用 Python 探针的心跳做独立帧源判断，量级小于噪声 |

---

## 5. 剩余热点（想继续做就从这里挑）

1. **首用管线**：只要还在渲染线程同步建管线，某个 VFX/卡牌组合第一次出现就一定卡一次。
   剩下的路只有"预热得更彻底"或 §4.5 的上游改动。
2. **PCK 里那个 34 KB 的手写粒子 shader**（`res://shaders/vfx/particles_floor_collision.gdshader`，
   898 行，内联 4D 梯度噪声）：冷编译 1420 ms 一条，占最近几次会话全部粒子编译时间的
   13–23%；它的 `turbulence_enabled` 全是 false，所以 `disable_turbulence` 开关碰不到它。
   可行方向是在 PCK 里把那 4 KB 噪声块换成 stub（零视觉变化、零引擎改动），但需要一次
   `pck_diet.py` 之后的再打包与实机验证。
3. **`draw` 3.6–5.1 ms、500–900 draw call**：要么降 draw call，要么继续用渲染倍率/粒子档位
   换余量。
4. **`scriptframe`（C# 续体泵）**：`PreloadManager` 的单个 `MoveNext` 就有 174/228/313 ms，
   属加载类卡顿（产品上暂不处理）；`AutoSlay.*` 的慢续体是**测试机器人自身**的开销，评估
   玩家体感时要排除。

---

## 6. 工具

| 工具 | 用途 | 开关 |
|---|---|---|
| `scripts/hsl_perf_trace.py` | 引擎侧追踪器：帧分段、canvas PSO 身份、同步加载、纹理上传、`#SHADERDEF`、`PROPSET/INSTANTIATE/PSC_*/PARTCOMPILE`、`MQTOP`、`DIST`、`PTOP` | 存在 `user://hsl_perf.on` 才启用（内容=阈值 ms，默认 24），输出 `user://hsl_perf.log`；`--revert` 从 pristine 还原 |
| `scripts/hsl_device_test.py` | 一键真机 A/B（见 `measurement.md`） | `--label/--seed/--seconds/--override/--dotnet-env/--cold` |
| `scripts/perf_report.py <log>` | 每个窗口的分位数与汇总 | — |
| `scripts/perf_tail.py <log> --percentile 1` | 最慢 1% 帧的逐帧归因（`dt / cpu / work / wait=`） | **判据以它为准** |
| `scripts/perf_hitches.py` | 长帧/卡顿清单 | — |
| `scripts/extract_warmup_plan.py` | 从日志与 PCK 生成预热清单 | — |
| `engine/godot`（`drivers/vulkan/rendering_device_driver_vulkan.cpp`） | `VkPipelineCache` 接受/拒绝原因 + 每条管线真实创建耗时（`[psocache]`） | `HSL_PSO_PROBE=1` 才做 FAIL_ON 探测；`CREATE >=5ms` 一直打印 |
| `mods/hsl-perf-probe/` | C# 探针：帧间隔/GC/alloc/pause + Harmony 计时 + 一次性 VFX 实例化基准（`BENCH`） | `HSL_PERF_PROBE=0` 关闭；输出 `user://hsl_perf_probe.log` |
| `mods/hsl-autoslay/` | 自动对局机器人（受控 A/B 的载荷发生器） | 存在 `user://hsl_autoslay.on` 才启用，内容即 seed（空 = 随机） |

> `ScriptManagerBridge.FrameCallback` 是 native 通过 `[UnmanagedCallersOnly]` 指针直接调的，
> Harmony patch 它会让运行时 `SIGABRT`。要测 C# 续体耗时只能用引擎侧的 `scriptframe` 分段。
