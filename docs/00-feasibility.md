> 独立仓库：`scripts/` 指本仓库根目录，`build/` 为 git-ignore 的产物目录。
> 上游移植树只作为 AOT 载荷与游戏安装的来源。

# 阶段 0 真机结论（2026-12-02）

设备：MOR-M1 / 192.168.31.138:40483，bundle `com.sts2ohos.hslprobe`
（HoKit test profile，含 `ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY`）。

## 已验证

| 试验 | 结果 | 含义 |
|---|---|---|
| `mprotect(RW→RX) + 执行` | **成功**，返回 42 | 只要 `module.json5` **声明** ACL 权限，沙箱允许 JIT/自映射代码；只放 profile 不够 |
| `dlopen(filesDir/xxx.so)` | **失败**（musl: "File exists"） | 内核 MAP_XPM 校验代码签名，数据目录的 .so 不能走系统加载器。与 amcl `elf_loader.cpp` 的注释一致 |
| 自研 loader 加载 `filesDir/shlib/testshim.so` | **成功**：`unresolved=6 unsupported=0`，`secure_getenv("PATH")` 返回非空 | 匿名 mmap + RELA + GNU hash + init_array 的路径在真机可用；这是方案 B 的地基 |
| CoreCLR 初始化 | 越过 seccomp（`get_mempolicy` nr=236 由 SIGSYS handler 模拟为 ENOSYS）后，`coreclr_initialize` 返回 `0x800701E7`（ERROR_INVALID_ADDRESS） | 不是权限问题，是 GC 虚拟保留/参数问题，属 P1 后续调优 |

日志：`build/hsl/probe/device/probe.log`（`hdc file recv …/files/probe.log`）。

## 关键实现点

1. **ACL 必须两端都有**：profile 的 `acls.allowed-acls` + 应用 `module.json5`
   的 `requestPermissions`。缺后者时 `mprotect` 返回 `EINVAL`，容易被误判成“设备禁 JIT”。
2. **seccomp**：OHOS 拦 `get_mempolicy`。我们无法用 `syscall()` 符号拦截（libc 先于
   我们的 .so 进入全局符号表），最终用 SIGSYS handler 读 `x8`、把 `x0` 设为
   `-ENOSYS`、`pc += 4` 继续执行，稳定越过。
3. **CoreCLR 起始失败不是 ACL**：`0x800701E7` 出现在初始化里，下一步要试
   `DOTNET_GCHeapHardLimit` / `DOTNET_GCRegionRange` / 关掉 W^X 的组合，并打印
   256 GB `MAP_NORESERVE` 试探的 errno。
4. 运行时包若要外部化，必须扩 loader：**TLS（TPREL/DTPMOD/DTPREL/TPREL64）与
   TLSDESC、IFUNC、C++ 异常注册（`__register_frame`）**。`libgodot.so` 有 582 条
   TLS 重定位、`sts2.so` 有 6 条 TLSDESC，当前 loader 还不支持。

## 与 amcl 对照

- amcl 把 JDK 作为数据：下载/导入 + SHA-256 + staging + journal；加载用自研 loader
  （`jvm/elf_loader.cpp`，GPL-3.0-only，3500+ 行）。我们只借鉴边界，不拷贝代码。
- amcl 的 HAP 仍包含 native 宿主与第三方库（32 MB 级）；JDK/Minecraft 是数据。
  对应到我们：HAP 只放 ArkTS 壳 + NAPI 桥 + loader；Godot/CoreCLR/游戏载荷全部
  走 runtime pack。


## 原版 PCK + 引擎兼容层（2026-12-02 验证）

目标：**不修改 Steam 的 `SlayTheSpire2.pck`**（2,156,859,618 B），仍然加载 FMOD/Spine。

- 原版 PCK 的 `.gdextension` 只有 `android.*.arm64` 条目，没有 `openharmony.*`。
  之前静态移植的做法是改 PCK 追加条目，这会污染游戏数据，也是“设置里出现渲染倍率”
  的来源（patched PCK 还注入了 `ohos_render_scale.gd` autoload）。
- 现在改为引擎侧兼容：`HSL/phase2-engine/patch_compat_extensions.py` 在
  `GDExtensionLibraryLoader::find_extension_library()` 里，当没有匹配到当前平台条目时，
  回退到 `android.release.arm64` 的**文件名**，指向 `res://libs/arm64-v8a/<name>`。
  `OS_Unix::open_dynamic_library()` 本来就会把裸文件名回退到 exe_dir（HAP 的 libs 目录），
  所以真正的 .so 仍然从 HAP 加载。
- 真机验证（原版 PCK）：`FMOD Sound System: Successfully initialized`；
  不再出现 `Cannot get class 'SpineSkeletonDataResource'`；Sentry 仍报
  `No GDExtension library ... sentry.gdextension`，非致命。
- 重新构建顺序：
  ```
  py -3 -I HSL/phase2-engine/patch_compat_extensions.py
  uv run --with scons==4.11.1 python -I scripts/build_engine.py     # 增量 ~1.5 min
  cp build/engine-src/bin/libgodot.openharmony...so build/hap-payload/libgodot.so
  py -3 -I HSL/scripts/build_launcher.py --with-devhost
  ```

## 存储：个人/下载/HSL（AMCL GameStorage 模式）

- 数据根：`Environment.getUserDownloadDir() + '/HSL'`，真机为
  `/storage/Users/currentUser/Download/HSL`（hdc 侧实际是
  `/storage/media/100/local/files/Docs/Download/HSL`）。
  布局：`games/<id>/`、`runtimes/<id>/`、`instances/`、`active/`。
- 需要的权限：`ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY`（normal / user_grant），
  entry 与 runtime 两个 module 都要声明，并用 `bm install -g` 或运行时弹窗授权。
- **关键限制**：Download 的映射路径只在 UIAbility 进程可见；`:game` 进程
  `open('/storage/Users/currentUser/Download/...')` 返回 ENOENT（引擎日志
  `Cannot open resource pack`）。因此壳在启动时把 `Download/HSL/.../game.pck`
  复制到 `/data/storage/el2/base/files/games/dev/game.pck`（实测 2.1 GB 约 2–5 s），
  `_cl_` 指向缓存；Download 里的文件仍是用户可见的唯一真相源。
- 调试 LAN 接收（TCP 48700）直接写 `Download/HSL`，无 UI。
