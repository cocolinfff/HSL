# CoreCLR 接入：还剩什么

`docs/09`（WSL 交接）已经完成：补丁版 CoreCLR 已构建并落在
`build/hsl/runtime/native/`，源码改动归档在 `loader/coreclr/ohos-coreclr.patch`。
下面是**从“能初始化”到“DLL mod 真正可用”**之间剩下的全部工作，按依赖顺序。

## 阶段 1：确认 CoreCLR 能在设备上初始化（阻塞：设备离线）

探针已用新库重新打包（`build/hsl/probe/hsl-probe-unsigned.hap`，132 MB，含引擎
用于 loader 自测）。设备回来后：

```bash
py -3 scripts/sign_hap_hokit.py --hap build/hsl/probe/hsl-probe-unsigned.hap \
  --bundle com.sts2ohos.hslprobe --connect <ip>:<port>
hdc file send build/hsl/probe/hsl-probe-unsigned-hokit-signed.hap /data/local/tmp/probe
hdc shell "bm install -r -g -p /data/local/tmp/probe/hsl-probe-unsigned-hokit-signed.hap"
hdc shell "aa start -a ProbeAbility -b com.sts2ohos.hslprobe"
hdc file recv /data/app/el2/100/base/com.sts2ohos.hslprobe/files/probe.log build/probe.log
```

判据：

- ✅ `coreclr_initialize rc=0x0` + `managed Run() returned 49`（Harmony prefix/postfix 命中）
- ❌ 仍 `0x8007000E`：读 `stderr.log` 里的 `[pal-ohos]` 行——补丁已经打开了失败点诊断
  （`VIRTUALCommitMemory` / `VirtualProtect` 的 addr/size/nProtect/flags/errno）

这一关不过，下面全部无意义。

## 阶段 2：把游戏切到托管运行时

现在引擎走的是 AOT 回退（`sts2.so`）。切到 `hostfxr → coreclr → 加载 sts2.dll`
需要：

1. **pack 里补齐托管载荷**（新增 `managed/`）：
   - 来自 Steam `data_sts2_windows_x86_64/` 的 `sts2.dll`、`GodotSharp.dll`、
     `0Harmony.dll`、`*.deps.json`/`*.runtimeconfig.json` 以及 BCL（IL 与架构无关，
     arm64 上可 JIT）；
   - 逐步替换：先用完整 BCL 跑通，再按需裁剪。
2. **告诉引擎去哪找**：`GodotSharpDirs::get_api_assemblies_dir()` 指向
   `<pack>/managed/`；`libhostfxr.so` 的搜索路径含 `<pack>/libs/`。现有钩子
   （`HSL_ELF_LOADER` / `HSL_PACK_LIBS`）已能覆盖动态库，托管目录再加一个
   `HSL_MANAGED_DIR` 即可（`engine/patches/` 里加一个 hunk）。
3. **强制托管路径**：`modules/mono/mono_gd/gd_mono.cpp` 的三级回退
   （hostfxr → coreclr → AOT）在 `HSL_FORCE_MANAGED=1` 时跳过 AOT 分支。
4. **让 `ModManager` 能看到本地 mod**：它扫 `<exe_dir>/mods`，而 exe_dir 在只读的
   HAP 里。两条路：给引擎补丁加 `HSL_MODS_DIR`（我们自己的 loader 已在用同名变量）
   并复用现有扫描代码；或让 `OS::get_executable_path()` 返回沙箱路径。
5. **打开 mod 加载开关**：`settings.save` 的 `mod_settings.mods_enabled` 与每个 mod 的
   `is_enabled` 必须为真，否则 `PlayerAgreedToModLoading == false` 时全部跳过
   （PC 上实测过）。

## 阶段 3：启动器侧放开 `.dll`

- `GameStorage.publishMods()` 目前只镜像 `.pck` / `.json`，需要带上 `.dll`（以及
  ModManager 需要的其它文件，如依赖库）；
- `Store.listInstanceMods()` 已有 `kind: 'dll'` 标记与“DLL 不支持”徽章——切换后要
  改成“需要托管运行时（beta）”并按当前实例所选 pack 决定是否可启用；
- 导入面板的提示文案同步更新。

## 阶段 4：验证与回归

1. 用一个已知可用的 DLL mod（PC 上验证过能加载的那种，注意 `min_game_version` 与
   依赖）跑通 `Harmony.PatchAll`；
2. 确认 AOT/托管两条路径可切换（`sts2-stable` 用 AOT，`sts2-beta` 用 CoreCLR），
   互不影响；
3. 回归：PCK 资源覆盖 mod（劣人 TV）、联机中转、diet PCK 性能。

## 阶段 5：收尾

- 把 `HSL_FORCE_MANAGED` / `HSL_MANAGED_DIR` / `HSL_MODS_DIR` 三个开关写进
  `docs/11`，并把 `engine/patches/` 的补丁清单固化成可复现脚本；
- 更新 `docs/02-mods.md` 的兼容性矩阵（DLL 从 ❌ 变 ✅，并注明需要 beta pack）；
- 发布：`sts2-beta` 提升为正式 pack 之前，保持两个 pack 并存，由用户选择。

## 现在就能做的（不依赖设备）

- [x] 补丁归档到 `loader/coreclr/`（含构建配方与产物 sha256）
- [x] beta pack 补上 `libclrgc/libclrgcexp/libhostfxr/libhostpolicy`
- [ ] 写 `scripts/stage_managed.py`：从 Steam 目录 + BCL 生成 `<pack>/managed/`，
      产出 manifest 条目（下一步要做）
- [ ] 引擎补丁增加 `HSL_MANAGED_DIR` / `HSL_FORCE_MANAGED` / `HSL_MODS_DIR` 三个钩子
      （可以在拿到设备验证前先写完并编译通过）
