# Canvas 管线明细（专家 Q1 第一步产出）

方法：在 `RendererCanvasRenderRD::CanvasShaderData::_create_pipeline` 打开
`PRINT_PIPELINE_COMPILATION_KEYS`（`servers/rendering/renderer_rd/pipeline_hash_map_rd.h:36`），
并把 shader 代码 sha 与 blend 一起打印（`renderer_canvas_render_rd.cpp:1513`），
打印用 `HSLPerf::enabled()` 门控，所以只有存在 `user://hsl_perf.on` 时才输出。
输出走 hilog（tag `LIB_GODOT`），不是 `stdout.log`：

```
hdc shell "hilog -x -T LIB_GODOT" | grep -a "HASH:" 
```

## 一次自动对局（含出牌）抓到的 51 条新管线

字段分布：

| 字段 | 分布 | 含义 |
|---|---|---|
| `variant` | QUAD 27 / **ATTRIBUTES 20** / NINEPATCH 4 | `0=QUAD 1=NINEPATCH 2=PRIMITIVE 3=PRIMITIVE_POINTS 4=ATTRIBUTES 5=ATTRIBUTES_POINTS` |
| `fb_format` | **4：48 / 5：3** | 确有第二种帧缓冲格式（3 条），与专家预判一致 |
| `vertex` | `-1`：31 / 288230376151711746：12 / …747：6 / …751：2 | `-1` = 无顶点缓冲；其余是 3 种 canvas **mesh** 顶点格式 |
| `primitive` | 5（全部） | `RENDER_PRIMITIVE_TRIANGLES` |
| `lcd` | 0（全部） | 未用 LCD 次像素混合，这一维可忽略 |
| `blend` | 0：37 / 1：12 / 5：2 | 混合模式（MIX / ADD / …） |
| `sha` | 各 1–3 次，另有一个 `e3b0c44298fc`（空 shader 的 sha） | 说明这 51 条**主要是不同 shader × 变体**，不是同一 shader 的重复 |

## 由此得到的收敛机会（按性价比）

1. **`fb_format=5` 的 3 条**：找出谁用了非主视口格式（`CanvasGroup` / `BackBufferCopy` /
   `SubViewport` / MSAA），能统一到 4 就能省 3 条/会话并消除一类"新组合"。
2. **`variant=ATTRIBUTES` 占 20 条**（配 3 种 mesh 顶点格式）：2D mesh 路径（粒子 draw pass、
   Spine、trail）每出现一种顶点格式就多一条管线。若能把 canvas mesh 的顶点格式统一
   （或把 ATTRIBUTES 折叠成 QUAD + 顶点属性统一布局），单这一项就能砍掉约 1/3 的新管线。
3. **`variant=NINEPATCH` 4 条 + `blend` 3 种**：属于"静态变体爆炸"的典型，专家建议把
   `USE_LIGHTING`/`USE_NINEPATCH`/`USE_ATTRIBUTES` 折叠为运行期分支；本表说明 NINEPATCH 只有 4 条，
   优先级低于 ATTRIBUTES。
4. `lcd` 全为 0、`primitive` 全为 5 → 这两维不需要动。

## 下一步（待做）

- 单独跑一次**只打一张卡**（`hsl_cardtest`，把 autoslay 关掉），把 `HASH:` 行按时间切片，
  得到"这张卡带来的 12 条"精确清单，再按上述 1/2 收敛。
- 采集方法已固化：`PRINT_PIPELINE_COMPILATION_KEYS=1` + `HSLPerf::enabled()` 门控，
  正常游玩（无 `hsl_perf.on`）不会打印。
