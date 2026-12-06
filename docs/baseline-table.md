# 基线数据表（in-run，60 秒窗口）

数据来源：`scripts/hsl_device_test.py`（每条 = 一次**点击启动 → 进对局 → 跳过 120 帧 → 60 秒窗口 → 优雅退出**的完整运行）。
判定口径见 `docs/measurement.md`。

## 环境（固定不变）

| 项 | 值 |
|---|---|
| 设备 | MateBook Pro S / Maleoon 935 / HarmonyOS PC |
| 引擎 | **不在这里写死 md5**。以 `build/test-runs/<label>.json` 的 `engine.lib_md5`（+ `engine.commit` / `engine.dirty` / `engine.src_in_sync`）为准；该值源自最近一次 `build/release/<label>/manifest.json` 的 `engine.engine_md5`，设备可读时用 `md5sum` 复核（`engine.lib_md5_device`，两边不一致则 `engine.lib_md5_match=false`） |
| 运行时 | `com.sts2ohos.hsl.runtime.coreclr`，versionCode 以报告的 `engine.runtime_version_code` 为准（`bm dump` 读设备，读不到回退到 manifest 的 `haps[].versionCode`） |
| 设置 | 全屏 · 快速动画 · 粒子极简 · 渲染倍率 0.50 · 4 个诊断 mod（非默认的那次得在报告 `overrides` 里看得见） |
| 起点 | 热缓存（`userdata/shader_cache` + `vulkan/pipelines*.cache` 已存在并被读取：日志有 `[psocache] accepted`；且 `[HslWarmup] cache warm, skipping shader compilation` 出现在 `stdout.log`，见 `gate.warmup_evidence`） |

> 表里早期的 md5 `dc11bc013f45f4155f7006b11bea38c6`（仓库 `22296c9`）与 versionCode `1000129`
> 是历史值，已经不能用来标识任何一次当前运行——看报告的 `engine` 段。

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

> **已被文末「2026-12-06 收尾」取代**：编译进发货引擎的源码里已无 `redraw_coalesce` 实现，
> 发货行为就是上游 `queue_redraw`。本节仅作历史记录。

> ⚠️ **不要直接引用下面的 −13% 与 `Spine -> 0`。这两条已被后续提交和更严的复测推翻/悬置。**
>
> 这条路径之后又改了两次：
> - `317c544`（defer 版：把重绘**推迟**而不是丢掉）之后出现了“**某些东西不画了**”的回归；
> - `ff51960` 把重绘合并整个 revert 掉，用来隔离那个回归；
> - `e9668be` 只丢掉 defer 尝试，**合并本体保留**——所以现在的行为是“合并”，不是“推迟”。
>
> 由此，上表里 `MQTOP SpineMesh2D:: = 0`（“从报表消失”）**不能被读成收益**：
> 它和后来那个“Spine 不再绘制”的回归长得完全一样。同理，`avg −13%` 也从未在相同
> 引擎 md5 / 相同 seed / 相同缓存状态的条件下重测过；当时的“改前/改后”两次运行并不只差这一个变量
> （违反 `docs/measurement.md` 的“一次只动一个变量”）。
>
> **状态：待重新验证（clean 3 臂）。** 要恢复任何一条结论，需要同 md5、同 seed、同缓存、同 mod 集、
> 同 `override.cfg` 的三次运行（无合并 / 合并 / 合并 + Spine 特例），并以 `perf.dist` 的尾部
> （`dt99` / `cpu99`）和 `perf_tail.py` 的逐帧归因为判据，而不是只看 `avg`。
> 在那之前，下面的表只能算“当时那一次运行的记录”，不算收益证据。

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

---

# 2026-12-06 收尾：12 次受控 A/B + 发货默认值合并验证（`ab-final-combined`）

本节是**收尾记录**，不是新结论的起点：上面所有“待重新验证”的条目到这里给出验收结果。
报告：`build/test-runs/<label>.json`；原始日志 `*.perf.log` / `*.stderr.log`；汇总 `build/test-runs/matrix-summary.json`。

## 本次运行的确切身份（只能用来标识这几次运行）

| 项 | 值 |
|---|---|
| 引擎 `.so` md5（staged/payload） | `99f2f62985b13dd1450904177fdc00fa` |
| 上述 `.so` 经 `llvm-strip --strip-all` 后 md5 | `fe8e12b43834fdbf1e312d1cee64a175` |
| 运行时 HAP | `build/hsl/runtime-app/coreclr/hsl-runtime-coreclr-unsigned-hokit-signed.hap`（md5 `f4cb668411732110ddb26afda147264f`） |
| 运行时 bundle / versionCode | `com.sts2ohos.hsl.runtime.coreclr` / **1000138**（`bm dump` 已复核） |
| 启动器 HAP | `build/hsl/launcher/hsl-shell-unsigned-hokit-signed.hap`（md5 `bd42d0176a5f809daf08344554588ebb`） |
| 启动器 bundle / versionCode | `com.sts2ohos.hsl` / **7000163**（`bm dump` 已复核） |
| 发布清单 | `build/release/20261206-hitch-hunt-final/manifest.json` |
| 引擎仓库 | `D:\py\godot-hsl-ohos` @ `e9668be`（dirty；0 missing / 0 differing / 0 untracked） |

> 打包验收而非口头验收：签名后的运行时 HAP 里 `libs/arm64-v8a/libgodot.so` 的 md5 实测为
> `fe8e12b43834fdbf1e312d1cee64a175`，与对 payload `.so`（`99f2f629…`）跑 `llvm-strip --strip-all`
> 的结果**逐位一致**。所以“HAP 里到底是哪版引擎”这条有明确证据，不依赖版本号推断。

## 12 次受控 A/B 矩阵（`seed=424242`，`gameplay_ok=true`，全部 `passed=true`）

矩阵在**上一版**运行时上跑：md5 `b8f93612250261c4b1965f31e31bd636`、versionCode `1000137`，
同一引擎提交 `e9668be`。变体靠 `--override` / `--dotnet-env` 切换（每行“变量”列即该次唯一的变量）。

| label | 变量 | frames | avg | per_avg | dt50 | dt95 | dt99 | o33 | o50 | cpu | hitch≥250ms |
|---|---|---|---|---|---|---|---|---|---|---|---|
| `ab-armA-upstream` | `redraw_coalesce_mode=0`（上游 `queue_redraw`） | 4800 | 11.70 | 20.91 | 7.55 | 23.20 | 83.95 | 2.9% | 1.81% | 10.68 | 6（max 1148） |
| `ab-armB-drop` | `=1`（丢弃式合并） | 4800 | 12.03 | 20.23 | 8.78 | 23.11 | 79.16 | 2.9% | 1.69% | 11.26 | 3（max 582） |
| `ab-armC-defer` | `=2`（推迟式合并） | 4800 | 12.77 | 20.31 | 9.53 | 23.49 | 79.42 | 3.0% | 1.60% | 11.95 | 3（max 488） |
| `ab-armA-rep2` | armA 重跑（噪声标尺） | 4800 | 11.75 | 19.53 | 9.24 | 22.24 | 60.85 | 2.4% | 1.33% | 10.98 | 2 |
| `ab-vsync60` | `vsync_expected_fps=60` | 4200 | 12.40 | 19.67 | 9.86 | 22.40 | 65.57 | 2.7% | 1.40% | 11.63 | 2 |
| `ab-vsync120` | `vsync_expected_fps=120` | 4800 | 11.03 | 18.16 | 8.59 | 19.16 | 62.39 | 2.0% | 1.27% | 9.81 | 3 |
| `ab-gameperf` | `hsl/game_perf_kit=true` | 4200 | 12.72 | 19.86 | 10.19 | 22.49 | 64.81 | 2.4% | 1.43% | 11.50 | 3 |
| `ab-async-pso-warm` | `canvas_async_pso=true` | 4800 | 10.39 | 19.16 | 8.06 | 19.71 | 48.69 | 1.9% | 1.02% | 9.55 | 5（max 339） |
| `ab-async-pso-cold` | 同上，冷缓存（`--cold`） | 3000 | 11.88 | 20.44 | 8.30 | 23.16 | 86.88 | 3.1% | 1.77% | 11.14 | 2 |
| `ab-dotnet-gcconc` | `DOTNET_gcConcurrent=1` | 4800 | 12.25 | 20.10 | 9.12 | 21.01 | 70.21 | 2.3% | 1.48% | 11.35 | 2 |
| `ab-dotnet-noquickloop` | `DOTNET_TC_QuickJitForLoops=0` | 4800 | 12.08 | 21.14 | 7.69 | 24.25 | 78.41 | 3.2% | 1.94% | 11.13 | 8 |
| `ab-dotnet-notiered` | `DOTNET_TieredCompilation=0` | 4200 | 12.21 | 20.63 | 8.36 | 23.96 | 77.53 | 3.2% | 1.67% | 11.32 | 5 |

读法与噪声：`ab-armA-upstream` 与 `ab-armA-rep2` 是同配置两次运行，`avg` 差 0.05、`dt99` 差 23 ms、
`cpu` 差 0.30 —— **这就是单次运行噪声的量级**。据此：三臂合并 `avg` 11.70/12.03/12.77 全部落在噪声内，
`dt99` 也无一臂稳定胜出；`vsync120`、`async-pso` 是少数在 `dt99`/`cpu` 上同时优于 armA 的变体。
`schema 2` 的报告不落盘 `seed` 字段，`seed=424242` 来自 harness 命令行（与本轮 `ab-final-combined` 相同）。

## 发货默认值合并验证：`ab-final-combined`（**零 `--override`**）

```
py -3 scripts/hsl_device_test.py --label ab-final-combined --seed 424242 --seconds 90
```

90 秒窗口（4800 帧 / 8 个窗口），跑的是**真正发货的默认值**，报告里 `overrides={}`、`dotnet_env={}`：

| 指标 | 值 |
|---|---|
| 闸门 | `passed=true`、`gameplay_ok=true`、`new_crash=false`、`crash_on_quit=false`、`override_ok=true` |
| `avg` | **11.15 ms** |
| `per_avg` / `per99` | **18.67** / 80.39 ms |
| `dt50` / `dt95` / `dt99` / `dtmax` | **8.18** / **19.69** / **76.10** / 1395.0 ms |
| `o33` / `o50` | **2.2%** / **1.4%** |
| `cpu`（`cpu50`/`cpu95`/`cpu99`） | **9.99**（7.33 / 17.25 / 65.33） |
| 分段 | scene 4.94 · mqflush 1.57 · draw 3.60 · present 2.11 · scriptframe 2.10 · vsyncwait 4.02 · tail 7.69 |
| `PTOP` | `pt_nodes` 3.05（max 3.45）· `pt_grp_nodes` 3.04 · `pt_xform` 1.40 |
| 落核 | `c4–11` 78.2% / `c12–13` 21.8%（4800 采样） |
| hitch ≥250 ms | 2（max 688.4 ms） |
| 引擎 md5 / 运行时 versionCode | `99f2f62985b13dd1450904177fdc00fa` / `1000138`（`runtime_version_matches_release=true`） |

关键日志（原文）：

```
[hsl] VSYNC set_expected_fps=120 range=[60,120,120] rc=0
PTOP 2344.1ms 3.91ms/f pt_grp_nodes
PTOP 2316.8ms 3.86ms/f pt_nodes
```

`PTOP` 第 2 列本轮是**真实 `ms/f`**（约 3.9），不再是过去的 `~2000`（那是有单位 bug 的旧格式，已修）。
切核/合并这些开关现在是**编进引擎的默认值**，不需要 `override.cfg`：

- `hsl/vsync_expected_fps` 默认 `120` → `OH_NativeVSync_SetExpectedFrameRateRange({60,120,120})`；
- `hsl/canvas_async_pso` 默认 `true`，且受 `RenderingDevice` 可用性保护（RD 不可用时不启用）；
- `PRINT_PIPELINE_COMPILATION_KEYS` = `0`（不再打管线键日志）；
- `HSL_NO_ATTRACTORS`/`HSL_NO_COLLIDERS`：当
  `rendering/particles/enable_3d_attractors_colliders=false`（默认）时在 ShaderRD 层注入，
  实测 `vkCreateComputePipelines` 1.1–1.4 s → 5–20 ms。

## 明确被否决 / 已回退的项

1. **Canvas 重绘合并：已回退到上游 `queue_redraw`。** 编译产物（`99f2f629…`）的引擎源码里已**没有**
   `redraw_coalesce` 任何实现，`hsl/redraw_coalesce_mode` 这个键本身不存在了；上面矩阵里三臂的差别
   全部落在噪声内，`armC-defer` 的 `avg` 还更差（12.77）。旧文档里“−13% / Spine→0”的结论保持作废，
   不再引用。
2. **`GameServiceKit`：`AUTH_FAILED (1010300002)`。** 12 次矩阵里的 `ab-gameperf` 与收尾运行都只打到
   `[hsl] GAMEPERF Init rc=1010300002`（`CreateInitParameters`/`SetBundleName`/`SetAppVersion` 均 `rc=0`，
   卡在 `Init`），即设备侧授权失败、**没有一次成功的 GameServiceKit 采样**；`ab-gameperf` 的 `avg` 12.72
   也是更差。所以该通道不作为收益项，日志里出现 `GAMEPERF` 只代表“又试了一次并失败”。
3. **`.NET 9` 运行时开关：全部否决。**
   - `DOTNET_gcConcurrent=1`：有一次 `SIGSEGV`（`HSL_GameThread`，`libcoreclr.so+0x627c1c`，`crash.txt.prev` 留证），
     且无收益；`ab-dotnet-gcconc` 那次 `avg` 12.25 也差于 armA。
   - `DOTNET_TC_QuickJitForLoops=0`：`avg` 12.08、`dt95` 24.25、`o33` 3.2%、hitch 8 条 —— 全面变差。
   - `DOTNET_TieredCompilation=0`：`avg` 12.21、`o33` 3.2%、`dt99` 77.53 —— 同样无收益。
   这三个键都不写进发货默认值。

## 收尾状态

设备上两个 HAP 均已 `install -r` 成功并由 `bm dump` 复核版本号（7000163 / 1000138）；启动器 UI 截图
`build/test-runs/launcher_ui_final.jpeg`（华为白红主题、`↑/↓/×` 图标清晰、`启动配置` 单屏放得下）；
运行结束后设备无残留 `override.cfg` / `hsl_dotnet.env`，进程已停止。
