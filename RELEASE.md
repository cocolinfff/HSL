# HSL 3.0 发布说明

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
