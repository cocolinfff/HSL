# Contributing to HSL

HSL 把《杀戮尖塔 2》搬到 HarmonyOS PC：启动器（ArkTS）、运行时宿主、ELF/CoreCLR loader、
一份 OpenHarmony 引擎 fork（子模块 `engine/godot`）与构建脚本。**仓库不含游戏数据、引擎
二进制或签名材料**，所有产物都在本地 `build/` 里生成。

在动代码之前请先读 `README.md` 的「架构」和「合法边界」两节 —— 不要提交游戏文件、
FMOD/Spine 二进制、`.p12/.p7b/.cer`、设备 IP 或 UDID。

---

## 1. 环境准备

```bash
cp hsl.env.example hsl.env       # OHOS_SDK / DEVECO_SDK_HOME / STS2_DIR …（docs/building.md §1）
git submodule update --init --depth 1 engine/godot    # 引擎源码，约 319 MB
py -3 -I scripts/bootstrap_host.py --from <已有 hvigor 工程>   # 或 cd host-template && <DevEco>/tools/node/npm.cmd install
py -3 -I scripts/fetch_runtime.py                     # .NET 9.0.17 linux-musl-arm64 pack
py -3 -I -m py_compile scripts/*.py
```

每个外部输入都必须有一个 `hsl.env` 变量名（`scripts/_hsl_env.py` 里集中解析），新增依赖
时同时更新 `hsl.env.example` 与 `docs/building.md` §1 的总表。

## 1.1 引擎改动怎么提

OpenHarmony 平台层与所有 HSL 钩子都在子模块 `engine/godot` 里（fork
`cocolinfff/godot-hsl-ohos`，分支 `hsl-4.5.1-ohos`，基于上游 `4.5.1-stable`）。
**构建时不再对引擎源码打补丁**，所以引擎改动走两条路：

| 想改什么 | 提到哪 |
|---|---|
| 引擎 / OHOS 平台层 / HSL 钩子 | `cocolinfff/godot-hsl-ohos` 的 `hsl-4.5.1-ohos` 分支，然后在本仓库推进子模块指针 |
| 构建、打包、诊断 | 本仓库 `scripts/` |

引擎侧改动必须满足：

- 在 `engine/godot` 里是**真实 commit**，不提未提交的工作区改动（`engine_sync.py` 会拒绝）；
- 不依赖本机路径，不改写与本次目标无关的文件；
- 提完子模块指针后，`py -3 -I scripts/engine_sync.py` 必须仍旧 `in sync`。

改完引擎请跑一遍：

```bash
py -3 -I scripts/engine_sync.py                 # 干净 clone：子模块工作区无源码改动
py -3 -I scripts/engine_sync.py --engine <独立构建树>   # 两棵树逐字节比对
```

## 2. Mod 兼容性指南

### 2.1 两种 mod

| 类型 | 形态 | 加载者 | 备注 |
|---|---|---|---|
| PCK mod | `<Mod>/*.pck`（可选 `*.json` 清单） | HSL 引擎（`engine/godot` 里的 `HSL_MODS_DIR` 挂载） | 资源覆盖 / 新场景；挂载前后保护 `global_script_class_cache` |
| DLL mod | `<Mod>/*.json` 清单 + `*.dll` | 游戏自己的 `ModManager`（需 CoreCLR 运行时） | C# / Harmony 补丁；AnyCPU IL 可直接跑 |

目录结构（**必须保持相对路径**，不要用 `hdc file send` 逐文件推平）：

```
<instance>/mods/
  BaseLib/                 BaseLib.json, BaseLib.dll, BaseLib.pck
  STS2-RitsuLib/           mod_manifest.json, STS2-RitsuLib.dll,
                           shared/*.dll, compat/0.114.0/*.dll
  RandomForeseer/          RandomForeseer.json, RandomForeseer.dll,
                           lib/0.17.1/*.dll
```

模块化 mod（RitsuLib / RandomForeseer 这类）会按 `compat/<game-version>/`、
`lib/<mod-version>/` 选变体。**目录被压平 = 启动报 `FileNotFoundException`，横幅出现
“检测到错误”**。批量部署请打包保路径：

```bash
cd <mod 目录> && tar -cf /tmp/mod.tar .
hdc file send /tmp/mod.tar /data/local/tmp/
hdc shell "rm -rf <instance>/mods/<Mod>; mkdir -p <instance>/mods/<Mod>; tar -xmf /data/local/tmp/mod.tar -C <instance>/mods/<Mod>"
```

（`-m` 必须加：共享目录上 `tar` 恢复 mtime 会 `Permission denied`。）

### 2.2 程序集架构：什么时候需要改

`scripts/_hslbin.py` 的 `managed_verdict()` 会把每个 DLL 归类：

| 分类 | 含义 | 能否在 arm64 CoreCLR 上跑 |
|---|---|---|
| `anycpu-il` | `Machine=0x014C` + ILONLY（PE32） | ✅ 直接跑 |
| `arm64-il` / `arm64-r2r` | `0xAA64`（或 `0xD11D`） | ✅ |
| `x64-il` | `0x8664` + PE32+ + ILONLY | ⚠️ **暂存时改成 `0xAA64`**（`patch_pe_x64_il_to_arm64`），游戏目录原文件不动 |
| `x64-r2r` | `0x8664` 且非 ILONLY | ❌ 只能改用 arm64 R2R 构建 |

`stage_dotnet.py` 会自动完成 `x64-il` 的重标记；`check_runtime_pack.py` 会把残留的
`x64-il` 判为 fatal，所以**不要手工往运行时 zip 里塞 DLL**。

### 2.3 `ModManager` 怎么找 mod

运行时由游戏自己扫描 `<instance>/mods/`：每个子目录里的 `*.json` 清单被读取
（`Found mod manifest file …`），然后按依赖顺序初始化（`Finished mod initialization for 'X'`）。
HSL 只负责把目录挂进沙箱可读路径并把实例 `release_info.json` 放在实例根目录，
让版本兼容检查有据可依。

## 3. 工具

```bash
# 发布产物上机前的唯一闸门：必须 0 problems
py -3 -I scripts/check_runtime_pack.py --runtime-zip build/release/<label>/hsl-runtime-coreclr.zip --allow-unversioned-coreclr

# PCK 瘦身（丢 CJK 字库/无关资源，保留 eng+zhs）与 mod 体检
py -3 -I scripts/pck_diet.py --pck "<Steam>/SlayTheSpire2.pck"
py -3 -I scripts/pck_mod_check.py --base <pck> --mod <mod.pck>

# 载荷整形（PE 机器字 / musl soname / 0Harmony / exhelper）与 RID 修正
py -3 -I scripts/stage_dotnet.py
py -3 -I scripts/fix_deps.py
```

调试开关：`HSL_DEBUG=1` 打开引擎 `[hsldbg]` 日志（默认只保留错误级），
`COREHOST_TRACE=1` 由宿主自动写到实例 `logs/hostfxr.log`。

## 4. 提 Bug / PR

提交前请自检：

- [ ] `py -3 -I -m py_compile scripts/*.py`
- [ ] `py -3 -I scripts/engine_sync.py` — `in sync`（子模块工作区无源码改动）
- [ ] `check_runtime_pack.py --runtime-zip` 0 problems
- [ ] 没有提交游戏数据 / 二进制 / 证书 / 私钥 / 设备地址 / UDID
- [ ] 新增第三方组件已写进 `THIRD_PARTY_NOTICES.md`

Issue 模板请附：

```
设备型号：           （例如 MateBook Pro S / MOR-M1）
HarmonyOS 版本：     （设置 → 关于本机）
运行时：             coreclr（3.0 唯一频道），HAP versionCode
复现步骤：           1) … 2) …
预期 / 实际：
实例 mod 列表：       mods/ 下的目录名与版本（不要贴路径里的用户名）
附件（脱敏）：
  - stderr.log（宿主日志，含 [hsldbg] / [hsl]）
  - crash.txt（引擎崩溃报告，若存在）
  - hilog -x | grep LIB_GODOT > hilog.log（建议只保留前后 200 行）
  - check_runtime_pack.py 输出
```

**不要**在 issue 里贴签名口令、`.p12`、`user_info.json` 或完整 UDID。

## 5. 代码风格

- Python：3.11+，`from __future__ import annotations`，纯标准库；路径一律走
  `scripts/_hsl_env.py` / `_hslbin.py` 的入口，不要硬编码本机绝对路径（引擎路径用
  `env.ENGINE_REPO` / `env.ENGINE_SRC`）。未配置的输入要报**变量名 + 去哪一节看**，
  不要静默猜一个默认目录。
- `local.properties`、`node_modules`、`bin/`、`obj/` 一律不入库（都由脚本生成）。
- C++（引擎侧）：注释要写**为什么**（OS 限制 / ABI 细节 / 崩溃现场），不要只写“fix”。
- 提交信息用一句话说明行为变化；涉及设备验证的请写清机型、运行时版本与验证结果。

## 6. 许可

提交即表示同意以 MIT 许可（见 `LICENSE`）发布你的贡献。
