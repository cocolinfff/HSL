# HSL — Slay the Spire 2 for HarmonyOS PC

在 HarmonyOS PC 上运行《杀戮尖塔 2》：一个约 1.7 MB 的 ArkTS 启动器 + 一个可导入的
运行时（引擎 + NativeAOT 游戏载荷）+ 一份瘦身过的游戏 PCK。仓库只放 HSL 自己的代码，
游戏数据、引擎二进制、SDK 与签名材料都不入库。

当前发布：**1.0**（`versionCode 7000045`），产物在 `build/release/`（git 忽略），
清单与安装步骤见 `docs/10-release-1.0.md`。

## 结构

```
launcher/            ArkTS 工程：启动器壳（entry）+ 游戏进程（runtime），同一 bundle
loader/              CoreCLR / ELF loader：elf/ 公共代码、shim/、probe/ 探针 HAP
engine/patches/      引擎补丁脚本
                     compat_gdextension.py  原版 PCK 的 Android 库回退
                     mod_loader.py          挂载 mods/*.pck + autoload + 全局类表保护
scripts/             构建、打包、签名、推送、PCK 工具（_hsl_env.py 是路径入口）
host-template/       hvigor 模板（node_modules 用 bootstrap_host.py 或 HSL_HOST_TEMPLATE）
mods/hsts_tuning/    渲染倍率 / 特效密度 mod 源
docs/                设计、可行性、mod、联机、发布与交接文档
tools/godot_diet/    headless Godot 工程（PCK 瘦身脚本的宿主）
```

构建产物全部落在 `build/`（git 忽略）：`hsl/launcher` 的 HAP、`runtime-pack`、
`hap-payload` / `payload-beta`、`pck/`、`release/`、签名 profile 等。

## 快速开始

```bash
cp hsl.env.example hsl.env          # 改 SDK / JDK / 游戏目录
py -3 scripts/bootstrap_host.py --from <已有 hvigor 工程>   # 一次性 node_modules
py -3 -I scripts/build_launcher.py --with-devhost           # 壳 + 运行时 HAP
py -3 -I scripts/build_runtime_pack.py --id sts2-lan        # 可导入的运行时包
```

`libgodot.so`、`sts2.so`、FMOD/Spine 等二进制放 `build/hap-payload/`（或用
`HSL_PAYLOAD` 指向别的目录，例如 `build/payload-beta`）。签名：

```bash
HOKIT_P12_PWD=... py -3 scripts/sign_hap_hokit.py --hap <hap> --bundle com.sts2ohos.hsl
```

设备调试、签名密码与安装错误码见本机 `LOCAL_NOTES.md`（git 忽略）。

PCK 瘦身与 mod 体检：

```bash
py -3 -I scripts/pck_diet.py --pck "<Steam>/SlayTheSpire2.pck"
py -3 -I scripts/pck_mod_check.py --base <pck> --mod <mod.pck>
```

## 设计要点

- **游戏数据零修改**：Steam 的 `SlayTheSpire2.pck` 原样使用；GDExtension 的
  `openharmony.*` 缺失由引擎兼容层回退到 Android arm64 库（`engine/patches/`）。
- **运行时是数据**：pack 为 zip + `runtime.json`（逐文件 sha256），由壳下载 /
  导入 / 局域网推送，装进 `个人/下载/HSL`，不经过系统安装。
- **mod 是附加 PCK**：引擎启动时挂载 `<files>/mods/*.pck`，有 `autoload` 的注册为
  单例；挂载前后会快照/恢复 `global_script_class_cache`，避免 mod 包覆盖掉游戏的
  72 个全局脚本类（`engine/patches/mod_loader.py`）。
- **联机中转**：AOT 载荷（`sts2.so`）内含 `LanMultiplayerPatches`，读
  `HSTS_MP_HOST`；壳把实例的联机地址写到 `<files>/mp_host.txt`，PC 端跑
  `HstsRelay.exe`。

## 状态

- **可用**：原版/diet PCK 进菜单、进局、60 FPS；Spine/FMOD 正常；资源覆盖型
  Workshop PCK mod（如「劣人TV」）已真机验证；联机中转链路已打通（需 PC 端中继）。
- **不可用**：`.dll` mod 与依赖游戏 `ModManager` 注册的新增内容 —— 运行时是
  NativeAOT，无法加载程序集。分析见 `docs/05-runtime-hybrid.md`、
  `docs/08-coreclr-blocker.md`；交叉编译方案与交接见 `docs/09-coreclr-build-handoff.md`。
- **已完成（待整机验证）**：引擎从 runtime pack 启动。安装单元只有一个 **3.3 MB** 的
  HAP（启动器 + `:game` 进程 + `hsl_elf` loader），引擎与游戏载荷在 74.8 MB 的 pack
  里，换引擎不经过安装。细节见 `docs/11-runtime-pack-engine.md`。
