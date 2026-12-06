# 测点与验收规范（HSL CoreCLR）

目标不是"跑一遍看起来更顺"，而是**任何一次改动都能被一条命令判定通过或否决**。
执行器：`scripts/hsl_device_test.py`（本地、真机、可重复）。

## 0. 铁律

1. **先过正确性闸门，再谈性能数字。** 闸门不通过，这次运行的性能数据一律作废。
2. **不留"保留但默认关"的代码。** 每个改动只有两种结局：证明有收益 → 默认开、写进文档；
   否则 → 删掉。A/B 开关只作为**测试期的临时手段**，不是交付形态。
3. **一次只动一个变量。** 引擎二进制、marker、缓存状态（冷/热）三者在一次 A/B 里只允许变一个。
4. 结论必须附：`label`、引擎 md5、runtime versionCode、冷/热、`build/test-runs/<label>.json`。

## 1. 正确性闸门（`--min-geom-pct 50`，默认值）

| 测点 | 来源 | 通过条件 | 失败含义 |
|---|---|---|---|
| `spine_ok` | `stderr.log` 里扩展打印的 `[SPINEDBG] update … v=N` / `draw … v=N` | 至少 1 条 `update`，且 `draw` 里 `v>0` 的比例 ≥ `--min-geom-pct`（默认 50） | Spine 没被驱动（角色/背景全空），渲染就是错的 |
| `in_gameplay` | 追踪器的 `res:///animations/{monsters,characters,vfx,backgrounds}/` `+LOAD` 面包屑 | 见过（`--preset play`） | 对局没开始，测的是菜单 |
| `warm_caches` | `userdata/shader_cache` + `vulkan/pipelines*.cache` | 测量那次启动之前就存在 | 测到的是编译过程 |
| `warmup_skipped` | **`userdata/hsl_warmup.log`** 里的 `warm skip …`（回退：`stdout.log` → `vulkan/hsl_warmup.stamp` 未变） | 出现，且增量里没有 `cold start …` | 这次启动重新编译了 shader（`--cold` 的配对运行不算） |
| `cache_read` | `stderr.log` 的 `[psocache] accepted` | 出现 | PSO 缓存没被用上 |
| `alive_before_stop` | `pidof` | 采集时进程仍在 | 闪退 |
| `new_crash` | `crash.txt` 大小增长 | 无新增 | 崩溃 |
| `frames_ok` | 窗口内帧数 | ≥ `--seconds` × 20 | 会话被 warmup/卡死吃掉 |
| `instrument_ok` | 追踪器 | 至少一个 `WINDOW` | 追踪器没开 |

> `[SPINEDBG]` 是扩展里的临时打印（`SpineSprite.cpp`，上限 80 行）。它是目前唯一能区分
> "画了但空白" 与 "根本没画" 的测点，**在自动化替代品出现前不要删**。
>
> **`warmup_skipped` 曾经恒为 false**：`[HslWarmup]` 是 GDScript 的输出，而在这份构建上
> **GDScript 的 `print()` 既不进 `stdout.log` 也不进 `stderr.log`，hilog 里也没有**（实测：
> 两个文件 + `hilog -x` 全部 0 命中），所以早期“在 `stderr.log` / `hilog -x` 里找
> `skipping shader compilation`”的闸门永远看不到热缓存，把 `warmup_done` 记成 false，
> 于是热缓存的 `planA-real`、`base` 被判 `passed: false`。
>
> 现在的证据链（`gate.warmup_evidence` 说明用的是哪个）：
> 1. `note` —— `hsl_warmup.gd` **自己写** `userdata/hsl_warmup.log`（`warm skip …` / `cold start …` /
>    `complete …`）。和 `user://hsl_gctune.log` 同样的理由：hilog 会转，文件不会。
> 2. `stdout` —— `stdout.log` 增量里真的找到了 `[HslWarmup]` 行（未来构建可能又会输出）。
> 3. `stamp` —— 上面两路都读不到时，才用“`userdata/vulkan/hsl_warmup.stamp` 在测量启动前后未变”作回退；
>    冷编译一定会重写这个 stamp，所以这个回退不会把“冷”误判成“热”。
>
> 另外：宿主每次启动都会把 `stdout.log`/`stderr.log` **改名为 `.prev` 并新建**（`crash_guard.cpp`
> 的 `rotate()`）。拿启动前的字节数去切新文件会把这次启动的开头切掉——现在用 inode 判断是否轮转过
> （轮转过就从 0 开始）。这个问题以前一直静默丢掉回捞日志的开头。

## 2. 性能测点（引擎追踪器，600 帧窗口）

来自 `user://hsl_perf.log` 的 `WINDOW` 行，脚本只取落在 `--settle-in-run`（默认 180 帧）之后、
`--seconds` 窗口内的窗口做加权平均：

| 指标 | 含义 | 用途 |
|---|---|---|
| `avg_ms` | 帧墙钟均值 | 主指标 |
| `o33_pct` / `o50_pct` | 超 33 / 50 ms 的帧占比 | 掉帧感受 |
| `cpu_ms` / `sched_ms` | 主线程 CPU 时间 / runqueue 等待 | 区分"干活多"与"排队久" |
| `proc` / `scene` / `mqflush` | 处理段、SceneTree、延迟调用排空 | 定位 CPU 去向 |
| `draw` / `present` | 绘制与呈现 | 区分合成器与驱动 |
| `scriptframe` | C# 续体泵 | 转场停顿 |
| `vsyncwait` / `tail` | 等待 vsync / 帧尾 | 空闲与帧间空洞 |
| `dist.dt50` / `dt95` / `dt99` / `dtmax` | `DIST` 行的帧墙钟分位数（`WINDOW` 后紧跟一行） | 真实尾部：均值 15 ms 也可能 `dt99` 130 ms |
| `dist.per50` / `per99` | `DIST` 的 begin-to-begin 周期分位数 | 交付节奏（vsync 是否被吃掉） |
| `dist.cpu50` / `cpu95` / `cpu99` | `DIST` 的主线程 CPU 分位数 | 区分“真的算得多”与“被卡住等” |
| hitches | `SPIKE` 中 `dt >= --hitch-ms`（默认 250 ms） | 本项目的 KPI |

`DIST` 是引擎在 `WINDOW` 之后打印的分布行：`DIST n=600 dt_avg=… dt50=… dt90=… dt95=… dt99=… dtmax=…`
（`per*` = 帧开始到下一帧开始，`cpu*` = 主线程 CPU）。`hsl_device_test.py` 把它挂到前一个 `WINDOW`
上、落在测量窗口内的才算，汇总成 `perf.dist`（按帧数加权；`*max` 取最大，不取平均）。
`scripts/perf_report.py <log>` 会把每个窗口的分位数和汇总打出来。**但分位数仍是“窗口的分位数”，
不能替代 `perf_tail.py` 的逐帧归因**。

**判据以尾部为准**：常态早已达标（avg ~15 ms、>33ms ~7%），玩家能感知的是播放动画/卡牌效果
的那几帧。所以每次改动先看 `scripts/perf_tail.py --percentile 1`：

```bash
py -3 scripts/perf_tail.py build/test-runs/<label>.perf.log --frames <lo>..<hi>
```

它把最慢 1% 的帧按 `dt / cpu / work / wait=`、段合计和首用标记（`INSTANTIATE`/`PROPSET`/
`PSO`）归因，并给出"我们自己的 CPU 占比 vs 非我方停顿占比"。**均值只作背景**：只有
尾部（`scriptframe`/`scene`/`mqflush`/`wait=`）出现跨多次运行稳定的下降才算收益；单次
运行 `avg` 的 ±1 ms 波动是噪声。

## 3. 用法

```bash
# 基线（热缓存）：保留上次的 shader/PSO 缓存
py -3 scripts/hsl_device_test.py --label base

# 基线（冷缓存）：删掉 userdata/{shader_cache,vulkan}，warmup 会重来
py -3 scripts/hsl_device_test.py --label base-cold --cold

# 候选改动：先试 marker（测试期开关）
py -3 scripts/hsl_device_test.py --label cand --marker hsl_x=1

# 候选改动：改 ProjectSettings（写进 <pck dir>/override.cfg，跑完自动还原）
py -3 scripts/hsl_device_test.py --label coalesce --override hsl/redraw_coalesce_mode=1
```

脚本自己完成：force-stop → （可选）打 `override.cfg` → 重置 marker → （可选）清缓存 →
记录 stdout/stderr/crash 游标与 stamp/PSO 缓存状态 → 启动 → 轮询帧号 → 回捞 perf/stderr →
判定 → 收集 `engine` 身份 → 还原 `override.cfg` → 写 `build/test-runs/<label>.json`。
退出码 0 表示闸门通过。

关于 `--override`：它只能改**能通过 `override.cfg` 表达的东西**（即 Godot `ProjectSettings`，
写法 `[section] key=value`，比如 `--override hsl/redraw_coalesce_mode=1` 落到 `[hsl]` 段）。
**CoreCLR 的 `DOTNET_*` 环境变量不在它的能力范围内**：那些是 `crash_guard.cpp` /
`napi_init.cpp` 在进程启动前 `setenv` 的，当前没有任何启动参数能透传，所以 `--override`
不假装支持。

`--flush-timeout`（默认 40 s）管的是预热尾：引擎最多每 20 s 存一次 PSO 缓存，而且只在
缓存真的变大时才存；harness 现在等“缓存文件变化 / 预热进程自己退出”而不是固定睡 3 s，
所以测量那次启动不会拿到一个少了最后一批 PSO 的“热”缓存。

## 4. 记录模板

```
label        base
engine       <libgodot.so md5> (+ commit / dirty / src_in_sync)
runtime      <versionCode>
cache        cold|warm（warm 要有 gate.warmup_evidence=note|stdout|stamp）
gate         spine_ok=… warmup_skipped=… cache_read=… alive=… new_crash=… frames_ok=…
perf         avg=… o33=…% >50=…% cpu=… sched=…
dist         dt50=… dt95=… dt99=…  cpu95=… per99=…
sections     scene=… mqflush=… draw=… present=… scriptframe=… vsyncwait=…
hitches      n=… max=…
overrides    （非默认设置时才写；对应报告里的 overrides）
verdict      keep(default on) | delete
```

## 5. `schema: 2` 的报告字段

`build/test-runs/<label>.json` 现在是 `"schema": 2`：

| 字段 | 内容 |
|---|---|
| `gate` | 上面的闸门，加上 `warmup_evidence`（`note` / `stdout` / `stamp` / `none`）、`warmup_note`（命中的那行原文）、`pso_cache_advanced`、`warm_stage`（预热阶段的 `warmup_done` / `pso_flushed`） |
| `perf` | `WINDOW` 加权均值 + `perf.dist`（`DIST` 汇总）；有 `PTOP` 时还有 `perf.ptop` |
| `engine` | `commit` / `dirty` / `branch`、`src_in_sync`（+ `src_sync_detail`，来自 `scripts/engine_sync.py`，默认缓存 900 s，`--engine-sync-ttl 0` 强制重算）、`lib_md5`(+`lib_md5_source`：`device` / `release-manifest` / `build-payload`，设备 md5 可读时还有 `lib_md5_match`)、`runtime_version_code`(+`runtime_version_source`)、`release_manifest` |
| `hsl` | 跑这测的那份 HSL 仓库的 `commit` / `dirty` |
| `overrides` / `markers` | 实际注入的 `override.cfg` 键与 `user://hsl_*.on` marker |

原则：**任何身份探测失败都只写 `null`（或少了那个键），不会让一次已经跑完的运行作废**。
反过来，缺了 `engine.lib_md5` 的报告不能用来下结论。
