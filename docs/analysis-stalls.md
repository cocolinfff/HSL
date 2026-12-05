# 0.3–2.5 s 主线程停顿：成因定位

数据来源：`build/x/perfX.log`（31815 行，引擎侧，阈值 20 ms）+ `build/x/probeX.log`
（891 行，C# 探针）。同一会话（2026-12-04T13:07Z 起，~5 分钟）。下面所有引用都是行号或帧号。

---

## 0. 一页结论

**先说一个方法论错误，它是"停顿归不到任何分段"的真正原因：**

> `SPIKE f=N` 这一行里，`dt` 是**第 N-1 帧**的时长，而 `work / proc / phys / sync / draw /
> pso / tex / ld` 全部是**第 N 帧**的。
> 因为 `ticks`（`main/main.cpp:5145`）在 `frame_begin()`（5143）之后才读，
> `dt = ticks(N) - ticks(N-1)` 覆盖的是**上一帧的整段生命周期**（含它的
> `scriptframe/extframe/audioupdate` 尾巴和帧间空隙），而 `work` 只是本帧函数体。

之前每一轮分析都是拿 `dt` 去比**同一行**的 `work/draw`，于是永远得出"96% 的 dt 不在任何分段里"。
按"dt 属于上一帧"重算后，**大约 2/3 的秒级停顿立刻有了主人**（交叉验证：f=7547
`work=268.1` → f=7548 `dt=274.9`；f=389 `dt=2450.2` ← 第 388 帧 `§draw 1175.27`
+ 探针 `mon_proc_ms=2393.33`，2450 ≈ 2393+7+16+33）。

**结论（按量级排序）**

| # | 成因 | 证据强度 |
|---|---|---|
| 1 | **新的 `ParticleProcessMaterial` → `RD::compute_pipeline_create` 落到驱动的慢路径，1108–1426 ms**。占本会话所有 ≥1 s 停顿的绝大多数（f=243 / 2533 / 2593 / 4531 / 7903 / 9477）。 | **强**（引擎 + C# 双侧同帧印证） |
| 2 | **`RenderingServer::draw()` 内 ~1.0 s 无主**（第 388 帧 `draw=1175.27 ms`，其中 canvas PSO 只占 132 ms、纹理 ~10 ms）。该区间里只有 `screen_prepare_for_drawing`（上一帧 present + `vkAcquireNextImageKHR(UINT64_MAX)` + 可能的 swapchain 重建）和 `end_frame`（`vkQueuePresentKHR` + `_stall_for_frame`）。**present/acquire 是这一段的唯一嫌疑**。 | **中**（金额确定，身份待一次埋点） |
| 3 | **`scriptframe` = C# 续体泵**：679 ms / 868 ms 两例（第 7505、7531 帧）。`GDScriptLanguage::frame()` 在 release 是空函数，所以 `scriptframe` **等于** `ScriptManagerBridge_FrameCallback`，即 `await` 续体在跑。 | **强**（值确定），成因中 |
| 4 | 100–700 ms 那一类（20 例）：只有 `vsyncwait 40–140 ms` + `draw 10–80 ms`，剩下的 200–400 ms 空白。像"丢 vsync + 一次没埋点的长帧"。 | **弱**（需要 1 次埋点） |
| 5 | GC / managed pause | **已排除**：`pause_frame_ms=0`、`gc2` 全程不变（除 f=388 的 `13.3 ms`，与 2450 ms 无关） |

**"先 133 ms 再 2450 ms"是什么**：不是 A 导致 B，是**同一段预热的最后三帧**——第 383/387 帧在
建新管线（`*PARTCOMPILE 37.7/38.5 ms` + `*PSC_PIPE 3.6/6.8 ms` + canvas `+PSO`），
把它们压到每帧 100–150 ms；最后一帧（388）干真正的活：`draw 1175 ms` + `INSTANTIATE main_menu
179.7 / main_menu_bg 166.0` + 节点数 116 → 1866。中间那段 `16.6 ms` 的间隔是正常帧。

---

## 1. 停顿清单（dt ≥ 250 ms，全部 26 例）

`dt` = 第 `f-1` 帧的时长；"阻塞点"列是**第 `f-1` 帧**里能查到的分段。

| f | dt (ms) | 第 f-1 帧里的分段 | 阻塞点 |
|---|---|---|---|
| 243 | 1317.0 | `*INSTANTIATE vfx_big_slash_impact 1223.5`（含 `*PSC_PIPE 1118.5`） | 粒子 compute 管线（perfX:592） |
| 389 | 2450.2 | `§draw 1175.27` + `INSTANTIATE=346` + `§vsyncwait 14` + `mon_proc 2393` | **draw 内 ~1.0 s 无主**（perfX:1313） |
| 1005 | 400.5 | `§draw 13` + `§vsyncwait 12` + `vantom_boss_background 35.9` | 无主 ~330 ms |
| 2441 | 584.5 | `§vsyncwait 141` + `§draw 76` | 无主 ~360 ms |
| 2533 | 1750.6 | `*PPUPDATE 1114.5`（perfX:7934） | 粒子 compute 管线 |
| 2593 | 1450.8 | `*PPUPDATE 1426.0`（perfX:8108） | 粒子 compute 管线 |
| 2911 | 433.2 | `§draw 162` + `§vsyncwait 33` + `PUPDATE 256.6` | 混合 |
| 4531 | 2457.9 | `§events 2441.59`（内含 `PSC_PIPE 1150.4 + 1129.3`） | 输入 flush 里实例化 timeline_screen → 2 条粒子管线（perfX:11226/11234/11240） |
| 5235 | 309.7 | `§draw 294.07` | draw（present/SSAO 侧，待证） |
| 639 / 731 / 845 / 925 / 1269 | 251–268 | `§vsyncwait 34–97` + `§draw 7–64` | 无主 ~180–200 ms |
| 7128 | 285.0 | `§draw 203.57` | draw |
| 7506 | 696.4 | `§scriptframe 679.06` | **C# 续体泵**（perfX:16372） |
| 7532 | 875.4 | `§scriptframe 868.24` | **C# 续体泵**（perfX:16416） |
| 7903 | 1898.7 | `*INSTANTIATE=1887`（`PUPDATE 207.1 + 1229.4 + 221.2`） | 粒子 compute 管线（perfX:17168） |
| 9477 | 1391.6 | `*INSTANTIATE vfx_debuff_applied 1213.0` + `§draw 107.78` + `+PSO 91.27` | **出牌**：粒子管线 1141.2（perfX:20630） |
| 2563 / 2597 / 2601 / 7547 / 7548 / 8074 | 265–394 | 除 `vsyncwait/draw` 个位数外**什么都没有** | 完全无主（含 present/OS 抢占/C# 侧） |

---

## 2. present / 缓冲区获取：能不能是它？

**能，而且它不在 `Main::iteration` 之外——它藏在 `draw` 里面。** 调用链（`D:/py/Hsts1/build/engine-src`）：

```
HSL_GameThread                                   platform/openharmony/bridge_openharmony.cpp:82-101
  sem_wait(vsync_sem)                        ←   :91   [§vsyncwait]
  godot_step()                               ←   :99 / :129-208
    OS_OpenHarmony::main_loop_iterate()      ←   platform/openharmony/os_openharmory.cpp:411-421
      DisplayServerOpenHarmony::process_events() → Input::flush_buffered_events()
                                             ←   platform/openharmony/display_server_openharmony.cpp:650-652  [§events]
      Main::iteration()                      ←   main/main.cpp:5140
        RenderingServer::sync()              ←   :5281                                        [§sync]
        RenderingServer::draw(wants_present) ←   :5297                                        [§draw]
          RenderingServerDefault::draw → compositor
            RendererCompositorRD::draw()     ←   servers/rendering/renderer_rd/renderer_compositor_rd.cpp:40
              RD::screen_prepare_for_drawing ← servers/rendering/rendering_device.cpp:4267
                command_queue_execute_and_present(prev swapchain)   ← :4284   → vkQueuePresentKHR
                swap_chain_acquire_framebuffer → AcquireNextImageKHR(UINT64_MAX)  ← :4289
                    drivers/vulkan/rendering_device_driver_vulkan.cpp:3431   ← 无限超时，会阻塞
                (resize_required) _flush_and_stall_for_all_frames + swap_chain_resize  ← :4290-4299
            …canvas / PSO / draw_list…
            RendererCompositorRD::end_frame(p_present)              ← renderer_compositor_rd.cpp:121-122
              RD::swap_buffers()        ← servers/rendering/rendering_device.cpp:6291
                _execute_frame(true)    ← :6295 / :6549  → vkQueuePresentKHR
                    drivers/vulkan/rendering_device_driver_vulkan.cpp:2802 / 2805
                _begin_frame(true)      ← :6300 / :6426
                    _stall_for_frame()  ← :6428  ← GPU fence，GPU 落后就等
        HSLPerf::section("draw", …)     ←   main/main.cpp:5302-5304
```

补充两条硬事实：

1. **引擎从不直接调 OHOS 的 `OH_NativeWindow_NativeWindowRequestBuffer / FlushBuffer /
   CancelBuffer`**（全仓 grep 只在 `platform/openharmony/template/entry/src/main/cpp/napi_init.cpp:97`
   有 `OH_NativeWindow_CreateNativeWindowFromSurfaceId`，`:137` 有 `DestroyNativeWindow`）。
   缓冲区的请求/上交只发生在 **Vulkan WSI 内部**，入口就是 `vkAcquireNextImageKHR` /
   `vkQueuePresentKHR`——两者都在 `draw` 段内。
2. surface 走的是 `vkCreateSurfaceOHOS`（`platform/openharmony/rendering_context_driver_vulkan_openharmony.cpp:44-56`），
   所以 WSI 用的就是 OHOS 原生的 buffer 队列。

**因此**：present/acquire 若阻塞 1 s，会原封不动地记账到 `draw`. 而第 388 帧正是
**`draw = 1175.27 ms`，里面只查到 132 ms canvas PSO + ~10 ms 纹理**（perfX:1294-1313）。
这就是 present/acquire/fence 的窗口。**我没有直接证据证明是它**（没有子段），
但它是那段代码里**唯一**能吃掉 1 s 又不在现有埋点里的东西。

---

## 3. `scriptframe` 是什么

`main/main.cpp:5325-5332` 的 `for (ScriptServer::get_language(i)->frame())` 包起来的段。
- `modules/gdscript/gdscript.cpp:2716` `GDScriptLanguage::frame()` 在 release 下**是空函数**；
- `modules/mono/csharp_script.cpp:537-541` `CSharpLanguage::frame()` →
  `ScriptManagerBridge_FrameCallback()`。

所以 `scriptframe` = **托管侧 `await` 续体/SynchronizationContext 的每帧泵**。679 / 868 ms
意味着"这一帧 C# 续体里跑了 679 / 868 ms 的游戏逻辑"——不是 GC（`pause=0`，`gc2` 不变），
是纯粹的托管代码耗时（`AwaitProcessFrame` / `OwnedTween` / `AssetLoadingSession.FinalizeLoading`
之类都在这条链上，见 `build/x/animation-hotpaths.md`）。

---

## 4. 1118.5 ms 那条 compute 管线：身份方案

**先纠正一个前提**：`engine-src` 里的埋点**已经**比设备上跑的新。设备日志是
`*PSC_PIPE 1118.5 FULL`（只有耗时 + 一个常量 tag），而
`servers/rendering/renderer_rd/storage_rd/particles_storage.cpp:1806-1826` 现在打的字段是

```
PSC_PIPE <ms> <sha16> len=<code 长度> ubo=<uniform_total_size> tex=<texture_uniforms.size()> ver=<version id>
```
并且 `_hsl_ms > 200` 时把整份 GLSL 写成
`user://hsl_slow_particle_<ms>_<sha>.glsl`（`:1822-1829`）。

**所以身份方案的"最小改动"其实是"重新部署一次"**，剩下要补的只有三样：

1. `gen_code.defines`（逐条拼成 `defs=USERDATA1,USERDATA2,COLLIDED,...`）——
   这是 397 条快 / 7 条慢的**最可能分界**（见下）。
2. `gen_code.uniform_offsets` 的长度 + `ubo_size`，用来判断 **VkPipelineLayout 是否变了**
   （pipeline cache key 里含 layout；layout 变了驱动就要重编）。
3. `gpu_particles_2d.cpp:161` 那行 `*PROPSET GPUParticles2D.process_material` 里补
   **节点路径**（`get_path()`）和来源场景路径 —— 这样一条 1.1 s 事件自带"谁触发的"。

**统计（本会话 408 条 `PSC_PIPE`，用设备日志现有的 `*PSC_VALID` 做代理指标）**：

| `PSC_VALID`（= 等 glslang 编译组的时间） | 条数 | 管线耗时 min / 中位 / max |
|---|---|---|
| `= 0`（版本已编译好） | 397 | 0.4 / **2.1** / 1118.5 |
| `0 < v ≤ 50` | 2 | 1141.2 / 1150.4 / 1150.4 |
| `> 50` | 9 | 116.7 / 151.8 / 1207.3 |

慢的 7 条：`1118.5(valid 0)`、`1108.4(0)`、`1207.3(166.7)`、`1150.4(22.2)`、`1129.3(85.2)`、
`1153.6(70.1)`、`1141.2(35.0)`。

**可证伪的假设**：1.1 s 不是"代码里的吸引子/碰撞体循环"本身密，而是**换了一套
`VkPipelineLayout`**（材质间 UBO 大小/纹理数不同 → 不同的 descriptor/pipeline layout →
驱动内部 cache 全部 miss，从头 JIT）。397 条快的是同一套 layout（`ubo=`/`tex=` 相同）。
验证方式就是上面第 2 条：把 `ubo=` `tex=` 和慢/快一一对上。
若假设成立，低成本缓解是让粒子 UBO 大小与纹理绑定数在所有材质间统一（padding）。**中等置信**。

顺带：整份 PCK 里只有 **1 条自定义 `shader_type particles`**（一个 floor-collision 的
手写粒子着色器，注释在解释它为什么只做 2D box 顶面碰撞），所以"自定义 .gdshader 材质
绕过 trim"最多只能解释 1 条慢管线，不足以解释 7 条。

---

## 5. 「愚蠢射击」= `FOOLISH_SHOT`

**能确认，链条闭合到具体 VFX 场景。**

- 本地化（PCK 内 `"FOOLISH_SHOT.title": "愚蠢射击"`）→ 卡 id `FOOLISH_SHOT`。
- `MegaCrit.Sts2.Core.Models.Cards.FoolishShot`（`sts2.dll`，`<OnPlay>d__9` 说明 `OnPlay` 是 async）：
  ```csharp
  AttackCommand attackCommand = DamageCmd.Attack(...).FromArrow().FromCard(this, cardPlay)
      .WithAttackerAnim(Fool.GetShootBowAnimIfApplicable(...), ...)
      .WithAttackerFx(null, "event:/sfx/characters/fool/fool_shot")
      .Targeting(cardPlay.Target)
      .WithHitFx("vfx/vfx_attack_slash");
  await ArrowCmd.ShootArrowAtTarget(cardPlay.Target, base.Owner, attackCommand, choiceContext);
  ```
- `ArrowCmd.ImpaleTarget`（`ArrowCmd` 反编译 `:125-145`）在 `AfterAttackerAnim` 里建
  **`NImpaledArrowVfx.Create(target, arrowSlot)`**，然后
  `await PowerCmd.Apply(context, ImpaledPower, target, 1, …)`。
- `NPowerAppliedDebuffVfx`（`MegaCrit.Sts2.Core.Nodes.Vfx.Ui`）：
  ```csharp
  public static readonly string scenePath = SceneHelper.GetScenePath("vfx/ui/vfx_debuff_applied");
  [Export] private Array<GpuParticles2D> _particles;
  PreloadManager.Cache.GetScene(scenePath).Instantiate<NPowerAppliedDebuffVfx>(...)   // Create()
  particle.Restart()   // PlaySequence()
  ```
  即：**加 debuff（`ImpaledPower`）→ 实例化 `res://scenes/vfx/ui/vfx_debuff_applied.tscn`
  → 里面是一串 `GPUParticles2D` → 首次赋 `process_material` → 1.14 s compute 管线。**

**这条就写在日志里**（第 9476 帧，紧跟在 `+LOAD res://src/Core/Nodes/Combat/NMouseCardPlay.cs`
之后，perfX:20625-20632）：

```
+LOAD res://src/Core/Nodes/Combat/NMouseCardPlay.cs 1.35ms
§events 9.17ms
*PARTCOMPILE 13.5 · +SHADER wait 1 variants 34.25ms · *PSC_VALID 35.0
*PSC_PIPE 1141.2 FULL · *PPUPDATE 1191.0 · *GPSETMAT 1191.0
*PROPSET GPUParticles2D.process_material 1191.0ms
*INSTANTIATE res://scenes/vfx/ui/vfx_debuff_applied.tscn 1213.0ms
+PSO hash=1632729391 ver=72 var=4 vtx=4 prim=5 … 91.27ms
§draw 107.78ms
```
→ 下一帧 `dt=1391.6`（探针 f=9476 `dt_ms=1392.4`，`methods=VfxCmd.PlayVfx`）。

用户看到"约 0.5 s"而日志是 1.39 s，差异可能来自这次会话里该材质已被别的法术预热过
（同会话另有 180 次 `PSC_PIPE` 只有 0.5–7 ms），换个 VFX 变体就是 `vfx_attack_slash`
/ `NImpaledArrowVfx` 的首次实例化。**不确定的部分**：`vfx_attack_slash` 与
`NImpaledArrowVfx` 的 `.tscn` 是否也带 `GPUParticles2D`，我没有把 PCK 里的 `.tscn` 展开核对。

---

## 6. 下一步（3 条，都是一次运行能证实/推翻的）

1. **把 `draw` 拆成四段**（一处改动，`engine-src`）：
   `compositor_prepare`（`renderer_compositor_rd.cpp:40` 那行 = present 上一帧 + acquire）、
   `canvas`（PSO + draw_list）、`present`（`end_frame` → `RD::swap_buffers`）、
   `fence`（`_stall_for_frame`）。
   判据：第 388 帧复现时，1175 ms 落在 `compositor_prepare` 还是 `present`。
   —— 这是唯一能把"present 假设"钉死或否掉的埋点，且不改任何行为。
2. **重新部署现有的粒子身份日志**（`particles_storage.cpp:1806-1829` 已经在
   `engine-src` 里，设备上是旧版），并补 `defs=` / `ubo_offsets` / 节点路径。
   判据：下一次 1.1 s 那一行自带 sha 与 define 集；与一条 2 ms 的行 diff 即得差异。
   若 `ubo=`/`tex=` 也一致 ⇒ 推翻"layout 变了"，转查 spec constants / 驱动 cache 淘汰。
3. **把 `vfx/ui/vfx_debuff_applied.tscn`、`vfx_big_slash_impact.tscn`、
   `vfx_attack_slash.tscn` 加进 `HslWarmup` Part B 的场景清单**（纯数据，不动引擎）。
   判据：出牌那一帧的 `*PROPSET … process_material` 从 1191 ms 降到 <20 ms；
   代价是加载屏多几百毫秒。

**顺带修掉的坑**：`scripts/hsl_perf_trace.py` 的 `frame_begin()` 应该在
`const uint64_t ticks = …` **之后**调用，或者干脆把 `dt` 改成 `frame_time` 的兄弟变量，
否则每一份日志都会继续误导下一个人（见 §0）。

---

## 7. 证据索引

| 事实 | 位置 |
|---|---|
| `dt = ticks - last_ticks`，`ticks` 在 `frame_begin()` 之后 | `main/main.cpp:5143-5150, 5172` |
| `draw` 段包住 `RenderingServer::draw()` | `main/main.cpp:5289-5304` |
| `scriptframe` 段 | `main/main.cpp:5325-5332` |
| `events` 段 = `Input::flush_buffered_events()` | `os_openharmory.cpp:411-421` + `display_server_openharmony.cpp:650-652` |
| `vsyncwait` 段 = `sem_wait` | `bridge_openharmony.cpp:88-95` |
| acquire 无限超时 | `rendering_device_driver_vulkan.cpp:3431` |
| present | `rendering_device_driver_vulkan.cpp:2802, 2805` |
| fence 等待 | `rendering_device.cpp:6428` |
| 粒子管线 + 现有身份字段 | `particles_storage.cpp:1740-1830` |
| 探针字段 | `mods/hsl-perf-probe/HslPerfProbeMain.cs:355-381` |
| 2450 ms 那帧的 `draw=1175.27` | `perfX.log:1313` |
| 2450 ms 那帧的探针 `mon_proc=2393.33` | `probeX.log:81` |
| 粒子慢管线 1118.5 / 1150.4+1129.3 / 1153.6 / 1141.2 | `perfX.log:592, 11226+11234, 17167, 20630` |
| `§events 2441.59`（timeline_screen） | `perfX.log:11240` |
| `§scriptframe 679.06 / 868.24` | `perfX.log:16372, 16416` |
