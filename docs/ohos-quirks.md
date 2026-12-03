# HarmonyOS PC 平台坑与排错

这里记录在 MateBook Pro S（MOR-M1，aarch64，OpenHarmony 7.0.0.130 / API 26）上实测到的
平台行为。每条都附带"症状 → 结论"，避免重复踩坑。

## 1. `dlopen` 命名空间：只能从 HAP `libs/<abi>` 或系统目录

| 试验 | 结果 |
|---|---|
| `dlopen("/data/storage/el2/base/files/xxx.so")`（数据目录） | ❌ `No such file or directory`，即使 `FileAccess::exists()` 为真 |
| `dlopen("/data/storage/el1/bundle/libs/arm64/xxx.so")`（HAP libs） | ✅ |

内核 MAP_XPM 校验代码签名，数据目录的 `.so` 不能走系统加载器。由此推出的两条工程结论：

- 运行时 App 把**引擎 + .NET 原生库 + 托管 DLL** 全放在 `libs/arm64`；
- 需要"引擎不进 HAP"的方案只能靠自研 ELF loader（`loader/elf`），把 `.so` 映射进匿名
  内存——代价是 TLS/TLSDESC/IFUNC/CFI 全套移植。

## 2. 可执行内存：匿名 RWX 可以，文件页 RX 不行

| 请求 | 结果 |
|---|---|
| 匿名 `PROT_NONE` reserve（512 MiB / 4 GiB） | ✅ |
| 匿名 `mmap` RWX | ✅ |
| 匿名 `PROT_NONE` → `mprotect(RWX)` | ✅ |
| 匿名 RW → RX / RX → RW | ✅ |
| memfd `MAP_SHARED`/`MAP_PRIVATE` → RX | ❌ `EACCES` |

结论：只拒绝**文件页**可执行。这直接决定了 CoreCLR 的两个默认策略都不可用（W^X 关闭时它对
镜像页做 `mprotect(RWX)`；W^X 打开时它走 memfd 双映射），因此必须用打过补丁的 CoreCLR
（见 `building.md` §5）。`module.json5` 必须声明
`ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY`，否则 JIT 直接失败。

## 3. seccomp 与 arm64 调用约定

| syscall | 行为 |
|---|---|
| `get_mempolicy`（236） | SIGSYS 陷阱。GC 的 NUMA 探测在 handler 安装之前执行，所以"运行时模拟"不可靠；正确做法是补丁里跳过探测 |
| `membarrier(QUERY)` | 返回 `0x19`（global + private expedited），**可用**，不要伪造 |
| `set_mempolicy` / `mbind` / `migrate_pages` | 需要模拟为成功 |

模拟 SIGSYS 时注意：**arm64 上陷阱发生时 `pc` 已经越过 `svc #0`**，handler 只能设置
`x0`（返回值），再 `pc += 4` 会跳过 musl 的 errno 转换，症状是"返回值看着对但行为不对"。

## 4. 栈：ArkUI 的 `OS_VSyncThread` 太小

CoreCLR 在 FMOD/Spine 就绪后会做一次较大的 `alloca`，在 `OS_VSyncThread` 上直接踩 guard
page：

```
*** FATAL SIGNAL 11 ... si_code=2 addr == sp   libcoreclr+0x63077c
```

修复：引擎补丁把 `godot_step` 循环搬到 8 MB 栈的 `HSL_GameThread`（
`pthread_setname_np(..., "HSL_GameThread")`）。排查时可用
`hdc shell "ps -T -p $(pidof com.x.hsl.runtime.coreclr)"` 看线程名。

## 5. 文件与路径

### 5.1 ArkTS 的 `fs` 看不到 ≥ 1 GiB 文件

| 操作 | 结果 |
|---|---|
| `fs.statSync(game.pck)`（约 2 GiB） | ❌ 报错，`size` 不可用 |
| 原生 `stat()`（NAPI，`libentry.hslPathSize`） | ✅ 正常 |

所以"游戏本体是否就绪"必须走原生 `stat`，不能靠 ArkTS。同理，把 PCK 复制进沙箱时应使用
流式拷贝（4 MiB 分块）以便上报进度，而不是一次性 `readSync`。

### 5.2 公共目录有两套路径

| 视角 | 路径 |
|---|---|
| 应用内（UIAbility，`Environment.getUserDownloadDir()`） | `/storage/Users/currentUser/Download/HSL` |
| `hdc shell` / 文件管理器 | `/storage/media/100/local/files/Docs/Download/HSL` |

传错路径的症状是 `Couldn't load project data at path "."`（引擎拿到空/错路径）。

### 5.3 沙箱是 per-HAP、per-module 的，公共目录才是共享的

- `context.filesDir` = `<bundle>/haps/<module>/files`，即使单模块 App 也要按模块取；
- 应用级是 `/data/storage/el2/base/files`；
- **不同 bundle 之间完全不可见**（启动器与运行时 HAP 是两个 bundle）。

因此实例数据（`mods/`、`save/`、`logs/`）必须放公共 `Download/HSL`，权限
`ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY` 需要在两个 bundle 的 `module.json5`
里都声明（`bm install -g` 或首次运行时弹窗授权）。

## 6. CFI 墙（自研 loader 路径）

系统回调（`OH_NativeVSync_RequestFrame`、音频写回调）进入**自研 loader 映射的代码**时，
OHOS 会做 CFI 校验，而映射出来的代码不在 CFI shadow 中：

```
SIGTRAP @ __cfi_slowpath_diag (OS_AudioWriteCB)
```

解决办法是让回调落在 HAP 里正常注册的 DSO（`libentry.so`）上做 trampoline，再转发进
pack 里的引擎；否则只能临时用 dummy 音频驱动绕过。主线（引擎在 HAP libs 里）没有这个
问题——这是选择"引擎随运行时 HAP 分发"的原因之一。

## 7. 构建与打包

| 现象 | 说明 |
|---|---|
| hvigor 对 `libs/` 里所有文件跑 `llvm-strip`，对 `.dll` 报 `option is not supported for COFF` | **无害**，DLL 完好（HAP 里 200 个 DLL 均在） |
| `bm install` 报 `9568263 install version downgrade` | 同 bundle 的 `versionCode` 必须单调递增；重新打包（每次打包自动 bump）或先卸载 |
| `hdc` 返回 `E001005` | 设备侧安装服务异常：重启 `hdc` 服务、确认设备解锁与调试授权 |
| 只 `bm install` 一个模块的 HAP | `bm` 会把同 bundle 的其它模块当成"移除"；同一 bundle 的 HAP 要一起装 |
| `tar` 解 musl rootfs 时设备号/权限报错 | 用 `tar -xmf`（忽略 mknod 失败） |

## 8. 错误码速查

| 值 | 含义 | 常见原因 |
|---|---|---|
| `0x8007000B` | `COR_E_BADIMAGEFORMAT` | 装了 x64 版托管程序集（ReadyToRun）到 arm64 载荷；检查 `.dll` 的 PE 机器字 |
| `0x80008089` | `CoreClrInitFailure`（hostfxr 包装） | 底层多半是下面的 `0x8007000B` / `0x800701E7` |
| `0x800701E7` | `ERROR_INVALID_ADDRESS` | PAL 试图对**镜像页**做 `mprotect(RWX)` → `EINVAL`；需要 patched CoreCLR |
| `0x8007000E` | `ERROR_OUTOFMEMORY` | memfd 双映射被拒（`EACCES`），执行堆拿不到内存 |
| `0x80008087` | `CoreClrResolveFailure` | `deps.json` 还是 `win-x64`（没跑 `fix_deps.py`） |
| `-38` / `ENOSYS` | 系统调用被 seccomp 拦住 | 见 §3 |
| `13900002` | ArkTS `fs` 对超大文件/越权路径的通用错误 | 见 §5.1 |
| `9568263` | `bm install` 版本降级 | 见 §7 |
| `E001005` | hdc 安装通道异常 | 见 §7 |

## 9. 日志与调试命令

```bash
# 启动器
hdc shell aa start -a EntryAbility -b com.x.hsl

# 运行时（由启动器拉起，也可以手动指定 ability）
hdc shell aa start -a GameAbility -b com.x.hsl.runtime.coreclr

# 实时日志
hdc shell hilog | grep -E "LIB_GODOT|LIB_ENTRY|HSL|sts2|FMOD|Spine|ModManager"

# 实例日志回捞
hdc file recv /storage/media/100/local/files/Docs/Download/HSL/instances/<id>/logs/stderr.log .
# 进程/线程
hdc shell "ps -T -p $(pidof com.x.hsl.runtime.coreclr)"
# 崩溃堆栈（crash.txt 里是 fault address + 线程名 + 模块偏移）
hdc file recv /storage/media/100/local/files/Docs/Download/HSL/instances/<id>/logs/crash.txt .
```

`hostfxr` 的诊断日志默认关闭，需要时给运行时环境加 `HSL_DOTNET_TRACE=1`，日志会写进
`<instance>/logs/hostfxr.log`。

## 10. 已知无害噪声

| 日志 | 说明 |
|---|---|
| `No GDExtension library … sentry.gdextension` | 原版 PCK 没有 `openharmony.*` 条目，Sentry 扩展缺失，不影响游戏 |
| `[sts2 ERROR] culture is en-US` | 游戏对非桌面 locale 的抱怨 |
| `text_server_adv … _ensure_cache_for_size` | 动态字体缓存警告 |
| `dxgi.dll` 缺失 | Windows 显卡探测，OHOS 上没有意义 |
| hvigor 的 `llvm-strip … not supported for COFF` | 见 §7 |
