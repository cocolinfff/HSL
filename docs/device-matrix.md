# 机型矩阵与预测

数据来源：同一份诊断 HAP 内容（`loader/execmem-probe`，A/B/C 三包仅签名与权限声明不同；
`loader/probe` 的合并运行时包）。判定项是 `mprotect(匿名页, RW→RX)` 是否成功——它决定
CoreCLR 能否 JIT，也就是 C# 游戏与 .NET mod 能否运行。

## 1. 实测

| 设备 | 型号 | 类型 | 系统 | release 签名 | debug 签名 |
|---|---|---|---|---|---|
| MateBook Fold S | SPN-W52 | 2in1 | 7.0.0.109 | ✅ 通过 | 未测 |
| Mate 90 | HLS-AL00 | 手机 | 7.0.0.111 | ❌ `EINVAL` | ✅ 通过 |
| Mate 90 Air | SUP-AL91 | 手机 | 7.0.0.111 | ❌ `EINVAL` | ✅ 通过 |
| OSTA O1 Pro | ACO-AL00 | 手机 | 7.0.0.111 | ❌ `EINVAL` | ✅ 通过 |
| Mate 90 Pro Max | CMM-AL00 | 手机 | 7.0.0.111 | ❌ `EINVAL` | 未测 |
| Pura 90 Pro Max | SCA-AL00 | 手机 | 7.0.0.105 | ❌ `EINVAL` | 未测 |
| Pura 90 Plus | — | 手机 | — | ❌ `EINVAL` | ❌ `EINVAL` |
| 畅享 100pm | — | 手机 | — | ❌ `EINVAL` | ❌ `EINVAL` |

补充：合并运行时形态（`libcoreclr.so` 等全部在 HAP `libs/`、无 ELF 装载器）在 release 手机
上同样失败，卡在 PAL 提交 RWX 页：

```
[pal-ohos] VIRTUALCommitMemory mprotect FAILED ... nProtect=7 ... errno=22
[fatal] signal 11 si_code=2 addr=0x5d77700000
```

## 2. 从数据能得出的规律

1. **release + 手机 = 失败**：5 个机型、3 个系统版本，无一例外。决定因素是签名形态与设备
   类别，不是机型档次、不是系统补丁级别、不是权限声明（A/B 对照逐项相同）。
2. **release + 2in1 = 通过**：仅 1 台，样本少，但方向与华为文档一致（该权限 Supported
   devices 为 PC/2in1 | Tablet）。
3. **debug 不可预测**：3 台通过、2 台失败，与系统版本、价位、是否开发者模式都没有可归纳的
   对应关系。可用作开发/内测，不能作为分发形态。
4. **平板（tablet）目前没有实测数据**，只有文档上的支持声明。

## 3. 预测

按“设备类别 + 签名形态”外推，而不是按机型：

| 设备类别 | release | debug | 置信度 |
|---|---|---|---|
| 手机（Mate / Pura / nova / 畅享 / 折叠屏手机） | ❌ 预期失败 | 不确定 | 高（5/5 实测一致，且是策略层拒绝） |
| 平板（MatePad 各系列） | ✅ 预期通过 | 未测 | 中（文档支持 + 2in1 实测，缺少平板实测） |
| 二合一 / PC（MateBook 系列） | ✅ 预期通过 | 未测 | 中高（1/1 实测 + 文档支持） |

结论性判断：**手机不因机型而例外，而是整类不支持**。因此“哪些手机能跑”这个问题的答案
是“release 下没有”；需要验证的只剩平板这一类。

## 4. 发布前必须补的一次实测

平板的唯一用途是把“中置信度”变成“已确认”：在任意一台 MatePad 上安装
`build/release/execmem-probe/hsl-probe-A-release-acl.hap`（release + 声明 ACL），点一次
Run test，看 `anon_rw_then_rx`：

- `OK` → `deviceTypes = tablet, 2in1` 的 3.2.2 可以直接发；
- `FAIL` → 这一版只能在 2in1 上发布，平板要从 `deviceTypes` 中移除，并把结论补进本文档。

## 5. 复生产物

| 包 | 用途 |
|---|---|
| `hsl-probe-A-release-acl.hap` | release + 声明 ACL（与上架形态一致） |
| `hsl-probe-B-release-noacl.hap` | release + 不声明（证明声明无关） |
| `hsl-probe-C-hokit-acl.hap` | debug + 声明（当前能跑的形态） |
| `hsl-jitprobe-merged-release-signed.hap` | 合并运行时形态，验证“放进 HAP 也救不了 JIT” |

全部在 `build/release/execmem-probe/`，附 `SHA256SUMS.txt` 与各包说明。
