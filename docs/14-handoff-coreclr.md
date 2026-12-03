# 14 · CoreCLR 通道交接（DLL mod 的最后一段）

日期：2026-12-03 · 交接原因：CoreCLR 初始化这一步卡住，交给更熟悉 .NET 宿主/OHOS 链接器的人继续。

> 阅读顺序：本文 → `docs/12-project-state.md`（架构）→ 本机 `LOCAL_NOTES.md`（构建/签名/调试命令、
> 密钥、设备 IP、鸿蒙平台坑，**不在 git 里**）。

---

## 1. 一句话现状

**AOT 通道已经能在 HarmonyOS PC 上完整跑原版游戏（60 FPS）；CoreCLR 通道的 hostfxr 已经能被加载并解析
运行时配置，但 `coreclr_initialize` 失败（`CoreClrInitFailure 0x80008089`），根因已定位为
“native CoreCLR 与 managed 运行时版本不匹配”。** 修掉这一步，DLL mod 才可能工作。

---

## 2. 已经确定可用的部分（不要动）

| 部分 | 状态 | 证据 |
|---|---|---|
| 方案 2 架构：启动器 App + 独立运行时 App | ✅ | `com.x.hsl` 3.3 MB + `…hsl.runtime.aot` 221 MB |
| 引擎由系统加载器 `dlopen`（不是自研 loader） | ✅ | AOT 通道 60 FPS，FMOD/Spine 正常 |
| 游戏 PCK 零拷贝直读公共目录 | ✅ | 日志 `pck=/storage/Users/currentUser/Download/HSL/versions/diet1/game.pck` |
| `user://` 指向公共实例目录（存档跨运行时互通） | ✅ | `HSL_USER_DATA_DIR`，实例里出现 `vulkan/`、`shader_cache/` |
| 启动器选择运行时通道并发 Want 参数 | ✅ | `launcher/.../common/Runtimes.ets` + `pages/Runtime.ets` |
| 运行时 App 解包/环境注入 | ✅ | `runtime-host/entry/src/main/cpp/napi_init.cpp` |
| 托管 DLL 与原生 .NET 库能在 HAP libs 里共存并被读取 | ✅ | 日志 `managed probe /data/storage/el1/bundle/libs/arm64/sts2.dll -> 1` |
| dens.json 已从 win-x64 改写为 linux-musl-arm64 | ✅ | `scripts/fix_deps.py`，hostfxr trace 不再报 `CoreClrResolveFailure` |

### 2.1 现在的运行时 App 里到底装了什么

```
entry/libs/arm64-v8a/           227 个文件（打包后挂到 /data/storage/el1/bundle/libs/arm64/）
  引擎:   libgodot.so, sts2.so(NativeAOT 镜像), libGodotFmod…, libfmod…, libfmodstudio…, libspine_godot…
  .NET:   libhostfxr.so libhostpolicy.so libcoreclr.so libclrjit.so libclrgc*.so
          libmscordaccore.so libmscordbi.so libcoreclrtraceptprovider.so
          libSystem.*.so ×5, libstdc++.so.6, libgcc_s.so.1
  托管:   171 个框架 DLL（官方 9.0.17 runtime pack）+ 游戏 DLL（GodotSharp/Harmony/sts2…）
          sts2.deps.json（fix_deps.py 生成）、sts2.runtimeconfig.json、Microsoft.NETCore.App.*.json
```

引擎补丁把 `HSL_MANAGED_DIR` 当作 `api_assemblies_dir`，所以**托管目录 = HAP libs 目录**。
（原因见第 6 节：OHOS 只允许从 HAP libs dlopen。）

---

## 3. 当前阻塞点与完整证据链

### 3.1 现象

```
LIB_GODOT: ERROR: hostfxr_get_runtime_delegate failed with code: -2147450743
  at: initialize_hostfxr_self_contained (modules\mono\mono_gd\gd_mono.cpp:425)
  at: initialize_hostfxr_and_godot_plugins (gd_mono.cpp:484)
  at: initialize (gd_mono.cpp:679)
```

`-2147450743 = 0x80008089 = CoreClrInitFailure`（`dotnet/runtime/src/native/corehost/error_codes.h`）。
即：hostfxr 找到了应用、解析了 deps、加载了 coreclr，但 `coreclr_initialize` 返回失败。

### 3.2 之前两级错误（都已修复，说明方法是对的）

| 阶段 | 错误 | 根因 | 修复 |
|---|---|---|---|
| ① 找不到 hostfxr | `Failed to load hostfxr` | hostfxr 指向沙箱目录，OHOS 不允许从数据目录 dlopen | 原生库全部进 HAP `libs/arm64`，新增 `HSL_DOTNET_LIBS`（引擎 `find_hostfxr()` 优先用它） |
| ② `CoreClrResolveFailure 0x80008087` | trace: `Processing native/culture for deps entry [runtimepack.Microsoft.NETCore.App.Runtime.win-x64, 9.0.7, coreclr.dll]` → `Could not resolve CoreCLR path` | Steam 的 `sts2.deps.json` 是 **win-x64**，列出 `coreclr.dll`/`hostpolicy.dll` | `scripts/fix_deps.py` 用我们自己的 `Microsoft.NETCore.App.deps.json` 重写成 `linux-musl-arm64`，并同步 runtimeconfig 版本 |
| ③ `Failed to load System.Private.CoreLib.dll … incorrect format 0x8007000B` | CoreClrExeFailure | 之前的框架 DLL 来自 **win-x64** 运行时包（ReadyToRun 映像是 x64 机器码） | 换成官方 `microsoft.netcore.app.runtime.linux-musl-arm64/9.0.17` 的托管 DLL（`build/hsl/fx-arm64/`） |
| ④ 现在 | `CoreClrInitFailure 0x80008089` | **版本不匹配**（见下） | 未解决 |

### 3.3 根因（高置信）

```
$ strings -a build/hsl/dotnet/libcoreclr.so | grep Commit
@(#)Version N/A @Commit: f883accb129f93d70aae1021dd3f841599aa41c1   ← 我们自己编的（release/9.0 HEAD, grafted）

$ strings -a build/hsl/fx-arm64/native/libcoreclr.so | grep Commit
@(#)Version 9.0.1726.26416 @Commit: f2c8152eed158e72950025393fde498c90a57a6b  ← 官方 nuget 9.0.17
```

CoreCLR 的 native 与 managed（`System.Private.CoreLib.dll` 等）**必须同版本**，否则 `coreclr_initialize`
直接失败（表现就是 `CoreClrInitFailure`）。我们编的 coreclr 是 9.0.17 **之后**的 release/9.0 HEAD（无版本号），
而托管侧是官方 9.0.17，于是失败。

---

## 4. 下一步（按推荐顺序）

### 路线 A（推荐）：用 **v9.0.17 tag** 重编补丁版 CoreCLR

```bash
# WSL，仓库在 ~/runtime（当前是 grafted shallow clone，需补 tag）
cd ~/runtime
git fetch --depth=1 origin tag v9.0.17       # 或重新 --branch v9.0.17 --depth 1 clone
git checkout v9.0.17
git apply /d/py/HSL/loader/coreclr/ohos-coreclr.patch     # 4 处改动，见 loader/coreclr/README.md
export PATH=$HOME/.local/bin:$HOME/bin:$HOME/llvmbin:$PATH
export LD_LIBRARY_PATH=$HOME/llvmroot/usr/lib/x86_64-linux-gnu
export ROOTFS_DIR=$HOME/crossrootfs
export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1
./build.sh --subset clr.runtime --configuration Release -arch arm64 --cross --os linux-musl /m:6
# 产物 > artifacts/bin/coreclr/linux-musl.arm64.Release/{dlls/mscoree/coreclr/libcoreclr.so, jit/, gc/}
```

拿到与 9.0.17 匹配的 `libcoreclr.so / libclrjit.so / libclrgc*.so / libhostfxr.so / libhostpolicy.so` 后：

```bash
cp .../libcoreclr.so .../libclrjit.so .../libclrgc*.so .../libhostfxr.so .../libhostpolicy.so \
   /d/py/HSL/build/hsl/runtime/native/
py -3 -I scripts/stage_dotnet.py      # 原生库会覆盖官方包里同名的未打补丁版本
py -3 -I scripts/fix_deps.py          # 重写 deps/runtimeconfig 到 linux-musl-arm64 9.0.17
HSL_HOST_TEMPLATE=... py -3 -I scripts/build_runtime_hap.py --channel coreclr
```

> 注意：`libmscordaccore.so`/`libmscordbi.so`/`libcoreclrtraceptprovider.so` 用官方包里的即可。

**验收**：hilog 出现 `.NET: hostfxr initialized`（`print_verbose`，需要 `--verbose` 或看
`[sts2] …` 输出）、`C# backtrace` 里的 `GodotSharp` 初始化、以及不再有 `CoreClrInitFailure`。

### 路线 B：用我们构建自带的那套 managed（保证自洽）

`clr.runtime` 子集构建会产出 `artifacts/bin/coreclr/<rid>/System.Private.CoreLib.dll` 等少量托管程序集。
把它们与同一次构建的 native 配对使用（缺的框架 DLL 从官方包补齐但**只补与 CoreLib 无强耦合的**）。
代价：需要重新构建（旧 artifacts 已被清理），且库清单要自己核对，不推荐作为首选。

### 路线 C：绕开 hostfxr，直接 `coreclr_initialize`（仅当 A/B 都失败时）

引擎侧不调用 hostfxr，而是自己 `dlopen(HSL_DOTNET_LIBS/libcoreclr.so)` + `coreclr_initialize`，
再用 `coreclr_create_delegate` 拿 `GodotPlugins.Game.Main.InitializeFromGameProject`。
好处：版本、探测路径、deps 全部由我们控制；坏处：要自己实现 TPA 列表（把 171 个 DLL 拼成 `TRUSTED_PLATFORM_ASSEMBLIES`），
约 200 行 C++。`loader/coreclr/` 里的探针代码（`loader/probe/…/probe.cpp`）已经跑通过 `coreclr_initialize`，
可以直接复用。

### 另外两个已知未解问题（不阻塞路线 A）

1. **游戏的 `ModManager` 从哪个目录读本地 mod**
   已排除：`user://mods`（=`<instance>/save/mods`）、`<instance>/mods`、`cwd/mods`、
   `mods_`、`mods_STEAMTEST`、`Mods`、`mods_steam`、`mods_default`、`mods_none`。
   已埋但未复验的钩子：`HSL_EXEC_PATH`（伪造 `OS.GetExecutablePath()` → `<instance>/SlayTheSpire2.ohos`）
   + `chdir(<instance>)`。下一步建议：在 `napi_init.cpp` 里 `access()` 探测几个候选后打日志，
   或者用 `strace`/`frida` 观察 `openat`；也可在 `Engine` 侧 hook `DirAccess::list_dir_begin()` 打印所有被扫描的目录。
   参考：`sts2.dll` 里的字符串 `Found mod manifest file `、`Loading assembly DLL `、`mods_STEAMTEST`、
   `ReadModsInDirRecursive`、`MegaCrit.Sts2.Core.Modding.ModManager`。
2. **BaseLib 的两段式加载**：`BaseLib.pck` + `BaseLib.dll` + `BaseLibCompatibilityHelper.dll`。
   资源部分可直接走现有引擎 mod_loader（挂 `<mods>/*.pck`）；DLL 部分必须等 CoreCLR 起来。

---

## 5. 关键文件地图（本次改动）

| 文件 | 作用 |
|---|---|
| `runtime-host/entry/src/main/cpp/napi_init.cpp` | 读 `launch.json`；设置 `HSL_MANAGED_DIR/HSL_DOTNET_LIBS/HSL_FORCE_DOTNET`、`COREHOST_TRACE`、`chdir`、`HSL_EXEC_PATH`；预加载 .NET 原生库 |
| `runtime-host/entry/src/main/ets/gameability/GameAbility.ets` | Want → `launch.json`（含 `channel`） |
| `scripts/build_runtime_hap.py` | 每个 channel 一个 bundle/versionCode；coreclr 频道把 **整套 .NET 载荷 + 原生库** 拷进 `entry/libs/arm64-v8a`（**不要**改成 rawfile，见第 6 节） |
| `scripts/stage_dotnet.py` | 三源合并：`build/hsl/fx-arm64/managed`（官方 arm64 框架）+ `build/managed-game`（Steam 游戏 DLL）+ `build/hsl/runtime/native`（补丁版 native，覆盖官方同名） |
| `scripts/fix_deps.py` | 把 `sts2.deps.json` 从 win-x64 改写为 linux-musl-arm64，并同步 runtimeconfig 的框架版本 |
| `scripts/stage_managed.py` | 从 Steam 安装目录抽游戏 DLL → `build/managed-game` |
| `engine/patches/*.py` | 引擎补丁（`mod_loader` 里有 `HSL_*` 钩子） |
| `loader/coreclr/ohos-coreclr.patch` + `README.md` | 4 处 CoreCLR 源码改动 + 构建配方 + 产物 sha256 |
| `docs/13-coreclr-integration.md` | 上一版设计说明（本文取代其“下一步”部分） |

引擎里与 .NET 相关的补丁点（`D:/py/Hsts1/build/engine-src`，用 `scripts/patch_engine.py` 重现）：
`modules/mono/godotsharp_dirs.cpp: get_api_assemblies_dir()`（`HSL_MANAGED_DIR`）、
`modules/mono/mono_gd/gd_mono.cpp: find_hostfxr()`（`HSL_DOTNET_LIBS`）与 `should_initialize()`（`HSL_FORCE_DOTNET`）、
`platform/openharmony/bridge_openharmony.cpp`（`HSL_CL_ARGS_FILE`）、
`platform/openharmony/os_openharmony.cpp`（`HSL_USER_DATA_DIR` / `HSL_EXEC_PATH`）。

---

## 6. 必须知道的鸿蒙约束（会直接导致误判）

1. **只能从 HAP 的 `libs/<abi>` 或系统目录 dlopen**。从 `/data/storage/el2/base/…` dlopen 会返回
   `No such file or directory`，**即使文件存在**（`FileAccess::exists()` 为 true）。这就是为什么整套 .NET
   载荷（含托管 DLL）必须放进 `libs/arm64-v8a`，而不是 rawfile/沙箱。
2. ArkTS `@ohos.file.fs` 看不到 ≥1 GiB 文件（`stat` → `13900002`），原生 POSIX 正常。
3. 公共目录有两套路径（壳内 `/storage/Users/currentUser/...` vs hdc `/storage/media/100/local/files/Docs/...`），
   传错会导致 `Couldn't load project data at path "."`。
4. `context.filesDir` 是模块级的（`.../haps/entry/files`），应用级是 `.../base/files`。
5. hvigor 会对 `libs/` 里所有文件跑 `llvm-strip`，对 `.dll` 报 `option is not supported for COFF`
   ——**无害**，文件完好（HAP 里 200 个 DLL 均在）。
6. 重装 HAP 会清空模块级 `files/`，解包型载荷（旧的 rawfile 方案）会重来。

调试命令、日志位置、签名、设备 IP、错误码都在本机 `LOCAL_NOTES.md`（git 忽略，含 keystore 密码）。

---

## 7. 交接验收标准

1. coreclr 频道启动后 hilog 出现 `[sts2] …` 且**没有** `CoreClrInitFailure`；
2. 主菜单出现「Modding」入口（游戏检测到 mod 时应出现），或日志出现 `Found mod manifest file …`；
3. 放入 BaseLib（`…/instances/<id>/mods/BaseLib/`，含 `BaseLib.json/.pck/.dll` + CompatibilityHelper）后，
   日志出现 `Loading assembly DLL …`、`Finished mod initialization for 'BaseLib'`，且不崩；
4. `docs/12-project-state.md` 更新 DLL mod 状态；`scripts/check_runtime_pack.py` 增加 coreclr 校验。

## 8. 遗留清理项

- 引擎里还有 `[hsldbg]` 调试输出（`godot_step`、`Main::start`、`.NET assemblies_dir`）。
- `napi_init.cpp` 里的 `COREHOST_TRACE=1` 与 preload 探针：修好后改为可选（`HSL_DOTNET_TRACE=1`），
  并把 `hostfxr.log` 写到实例 `logs/` 而不是模块 files。
- `.gitignore` 需要忽略 `runtime-host/entry/libs/`（打包中间产物，200 MB 级）。
- 运行时 HAP 目前 322 MB（含托管）。若最终发布，考虑把托管 DLL 拆成第二个 HAP 或按需下载。
