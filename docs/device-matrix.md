# 机型矩阵与预测

数据来源：同一份诊断 HAP 内容（`loader/execmem-probe`，A/B/C 三包仅签名与权限声明不同；
`loader/probe` 的合并运行时包）。判定项是 `mprotect(匿名页, RW→RX)` 是否成功——它决定
CoreCLR 能否 JIT，也就是 C# 游戏与 .NET mod 能否运行。

## 0. 结论与当前口径

手机端只有**部分较新设备**允许应用申请可执行匿名内存；在 release 签名下实测的多款手机都会被内核拒绝
（`mprotect(匿名页, RW→RX)` 返回 `EINVAL`），平板与二合一不受影响。

因此当前口径是：

- `deviceTypes` **仍保留 `phone`**——部分设备可用，其余设备至少能安装并启动启动器；
- **暂不把手机兼容作为发布承诺**，也不为手机单独做适配（限制来自系统策略，应用侧无法绕过）；
- release 发布范围的实际取舍见 `docs/aot-route.md` 与 `scripts/build_release.py` 的 `--devices`。

## 1. 实测

| 设备 | 型号 | 类型 | 系统 | release 签名 | debug 签名 |
|---|---|---|---|---|---|
| MateBook Pro S | — | 2in1 | API 26 | — | ✅ 3.1 实测：完整游戏 + 4 个 DLL Mod |
| MateBook Fold S | SPN-W52 | 2in1 | 7.0.0.109 | ✅通过 | ⭕预测通过 |
| MatePad Air | WKI-W10 | 平板 | 7.0.0.111 | ✅通过 | ⭕预测通过 |
| MatePad Mini | MLR-AL10 | 平板 | 6.1.0.125 | ✅通过 | ⭕预测通过 |
| Mate 90 | HLS-AL00 | 手机 | 7.0.0.111 | ❌`EINVAL` | ✅ 通过 |
| Mate 90 Air | SUP-AL91 | 手机 | 7.0.0.111 | ❌ `EINVAL` | ✅ 通过 |
| OSTA O1 Pro | ACO-AL00 | 手机 | 7.0.0.111 | ❌ `EINVAL` | ✅ 通过 |
| Mate 90 Pro Max | CMM-AL00 | 手机 | 7.0.0.111 | ❌ `EINVAL` | ⭕预测通过 |
| Pura 90 Pro Max | SCA-AL00 | 手机 | 7.0.0.105 | ❌ `EINVAL` | ⭕预测通过 |
| 畅享 100 Pro Max | — | 手机 | — | ❌ `EINVAL` | ❌ 预测失败 |
| Pura 90 Plus | — | 手机 | — | ❌ `EINVAL` | ❌ `EINVAL` |
| Mate 80 Pro | — | 手机 | — | ❌ `EINVAL` | ❌ `EINVAL` |
| Mate 80 | — | 手机 | — | ❌ `EINVAL` | ❌ `EINVAL` |
| nova 16 | — | 手机 | — | ❌ `EINVAL` | ❌ `EINVAL` |
| x86_64 模拟器 | — | 模拟器 | — | — | —（缺 ARM64 原生库，`9568347`） |

补充：合并运行时形态（`libcoreclr.so` 等全部在 HAP `libs/`、无 ELF 装载器）在 release 手机
上同样失败，卡在 PAL 提交 RWX 页：

```
[pal-ohos] VIRTUALCommitMemory mprotect FAILED ... nProtect=7 ... errno=22
[fatal] signal 11 si_code=2 addr=0x5d77700000
```

README 的兼容性警告与矩阵与本文保持一致；README 只列结论，逐机型证据、复现方法与判据留在本文。

## 2. 从数据能得出的规律

1. **release + 手机 = 失败**：目前 8 个机型（Mate 80 / Mate 80 Pro / Mate 90 系列 /
   Pura 90 系列 / nova 16 / 畅享 100 系列 / OSTA），跨 6.1 与 7.0 两个系统分支，无一例外。
   决定因素是签名形态与设备类别，不是机型档次、不是系统补丁级别、不是权限声明
   （A/B 对照逐项相同）。
2. **release + 平板/2in1 = 通过**：MateBook Fold S（2in1）、MatePad Air、MatePad Mini
   共 3 台，覆盖 6.1.0.125 与 7.0.0.109/111，方向与华为文档一致（该权限 Supported
   devices 为 PC/2in1 | Tablet）。
3. **debug 不可预测**：Mate 90 / 90 Air / OSTA 通过，Pura 90 Plus、畅享 100、Mate 80
   家族失败；与系统版本、价位、是否开发者模式都没有可归纳的对应关系。可用作开发/内测，
   不能作为分发形态。
4. 平板与 2in1 两类均有实测通过样本，手机类跨多个系统分支稳定失败。

## 3. 预测

按“设备类别 + 签名形态”外推，而不是按机型：

| 设备类别 | release | debug | 置信度 |
|---|---|---|---|
| 手机（Mate / Pura / nova / 畅享 / 折叠屏手机） | ❌ 预期失败 | 不确定 | 很高（8/8 实测一致，且是策略层拒绝） |
| 平板（MatePad 各系列） | ✅ 预期通过 | ⭕ 预期通过 | 高（2/2 实测，含 6.1 与 7.0） |
| 二合一 / PC（MateBook 系列） | ✅ 预期通过 | ⭕ 预期通过 | 中高（1/1 实测 + 文档支持） |

结论性判断：**手机不因机型而例外，而是整类不支持**。因此“哪些手机能跑”这个问题的答案
是“release 下没有”；平板与 2in1 三类样本全部通过，可以放心作为发布范围。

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
