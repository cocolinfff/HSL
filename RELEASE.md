# HSL 3.1.0 发布说明

**《杀戮尖塔 2》HarmonyOS 手机 / 平板 / PC 三设备原生启动器 + 运行时**

3.1 是 3.0 单 HAP 架构的收口版本：**同一个 HAP 同时原生跑在手机、平板与 PC 上**。
发布资产仍是「一个启动器 HAP + 一个运行时 ZIP」，没有新增安装包、没有分设备构建、
没有额外运行时。

---

## 1. 三设备原生支持（单 HAP）

| 设备形态 | 实测机型 | `deviceTypes` | 结论 |
| :--- | :--- | :--- | :--- |
| 手机 | Huawei **Mate 90 Pro** | `phone` | ✅ 原生运行，零权限沙盒存储 |
| 平板 | Huawei **MatePad Mini** | `tablet` | ✅ 原生运行（紧凑横屏布局） |
| PC | Huawei **MateBook Pro S** | `2in1` | ✅ 原生运行（`Download/HSL` 公共目录） |

- 同一个 HAP 声明 `deviceTypes: ["phone", "tablet", "2in1"]`，用 **HarmonyOS SDK 26.0.1**
  编译（`targetSdkVersion` 6.1.0(23) / `compatibleSdkVersion` 6.0.0(20)），`libs/` 里仍然
  **只有** `libentry.so`（不含引擎、不含任何 `.dll`）。
- 三设备共用同一份 `hsl-runtime-coreclr.zip`（sha256 与 3.0 完全一致，运行时本身没有
  重新打包），设备差异全部由启动器在运行时探测 `deviceInfo.deviceType` 后分流，
  没有第二套代码路径、没有第二个包。
- 启动器按机型自适应：手机走 `compactLayout` 紧凑横屏单列、`HARMONY PHONE` 角标；
  平板 / PC 保持原大屏双列布局（`HARMONY PAD` / `HARMONY PC` 角标）。

---

## 2. 手机：零权限沙盒存储

手机端 `ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY` 的系统授权流程不可用（公共下载
目录在手机上不属于本应用），3.0 在 Mate 90 Pro 上会卡在授权弹窗。3.1 的处理：

- `GameStorage` 新增 `supportsPublicDownloadStorage()`：`deviceType === 'phone'`、或系统
  缺少 `SystemCapability.FileManagement.File.Environment.FolderObtain` 时**直接判否**，
  不再尝试 `getUserDownloadDir()`。
- 手机 / 无能力设备的数据根目录固定落到应用沙盒 `<filesDir>/HSL`（`initStorage` 里
  `HAS_PERMISSION = true` 短路），`EntryAbility` 也不再弹出下载目录授权框，
  冷启动少一次系统弹窗；平板 / PC 行为完全不变（`<Download>/HSL`）。
- `requestDownloadPermission` / `ensureDownloadPermission` 在沙盒模式下立即返回 `true`；
  授权接口回 `12100001` / `801`（能力不存在 / 参数不支持）时自动 `fallbackToSandboxStorage()`，
  不再把设备留在「未授权」死状态。
- `GameAbility` 只在 `launch.json` 里真的出现 `/storage/` 路径时才申请下载目录权限
  （手机永远不申请），权限列表按需拼装，避免无意义弹窗。
- 设置页把「存储目录」明确标成 `应用沙箱模式 (files/HSL)` 并隐藏无效的「检查 / 申请权限」
  按钮，用户不会对着一个永远授权不了的按钮点。

---

## 3. 手机：CoreCLR SELinux 复制回退

`hostpolicy` 从**应用目录**（`managed/`）推导 `NATIVE_DLL_SEARCH_DIRECTORIES`，而原生库在
`libs/`。PC 上这是零成本硬链接，但 **HarmonyOS 手机的 SELinux 策略在 `el2` 沙盒里同时禁止
`link()` 与 `symlink()`**，于是所有 P/Invoke（`libSystem.Native.so` 等）在手机上解析失败。

3.1 在 `hsl_runtime.cpp::link_natives_into_managed()` 里加了第三条路径：

1. `link()` → 2. `symlink()` → 3. **`copy_file_atomic()`**：`<dst>.tmp` 分块拷贝 → `chmod 0644`
   → `rename()` 原子落盘，半成品永远不会以正式文件名出现；
2. 目标文件已存在且**大小一致**即视为已同步（热启动每条库一次 `stat()`，0 拷贝），
   大小不一致则是上次中断的残留，先 `unlink` 再重来；
3. `libgodot.so`（~80 MiB，只由 `hsl_elf_loader` 映射、.NET 从不加载）被显式跳过，
   手机首启动只拷 ~25 MiB（约 30 ms），之后 0 开销；
4. 日志按 `linked / copied / skipped / failed` 四项分别计数，手机上能直接看到走的是哪条路。

---

## 4. `librawfile.z.so` 预加载（三设备通用）

`libgodot.so` / `libfmod.so` / `libfmodstudio.so` 都 import `OH_ResourceManager_*`
（`pck://` 与图片加载走的 rawfile 接口），该符号在 `/system/lib64/ndk/librawfile.z.so` 里，
而 app namespace 不继承 `/system/lib64/ndk`。3.1 把它加进 `preload_platform()`，
未解析导入从 26 个降到 0。

同时把预加载改成**「裸 soname 优先、绝对路径兜底」**：HarmonyOS 6.x 的 musl-ldso 会用
namespace 检查拒绝 `dlopen()` 绝对 `/system/lib64` 路径
（`check ns accessible failed namespace=moduleNs_default`），而裸 soname 能经由 app
namespace 正常解析；老镜像只认绝对路径。两条都试、失败才记日志，兼容新旧系统。

---

## 5. `LanInbox` PCK 自动回收

旧逻辑在启动时把 `versions/<id>/game.pck` 搬到 `active/game.pck`。在**沙盒模式（手机）**下
两者在同一文件系统，`renameSync` 会成功，于是版本目录里的包被「偷」到 `active/`，游戏卡片
显示成缺包。3.1 把 `repairActive()` 换成 `recoverMisplacedActivePck()`：

- 扫描所有版本，找出 `pckBytes` 与 `active/game.pck` **大小完全一致**的版本（同尺寸多个时
  只认唯一候选），把包**反向搬回** `versions/<id>/game.pck`；
- 只在 `versionsDir()` 内部搬，绝不把包搬出/搬进公共目录；
- 找不到确定目标时什么都不做（宁可不修，不猜错），失败只记日志。

---

## 6. JIT / ELF 内存权限（ACL）诊断

`mprotect(PROT_EXEC)` 失败（HAP 签名未授予 `ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY`）
以前的表现是：`setup()` 返回 `null`、游戏页黑屏、日志里只有一句 `SEGV_ACCERR`。
3.1 把它变成可诊断的显式错误链：

- `hslelf::end_batch()` 改为返回 `bool`：任一对象无法切成 RX 就**不跑任何初始化器**，
  由 `hsl_runtime.cpp` 返回 `elf loader: ...` 错误串，绝不跳进未执行映射自杀；
- `napi_init.cpp` 的 `setup()` 改为返回**字符串**：成功是 `""`，失败是可读错误
  （`libs/x.so FAILED to map: ...`、`libgodot.so did not export godot_init` ……），
  ArkTS 侧直接把它渲染在游戏页上，不再是黑屏；`Index.d.ts` 同步（`=> string`）；
- 关键路径错误（`rt_log_error`）同时写 `runtime_boot.log`、stderr 与 **HiLog**
  （`hdc hilog` 就能看到，不必先 `hdc file recv`）；
- 设置页新增只读诊断：`ALLOW_WRITABLE_CODE_MEMORY granted=yes/no`、缺失时给出
  「华为云调试默认签名不含此 ACL，需 DevEco / HoKit 带 ACL 签名」的明确指引；
- 启动器主页在缺 ACL 时显示可关闭的提示条，而不是等进游戏才炸。

---

## 7. 日志与崩溃符号化

- **`runtime_boot.log`**：`hsl_runtime.cpp` 的持久引导日志（解包 / 映射 / 重定位 / 初始化
  每一步），写 `<filesDir>/runtime_boot.log`；日志页现在会跨 `filesDir` 与
  `getApplicationContext().filesDir` 两处找它，并按 `mtime` 选出最新的一份默认展示。
- **`crash.txt` 真正可读**：`crash_guard.cpp` 的地址解析改走 `hsl_elf_loader` 的
  `hsl_dladdr()`（平台 `dladdr()` 只认识系统链接器加载的镜像，对我们匿名映射的
  `libgodot.so` / `libcoreclr.so` / `libfmod.so` **全部返回空**），因此现在每一帧都带
  `模块名 + 偏移`（可直接喂 `addr2line` / `llvm-symbolizer` / IDA）；
- **39 位地址空间**：Mate 90 Pro 的栈落在 `0x5a..`–`0x7f..` 区间，旧代码硬编码的
  `0x7e0000000000..0x800000000000` 窗口把每一帧都判成非法，帧指针链是空的。3.1 改成
  **相对 SP 的有界窗口**（`sp .. sp+16 MiB`），手机与 PC 都能走出完整链；
- 崩溃头部与每条已解析地址同时镜像到 HiLog（前 12 帧），沙盒文件读不到时日志仍在；
  原始 `pc/lr/addr` 在解析**之前**先落盘，解析卡住也不会丢掉现场。
- 启动器日志页：新增 `runtime_boot.log` / `godot.log`、按 `mtime` 排序、同名多份自动去重
  编号、切换文件自动回到顶部、崩溃日志默认优先展示。

---

## 8. 发布资产

| 资产 | 体积 | 说明 |
| :--- | ---: | :--- |
| `hsl-launcher-unsigned.hap` | **~3.7 MiB** | 启动器（`com.sts2ohos.hsl`），`deviceTypes: ["phone","tablet","2in1"]`，`libs/arm64-v8a/` 里只有 `libentry.so` |
| `hsl-runtime-coreclr.zip` | **~66.6 MiB** | 引擎 + CoreCLR + FMOD + Spine + 187 个托管程序集（`libs/` 24 个原生库、`managed/` 187 `.dll` + 4 `.json`、`runtime_manifest.json`），**与 3.0 字节一致** |

两个文件配对使用：启动器 HAP 装一次，运行时 ZIP 由启动器「一键安装」下载并解包到
`filesDir/runtimes/coreclr`（也可以手动把 zip 放进下载目录或拖进窗口）。

> 发布时请把 `scripts/build_release.py` 生成的 `manifest.json` 与上面两个文件**一起**传到
> Release 资产里。启动器的「检查更新」直接读
> `ghfast.top/https://github.com/<repo>/releases/latest/download/manifest.json`，
> 大陆网络不用代理就能秒出更新提示；缺了它就只能回退 GitHub API，等于必然超时。

> HAP 未签名。装到本机前请用 [HoKit](https://github.com/yabi-zzh/HoKit) 或自己的开发者
> 证书自签名（见 [docs/building.md](docs/building.md#8-签名与安装)）。**签名 profile 必须
> 带 `ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY`**，否则 `hsl_elf_loader` 无法把
> 匿名映射切成可执行，运行时会在启动阶段明确报错退出（设置页会直接显示缺 ACL）。

---

## 9. 升级注意事项

1. 从 3.0 升级：**直接 `hdc install -r` 覆盖安装即可，不要卸载**。数据根目录（PC / 平板
   `<Download>/HSL`、手机 `<filesDir>/HSL`）、存档槽位与实例都不动。
2. 3.1 没有更换运行时格式：`hsl-runtime-coreclr.zip` 与 3.0 完全相同，已装过 3.0 运行时的
   设备**不需要**重新下载运行时。
3. 从 2.x 升级仍然是破坏性变更：旧的 AOT 通道与外挂 `runtime-host` 运行时 HAP 不再被支持，
   请先卸载 `com.sts2ohos.runtime*` 包。
4. **存档兼容**：`Download/HSL/saves/` 与 `Download/HSL/instances/<id>/save/` 下的存档继续可用，
   不需要迁移。手机沙盒模式下存档位于 `<filesDir>/HSL/saves/`，首次启动一次性迁移/新建。
5. 手机上如果旧版把 `active/game.pck` 搬走过，3.1 启动时自动搬回对应版本目录，无需手动干预。
6. 若签名缺 `ALLOW_WRITABLE_CODE_MEMORY`，设置页会显示「缺少 JIT 内存权限 (ACL)」并拒绝
   启动运行时——换带 ACL 的签名重装即可，不是运行时包损坏。

---

## 10. 校验

每次发布都会产出 `build/release/<label>/manifest.json`，内含两个仓库的 commit、引擎
`libgodot.so` 的原始与 strip 后 md5、`hsl-runtime-coreclr.zip` 的 sha256、launcher HAP 的
md5/sha256 与 `versionCode`，以及 `hsl.dirty` / `engine.dirty`（3.1.0 起必须在干净工作树上
构建，两者都为 `false`）。`hsl-runtime-coreclr.zip.sha256` 随构建生成，可直接比对。

复现构建见 [docs/building.md](docs/building.md)。

---

## 附录 A：3.0 基线（3.1 继续沿用）

3.0 建立的架构在 3.1 里一行未改，此处保留要点：

- **单 HAP + CoreCLR ZIP**：不再有独立 `runtime-host` HAP 与 AOT 通道；进程内 clean-room
  AArch64 ELF 加载器（`hsl_elf_loader`）+ `OHAudio` CFI trampoline（`audio_cfi_shim`）。
- **性能（MateBook Pro S，90 秒同种子 AutoSlay A/B）**：帧均值 15.2–16.2 ms → **11.15 ms**，
  主线程 CPU 13.7 → **9.99 ms**，`dt95` 43–44 → **19.69 ms**，`dt99` 94–103 → **76.10 ms**，
  `>33 ms` 帧 8.2% → **2.2%**，`>50 ms` 帧 4.0% → **1.4%**。
- **UI**：华为白红配色自动跟随系统浅/深色、动漫风格界面、紧凑 Mod 列表、夸克网盘备用下载
  弹窗、Diet 包 O(1) 原地导入。

---

# HSL 3.0 发布说明（历史）

**《杀戮尖塔 2》HarmonyOS PC 原生启动器 + 运行时**

3.0 是一次架构换代：**一个 HAP + 一个运行时 ZIP**。旧的 AOT 通道、外挂
`runtime-host` 运行时 HAP、以及"引擎打进 HAP"的打包方式全部移除。

---

## 1. 发布资产

| 资产 | 体积 | 说明 |
| :--- | ---: | :--- |
| `hsl-launcher.hap` | **~5.5 MiB** | 启动器（`com.sts2ohos.hsl`）。`libs/arm64-v8a/` 里只有 `libentry.so`，不含引擎、不含 `.dll` |
| `hsl-runtime-coreclr.zip` | **~66.6 MiB** | 引擎 + CoreCLR + FMOD + Spine + 187 个托管程序集（`libs/` 23 个原生库、`managed/` 187 `.dll` + 4 `.json`、`runtime_manifest.json`） |

两个文件配对使用：启动器 HAP 装一次，运行时 ZIP 由启动器「一键安装」下载并解包到
`filesDir/runtimes/coreclr`（也可以手动把 zip 放进 `Download/HSL/coreclr/` 或拖进窗口）。

> 发布时请把 `scripts/build_release.py` 生成的 `manifest.json` 与上面两个文件**一起**传到
> Release 资产里。启动器的「检查更新」直接读 `ghfast.top/https://github.com/<repo>/releases/latest/download/manifest.json`，
> 大陆网络不用代理就能秒出更新提示；缺了它就只能回退 GitHub API，等于必然超时。

> HAP 未签名。装到本机前请用 [HoKit](https://github.com/yabi-zzh/HoKit) 或自己的开发者
> 证书自签名（见 [docs/building.md](docs/building.md#8-签名与安装)）。

---

## 2. 游戏瘦身包（Diet Pack）

`SlayTheSpire2.diet.zip` **固定在 `2.0` Release，不随每个版本重传**（内容与游戏版本相关，
与 HSL 版本无关）：

| 通道 | 地址 |
| :--- | :--- |
| CDN 直链 | <https://h-sts2-launcher.bond/SlayTheSpire2.diet.zip> |
| GitHub `2.0` Release | <https://github.com/cocolinfff/HSL/releases/download/2.0/SlayTheSpire2.diet.zip> |
| 夸克网盘（备用） | <https://pan.quark.cn/s/32c3d01e413f> 提取码 `r5aj` |

启动器默认先走 CDN、失败回退 GitHub；夸克网盘只在两个直链都不可达时作为人工兜底
（启动器里会给出提示与提取码）。有 Steam 正版也可以用 `scripts/pck_diet.py` 自己生成。

---

## 3. 3.0 主要变化

### 3.1 单 HAP + CoreCLR ZIP 运行时

- **进程内 clean-room AArch64 ELF 加载器**（`hsl_elf_loader`）编进已签名的 `libentry.so`：
  `mmap(MAP_ANONYMOUS)` 预留 + `pread` 载入段 + `mprotect(PROT_EXEC)`，裸 TLSDESC thunk、
  `p_filesz` 静态 TLS 拷贝、`dl*` / `dl_iterate_phdr` interposition。因为
  HarmonyOS 内核的 `MAP_XPM` 校验拒绝 `dlopen()` 非 HAP 来源的 `.so`，这是"引擎不进 HAP"
  唯一的合规路径。
- **`OHAudio` CFI trampoline**（`audio_cfi_shim`）：`libohaudio` 的写回调经
  `__cfi_slowpath` 校验，回调指针落进匿名映射会 `SEGV_ACCERR`。回调改注册在
  `libentry.so`（链接器正常加载的 DSO，shadow 条目为"无 CFI"）再转发，Godot 与 FMOD
  两套音频注册 API 都覆盖。
- **效果**：不再需要独立 `runtime-host` HAP，也不再有任何 AOT / `beta` 兼容层。实测
  稳态开销 **~0%**，每次启动的 ELF 加载约 **212 ms**（之后走 `.ready` 缓存，0 ms 解包）。

### 3.2 引擎与运行时性能

MateBook Pro S、90 秒 AutoSlay 受控 A/B（`seed=424242`，同引擎、同缓存状态）：

| 指标 | 改前 | 3.0 |
| :--- | ---: | ---: |
| 帧均值 | 15.2–16.2 ms | **11.15 ms**（−27~31%） |
| 主线程 CPU | 13.7 ms | **9.99 ms** |
| `dt95` | 43–44 ms | **19.69 ms** |
| `dt99` | 94–103 ms | **76.10 ms** |
| `>33 ms` 帧 | 8.2% | **2.2%** |
| `>50 ms` 帧 | 4.0% | **1.4%** |

关键收益点：

- `particles.glsl` 的 3D 吸引子 / 碰撞体按 `ShaderRD` defines 裁剪
  （`vkCreateComputePipelines` 1.1–1.4 s → 5–20 ms）；
- RenderingDevice 空管线保护 + Canvas 异步 PSO（首帧管线创建不再落在帧内）；
- `OH_NativeVSync_SetExpectedFrameRateRange({60,120,120})`；
- VFX draw-warm 预热（首次出现的特效在加载期先画一帧）；
- 去掉游戏 `PreloadManager` 里强制的 3 处 `GC.Collect()`；
- PSO 缓存预热收尾改为按 `mtime` 轮询判定（不再固定等待，热缓存一定完整）。

被否决并已回退的方案（Canvas 重绘合并、`GameServiceKit`、`uclamp`/QoS、`.NET 9` GC 环境
变量、粒子管线移出渲染线程 ……）记在 [docs/performance.md](docs/performance.md)，**不要重复尝试**。

### 3.3 启动器 UI 与体验

- 华为白红配色，自动跟随系统浅色/深色，动漫风格界面；新的 HSL v3 启动器图标 + 原版
  STS2 `GameAbility` 图标。
- 夸克网盘备用下载弹窗（直链不可达时给地址 + 提取码）。
- 紧凑 Mod 列表：拖动或箭头排序、一键全开/全关、类型标签。
- 纯净设备首次启动的下载目录权限申请流程（未授权时给出明确原因与跳转）。
- Diet 包导入 O(1)：1 GB 级 zip 只做条目索引，不再逐文件复制。

---

## 4. 升级注意事项

1. **破坏性变更**：旧的 AOT 通道与外挂 `runtime-host` 运行时 HAP 不再被支持。请先卸载
   设备上的 `com.sts2ohos.runtime*` 包（`bm uninstall -n com.sts2ohos.runtime.coreclr` 等），
   再装 3.0 启动器，避免两个图标/两份数据并存。
2. 3.0 启动器只装一个 HAP，桌面只有一个图标；`GameAbility` 跑在同一个 HAP 的 `:game` 进程里。
3. **存档兼容**：`Download/HSL/saves/` 与 `Download/HSL/instances/<id>/save/` 下的存档继续可用，
   不需要迁移。
4. 旧的 `Download/HSL/versions/<id>/game.pck` 仍能识别（兼容分支），但推荐用
   「一键安装」或把游戏包导入到 `Download/HSL/games/<id>/`。
5. 如果之前手动往 `Download/HSL/coreclr/` 放过旧的 zip，3.0 会重新解包（`.ready` 戳记里的
   大小/条目数不匹配即视为过期），无需手动删除。

---

## 5. 校验

每次发布都会产出 `build/release/<label>/manifest.json`，内含两个仓库的 commit、引擎
`libgodot.so` 的原始与 strip 后 md5、`hsl-runtime-coreclr.zip` 的 sha256、launcher HAP 的
md5 与 `versionCode`。`hsl-runtime-coreclr.zip.sha256` 随构建生成，可直接比对。

复现构建见 [docs/building.md](docs/building.md)。
