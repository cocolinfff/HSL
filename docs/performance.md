# 性能：动画掉帧攻坚记录

本文只记录**结论和可复现的操作**。历史探索过程（失败的尝试、被回滚的方案）写在每节末尾的
"已否决"里，代码里对应位置也有注释，避免以后重复踩。

设备基线：MateBook Pro S / Maleoon 935 / HarmonyOS PC / 60 fps 锁帧 /
游戏包 `sts2-diet`（ASTC 1.09 GB）/ CoreCLR 频道。

---

## 1. 掉帧的三层结构

用引擎侧追踪器（`scripts/hsl_perf_trace.py`）把帧拆成
`process / draw / sync / vsyncwait / events(ArkUI) / extframe(GDExtension) / scriptframe(C# 续体) / audio`，
得到的三类问题：

| 类别 | 量级 | 归属 |
|---|---|---|
| 首次出现 VFX 的实例化 | **1.1–3.1 s** → 现在 **30–100 ms** | `GPUParticles2D.process_material` → 粒子 compute 管线 |
| 首次绘制新着色器/顶点格式 | 30–140 ms | canvas `PipelineKey`（`vkCreateGraphicsPipelines`） |
| 稳态丢 vsync | 33.3 / 50.0 ms 整齐间隔 | 帧预算已贴着 16.7 ms |

稳态预算（暖缓存、战斗内）：`vsyncwait 5–8 ms + draw 6–8 ms + process 2–5 ms`。
所以"某些动画掉帧"的观感 = 上面第一/二类的一次性卡顿 + 稳态余量不足。

---

## 2. 已修：粒子 compute 管线（1.1 s → 2–5 ms）

**根因**：`servers/rendering/renderer_rd/shaders/particles.glsl` 无条件包含整套 3D 吸引子
（Sphere/Box/VectorField + `sampler3D`）和整套碰撞体（2D SDF / 3D Box/SDF/HeightField）代码，
两段都是运行期边界循环（`for (uint i = 0; i < FRAME.attractor_count; i++)`），没有 `#ifdef`。
`ParticlesShaderData::set_code()` 末尾同步调用 `compute_pipeline_create`，于是**每个不同的
`ParticleProcessMaterial` 首次出现**都要在出牌那一帧付 1.1–1.45 s。

**证据**（`[psocache] CREATE compute`，同设备同包）：

```
修前: 1093.48 / 1102.27 / 1112.58 / 1138.11 / 1196.68 ms
修后:    2.5 /    2.9 /    3.4 /    4.9 /    5.0 ms
```

**修法**：`engine/patches/particles_attractor_trim.py`
- `particles.glsl` 两段加 `#ifndef HSL_NO_ATTRACTORS/HSL_NO_COLLIDERS`；
- `ParticlesStorage` 构造时把这两个 define 加进粒子 ShaderRD 的 defines，
  由项目设置 `rendering/particles/enable_3d_attractors_colliders`（默认 false）控制。

**依据**（离线扫描整份 PCK）：

```
ParticleProcessMaterial 块 1424 个：collision_* = 0，attractor = 0
GPUParticlesAttractor* 节点 = 0，GPUParticlesCollision* 节点 = 0
```

**必须做在 ShaderRD 层**：按材质加 define 时，自定义 `.gdshader` 粒子材质拿不到，
实测仍是 `PSC_PIPE ... FULL` + 1.1 s。

**已否决**
- 只裁吸引子、保留碰撞体：仍 1.1 s（两段都占大头）。
- 按 `attractor_interaction_enabled` 门控：该字段构造函数里默认 **true**，
  导致所有材质都不裁（日志里 12 条全 FULL）。
- 异步创建 + 管线未就绪时跳过：会把 WorkerThreadPool 占满（加载变慢），
  且绘制仍读旧实例缓冲（残影）。要做必须单开一条线程并同时跳过绘制。

---

## 3. 已修：启动器设置不生效

| 设置 | 原来为什么无效 | 现在 |
|---|---|---|
| 渲染倍率 | 启动器根本没把 `renderScale` 传给运行时 | 写入 `override.cfg` 的 `[display] window/stretch/render_scale`，引擎已有 `Window.render_scale` 补丁（视口按比例分配、合成器放大） |
| 全屏/窗口化/无边框/分辨率 | ① `runtime-host` 的 ability 只声明 `supportWindowMode:["fullscreen"]`，所有窗口 API 静默无效；② 游戏启动后又用 `settings.save` 的 `fullscreen/window_size` 改回去 | ① 声明 `["fullscreen","split","floating"]`；② 启动前用文本补丁改 `settings.save`（不 JSON 往返，否则游戏会改名 `*.UNR.corrupt`） |

---

## 4. 已加：启动器两个画质/节奏开关

`InstanceMeta.particleDensity`（完整/轻量/关闭，默认轻量）→
`user://hsl_particles.cfg` + autoload `HslParticles="*user://hsl_particles.gd"`：
- 完整 `amount_ratio=1.0`；轻量 `0.35`；关闭 `0` + `emitting=false` + `visible=false`。
- **不改节点类型**（换 `CPUParticles2D` 会让游戏/mod 的 `GetNode<GpuParticles2D>()` 抛异常）。
- 每 120 帧重新扫一遍，因为游戏会自己重新打开 `emitting/visible`。

`InstanceMeta.fastMode`（正常/快速/瞬间，默认正常）→ 文本补丁 `prefs.save` 的
`"fast_mode"`（游戏自带 `FastModeType { None, Normal, Fast, Instant }`）。
这是"原版加速模式"，由游戏自己决定加速什么，不碰 gameplay 逻辑。

---

## 5. 已验证但未采用

- **磁盘管线缓存**：`user://vulkan/pipelines.*.cache` 头校验通过（`[psocache] accepted`），
  但 compute 管线仍要 1.1 s，graphics 也有 300 ms 级条目 → 该驱动的 `VkPipelineCache`
  对这类管线基本无效。`VK_EXT_pipeline_creation_cache_control` 的
  `FAIL_ON_PIPELINE_COMPILE_REQUIRED` 驱动未实现（探测调用秒返回）。
- **canvas 异步管线**：能让 30–140 ms 不落在帧里，但需要一个"空管线时跳过绘制"的全局保护；
  只给 4 个绘制点加保护不够，仍有路径在管线为空时绑 push constant → `SIGSEGV @ command_bind_push_constants`。
  两次闪退后回滚。要做的话先把所有 `draw_list_*` 在 RD 层做空管线保护。
- **`rendering/driver/threads/thread_model=2`（独立渲染线程）**：此端口启动即
  `SIGSEGV`（WorkerThread，`libgodot.so+0x48e7f34`），不要开。
- **着色器缓存**：跨进程确实命中（同一批 VFX：冷缓存 200–370 ms → 热缓存 30–100 ms）。
  改着色器代码会失效并自动重编（符合预期），所以每次改粒子 shader 后第一次启动会慢一次。

---

## 6. 工具

| 工具 | 用途 | 开关 |
|---|---|---|
| `scripts/hsl_perf_trace.py` | 引擎侧追踪器：帧分段、canvas PSO 身份、同步加载、纹理上传、`#SHADERDEF`、`PROPSET/INSTANTIATE/PSC_*/PARTCOMPILE` | 存在 `user://hsl_perf.on` 才启用（内容=阈值 ms，默认 24），输出 `user://hsl_perf.log`；`--revert` 从 pristine 还原 |
| `engine/patches/pso_cache_probe.py` | 打印 VkPipelineCache 接受/拒绝原因 + 每条管线真实创建耗时（`[psocache]`） | `HSL_PSO_PROBE=1` 才做 FAIL_ON 探测；`CREATE >=5ms` 一直打印 |
| `mods/hsl-perf-probe/` | C# 探针：帧间隔/GC/alloc/pause + Harmony 计时 + 一次性 VFX 实例化基准（`BENCH`） | `HSL_PERF_PROBE=0` 关闭；输出 `user://hsl_perf_probe.log` |

> 注意：`ScriptManagerBridge.FrameCallback` 是 native 通过 `[UnmanagedCallersOnly]` 指针直接调的，
> Harmony patch 它会让运行时 `SIGABRT`。要测 C# 续体耗时只能用引擎侧 `scriptframe` 分段。

---

## 7. 待办

1. canvas PSO（30–140 ms）：要么在 RD 层做空管线保护后重开异步，要么把"游戏运行期新建的
   `CanvasItemMaterial`"数量压下去（每个新材质版本 = 一套新管线）。
2. 稳态 33 ms 丢帧：`draw 6–8 ms` 偏高（500–900 draw call），可考虑降 draw call 或继续用
   渲染倍率/粒子档位换余量。
3. `HslWarmup` 的定位需要重定：粒子 trim 之后它的收益变小，而它自己的
   `load_threaded_get` 落地（`scriptframe` 曾有 1.7 s）仍是隐患。

---

## 8. 已否决：粒子管线移出渲染线程（收益很大，但会崩）

对着"帧内 0.5–1.1 s"最直接的办法是把 `compute_pipeline_create` 挪到别的线程。实测收益：

```
                      同步编译      专用线程
冷扫 vfx 总耗时        32254.3 ms   5829.3 ms
> 100 ms 的步数            79           7
最慢单步               1346.1 ms     144.5 ms
整场 dt > 250 ms 的帧      50           7
```

**但第三次尝试依然崩，而且这次坐实了根因**：

```
*** FATAL SIGNAL 11 (addr=0xfffffffffffff008)  thread=WorkerThread 1 / 2
pc in libgodot.so + 0x45849ac  ->  Callable::Callable(Callable const&)
崩溃前最后一行: [psocache] CREATE compute 664.79ms   （来自编译线程）
```

两个 WorkerThread 同时死在**无关的** `Callable` 拷贝，地址是 `0 - 0xff8` —— 典型的堆被写坏、
在别处显形。原因是 `RenderingDevice::compute_pipeline_create` **不在**那 39 个
`_THREAD_SAFE_METHOD_` 里，RD 的 RID owner / 依赖记账不是线程安全的；在工作线程上调它会破坏
RD 内部结构，之后再随机崩在别处。这不是加锁能解决的（RD 的锁是私有的、粒度也不对），
除非给 RD 加一条专门的"管线创建"线程安全入口。

已回滚，代码里保留注释说明原因。**结论：这条路要么改 RD（上游级改动），要么别走。**

## 8.1 仍然可用的相关结论

- 轻量档的 `cheap_turbulence_noise` 把单条编译从 1.09 s 降到 0.53–0.62 s（见第 9 节），
  这是目前唯一能减轻这类卡顿又不动 RD 的手段。
- 一次完整冷扫（319 个 VFX）在关掉 async 后仍有 32 s 花在编译上，也就是说：
  **只要还在渲染线程同步建管线，首次使用某个 VFX 就一定会各卡一次**，只能靠"提前用掉"
  （加载期预热 / 出牌前预热）来规避，而不是靠线程。

## 9. 已测但不采用：把 turbulence 噪声写小

turbulence 有 291/1424 个材质在用（strength 5–20），而**所有 50 条慢管线的 shader 都含
turbulence，不含的一条都不慢**。它生成的是 4D 梯度噪声，`curl_3d` 调用 18 次，等于每份
shader 内联 ~288 次梯度求值。

- 重命名 `noise/grad/...` → `hsl_*`（怀疑撞 GLSL 内建名）：**无变化**，仍 1085–1137 ms。
- 换成标量 hash 值噪声（同 lattice/旋转/curl/值域，指令数约 1/2）：**1.09 s → 0.53–0.62 s**。
  驱动这一项与指令数近似线性，斜率却很差，砍到毫秒级不可能，还要改外观。

所以保留原外观，把变体放在 `rendering/particles/cheap_turbulence_noise`（默认 false，轻量档由启动器
写入 true）。脚本：`engine/patches/cheap_turbulence_noise.py`。
