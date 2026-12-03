# HSL — Slay the Spire 2 for HarmonyOS PC

一个 HarmonyOS PC 上的《杀戮尖塔 2》启动器与运行时。仓库只包含 HSL 自己的代码：
壳（ArkTS）、运行时打包、引擎补丁、mod 与工具。游戏数据、引擎和 SDK 都不入库。

## 结构

```
launcher/            ArkTS 工程：启动器壳（entry）+ 游戏进程（runtime），同一个 bundle
loader/              P2 的 CoreCLR / ELF loader：elf/ 公共代码，probe/ 探针 HAP
engine/patches/      引擎补丁脚本
                     compat_gdextension.py  原版 PCK 的 Android 库回退
                     mod_loader.py          挂载 mods/*.pck + autoload
scripts/             构建、打包、签名、推送（_hsl_env.py 是路径入口）
host-template/       hvigor 模板（node_modules 由 bootstrap_host.py 提供）
mods/hsts_tuning/    渲染倍率 / 特效密度 mod 源
docs/                设计、可行性、mod、联机（PLAN.md 是迁移记录）
```

构建产物全部落在 `build/`（git 忽略）：`launcher` HAP、`runtime-pack`、
`hap-payload`、签名 profile 等。

## 快速开始

```bash
cp hsl.env.example hsl.env          # 改 SDK / JDK / 游戏目录
py -3 scripts/bootstrap_host.py --from <已有 hvigor 工程>  # 一次性 node_modules
py -3 -I scripts/build_launcher.py  # 壳 HAP，约 1.4 MB
```

带引擎的调试 HAP 需要先把 `libgodot.so`、`sts2.so`、FMOD/Spine 等放进
`build/hap-payload/`（`HSL_PAYLOAD` 可指向别处），然后：

```bash
py -3 -I scripts/build_launcher.py --with-devhost
```

签名用本机 HoKit 调试证书：

```bash
HOKIT_P12_PWD=... py -3 scripts/sign_hap_hokit.py --hap <hap> --bundle com.sts2ohos.hsl
```

安装、设备调试、签名密码与常见错误码见本机的 `LOCAL_NOTES.md`（git 忽略）。

## 设计要点

- **游戏数据零修改**：Steam 的 `SlayTheSpire2.pck` 原样使用；GDExtension 的
  `openharmony.*` 缺失由引擎兼容层回退到 Android arm64 库（`engine/patches/`）。
- **运行时是数据**：pack 为 zip + `runtime.json`（逐文件 sha256），由壳下载 /
  导入 / 局域网推送，装进 `个人/下载/HSL`，不经过系统安装。
- **mod 是附加 PCK**：引擎启动时挂载 `<files>/mods/*.pck` 并注册 autoload，
  不改游戏包（`engine/patches/`）。
- **联机中转**：AOT 载荷读 `HSTS_MP_HOST`（源码补丁在父项目的 `patches/`），
  壳把实例的联机地址写到 `<files>/mp_host.txt`，PC 端跑 HstsRelay。

## 状态

- 原版 PCK 可进菜单、进局，Spine/FMOD 正常，60 FPS。
- 壳：实例 / 运行时 / 导入 / 日志页面可用；运行时 pack 安装与 LAN 推送可用。
- 未完成：零安装 loader（CoreCLR `coreclr_initialize`、TLS/TLSDESC），目前引擎
  仍在 runtime HAP 里。
