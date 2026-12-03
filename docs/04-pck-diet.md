# PCK diet (textures / fonts / boot splash)

Goal: one shippable pack, < 1 GiB on disk, native GPU formats for Maleoon.

## Rules

| 内容 | 处理 |
|---|---|
| `.ctex` ≥3000px 长边 | 缩到 2560，ASTC 8x8 |
| `.ctex` <256px | ASTC 4x4（图标/小 UI 保持锐利） |
| 其它 `.ctex` | ASTC 8x8 |
| 字体 | 只留简中 + 拉丁：删 `CJKjp`/`CJKtc`/`Gyeonggi`/`SourceHanSerifTC` |
| 本地化 | 只留 `eng` + `zhs` |
| 其它 | 删 `debug_audio/`、`*.md`、`RiderTestRunner`、`character_icon_deprecated*`、`test_subject*`、`boot_sequence.png` |
| 启动 | `project.binary` 里 `application/boot_splash/show_image=false` |

纹理文件名和 `.import` 不变，只改 `.ctex` 内部格式，因此资源引用无需改动。
原版 BC7/BC3 在 Maleoon 上不可用（引擎会转 RGBA8）；ASTC 是原生格式，同时消掉
2455 个 PNG-in-ctex 的解码开销。

## 结果

| 类别 | 原版 | diet |
|---|---|---|
| 纹理 | 1267 MiB | **404 MiB** |
| 字体 | 380 MiB | **146 MiB** |
| FMOD bank | 351 MiB | 351 MiB |
| Spine | 20 MiB | 20 MiB |
| 其它 | 40 MiB | 20 MiB |
| **PCK** | **2058 MiB** | **941 MiB** |
| deflate(6) | — | **652 MiB** |

条目 17392 → 16376。全部 md5 校验通过；Godot 能挂载并解码新的 ASTC 纹理。

## 复现

```bash
# 一次性：把官方 Godot 4.5.1 win64 放到 build/tools/
py -3 -I scripts/pck_diet.py --pck "<Steam>/SlayTheSpire2.pck"
# 只重打包（纹理已编码在 build/diet/out）：
py -3 -I scripts/pck_diet.py --pck "<Steam>/SlayTheSpire2.pck" --skip-encode
```

输出 `build/pck/SlayTheSpire2.diet.pck`；Steam 安装始终只读。

## 已知取舍

- JP/KR/繁中 UI 会回退到简中字体；对应本地化已删除。
- 大图缩到 2560 且 8x8，背景/卡面会有轻微软化。
- 主菜单的 MegaCrit logo 动画保留（1.7MB）：场景脚本是编译产物，
  改场景风险高；开场 splash 已关闭，logo 动画可在设备上验证后用 mod 跳过。
