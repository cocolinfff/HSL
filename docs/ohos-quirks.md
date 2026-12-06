# HarmonyOS PC 平台坑与排错

在 MateBook Pro S（aarch64，HarmonyOS PC / OpenHarmony 7.0）上实测到的平台行为。每条都是
"症状 → 结论 → 该怎么绕"，避免重复踩。

---

## 1. `dlopen` 只认 HAP `libs/<abi>` 与系统目录

| 试验 | 结果 |
|---|---|
| `dlopen("/data/storage/el2/base/files/xxx.so")`（数据目录） | ❌ `No such file or directory`，即使 `FileAccess::exists()` 为真 |
| `dlopen("/data/storage/el1/bundle/libs/arm64/xxx.so")`（HAP `libs/`） | ✅ |
| `mmap(PROT_READ, fd)` 源文件 + 匿名 `mmap` 段 + `mprotect(PROT_EXEC)` | ✅（见 §2） |

内核在 `MAP_XPM` 里校验可执行页的代码签名，数据目录的 `.so` 不能走系统加载器。由此推出
3.0 的唯一合规路径：**自己映射**（`hsl_elf_loader`，见 `architecture.md` §2）。需要
`ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY`，否则匿名页 `mprotect(PROT_EXEC)` 失败。

## 2. 可执行内存：匿名 RWX 可以，文件页 RX 不行

| 请求 | 结果 |
|---|---|
| 匿名 `PROT_NONE` reserve（512 MiB / 4 GiB） | ✅ |
| 匿名 `mmap` RWX | ✅ |
| 匿名 `PROT_NONE` → `mprotect(RWX)` | ✅ |
| 匿名 RW → RX / RX → RW | ✅ |
| memfd `MAP_SHARED`/`MAP_PRIVATE` → RX | ❌ `EACCES` |

结论：只拒绝**文件页**可执行。这决定了 CoreCLR 的两个默认策略都不可用（W^X 关闭时它对镜像页
做 `mprotect(RWX)`；W^X 打开时它走 memfd 双映射），因此必须用打过补丁的 CoreCLR
（见 `building.md` §5.1），并且必须声明 `ALLOW_WRITABLE_CODE_MEMORY`。

## 3. CFI shadow：`ld-musl` 的 2 GiB `PROT_NONE` 表

`ld-musl` 的 `init_cfi_shadow()` 用
`mmap(NULL, 2 GiB, PROT_NONE, MAP_PRIVATE|MAP_ANON|MAP_NORESERVE)` 预留 CFI shadow 表，
`map_dso_to_cfi_shadow()` 只为**链接器自己加载的 DSO** 物化切片（16 位表项，索引
`(Ptr >> 17) & ~1`）。

`hsl_elf_loader` 映射的 `libgodot.so` / `libfmod.so` 不在表里，而 `libohaudio.so` 是 CFI
加固库，间接调用音频回调前先 `__cfi_slowpath` —— 于是这次**读**直接 `SEGV_ACCERR`：

```
*** FATAL SIGNAL 11 (si_code=2) thread=OS_AudioWriteCB
#00 pc b5b1c /system/lib/ld-musl-aarch64.so.1(__cfi_slowpath+64)
#01 pc 47c98 /system/lib64/ndk/libohaudio.so(OHAudioRendererModeCallback::OnWriteData+412)
x1 = 回调地址（落在匿名映射里）   x8 = CFIShadow   x8 + ((x1>>17)&~1) = 故障地址
[CFI] Invalid shadow value of address:…   [CFI] … can not find matched dso
```

**不要试图改写 shadow 表。** 正确做法是 `audio_cfi_shim`：回调注册在 `libentry.so`
（正常的链接器 DSO，shadow 条目表示"无 CFI"，检查立即返回）再转发给引擎/FMOD。见
`architecture.md` §3。

判据：`stderr.log` / `crash.txt` 里出现 `__cfi_slowpath` 或 `SEGV_ACCERR` 且栈顶是
`OS_AudioWriteCB`，就是又有一条注册路径没被 shim 覆盖。

## 4. seccomp 与 arm64 调用约定

| syscall | 行为 |
|---|---|
| `get_mempolicy`（236） | SIGSYS 陷阱。GC 的 NUMA 探测在 handler 安装之前执行，"运行时模拟"不可靠 → 补丁里直接跳过 |
| `membarrier(QUERY)` | 返回 `0x19`（global + private expedited），**可用**，不要伪造 |
| `set_mempolicy` / `mbind` / `migrate_pages` | 需要模拟为成功 |

模拟 SIGSYS 时注意：**arm64 上陷阱发生时 `pc` 已经越过 `svc #0`**，handler 只能设置 `x0`
（返回值）；再 `pc += 4` 会跳过 musl 的 errno 转换，症状是"返回值看着对但行为不对"。

## 5. 文件、路径与权限

### 5.1 ArkTS 的 `fs` 看不到 ≥ 1 GiB 文件

| 操作 | 结果 |
|---|---|
| `fs.statSync(game.pck)`（约 2 GiB，公共 Download） | ❌ 报错，`size` 不可用 |
| 原生 `stat()`（NAPI，`libentry.hslPathSize`） | ✅ 正常 |

所以"游戏本体是否就绪"必须走原生 `stat`，不能靠 ArkTS。同理，把 PCK 复制进沙箱要用流式拷贝
（4 MiB 分块）以便上报进度，而不是一次性 `readSync`。

### 5.2 公共目录有两个路径视角

| 视角 | 路径 |
|---|---|
| 应用内（`Environment.getUserDownloadDir()`） | `/storage/Users/currentUser/Download/HSL` |
| `hdc shell` / 文件管理器 | `/storage/media/100/local/files/Docs/Download/HSL` |

传错路径的症状是 `Couldn't load project data at path "."`（引擎拿到空/错路径）。

### 5.3 `READ_WRITE_DOWNLOAD_DIRECTORY` 的申请时序

`ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY` 是 **user_grant** 权限，且必须在**创建/读取
目录之前**拿到，否则整个 `Download/HSL` 都不可写：

1. `EntryAbility.onWindowStageCreate` 里先 `storeInit()` 读 `getUserDownloadDir()`，再
   `checkAccessTokenSync()`；
2. 未授权时**不要在 init 阶段弹窗**（窗口还没起来，弹窗会被吞）：UI 首帧后再
   `requestPermissionsFromUser()`，成功后重新 `storeInit()`；
3. 权限被拒时 `Store.isPublicStorageWritable()` 返回 false，所有写操作必须走"明确原因 +
   去设置页"的分支，而不是静默失败；
4. 纯净设备（从未授权过）的首次一键安装必须在授权完成后再开始下载，否则下载到一半才发现
   目标目录不可写。

`GameAbility` 在同一个 HAP 里，权限随之继承，不需要重复申请；但如果用户在设置里撤销了权限，
下次启动会重新走一遍上面的流程。

### 5.4 沙箱是 per-HAP、per-module 的

- `context.filesDir` = `<bundle>/haps/<module>/files`；
- 应用级是 `/data/storage/el2/base/files`；
- **不同 bundle 之间完全不可见**（2.x 的启动器与运行时是不同 bundle，因此必须共享
  `Download/HSL`；3.0 虽然同 bundle，但仍把用户数据留在 `Download/HSL`，理由是可读、可备份、
  可用 `hdc` 直接捞）。

## 6. 运行时目录、解包与配额

- 运行时解包目标是 `<filesDir>/runtimes/coreclr`，先解到 `<dir>.unpack` 再 `rename`，中途被杀
  不会留下半个运行时。
- el2 有配额：70 MiB 的 zip 解包后约 250 MiB。空间不足时解包失败，日志是
  `[hsl-rt] extract … failed`，旧运行时（如果存在）仍然可用。
- `.ready` 戳记记录 zip 的 `size`+`mtime`+条目数+引擎大小。换 zip 后第一次启动会重新解包；
  如果 zip 被截断（`hdc file send` 中途取消），戳记对不上，同样会重解包。

## 7. `NativeVSync` 与 120 Hz 期望帧率

面板是 60 Hz，但 `OH_NativeVSync_SetExpectedFrameRateRange({60,120,120})` 能让调度器不再把
帧按 60 Hz 量化到下一个 tick，`dt95`/`cpu` 同时改善（`docs/performance.md` §2.3）。启动日志：

```
[hsl] VSYNC set_expected_fps=120 range=[60,120,120] rc=0
```

设置项是 `hsl/vsync_expected_fps`，默认 120。改成 60 反而更差（实测 `avg` 12.40 vs 11.03）。

## 8. `override.cfg` 的注释字符

`;` 是 ProjectSettings **唯一**接受的注释字符。`#` 会被 `VariantParser::parse_tag_assign_eof()`
当成赋值名的开头，于是**这一行以及文件后面的一切被静默吞掉**（没有报错，只在那个不存在的
`=` 上 `ERR_FILE_EOF`）。曾经因此让六臂 A/B 的每一臂都跑在上一次的设置上。

- 写 `override.cfg` 只用 `;` 注释；
- `override.cfg` 放在 `<pck 所在目录>/`，`[section] key=value` 覆盖 `project.godot`；
- 它只覆盖 `ProjectSettings`（含 `hsl/*`）。`DOTNET_*` / `COMPlus_*` 是 hostpolicy 从
  进程环境读的，走 `userdata/hsl_dotnet.env`（见 `measurement.md` §4.1）。

## 9. 签名：`--bundle` 必须与 HAP 一致

`scripts/sign_hap_hokit.py` 的 profile 是 bundle 绑定的：

```bash
HOKIT_P12_PWD=... py -3 scripts/sign_hap_hokit.py \
  --hap <unsigned.hap> --bundle com.sts2ohos.hsl \
  --profile build/hokit-provision/com.sts2ohos.hsl.p7b
```

- `--bundle` 与 HAP 里的 `bundleName` 不一致 → `9568257 fail to verify pkcs7 file`；
- 启动器需要 `--acl ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY`（默认已带），否则
  JIT 与 ELF 加载会失败；
- profile 缓存到 `build/hokit-provision/` 后可以完全离线签名。

## 10. 构建与安装

| 现象 | 说明 |
|---|---|
| `bm install` 报 `9568263 install version downgrade` | 同 bundle 的 `versionCode` 必须单调递增；重新打包（每次自动 +1）或先卸载 |
| `bm install -r` 后桌面出现两个图标 | 设备上还有 2.x 的 `com.sts2ohos.runtime*` 包，卸载它们 |
| `hdc` 返回 `E001005` | 设备侧安装服务异常：重启 `hdc` 服务，确认设备解锁与调试授权 |
| 只 `bm install` 一个模块的 HAP | `bm` 会把同 bundle 的其它模块当成"移除" |
| `tar` 解 musl rootfs 时报设备号/权限错 | 用 `tar -xmf`（忽略 mknod 失败） |
| hvigor 对 `libs/` 里所有文件跑 `llvm-strip` | 现在 `libs/` 只有 `libentry.so`，不再有 `.dll`；旧流水线那句 `option is not supported for COFF` 已消失 |
| Node ≥ 26 下 hvigor 报 `ERR_INVALID_ARG_VALUE` | 它调 `fs.rmdirSync(dir,{recursive:true})`；用 DevEco 自带 Node 24（`HSL_NODE` 可覆盖） |

## 11. 错误码速查

| 值 | 含义 | 常见原因 |
|---|---|---|
| `0x8007000B` | `COR_E_BADIMAGEFORMAT` | 载荷里混进了 x64 托管程序集（ReadyToRun）；查 `.dll` 的 PE 机器字 |
| `0x80008089` | `CoreClrInitFailure`（hostfxr 包装） | 底层多半是 `0x8007000B` / `0x800701E7` |
| `0x800701E7` | `ERROR_INVALID_ADDRESS` | PAL 对**镜像页**做 `mprotect(RWX)` → `EINVAL`；需要打过补丁的 CoreCLR |
| `0x8007000E` | `ERROR_OUTOFMEMORY` | memfd 双映射被拒；或 `DOTNET_GCHeapHardLimit` 没设（region GC 默认按 256 GB 预留） |
| `0x80008087` | `CoreClrResolveFailure` | `deps.json` 还是 `win-x64`（没跑 `fix_deps.py`） |
| `-38` / `ENOSYS` | 系统调用被 seccomp 拦住 | 见 §4 |
| `13900002` | ArkTS `fs` 对超大文件/越权路径的通用错误 | 见 §5.1 |
| `9568263` / `9568257` | 版本降级 / pkcs7 校验失败 | 见 §9、§10 |
| `E001005` | hdc 安装通道异常 | 见 §10 |

## 12. 日志与调试命令

```bash
# 启动器
hdc shell aa start -a EntryAbility -b com.sts2ohos.hsl

# 游戏（正常路径是启动器点按钮；手动调试）
hdc shell aa start -a GameAbility -b com.sts2ohos.hsl

# 实时日志
hdc shell hilog | grep -E "LIB_GODOT|LIB_ENTRY|hsl-rt|hsl_elf_loader|HSL|sts2|FMOD|Spine|ModManager"

# 运行时启动日志（解包/映射耗时都在这里）
hdc shell "cat /data/app/el2/100/base/com.sts2ohos.hsl/haps/entry/files/runtime_boot.log"

# 实例日志回捞
hdc file recv /storage/media/100/local/files/Docs/Download/HSL/instances/<id>/logs/stderr.log .

# 进程/线程
hdc shell "ps -T -p $(pidof com.sts2ohos.hsl)"

# 崩溃（crash.txt 里是 fault address + 线程名 + 模块偏移）
hdc file recv /storage/media/100/local/files/Docs/Download/HSL/instances/<id>/logs/crash.txt .
```

`hostfxr` 诊断默认关闭，`HSL_DOTNET_TRACE=1` 时会写 `<logDir>/hostfxr.log`。

## 13. 已知无害噪声

| 日志 | 说明 |
|---|---|
| `No GDExtension library … sentry.gdextension` | 原版 PCK 没有 `openharmony.*` 条目，Sentry 扩展缺失 |
| `[sts2 ERROR] culture is en-US` | 游戏对非桌面 locale 的抱怨 |
| `text_server_adv … _ensure_cache_for_size` | 动态字体缓存警告 |
| `dxgi.dll` 缺失 | Windows 显卡探测，OHOS 上没有意义 |
