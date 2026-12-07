# 架构（HSL 3.0）

HSL 3.0 是**一个 HAP + 一个 ZIP**：

```
                      ┌─────────────────────────────────────────────────────┐
   用户 ─────────────▶│ hsl-launcher.hap   com.sts2ohos.hsl          │
                      │                                                     │
                      │  EntryAbility（启动器 UI，ArkTS/ArkUI）              │
                      │  GameAbility （process = ":game"）                  │
                      │  libs/arm64-v8a/libentry.so  ← 唯一的原生库          │
                      │      ├─ hsl_runtime.cpp      解包/挂载/环境变量      │
                      │      ├─ hsl_elf_loader.cpp   进程内 AArch64 ELF 加载 │
                      │      ├─ audio_cfi_shim.cpp   OHAudio CFI trampoline  │
                      │      ├─ napi_init.cpp        NAPI + launch.json      │
                      │      └─ crash_guard.cpp      seccomp/GC/日志轮转     │
                      └───────────────────────┬─────────────────────────────┘
                                              │ 解包一次
                      ┌───────────────────────▼─────────────────────────────┐
                      │ <filesDir>/runtimes/coreclr/                        │
                      │   libs/      24 个原生库（strip 过的引擎 + CoreCLR/   │
                      │              FMOD/Spine/libc++_shared/OpenSSL…）     │
                      │   managed/   186 .dll + 4 .json（sts2.dll、BCL…）    │
                      │   runtime_manifest.json   引擎 md5 + 每文件 md5      │
                      │   .ready      size+mtime+条目数+引擎大小 戳记        │
                      └─────────────────────────────────────────────────────┘
                                              │ mmap/memcpy/mprotect
                      ┌───────────────────────▼─────────────────────────────┐
                      │ 引擎（匿名映射，内核无文件页可执行权限）             │
                      │ hostfxr → hostpolicy → coreclr → sts2.dll → mods     │
                      └─────────────────────────────────────────────────────┘
```

数据面（游戏包 / 实例 / mod / 存档）在公共 `Download/HSL/`，见 §6。

---

## 1. 一个 HAP，两个 ability

| ability | 进程 | 职责 |
|---|---|---|
| `EntryAbility` | 默认进程 | 启动器 UI：运行时安装、游戏包导入、Mod 管理、设置、日志 |
| `GameAbility` | `:game`（`module.json5` 的 `"process": ":game"`） | 承载游戏：写 `launch.json`、调 `libentry.so`、跑引擎主循环 |

- 两个 ability 在**同一个 bundle、同一个 HAP**，所以桌面只有一个图标，沙箱也只有一个。
- `module.json5` 的权限只有三条：`INTERNET`、`kernel.ALLOW_WRITABLE_CODE_MEMORY`
  （JIT 与 ELF 加载必需）、`READ_WRITE_DOWNLOAD_DIRECTORY`（公共 `Download/HSL`）。
- `GameAbility` 的窗口模式声明为 `fullscreen`；分屏/浮窗由启动器按实例设置处理。

## 2. 进程内 AArch64 ELF 加载器（`hsl_elf_loader`）

### 2.1 为什么需要它

HarmonyOS 内核在 `MAP_XPM` 里校验可执行页的代码签名：**只允许 `dlopen()` HAP
`libs/<abi>/` 或系统目录下的 `.so`**，从数据目录（`el2`）打开会得到
`No such file or directory`，即使 `FileAccess::exists()` 为真。因此"引擎不进 HAP"
只有一条合规路径——自己把 `.so` 映射进**匿名内存**（匿名 RW → RX 是允许的）。

### 2.2 怎么做的

对每个 `.so`：

1. `open(O_RDONLY)` + `mmap(PROT_READ, MAP_PRIVATE, fd)` 只读映射源文件（**没有**
   `PROT_EXEC`，所以不触发代码签名校验）；
2. 按 `PT_LOAD` 的 `p_vaddr` 范围算出镜像跨度，`mmap(PROT_READ|PROT_WRITE,
   MAP_PRIVATE|MAP_ANONYMOUS)` 预留，然后 `memcpy` 每个段的 `p_filesz` 字节（`.bss` 靠
   `memset` 归零）；
3. 解析 `PT_DYNAMIC`：`DT_NEEDED` 递归加载、`DT_HASH`/`DT_GNU_HASH` 符号查找、
   `VERDEF`/`VERNEED`/`VERSYM` 版本过滤；
4. 重定位：`RELATIVE`、`ABS64`、`GLOB_DAT`、`JUMP_SLOT`、`TLSDESC`、
   `TLS_DTPMOD64`/`TLS_DTPREL64`/`TLS_TPREL64`、`IRELATIVE`、`COPY`、`NONE`；
5. 按 `p_flags` 逐段 `mprotect`（`r-x` / `rw-`），`PT_GNU_RELRO` 单独收成 `PROT_READ`；
6. 按依赖顺序跑 `DT_INIT_ARRAY` / `DT_INIT`。

### 2.3 TLS

- 一个 **32 KiB 的 `thread_local` 静态 TLS 块**（`kTlsBlockSize`，最多 64 个模块）由所有
  自加载对象共享，`TLSDESC` 解析就是一次指针加法。刻意做小：`libentry.so` 的 `PT_TLS`
  会被引擎的每个线程各分配一份，128 KiB 会平白吃掉 ~5 MiB RSS。
- 只拷贝 `PT_TLS.p_filesz`（真正的初始化镜像），其余 `.tbss` 保持清零。`libcoreclr` 的
  `PT_TLS` 是 `p_filesz=4 / p_memsz=448`——按 `p_memsz` 拷贝会把堆上的邻居踩掉。
- `TLSDESC` 用一条 **naked thunk**（`hsl_tlsdesc_resolver`）进 C 解析器，避免在编译器
  生成的 TLS 序列里做函数调用；`__tls_get_addr` 有独立 trampoline（我们的块不是
  TP 相对的）。

### 2.4 `dl*` interposition 与栈回溯

自加载对象对 `dlopen`/`dlsym`/`dlvsym`/`dlclose`/`dlerror`/`dladdr`/`dl_iterate_phdr`
的重定位绑定到 `hsl_*` 实现：

- 参数是**自加载的** handle → 我们自己的分层查找；
- 参数是系统 handle / 未知名字 → 转发给平台实现，所以系统代码调这些函数行为不变；
- 查找层次：自加载对象 → `libentry.so` 导出 → `RTLD_DEFAULT` → 桩函数。

`dl_iterate_phdr` 会把匿名映射的镜像也报出来，并保留 `PT_GNU_EH_FRAME`，这样 libgcc 的
unwinder 与 CoreCLR 自己的栈回溯器都能穿过匿名映射。

### 2.5 为什么 `libgodot.so` 一个 `DT_NEEDED` 都没有

引擎在 `platform/openharmony` 下把依赖全部编译进来（`use_static_cpp=no` 只影响
`libc++_shared.so` 这一条，由 elf 加载器按 soname 显式解析），所以 `libs/libgodot.so` 的
`PT_DYNAMIC` 里 **`DT_NEEDED` 条目数为 0**——它不是靠自己的依赖链
去找 `libcoreclr.so` / `libc++_shared.so` / FMOD，而是靠 `libentry.so`（HAP 里唯一的原生库）
建立的**全局符号作用域**：`hsl_elf_loader` 先映射 `libentry.so` 让系统把它的导出放进
`RTLD_DEFAULT`，之后每个自加载对象的重定位都在"自加载对象 → `libentry.so` 导出 →
`RTLD_DEFAULT` → 桩函数"这条层次里查找（§2.4）。

实际后果有两个：

- 换库顺序/漏库不会表现为 `DT_NEEDED` 报错，而是加载期的 "symbol not found"；
  `scripts/check_runtime_pack.py` 因此显式核对 `libs/` 的条目集合；
- 任何**真的**带 `DT_NEEDED` 的自加载对象（`libcoreclr.so` 带
  `libgcc_s.so.1`/`libstdc++.so.6`/`libc.so`，FMOD 带 `libohaudio.so` 等）都必须由加载器的
  `DT_NEEDED` 递归逻辑先解析掉，并且名字不能是 musl 的
  `libc.musl-aarch64.so.1`（`stage_dotnet.py` 原地改写）。

### 2.6 代价

- 每次启动：`libs/` 全量映射 + 重定位 **约 212 ms**；`.ready` 命中时解包 0 ms。
- 稳态：**~0%** 开销（所有调用点都是正常间接调用，没有解释层）。
- 只在 `HSL_ELF_LOADER=1` 时引擎侧才把 `OS_Unix::open_dynamic_library` 等改走
  `hsl_elf_*`（`engine/godot` 的 `drivers/unix/os_unix.cpp`）；3.0 由 `hsl_runtime.cpp` 无条件设置。

## 3. `audio_cfi_shim`：OHAudio 回调不能落在匿名映射里

`libohaudio.so` 是 CFI 加固库，间接调用音频回调前先走
`__cfi_slowpath(TypeId, Ptr)`，它读 `CFIShadow[(Ptr >> 17) & ~1]`。`ld-musl` 的
`init_cfi_shadow()` 用 `mmap(PROT_NONE, 2 GiB)` 预留 shadow 表，只为**链接器自己加载的**
DSO 物化切片。`hsl_elf_loader` 映射的 `libgodot.so` / `libfmod.so` 不在表里，于是这次
**读**直接 `SEGV_ACCERR`：

```
*** FATAL SIGNAL 11 (si_code=2) thread=OS_AudioWriteCB
#00 ld-musl-aarch64.so.1(__cfi_slowpath+64)
#01 libohaudio.so(OHAudioRendererModeCallback::OnWriteData+412)
```

修法：**永远不把自加载的函数指针交给 CFI 加固的系统库**。回调一律注册在 `libentry.so`
（普通的链接器加载 DSO，shadow 条目表示"本 DSO 无 CFI"，检查立即返回），由 shim 转发到
引擎/FMOD 的真实回调。两套注册 API 都覆盖：

| 模块 | API |
|---|---|
| `libgodot.so` | `OH_AudioStreamBuilder_SetRendererWriteDataCallback`（typed） |
| `libfmod.so` | `OH_AudioStreamBuilder_SetRendererCallback`（deprecated struct） |

另外也覆盖 capturer 回调（同样的间接调用）。shim 打印的证据行会给出回调地址落在哪个
VMA，方便区分"匿名映射"与"DSO"。

## 4. 运行时目录、解包与 `.ready`

- 目录：`<filesDir>/runtimes/<channel>`。频道即运行时家族：`coreclr`（STS2/CoreCLR）与
  `universal`（Godot 4.5 GDScript）出货，未来的 Godot 3 / Ren'Py / RPG Maker 只是新频道；
  载荷的形态（入口库、加载顺序、是否带 `managed/`）由 `runtime_manifest.json` 描述，
  见 **`runtimes.md`**。
- zip 来源顺序：`launch.json` 指定的路径 → `Download/HSL/<channel>/hsl-runtime-<channel>.zip`
  → `Download/HSL/hsl-runtime-<channel>.zip` → `filesDir/hsl-runtime-<channel>.zip`。
- **原子解包**：先解到 `<dir>.unpack`，成功后 `rename` 覆盖 `<dir>`；中途被杀或 el2 配额
  用尽，旧运行时仍然可用。
- **`.ready` 戳记**：记录 zip 的 `size`+`mtime`、条目数、`entryLib`（默认
  `libs/libgodot.so`）大小。命中即
  "两次 `stat()` + 一次小文件读"直接进入映射；不命中（zip 换了、被截断、条目数不对）才
  重新解包。
- 启动日志固定写在 `<filesDir>/runtime_boot.log`：

```
[hsl-rt] runtime=... zip=... cached=1|0
[hsl-rt] extract_ms=... files=...
[hsl-rt] lib libgodot.so mapped in ... ms span=... unresolved=0
[hsl-rt] engine ready: godot_init=0x... total_boot_ms=...
```

## 5. 启动契约

`GameAbility` 把参数写成 `<module files>/launch.json`，`napi_init.cpp` 读它并转成环境变量；
`hsl_runtime.cpp` 再补运行时侧的一组：

| 来源 | 名称 | 作用 |
|---|---|---|
| `launch.json` | `pckPath` / `modsDir` / `saveDir` / `logDir` | 游戏包、mod、`user://`、日志目录 |
| `launch.json` | `channel` | 运行时频道（`coreclr` / `universal` / 未来的家族，见 `runtimes.md`） |
| `launch.json` | `engineKind` / `extraArgs` | 引擎家族提示（缺省 `sts2`）。`extraArgs` 里的内部哨兵 `generic-godot`、`engine=<kind>` 被消费，其余 token 逐条进入 argv |
| `launch.json` | `mpHost` / `mpPort` / `mpClientId` | 联机地址，折叠成 `HSL_MP_*` / `HSTS_MP_*` |
| `launch.json` | `clArgs` | 逐字 argv（`--main-pack`、`--force-steam=off`…） |
| 环境变量 | `HSL_MODS_DIR` / `HSL_USER_DATA_DIR` / `HSL_EXEC_PATH` / `HSL_LOG_DIR` | 引擎补丁读的路径 |
| 环境变量 | `HSL_MANAGED_DIR` / `HSL_DOTNET_LIBS` / `HSL_PACK_LIBS` | 托管目录与原生库目录（同一个 `runtimes/<channel>/libs`）；前两个只在 `monoEnabled` 时设置 |
| 环境变量 | `HSL_ELF_LOADER=1` | 引擎的 `dlopen` 走 `hsl_elf_*` |
| 环境变量 | `MONOMOD_HelperDropPath` | 指向解包出来的 `libs/libmm_exhelper.so` |
| 环境变量 | `DOTNET_*` / `COMPlus_*` | 见 `modding.md` §5.5；GC 上限由 `crash_guard.cpp` 先设 |

## 6. 目录布局

### 6.1 公共 `Download/HSL/`（用户可见、两个 ability 共享）

```
Download/HSL/
  games/<id>/game.pck          游戏包（原版 / Diet / 用户自己导入）
  instances/<id>/
    instance.json              名称、版本、渲染设置、mpHost、控制台开关
    mods/                      启用的 mod（运行时只扫这里，这就是开关）
    mods-disabled/             禁用的 mod
    save/                      user://（存档、vulkan/、shader_cache/）
    logs/                      stdout.log / stderr.log / crash.txt / hostfxr.log
    release_info.json          游戏版本信息（联机与 mod 校验依赖它）
  saves/slot<N>/<profile>/saves/  存档槽（多槽并存的"当前进度/当前局"）
  mods/                        全局 mod 池
  inbox/                       拖拽/批量导入的暂存
  coreclr/hsl-runtime-coreclr.zip   可选的手动投放点
```

### 6.2 应用沙箱 `<filesDir>/`

```
files/
  runtimes/coreclr/{libs,managed,runtime_manifest.json,.ready}
  games/<id>/game.pck          内部缓存副本（导入时生成）
  tmp/                         CoreCLR/hostfxr 的 TMPDIR
  runtime_boot.log             运行时启动日志
  launch.json                  GameAbility 写的启动参数
```

> 公共目录有两个路径视角：应用内 `Environment.getUserDownloadDir()` 给出
> `/storage/Users/currentUser/Download/HSL`，`hdc shell` 看到的是
> `/storage/media/100/local/files/Docs/Download/HSL`。传错的表现是
> `Couldn't load project data at path "."`。

## 7. `HSL_GameThread`：8 MB 专用游戏线程

ArkUI 的 `OS_VSyncThread` 栈太小，CoreCLR 在 FMOD/Spine 就绪后的 `alloca` 会踩 guard page
（`SIGSEGV ... addr == sp`，`libcoreclr+0x63077c`）。引擎 fork（`engine/godot` →
`platform/openharmony/os_openharmory.cpp`）把整个 `main_loop_iterate`/`godot_step` 搬到一条
8 MB 栈的线程（`pthread_setname_np("HSL_GameThread")`），ArkUI 线程只投递窗口与输入事件。
这是 CoreCLR 能跑长局的必要条件，排查时用

```bash
hdc shell "ps -T -p $(pidof com.sts2ohos.hsl)"
```

## 8. .NET 载荷从哪来

| 来源 | 内容 |
|---|---|
| 官方 `Microsoft.NETCore.App.Runtime.linux-musl-arm64` 9.0.x | arm64 框架程序集 + `libSystem.*.so`（`build/hsl/fx-arm64/`） |
| 打过补丁的 CoreCLR（`loader/coreclr/ohos-coreclr.patch`） | `libcoreclr/libclrjit/libclrgc/libhostfxr/libhostpolicy`（`build/hsl/runtime/native/`） |
| Steam `data_sts2_windows_x86_64/` | 游戏与第三方托管 DLL（IL 与架构无关，`build/managed-game/`） |
| Alpine crossrootfs | `libstdc++.so.6`、`libgcc_s.so.1`、`libcrypto.so.3`、`libssl.so.3` |

四者在 `scripts/stage_dotnet.py` 里合成一个自包含目录（`fix_deps.py` 之后改写 deps），再由
`scripts/build_runtime_zip.py` **直接拼装**成 `libs/` + `managed/`：引擎 `.so` 加
`build/hap-payload` 的 FMOD/Spine/GDExtensions，加上 `build/hsl/dotnet` 的全部原生库与托管
程序集，以及 SDK 的 `libc++_shared.so`。**没有中间载荷 HAP**。详见 `building.md`。

## 9. 与 2.x 的差异

| 2.x | 3.0 |
|---|---|
| 启动器 HAP + 运行时 AOT HAP + 运行时 CoreCLR HAP | 一个启动器 HAP + 一个运行时 ZIP |
| 引擎在 HAP `libs/` 里，由系统链接器 `dlopen` | 引擎在 el2，由 `hsl_elf_loader` 映射进匿名内存 |
| AOT（NativeAOT `sts2.so`）与 CoreCLR 双通道 | 只有 CoreCLR |
| 跨 bundle `startAbility` + Want 参数 | 同一 HAP 的 `:game` 进程 + `launch.json` |
| 引擎由系统链接器加载，回调天然在 CFI shadow 里 | 引擎在匿名映射里，回调必须经 `audio_cfi_shim` 转发 |
