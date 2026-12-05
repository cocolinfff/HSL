# 34 KB 粒子着色器：定位、拆解与替换方案

只读分析（未改 PCK / 引擎 / 设备）。所有结论都带可复核的偏移、行号或 grep 命令。

## 0. 结论

| 项 | 值 |
|---|---|
| 是不是 4 个 | **不是。整份 PCK 只有 1 个自定义 `shader_type particles`**，就这一个文件 |
| 路径 | `res://shaders/vfx/particles_floor_collision.gdshader` |
| 大小 | 38428 B / 898 行（UTF-8，纯 ASCII），sha256 `9bd1b55514094a98…` |
| 日志里的身份 | `PSC_PIPE … da594d11778e816d len=34000 ubo=784 tex=23`（`len` 是**预处理后**长度，不是文件长度） |
| 冷测 | 1420.3 / 1437.5 / 1447.9 / 1465.1 ms（4 次，4 个不同会话） |
| 热测 | 0.0 / 1.9 / 3.7 / 4.6 ms（PSO cache 命中） |
| 使用者 | 8 个场景 / 9 个 `GPUParticles2D`，**全部 `turbulence_enabled = false`** |
| 占比 | 最近 3 次会话里，它一条占全部粒子管线编译时间的 **13–23 %**（1.42 s / 6.2–11.0 s） |
| 为什么开关碰不到 | 它是**手写 `Shader` 资源**，噪声块无条件写在源码里，只由 `if (turbulence_enabled)` 这个**运行期 uniform 分支**守着；`rendering/particles/disable_turbulence` 只改 `ParticleProcessMaterial::_update_shader()` 生成的源码，碰不到这个文件 |
| 推荐方案 | **A：PCK 内把这 4 KB 噪声块换成 5 行 stub**，预期 1420 ms → 单位 ms（同类无噪声 shader 实测 0.5–7 ms，`docs/performance.md` §2），**零视觉变化、零引擎改动、零 shader 缓存失效** |
| 已备好的改动后文件 | `build/x/pshaders/floor.slim.gdshader`（34851 B / 825 行，sha256 `e9e557efca02c08f…`，md5 `f71a4e8a0b150a6d…`） |

## 1. 它是哪个文件

### 1.1 定位方法（可复核）

照着 `build/x/scan_ppm_feats.py` 的写法扫整份 diet PCK：

```
build/x/scan_pshaders.py      # 102 个 .gdshader，只有 1 个含 shader_type particles
build/x/scan_refs.py          # 谁引用了它：9 个条目（含 .godot/uid_cache.bin）
```

输出：

```
entries=16552 file_base=112
gdshader entries: 102
  PARTICLES shaders/vfx/particles_floor_collision.gdshader size=38428 note=False turb=28 samp=23 floor=True

-- tscn/tres embedded Shader sub-resources with shader_type particles --
(空)
```

所以问题 1 的答案是：**没有 `.tscn` 内嵌 `[sub_resource type="Shader"]`，只有这一个 `.gdshader` 文件**。
`analysis-stalls.md:165` 早先也注意到了「整份 PCK 里只有 1 条自定义 `shader_type particles`」，
但当时把它当成"最多解释 1 条慢管线，不足以解释 7 条"而搁置了——现在剩下没修的恰恰就是这一条。

另外它也是全包最大的 `.gdshader`，比第二名大 5.4 倍：

| B | path |
|---|---|
| 38428 | `shaders/vfx/particles_floor_collision.gdshader` |
| 7161 | `shaders/blur/canvas_group_mask_blur.gdshader` |
| 6254 | `shaders/scry_reveal.gdshader` |
| 3703 | `shaders/afflictions/devoured.gdshader` |

### 1.2 为什么 `len=34000` 不等于文件 38428 B

`ParticlesStorage::ParticlesShaderData::set_code()`（`servers/rendering/renderer_rd/storage_rd/particles_storage.cpp:1780-1785`）
打的是 `code.length()`，而 `code` 是**过了 shader 预处理器**的源码（注释被剥掉、行首空白归一）。
`particles_storage.cpp:1777` 的 `code.sha256_text().substr(0,16)` 算的是同一份文本，所以 `da594d11778e816d`
在文件层面复现不出来，只能按长度 + ubo + tex 对齐。

实测对齐：把 `floor.gdshader` 的头 30 行注释（2470 B）换成 31 个换行、并做"去注释 + 行首单空格"后
得到 34147 B（≈34000，差 0.4 %）；`diff` 只有 1374 行是"注释/空白差异"，没有内容差异。
即 `len=34000` = 这个文件。

### 1.3 关于"4 个"的更正

四个不同的会话各出现一次同一个 sha：

```
build/x/perfAC.log  *PSC_PIPE 1437.5 da594d11778e816d len=34000 ubo=784 tex=23
build/x/perfAU.log  *PSC_PIPE 1465.1 da594d11778e816d len=34000 ubo=784 tex=23
build/x/perfAV.log  *PSC_PIPE 1420.3 da594d11778e816d len=34000 ubo=784 tex=23
build/x/perfAW.log  *PSC_PIPE 1447.9 da594d11778e816d len=34000 ubo=784 tex=23
```

另有 4 次命中 PSO cache（`perfAB 0.0 / perfY 1.9 / perfAT 3.7 / perfAS 4.6 ms`）。
`grep -h "len=34000" build/x/*.log` 一共 8 行，**sha 全部相同**——所以"4 个 1.4 s 着色器"
是 4 次冷测样本，不是 4 个不同的 shader。修复收益是"每次冷启动省 1.4 s"，不是"省 5.6 s"。

顺带解释了为什么有些会话一点都不卡：Godot 4.5 会把驱动管线缓存落到
`user://vulkan/pipelines.<method>.<device>.cache`（`servers/rendering/rendering_device.cpp:6887-6899`，
开关 `rendering/rendering_device/pipeline_cache/enable`）。**冷测必须清掉这个文件**，否则拿到的是热数据。

## 2. 谁在用（8 场景 / 9 材质 / 9 个粒子节点）

`build/x/scan_floor_table.py` 的输出，`auto7.log` 是 `AUTO` 首用耗时（`load` / `inst`）：

| 场景 | 材质 | 节点 | amount | turbulence_enabled | 首用（auto7） |
|---|---|---|---|---|---|
| `scenes/rooms/treasure_room.tscn` | `ShaderMaterial_y6pmb` | `GoldExplosion` | **500** | false | 不在 auto7 清单（rooms，非 vfx） |
| `scenes/vfx/vfx_blood_wall.tscn` | `ShaderMaterial_hro6w` | `blood_splash_bottom2` | 10 | false | `i=57 load=0.5 inst=41.0`（L205） |
| `scenes/vfx/vfx_coin_explosion_jumbo.tscn` | `ShaderMaterial_jkwgt` | `Coins` | 30 | false | `i=67 load=0.2 inst=71.9`（L215） |
| `scenes/vfx/vfx_coin_explosion_regular.tscn` | `ShaderMaterial_jkwgt` | `Coins` | 10 | false | `i=68 load=0.1 inst=0.5`（L216） |
| `scenes/vfx/vfx_coin_explosion_small.tscn` | `ShaderMaterial_jkwgt` | `Coins` | 4 | false | `i=69 load=0.2 inst=0.6`（L217） |
| `scenes/vfx/vfx_rock_shatter.tscn` | `ShaderMaterial_jkwgt` | `rock` | 10 | false | `i=110 load=0.1 inst=33.2`（L258） |
| `scenes/vfx/vfx_sandy_impact.tscn` | `ShaderMaterial_8gx5o` | `rock` | 20 | false | `i=112 load=0.1 inst=78.1`（L260） |
| `scenes/vfx/vfx_slime_impact.tscn` | `ShaderMaterial_vjqlv` | `clumps` | 12 | false | `i=118 load=0.1 inst=0.6`（L266） |
| `scenes/vfx/vfx_slime_impact.tscn` | `ShaderMaterial_hdht3` | `droplets` | 20 | false | 同上 |

要点：

1. **9 个材质全部 `turbulence_enabled = false`**，`use_tex_param` 里只有 `PARAM_SCALE`（index 8）为真，
   另外 8 个材质 `attractor_enabled = true`（吸引子已在引擎层 trim 掉，与这 1.4 s 无关）。
2. 管线只有 **1 条**（同一个 shader 代码 + 同一套 uniform → 同一个 `ShaderRD` version），
   只有**第一个**用它的场景付这 1.4 s。9 个节点里谁先出现，谁就是那个倒霉鬼。
3. `auto7.log` 里 8 个场景的 `inst` 都是 0.5–78 ms，**没有 1.4 s** ——因为扫之前管线已经建好了。
   这也是为什么这个 bug 在自动扫描里一直不显形：它藏在"扫描前的某次场景加载"里。
4. 场景侧没有 C# 参与：`build/managed-game/sts2.dll` 里 `particles_floor_collision` /
   `turbulence_enabled` / `shaders/vfx/` 的出现次数都是 **0**，运行时不会有人改这个 uniform。

## 3. 为什么 1.4 s：拆解

### 3.1 尺寸账（38428 B）

| 段 | 字节 | 占比 |
|---|---|---|
| 头注释（行 1–30，讲 floor 碰撞为什么这么写） | 2470 | 6.4 % |
| **噪声块（行 169–250）** `grad` / `noise` / `noise_3x` / `curl_3d` / `get_noise_direction` | **4058** | 10.6 % |
| 其余（97 个 uniform 声明、31 个 `const int`、`start()`/`process()` 主体、floor 碰撞） | 31900 | 83 % |

### 3.2 噪声块的形状（和引擎生成版完全一致）

```
grad()            ← 4 次 dot + fract + 乘，返回 vec4 伪随机梯度
noise()           ← 16 个 4D 角点（2⁴）各 1 次 grad()，4D 五次 fade
noise_3x()        ← 3 次 noise()
curl_3d()         ← 6 次 noise_3x()
⇒ 18 次 noise() = 18 × 16 = 288 次内联 grad()
```

`grad(` 调用点 16 个、`noise_3x(` 调用点 6 个，与 `cheap_turbulence_noise.py` 注释里
"18 次 noise、~288 次梯度求值"完全对上。**它就是从 `ParticleProcessMaterial` "Convert to Shader"
出来的那份代码**（`vec4 grad(vec4 p)` 的 4 个常数向量、`noise()` 的 16 行 `grad_0000…`、
`noise_3x` 的 `1.7320508 * 2048.333333` 偏移都是引擎原文），只是被作者改过：加了 floor 碰撞、
删了 collision_mode/sub_emitter、把 NOTE 头换成 30 行英文说明。

### 3.3 成本来自 IR，不来自字节

只有 4 KB 源码，但它是 **288 段内联 SSA**。已有实测给出斜率（`docs/performance.md`）：

| 变体 | 单条编译 | 出处 |
|---|---|---|
| 保留噪声（上游原文） | 1.09 s | §9 |
| 换成标量 hash 值噪声（指令数约 1/2） | 0.53–0.62 s | §9 |
| **整段不生成**（`rendering/particles/disable_turbulence`） | **0.5–7 ms** | §2 |

"改小"和"删掉"差两个数量级，所以方案 A 走"删掉"，不走"改小"。

### 3.4 其余构造都不是元凶

| 构造 | 数量 | 备注 |
|---|---|---|
| `for` / `while` 循环 | **0** | 没有运行期边界循环 |
| `if` | 78（`if (` 62 + `if(` 16） | 展平的分支，无发散循环 |
| `texture()` | 22 | 都在曲线/斜坡采样点 |
| `texelFetch` / `textureSize` | 4 / 3 | 只在 `emission_shape = POINTS/DIRECTED_POINTS` 分支里，9 个材质用的是 shape 0/1/6 → 运行期从不执行 |
| `textureLod` | 1 | 只采 `turbulence_influence_over_life`，在 turbulence 分支里 |
| `sampler2D` | 23 | 见下 |

23 个 sampler 的来路：3 个 emission 纹理 + 19 条属性曲线 + `turbulence_influence_over_life`。
运行期真正被采样的只有 3 个（`color_ramp`、`alpha_curve`、`scale_curve`），其余 20 个只贡献
descriptor 槽位和 `ubo=784`（普通生成 shader 是 224–320）。**它们不是这 1.4 s 的原因**——
同类没有噪声的 shader 也是 784 级的 UBO，照样 0.5–7 ms。

### 3.5 它现在是仅剩的一条大鱼

| 会话 | 粒子管线条数 | p50 | p90 | >200 ms 的条数 | 我们这条占比 |
|---|---|---|---|---|---|
| `perfAU` | 153 | 89.6 ms | 128.8 ms | 1（1465.1） | 13 %（总 11020.6 ms） |
| `perfAV` | 106 | 0.8 ms | 104.0 ms | 1（1420.3） | 23 %（总 6237.0 ms） |
| `perfAW` | 135 | 1.0 ms | 110.1 ms | 1（1447.9） | 18 %（总 7975.1 ms） |

`perfAU` 的 p50 高到 89.6 ms（那次会话生成类 turbulence 还没关），只用它交叉验证这条自定义
shader 的耗时；`perfAV` / `perfAW` 是 `disable_turbulence` 生效后的分布——**除它以外全包都在
200 ms 以下**，所以删掉它就把粒子管线首用这一栏收尾了。

复现：`grep -o "PSC_PIPE [0-9.]*" build/x/perfAW.log | awk '$2>200'`。

## 4. 三个方案

### 方案 A（推荐）：PCK 内把噪声块换成 stub

#### A.1 精确锚点

文件内（`shaders/vfx/particles_floor_collision.gdshader`）：

| 项 | 值 |
|---|---|
| 起始行 | **169**，`vec4 grad(vec4 p) {`（第 168 行是 `// Functions for 3D noise / turbulence.`，可留可改） |
| 结束行 | **249**，`}`（第 250 行空行，第 251 行是 `vec4 rotate_hue(vec4 current_color, float hue_rot_angle) {`） |
| 字节区间 | **[7734, 11792)**，共 **4058** B |

也就是说：删掉从 `vec4 grad(vec4 p) {` 起、到 `vec4 rotate_hue(` 前一字节为止的全部内容，插入下面 481 B。
在 Python 里最稳的写法是**按符号切**，不要按行号：

```python
START = "vec4 grad(vec4 p) {"
END   = "vec4 rotate_hue(vec4 current_color, float hue_rot_angle) {"
i, j = s.index(START), s.index(END)      # 各只出现一次
s = s[:i] + STUB + s[j:]
```

#### A.2 替换文本（ASCII，481 B）

```glsl
// HSL slim: the 288-corner gradient noise bought compile time only. Its one caller,
// get_noise_direction, is called from the two `if (turbulence_enabled)` guards in
// start()/process(), and every material using this shader leaves that uniform
// false (docs/vfx-heavy-shaders.md). Keep the symbol so those guards still
// compile; return a fixed direction rather than zero because process() normalize()s it.
vec3 get_noise_direction(vec3 pos) {
	return vec3(0.0, 1.0, 0.0);
}
```

三个设计取舍，都不是随手写的：

* **保留 `get_noise_direction` 符号**：它在行 633（`start()`）和行 796（`process()`）各被调用一次，
  两处都在 `if (turbulence_enabled)` 里。删符号 = 改代码结构，风险白送。
* **返回 `(0,1,0)` 而不是零**：`process()` 里是 `normalize(noise_direction) * …`，
  `normalize(vec3(0.0))` 是 NaN。虽然 `turbulence_enabled = false` 时这条路径根本不执行，
  但将来某个上游版本把它打开时，我们要的是"金币直着飞"而不是"速度变 NaN、粒子消失"。
* **不改 uniform 声明**：`ShaderMaterial` 侧每个材质都还写着 9 个 `shader_parameter/turbulence_*`，
  声明留着就不会刷 "shader parameter not found"，`ubo=784 / tex=23` 的 pipeline layout 也就不变。

#### A.3 写回 PCK

`scripts/pck_diet.py:repack(pck, hdr, entries, drops, repl, out)` 本来就支持替换单条目
（`repl: dict[entry_index, Path]`），`repl[i]` 存在时直接读新文件：`pck_diet.py:256-296`，读替换的那三行在 `272-274`。

```python
import sys, pathlib
sys.path.insert(0, "scripts")
import pck_diet as P

src = pathlib.Path("build/pck/SlayTheSpire2.diet.pck")     # 我们自己的产物，不动 Steam 包
new = pathlib.Path("build/x/pshaders/floor.slim.gdshader")  # 已生成好，sha256 e9e557ef…
f, hdr, entries = P.read_pck(src)
i = next(k for k, e in enumerate(entries)
         if e["path"] == "shaders/vfx/particles_floor_collision.gdshader")
P.repack(src, hdr, entries, set(), {i: new}, src.with_name("SlayTheSpire2.diet.slim.pck"))
```

`repack` 会顺手写新的 `off/size/md5` 和 `dir_off`（`pck_diet.py:278-296`），全程不经 Godot 编辑器，
不重编码任何贴图。（代价：整包 1.09 GB 顺序拷贝一次；如果嫌慢，也可以"追加到文件尾 + 重写目录 + 改
header 的 `dir_off`"，但没必要引入这一段自定义磁盘手术。）

#### A.4 验证

| 检查 | 期望 |
|---|---|
| 文件 | 38428 → **34851** B，898 → **825** 行 |
| `*PSC_PIPE` 的 `len` | 34000 → ≈ **30400**（头注释不再被剥，差值 = 4058 − 481 = 3577） |
| `*PSC_PIPE` 的 sha16 | 从 `da594d11778e816d` 变成别的（代码变了，理应变） |
| `*PSC_PIPE` 的耗时 | **< 10 ms**（同类无噪声 shader 实测 0.5–7 ms） |
| `ubo` / `tex` | 仍是 **784 / 23**（uniform 没动），这本身就是"改对了"的旁证 |
| 冷测前提 | 先删 `user://vulkan/pipelines.*.cache`，否则读到的是缓存 |
| 视觉 | 金币/碎石/沙/史莱姆/血墙落地行为应当**逐帧相同**（噪声从未执行） |

#### A.5 风险与回退

| 项 | 结论 |
|---|---|
| 视觉变化 | **无**。9 个材质 `turbulence_enabled = false`，这 288 次梯度求值从来没跑过 |
| 影响其它 VFX | **无**。只改 1 个文件、1 条管线；这 8 个场景里其它粒子节点用的都是 `ParticleProcessMaterial` |
| 要不要重编译引擎 | **不要**。源码在包里，运行期才预处理 + glslang + 建管线（包里没有 `.remap`、没有 `.godot/exported/*.shader`，见 1.1） |
| 缓存失效 | 只需一次：代码变了 → pipeline hash 变 → 该设备下次启动 miss 一次（但新的只要几 ms） |
| 回退 | 把 pck 换回未改的那份即可（`build/pck/` 是我们的产物，Steam 原包始终未动）；旧管线的 PSO cache 条目可能还在，回退后也是秒级 |
| 残留风险（低） | 若将来上游把某个材质的 `turbulence_enabled` 改成 true，该材质会变成"直着飞"而不是"旋转飞"。这是**与 `rendering/particles/disable_turbulence` 完全同性质**的已知取舍 |

### 方案 B：运行期用 mod 覆盖同名资源

机制是干净的、而且**引擎源码已经站在这一边**：

* `PackedData::add_path()`：`if (!exists || p_replace_files) { files[pmd5] = pf; }`
  —— 后挂载的 pack 对**同名路径**直接顶掉（`core/io/file_access_pack.cpp:65`）。
* `mod_loader.py` 在 `Main::start()` 里对 mods 目录下每个 `*.pck` 调
  `load_resource_pack(hsl_pack, /*replace_files=*/true, 0)`（`engine/patches/mod_loader.py:63`），
  在任何场景加载之前。
* `.tscn` 里的 `[ext_resource type="Shader" uid="uid://lw5xygnodmcb" path="res://shaders/vfx/…"]`
  最终仍按路径加载：`ResourceLoader::_validate_local_path()` 把 uid 翻成路径
  （`core/io/resource_loader.cpp:508-513`），所以拿到的是 mod 版。

做法：mod 的 `.pck` 里放**根级** `shaders/vfx/particles_floor_collision.gdshader`（内容 = A.2），
清单可以不写 `autoload`（`autoload`/`script` 为空时只跳过注册，pack 照样挂上）。

注意：`scripts/build_mod_pck.py` 现在**强制**打 `mods/<id>/` 前缀（`prefix = f"mods/{mod_id}/"`），
只能做"新增"不能做"覆盖"，需要给它加一个 `--prefix ""`（或 20 行的 `scripts/pack_override.py`）。

| 项 | 结论 |
|---|---|
| 视觉变化 | 无（同 A） |
| 是否要改 PCK | **不改**；Steam 包/diet 包升级后 mod 还能复用 |
| 缓存失效 | 同 A |
| 风险 1 | mod 依赖：多一个必须在 `mods/` 里的东西，AOT 频道也支持资源 mod（`docs/modding.md` 表一） |
| 风险 2 | 上游若把 shader 改名/改路径，mod 静默失效，表现是"又开始卡 1.4 s"，不会报错 |
| 风险 3 | 需一次设备验证 uid→path 那条链（理论上成立，但没实测过覆盖 `.gdshader`；md 里实测的是 `.remap` 覆盖 `.scn`） |
| 回退 | 删掉/禁用 mod |

### 方案 C：黑名单（不建议）

要牺牲的正是"钱币/碎石落地"这类最显眼的效果：

* `treasure_room` 的 `GoldExplosion`（**500** 粒，宝箱开箱金币）
* `vfx_coin_explosion_{small,regular,jumbo}` 的 `Coins`（4/10/30）
* `vfx_rock_shatter` 的 `rock`、`vfx_sandy_impact` 的 `rock`、`vfx_slime_impact` 的 `clumps`/`droplets`、`vfx_blood_wall` 的血溅

收益 = 一次冷启动 1.4 s；代价 = 9 个粒子节点直接消失，而且**目前没有现成的黑名单管线**
（auto 探针是全量枚举，`scripts/` 里没有 vfx skip list），要新写一处挂钩。

结论：只有 A/B 都落不了地时才考虑。收益/代价比最差。

### 方案排序

1. **A**（改 PCK 文本）：改动面最小、收益确定、可回退、可离线验证、与已有 `*PSC_PIPE` 日志直接对账。
2. **B**（mod 覆盖）：不动 1.09 GB 包、跨版本可复用，适合把 A 做成"上游更新后自动再生效"的长期形态；
   前提是给 `build_mod_pck.py` 加根级前缀 + 一次设备实测。
3. **C**（黑名单）：不推荐。

## 5. 一个必须复核的疑点（不影响方案 A）

4 次冷测的 `*PSC_PIPE` 都落在**一帧 dt≈10–33 ms 的日志块**里（`perfAV:1423` 属 `SPIKE f=643`、
`perfAC:1436` 属 `f=721`、`perfAW:1552` 夹在 5–12 ms 的 `§draw` 之间），同会话最大的帧只有
1140–1359 ms，而且都是 canvas PSO（`pso=C4`）或别的粒子管线，**没有一条对得上这 1.4 s**。
而 `particles_storage.cpp:1775-1778` 的注释明确写着 "同步、故意的，挪到线程会崩"。

两者对不上，只剩两种解释：

1. 这次建管线发生在**后台加载线程**（场景/材质 `load_threaded_request`）：吃的是"这个 VFX 准备就绪"
   的延迟，不是帧时间 —— 与"日志里没有 `PROPSET GPUParticles2D.process_material` 包裹"一致；
2. `dt` 采样漏了这一帧。

不管是哪种，方案 A 的价值都成立（少 1.45 s 冷路径 CPU），但**"用户感知到的是 1.4 s 冻结还是
1.4 s 延迟出现"必须上设备用帧时间戳复核一次**——这次的结论只到静态分析。

## 6. 复核命令

```bash
# 1) 全包只有 1 个 particles shader
py build/x/scan_pshaders.py build/pck/SlayTheSpire2.diet.pck | head -3

# 2) 谁引用它
py build/x/scan_refs.py build/pck/SlayTheSpire2.diet.pck particles_floor_collision

# 3) 9 个材质 + turbulence_enabled
py build/x/scan_floor_table.py build/pck/SlayTheSpire2.diet.pck

# 4) 历史冷/热数据
grep -h "len=34000" build/x/*.log

# 5) 仅剩的大鱼
grep -o "PSC_PIPE [0-9.]*" build/x/perfAW.log | awk '$2>200'

# 6) 生成/校验改后文件
py build/x/make_slim_shader.py
```

## 7. 附：辅助脚本（本次新建，只读）

| 文件 | 作用 |
|---|---|
| `build/x/scan_pshaders.py` | 扫 `.gdshader` / `.tscn` 内嵌 `Shader`，找 `shader_type particles` |
| `build/x/scan_refs.py` | 全文引用扫描（含 `.dll`） |
| `build/x/scan_floor_use.py` | 早期草稿（材质参数 + 节点匹配） |
| `build/x/scan_floor_table.py` | 上面那张 9 材质表的生成器 |
| `build/x/make_slim_shader.py` | 生成 `floor.slim.gdshader` 并打印 sha256/md5/字节数 |
| `build/x/pshaders/floor.gdshader` | 从 diet PCK 原样导出的当前版本（38428 B） |
| `build/x/pshaders/floor.slim.gdshader` | 方案 A 的目标文件（34851 B） |
