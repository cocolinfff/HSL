# 测点与验收规范（HSL CoreCLR）

目标不是"跑一遍看起来更顺"，而是**任何一次改动都能被一条命令判定通过或否决**。
执行器：`scripts/hsl_device_test.py`（本地、真机、可重复）。

## 0. 铁律

1. **先过正确性闸门，再谈性能数字。** 闸门不通过，这次运行的性能数据一律作废。
2. **不留"保留但默认关"的代码。** 每个改动只有两种结局：证明有收益 → 默认开、写进文档；
   否则 → 删掉。A/B 开关只作为**测试期的临时手段**，不是交付形态。
3. **一次只动一个变量。** 引擎二进制、marker、缓存状态（冷/热）三者在一次 A/B 里只允许变一个。
4. 结论必须附：`label`、引擎 md5、runtime versionCode、冷/热、`build/test-runs/<label>.json`。

## 1. 正确性闸门（`--min-geom-pct 90 --expect-mods 4`）

| 测点 | 来源 | 通过条件 | 失败含义 |
|---|---|---|---|
| `spine_ok` | `stderr.log` 里扩展打印的 `[SPINEDBG] update … v=N` / `draw … v=N` | 至少 1 条 `update`，且 `draw` 里 `v>0` 的比例 ≥ 90% | Spine 没被驱动（角色/背景全空），渲染就是错的 |
| `alive` | `pidof` | 采集时进程仍在 | 闪退 |
| `new_crash` | `crash.txt` 大小增长 | 无新增 | 崩溃 |
| `frames_ok` | 引擎追踪器末窗帧号 | ≥ 目标帧数 × 0.9 | 会话被 warmup/卡死吃掉 |
| `mods_ok` | `Loaded N mods` | == 4 | mod 加载路径被改坏 |

> `[SPINEDBG]` 是扩展里的临时打印（`SpineSprite.cpp`，上限 80 行）。它是目前唯一能区分
> "画了但空白" 与 "根本没画" 的测点，**在自动化替代品出现前不要删**。

## 2. 性能测点（引擎追踪器，600 帧窗口）

来自 `user://hsl_perf.log` 的 `WINDOW` 行，脚本只取 `frame >= --settle`（默认 1200，
即跳过着色器 warmup）的窗口做加权平均：

| 指标 | 含义 | 用途 |
|---|---|---|
| `avg_ms` | 帧墙钟均值 | 主指标 |
| `o33_pct` / `o50_pct` | 超 33 / 50 ms 的帧占比 | 掉帧感受 |
| `cpu_ms` / `sched_ms` | 主线程 CPU 时间 / runqueue 等待 | 区分"干活多"与"排队久" |
| `proc` / `scene` / `mqflush` | 处理段、SceneTree、延迟调用排空 | 定位 CPU 去向 |
| `draw` / `present` | 绘制与呈现 | 区分合成器与驱动 |
| `scriptframe` | C# 续体泵 | 转场停顿 |
| `vsyncwait` / `tail` | 等待 vsync / 帧尾 | 空闲与帧间空洞 |
| hitches | `SPIKE` 中 `dt >= --hitch-ms`（默认 250 ms） | 本项目的 KPI |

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
py -3 scripts/hsl_device_test.py --label base --frames 1800

# 基线（冷缓存）：删掉 userdata/{shader_cache,vulkan}，warmup 会重来
py -3 scripts/hsl_device_test.py --label base-cold --frames 1800 --cold

# 候选改动：只加一个 marker（测试期开关）
py -3 scripts/hsl_device_test.py --label cand --frames 1800 --marker hsl_x=1
```

脚本自己完成：force-stop → 重置 marker → （可选）清缓存 → 记录 stderr/crash 游标 →
按运行时参数直接 `aa start` → 轮询帧号 → 回捞 perf/stderr → 判定 → 写
`build/test-runs/<label>.json`。退出码 0 表示闸门通过。

## 4. 记录模板

```
label        base
engine       <libgodot.so md5>
runtime      <versionCode>
cache        cold|warm
gate         spine_ok=… alive=… new_crash=… frames_ok=… mods_ok=…
perf         avg=… o33=…% >50=…% cpu=… sched=…
sections     scene=… mqflush=… draw=… present=… scriptframe=… vsyncwait=…
hitches      n=… max=…
verdict      keep(default on) | delete
```
