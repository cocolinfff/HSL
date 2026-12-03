# 项目状态对齐（2026-12-03）

一句话：**一个启动器 HAP + 两个 zip 运行时（稳定 / DLL mod 测试）+ 一个 diet 游戏包**。
安装单元只有 3.3 MB，引擎与载荷都在 zip 里。

## 1. 交付物

| 文件 | 大小 | 用途 | 状态 |
|---|---|---|---|
| `hap/hsl-launcher-1.0.hap` | 3.3 MB | 唯一安装包：启动器 UI + `GameAbility`（`:game` 进程）+ `hsl_elf` loader + `libc++_shared` | 构建完成，**待整机验证** |
| `runtime/runtime-sts2-stable-1.1.0.zip` | 74.8 MB | 稳定运行时：引擎（含局域网联机补丁）+ NativeAOT 载荷 + FMOD/Spine + libc++ | 构建完成，loader 已单独验证，**待整机验证** |
| `runtime/runtime-sts2-beta-1.2.0-dllmod.zip` | 89.7 MB | 测试运行时：在上面基础上加入 `libcoreclr`/`libclrjit`/`libSystem.*` + 64 MB 托管 BCL，供 DLL mod 试验 | 载体就绪；**托管运行时本身仍阻塞**（见 §4） |
| `game/game-diet-1.0.zip`（另有等价 `.pck`） | 710.5 MB / 1089.7 MiB | diet 游戏数据（ASTC 重编码，资源路径与原版一致） | 已验证（设备上跑进主菜单） |
| `relay/HstsRelay-win-x64.zip` | 31.0 MB | PC 端联机中转（需 Steam 在线） | 已验证可用 |
| `SHA256SUMS.txt` / `RELEASE.md` | — | 校验值与安装说明 | 已更新 |

命名规则：`hsl-launcher-<major>.<minor>.hap`、`runtime-sts2-{stable|beta}-<semver>.zip`、
`game-diet-<ver>.{zip,pck}`。pack 的 id 与文件名一致（`sts2-stable` / `sts2-beta`），
壳通过 `runtimes/active.json` 选择其中一个，两个 pack 可以并存。

## 2. 架构（已定型）

```
hsl-launcher.hap (3.3 MB)          runtime pack (zip, 不安装)
├─ EntryAbility  (启动器 UI)   ──▶  <pack>/libs/libgodot.so   ← hsl_elf 三阶段装载
├─ GameAbility   (":game" 进程)      <pack>/libs/libfmod, libspine, libc++_shared
└─ libentry.so   (hsl_elf loader)    <pack>/payload/sts2.so   ← 引擎经 HSL_ELF_LOADER 钩子加载
```

- 安装单元不含引擎，换引擎 = 换 zip，不碰 `versionCode`，也没有多模块配对问题。
- `GameAbility` 仍跑独立进程（`module.json5` 的 `abilities[].process = ":game"`）。
- `OS_Unix::open_dynamic_library` / `close_dynamic_library` /
  `get_dynamic_library_symbol_handle` 由 `engine/patches/elf_loader.py` 加了 env 门控钩子
  （`HSL_ELF_LOADER`、`HSL_PACK_LIBS`），未设置时行为与原生完全一致。

## 3. 验证状态

已确认（真机）：

- 引擎从 pack 装载：`libc++_shared → libgodot.so`（83.9 MB，`unsupported_relocs=0`）→
  `libspine`（`unresolved=0`），TLS/TLSDESC/emutls 自测通过。
- diet PCK 进主菜单、`Project FPS: 60`、FMOD/Spine 正常。
- 资源覆盖型 Workshop PCK mod（「劣人TV」）可用；`libgodot` 里 95 个未解析符号全是
  OHOS 平台 API，真实进程里由 libentry 链接的系统库提供。

待办（设备上线即可做，约 15 分钟）：

1. 安装 `hsl-launcher-1.0.hap`（本次会顺带移除遗留的 `runtime` 模块）。
2. 导入 `runtime-sts2-stable-1.1.0.zip`，`active.json` 指向 `sts2-stable`。
3. 启动到主菜单 → 检查 `HSL engine from pack`、FMOD、FPS；再验一次劣人 mod。

## 4. DLL mod（beta 通道）

beta pack 已经带上 CoreCLR 载体，但**托管运行时本身仍不可用**：

- 内核只允许**匿名页**可执行（RWX 或 RW↔RX），拒绝文件页可执行 → 官方 CoreCLR 的
  两条原生路径（`WXE=0` 请求 RWX、`WXE=1` 用 memfd 翻 RX）都被封死；
- **补丁版 CoreCLR 已构建完成**（`loader/coreclr/ohos-coreclr.patch`，产物在
  `build/hsl/runtime/native/`，`sts2-beta` pack 已带上 `libclrgc/libhostfxr/libhostpolicy`）；
  设备验证与后续接入见 `docs/13-coreclr-integration.md`。

因此 beta pack 的作用是：一旦补丁版 `libcoreclr.so` 就绪，直接替换 pack 内文件即可测试
DLL mod，不需要重装任何东西。

## 5. 开源计划（设备验证后执行）

**先做**（不依赖设备）：

- [x] `LICENSE`（MIT）、`THIRD_PARTY_NOTICES.md`（Godot/.NET/FMOD/Spine/amcl/游戏数据）
- [x] 仓库不含密钥：`hsl.env`、`LOCAL_NOTES.md`、`*.p12/*.p7b/*.cer` 均在 `.gitignore`
- [x] `build/` 全忽略；`docs/` 全部纳入版本管理
- [ ] README 补“从零构建”检查清单（SDK/JDK/Godot 源码/Steam 数据各自的来源）
- [ ] 把 `engine/patches/` 的补丁列表与引擎版本固定写进 `docs/`（可复现）

**发布前必须确认**：

- [ ] 再跑一次密钥扫描：`git log -p | grep -iE 'p12|P12_PWD|password'`，确认没有历史泄漏
- [ ] 确认二进制分发边界：FMOD/Spine/游戏数据是否可再分发（若不可，只发布源码 +
      启动器 HAP，pack 由用户本地生成，`docs/11` 里已有生成步骤）
- [ ] 决定仓库形态：单仓库（现状）还是拆 `loader/` 为独立子项目
- [ ] CI 草案：`pck_mod_check.py`、`check_runtime_pack.py`、Python 语法与 lint；
      引擎/loader 构建需要 SDK，先不放进公共 CI

**开源后优先补的文档**：

- `CONTRIBUTING.md`（mod 兼容性判定流程、如何跑 `pck_diet.py`、如何报设备问题）
- `docs/02-mods.md` 里补“为什么需要 `ModManager` 注册”的实例；
- 一个“最小复现”模板：设备型号 / 系统版本 / pack id / `hsl_elf` 日志。

## 6. 版本对应

| 层 | 版本 |
|---|---|
| 启动器 HAP | 1.0（`versionCode 7000065`） |
| 稳定 pack | `sts2-stable` 1.1.0 |
| 测试 pack | `sts2-beta` 1.2.0-dllmod |
| 游戏数据 | diet 1.0（源：Steam 2156859618 B，输出 1089658432 B） |
| 引擎 | Godot 4.5.1 + `engine/patches/`（compat_gdextension、mod_loader、elf_loader） |
