# 测量与验收规范

目标不是"跑一遍看起来更顺"，而是**任何一次改动都能被一条命令判定通过或否决**。
执行器：`scripts/hsl_device_test.py`（本地、真机、可重复），报告落在
`build/test-runs/<label>.json`（`schema: 2`），退出码 0 表示闸门通过。

## 0. 铁律

1. **先过正确性闸门，再谈性能数字。** 闸门不过，这次运行的性能数据一律作废。
2. **不留"保留但默认关"的代码。** 每个改动只有两种结局：证明有收益 → 默认开、写进文档；
   否则 → 删掉。A/B 开关只是**测试期的临时手段**。
3. **一次只动一个变量。** 引擎二进制、marker/`override.cfg`/`DOTNET_*`、缓存状态（冷/热）
   在一次 A/B 里只允许变一个。
4. 结论必须附：`label`、引擎 md5、运行时版本、冷/热、`build/test-runs/<label>.json`。
5. 判据以**尾部**为准（`dt95`/`dt99`/`cpu99` + `perf_tail.py` 归因），均值只作背景；
   同配置两次运行的噪声量级是 `avg` ±0.05–1 ms、`dt99` ±23 ms。

## 1. 测量契约（`--preset play`，默认）

`play` 测的是**对局内、缓存已热**的那一段：

1. **WARM STAGE**：`userdata/shader_cache` 或 `userdata/vulkan` 缺失时先启动一次，等 shader
   编译浮层消失后杀掉。这次启动**从不计入**，只为让第二阶段没有 shader 要编。
2. **RUN STAGE**：带 AutoSlay 启动，等引擎追踪器看到对局内资产
   （`res:///animations/{monsters,characters,vfx,backgrounds}` 的 `+LOAD`），把那一帧记为 `f0`。
3. **只统计** `f0 + --settle-in-run`（默认 180 帧）之后、`f0 + --frames` 之前的帧。

`--preset basic` 保留旧行为（测启动过程本身），只用于调试 harness。

## 2. 正确性闸门

| 测点 | 来源 | 通过条件 | 失败含义 |
|---|---|---|---|
| `spine_ok` | `[SPINEDBG] update … v=N` / `draw … v=N` | ≥1 条 `update`，且 `draw` 里 `v>0` 的比例 ≥ `--min-geom-pct`（默认 50） | Spine 没被驱动，渲染就是错的 |
| `in_gameplay` | 追踪器的对局内资产面包屑 | 见过（`play` 预设） | 测的是菜单 |
| `warm_caches` | `userdata/shader_cache` + `vulkan/pipelines*.cache` | 测量那次启动之前就存在 | 测到的是编译过程 |
| `warmup_skipped` | 见下 | 出现热路径，且增量里没有 `cold start` | 这次启动重新编了 shader |
| `alive` | `pidof` | 采集时进程仍在 | 闪退 |
| `no_crash` | `crash.txt` 是否增长 | 无新增 | 崩溃 |
| `frames_ok` | 窗口内帧数 | ≥ `--seconds` × 20 | 会话被 warmup/卡死吃掉 |
| `instrument_ok` | 追踪器 | 至少一个 `WINDOW` | 追踪器没开 |
| `override_ok` | `override.cfg` 回读 | 本次注入的每个键都真的被引擎读到（`[hsl]` 段有对应日志行），且文件未被改写 | 设置没生效，A/B 无效 |
| `gameplay_ok` | 见下 | AutoSlay 真的开始了，且多窗口的 `MQTOP` 有 ≥2 种签名、`scriptframe` 均值 ≥ `--min-scriptframe` | 测的是"主菜单以 120 Hz 重绘" |

### 2.1 `warmup_skipped` 的证据链（`gate.warmup_evidence`）

`[HslWarmup]` 是 GDScript 输出，而在这份构建上 **GDScript 的 `print()` 既不进 `stdout.log`
也不进 `stderr.log`，hilog 里也没有**。所以证据按强弱三级：

1. `note` —— `hsl_warmup.gd` 自己写 `userdata/hsl_warmup.log`（`warm skip …` / `cold start …` /
   `complete …`）。`cold start` **优先判定**，这样陈旧的 "warm" 行永远压不过它。
2. `stdout` —— `stdout.log` 增量里真的出现 `[HslWarmup] …`（未来构建可能又会输出）。
3. `stamp` —— 前两路都读不到时，才用 `userdata/vulkan/hsl_warmup.stamp` 在测量启动前后
   未变化作回退（冷编译一定会重写它，所以不会把"冷"误判成"热"）。

另外：宿主每次启动都会把 `stdout.log`/`stderr.log` **改名为 `.prev` 并新建**
（`crash_guard.cpp` 的 `rotate()`）。拿启动前的字节数去切新文件会把这次启动的开头切掉，
所以 harness 用 inode 判断是否轮转过（轮转过就从 0 开始）。

### 2.2 `gameplay_ok`

一个没进对局、只停在主菜单的运行**同样**会产出完整的 `WINDOW`/`DIST` 行：120 Hz 重绘静态
菜单，`scriptframe` ~0.0 ms、`mqflush` ~0.5 ms、每个窗口的 `MQTOP` 一模一样。这不是基准，
所以要在闸门里判掉，而不是靠人看图：

- 必须看到 `[HslAutoSlay] starting AutoSlayer`；
- 窗口的 `MQTOP` 签名（`(class, method)` 集合）至少 2 种；
- `scriptframe` 均值 ≥ `--min-scriptframe`（默认 0.5 ms）。

### 2.3 `override_ok`

`override.cfg` 是唯一不需要重编译就能改引擎 `ProjectSettings`（含 `hsl/*`）的通道。闸门回读
`<pck dir>/override.cfg` 并检查引擎日志里对应的观测行（例如 `hsl/vsync_expected_fps` →
`[hsl] VSYNC set_expected_fps=120`）。

## 3. 三个数据行：`WINDOW` / `DIST` / `PTOP`

追踪器（`scripts/hsl_perf_trace.py`）每 600 帧打一组：

| 行 | 内容 | 用途 |
|---|---|---|
| `WINDOW` | 该窗口的分段加权均值 | 分段归因（`proc/scene/mqflush/draw/present/scriptframe/vsyncwait/tail`） |
| `DIST` | 该窗口的 `dt` / `per`（帧开始到下一帧开始）/ `cpu`（主线程 CPU）分位数：`dt_avg/dt50/dt90/dt95/dt99/dtmax` | **真实尾部**：均值 15 ms 也可能 `dt99` 130 ms |
| `PTOP` | `PTOP <总 ms> <ms/f> <name>`，每个窗口 Top-N 热点（如 `pt_nodes`、`pt_grp_nodes`、`pt_xform`） | CPU 去向，`ms/f` 才是可比的量 |

`hsl_device_test.py` 把 `DIST` 挂到前一个 `WINDOW` 上、只收落在测量窗口内的，按帧数加权汇总成
`perf.dist`（`*max` 取最大，不取平均）；`PTOP` 汇总成 `perf.ptop`（`mean`/`max` per-frame）。
`scripts/perf_report.py <log>` 可以单独把每个窗口的分位数打出来，但**分位数仍不能替代
`perf_tail.py` 的逐帧归因**：

```bash
py -3 scripts/perf_tail.py build/test-runs/<label>.perf.log --frames <lo>..<hi> --percentile 1
```

它把最慢 1% 的帧按 `dt / cpu / work / wait=`、段合计与首用标记（`INSTANTIATE`/`PROPSET`/`PSO`）
归因，并给出"我们自己的 CPU 占比 vs 非我方停顿占比"。

> `MD5`：报告里的引擎身份来自 `md5sum` 读设备上的 `libgodot.so`（读不到就回退到最新的
> `build/release/*/manifest.json`，再回退到 `build/hap-payload/`）。`engine.lib_md5_source`
> 说明用的是哪一个，`engine.lib_md5_match` 说明设备与清单是否一致。**缺
> `engine.lib_md5` 的报告不能用来下结论。**

## 4. 用法

```bash
# 基线（热缓存，60 s）：保留上次的 shader/PSO 缓存
py -3 scripts/hsl_device_test.py --label base

# 基线（冷缓存）：删掉 userdata/{shader_cache,vulkan}，warm stage 会重建
py -3 scripts/hsl_device_test.py --label base-cold --cold

# 候选改动：试 marker（测试期开关）
py -3 scripts/hsl_device_test.py --label cand --marker hsl_x=1

# 候选改动：改 ProjectSettings（写进 <pck dir>/override.cfg，跑完自动还原）
py -3 scripts/hsl_device_test.py --label pso --override hsl/canvas_async_pso=true

# 候选改动：改 CoreCLR 环境变量（写 <userdata>/hsl_dotnet.env）
py -3 scripts/hsl_device_test.py --label gc --dotnet-env DOTNET_gcConcurrent=1

# 正式验收：90 s 窗口 + 固定 seed，两次运行必须同 seed
py -3 scripts/hsl_device_test.py --label ab-final --seed 424242 --seconds 90
```

脚本自己完成：force-stop →（可选）打 `override.cfg` / `hsl_dotnet.env` → 重置 marker →
（可选）清缓存 → 记录 stdout/stderr/crash 游标与 stamp/PSO 缓存状态 → 启动（默认**点启动器
的按钮**，即真实路径；`--launch ability` 才直接 `aa start`）→ 轮询帧号 → 回捞 perf/stderr →
判定 → 收集引擎身份 → 还原 `override.cfg` → 写 `build/test-runs/<label>.json`。

常用开关：

| 开关 | 作用 |
|---|---|
| `--seed <s>` | AutoSlayer seed，写进 `user://hsl_autoslay.on` 的内容；两次运行必须相同 |
| `--seconds`（60）/`--settle-in-run`（180）/`--timeout`（420）/`--warm-timeout`（900） | 窗口与超时 |
| `--min-geom-pct`（50）/`--hitch-ms`（250）/`--spike-ms`（24）/`--min-scriptframe`（0.5） | 闸门阈值 |
| `--require-marker PROPSET` | 额外要求窗口内出现某类追踪标记 |
| `--keep-overrides` | 跑完不还原 `override.cfg`（仅调试） |
| `--flush-timeout`（40 s） | 等预热后的 PSO 缓存落盘；引擎最多每 20 s 存一次且只在缓存变大时存，所以等"文件变化/进程退出"，不固定 sleep |
| `--engine-sync-ttl`（900 s） | `engine_sync.py` 结果缓存时长，0 = 每次重算（走两棵树，~30 s） |
| `--no-tracer` / `--no-identity` | 关追踪器（量仪器开销）/ 关身份探测 |

### 4.1 `override.cfg` 的 `;` 规则

`;` 是 ProjectSettings **唯一**接受的注释字符。`#` 会被 `VariantParser` 当成赋值名的开始，
于是**这一行以及文件后面的一切被静默吞掉**（没有报错，只在那个不存在的 `=` 上 `ERR_FILE_EOF`）。
harness 曾经用 `#` 做标记，结果六臂 A/B 的每一臂都跑在上一次的设置上。现在：

- 标记块用 `; >>> hsl_device_test overrides >>>` / `; <<< … <<<`；
- 任何写进 `override.cfg` 的行含 `#` 就直接 `SystemExit`。

`--override` 只能表达**能写进 `override.cfg` 的东西**（Godot `ProjectSettings`，写法
`section/key=value`）。`DOTNET_*` / `COMPlus_*` 由 hostpolicy 在进程启动时从环境读，走
`--dotnet-env` / `hsl_dotnet.env` 这条独立通道，`--override` 不假装支持它。

## 5. `schema: 2` 报告字段

| 字段 | 内容 |
|---|---|
| `gate` | §2 的闸门，外加 `warmup_evidence`（`note`/`stdout`/`stamp`/`none`）、`warmup_note`（命中的那行原文）、`pso_cache_advanced`、`warm_stage`、`autoslay_started`、`mqtop_variants`、`scriptframe_ms`、`override`（逐键观测） |
| `perf` | `WINDOW` 加权均值 + `perf.dist`（`DIST` 汇总）+ `perf.ptop`（有 `PTOP` 时）+ `perf.cpus`（落核分布） |
| `engine` | `commit`/`dirty`/`branch`、`src_in_sync`（+`src_sync_detail`，来自 `engine_sync.py`）、`lib_md5`(+`lib_md5_source`：`device`/`release-manifest`/`build-payload`，设备可读时还有 `lib_md5_match`)、`runtime_version_code`(+`runtime_version_source`)、`release_manifest` |
| `hsl` | 跑这测的那份 HSL 仓库的 `commit`/`dirty` |
| `overrides` / `dotnet_env` / `markers` | 实际注入的 `override.cfg` 键、`DOTNET_*` 值、`user://hsl_*.on` marker |

原则：**任何身份探测失败都只写 `null`（或少了那个键），不会让一次已经跑完的运行作废**。

## 6. 记录模板

```
label        ab-final
engine       <libgodot.so md5> (+ commit / dirty / src_in_sync)
runtime      <versionCode>
cache        cold|warm（warm 必须有 gate.warmup_evidence=note|stdout|stamp）
gate         spine_ok=… warmup_skipped=… override_ok=… gameplay_ok=… alive=… new_crash=… frames_ok=…
perf         avg=… o33=…% o50=…% cpu=… sched=…
dist         dt50=… dt95=… dt99=…  cpu95=… per99=…
ptop         pt_nodes=… pt_grp_nodes=… pt_xform=…
sections     scene=… mqflush=… draw=… present=… scriptframe=… vsyncwait=…
hitches      n=… max=…
overrides    （非默认设置时才写；对应报告里的 overrides / dotnet_env）
verdict      keep(default on) | delete
```
