# AOT 通道评估：能否让 release 签名的手机跑起来

结论先说：**能跑，但只对“无 mod”或“仅资源替换型 pck mod”成立；代价是放弃 .NET mod 生态，
并且必须为每个游戏版本重新生成 AOT 镜像。** 另外，当前版本的动画/粒子优化有相当一部分是以
C# mod 形式存在的，AOT 下会整体失效，需要改写进引擎或静态代码。

## 1. 为什么 AOT 在手机上可行

release 签名下手机拒绝的是**匿名可执行内存**（`mprotect(RW→RX)` = `EINVAL`），而不是文件映射：

| 能力 | release + 手机实测 |
|---|---|
| `dlopen` HAP `libs/arm64-v8a/*.so` 并调用 | ✅ 成功（返回 42） |
| HAP 内文件 `mmap(PROT_READ\|PROT_EXEC)` | ✅ 成功 |
| 匿名页 `RW→RX` / `RWX` | ❌ `EINVAL` |
| CoreCLR `coreclr_initialize` | ❌ PAL 提交 RWX 失败后 `SIGSEGV` |

AOT 镜像（`sts2.so`）是普通 ELF 共享库，随 HAP 一起签名、由系统加载器映射，走的是第一行那条
路径——**不需要任何匿名可执行页**。2.x 时期的产物可以证明这条路曾经成立：

```
build/huawei-test/aot/hsl-runtime-aot-release-unsigned.hap   218 MB, versionCode 1000057
  libs/arm64-v8a/sts2.so            129.4 MB   NativeAOT 复合镜像
  libs/arm64-v8a/libgodot.so         81.8 MB
  libs/arm64-v8a/libfmod*.so / libspine… / libc++_shared.so
```

## 2. 这条路丢了什么

| 能力 | CoreCLR（现状） | AOT |
|---|---|---|
| C# 游戏本体 | ✅ | ✅（编译进 `sts2.so`） |
| 资源替换型 `.pck` mod | ✅ | ✅（`load_resource_pack` 即可，见 `scripts/pck_mod_check.py`） |
| 需要 `ModManager` 注册的 `.pck` mod | ✅ | ❌（ModManager 是 C#，AOT 下不执行） |
| DLL mod / Harmony detour | ✅ | ❌（没有 IL，没有动态代码生成） |
| 内建 C# mod（`HslVulkanWarmup`、`HslGcTune`、`HslAutoProbe`、`HslLanMultiplayer`） | ✅ | ❌ 必须改写进引擎或游戏代码 |
| 分层 JIT / PGO 调优 | ✅ | ❌（AOT 无 tiering，热路径一次性定型） |

`scripts/pck_mod_check.py` 的注释把这个边界说得很直白：它判断的是“这个包是替换已有资源，
还是要求 C# 侧的 `ModManager` 注册新内容”——前者能挂载，后者在 AOT 上无法运行。

## 3. “旧 AOT 没跟上现在的优化”——具体差在哪

旧镜像（1000057）早于 3.x 的这批工作，其中**只有一部分会随重新编译自动继承**：

| 优化 | 所在层 | AOT 重建后是否保留 |
|---|---|---|
| 粒子管线预编译、粒子预设三档 | 引擎 C++（`engine/godot` fork） | ✅ 随 `libgodot.so` 重编 |
| `NativeVSync` 120 Hz 提示、PTOP 帧分解 | 引擎 C++ | ✅ |
| 着色器预热顺序、PSO 缓存轮询 | 启动器（ArkTS/C++）+ 预热计划 | ✅（与运行时无关） |
| **首帧 VFX 开销挪到空闲帧** | C# 内建 mod `HslVulkanWarmup` | ❌ 需改写进引擎 |
| **去掉强制的全堆 `GC.Collect()`** | C# 内建 mod `HslGcTune` | ❌ 需改写进游戏代码 |
| 帧预算探针、AutoSlayer 无人值守 | C# mod / 测试工具 | ❌（仅开发用途，可不追） |

也就是说：**动画/粒子这块最影响观感的收益，恰好落在会被 AOT 砍掉的 C# mod 层**。要让 AOT
版本达到当前体验，必须先做一次“mod → 引擎/静态代码”的搬迁，否则 AOT 手机版会比平板版更卡。

## 4. 重建 AOT 通道需要做什么

1. **找回 AOT 管线**：2.x 的 NativeAOT 构建脚本在 3.0 被移除（`docs/building.md` 明确写
   “没有 AOT 通道”），需要从历史提交里恢复，并适配当前 `stage_dotnet.py` 的输入。
2. **镜像按游戏版本重生成**：`sts2.so` 与 `SlayTheSpire2.pck`、`sts2.dll` 版本强绑定，
   游戏一更新就必须重编，不能像现在的运行时 zip 那样跨版本复用。
3. **搬迁 C# mod**：`HslVulkanWarmup`（VFX 预热）、`HslGcTune`（GC 调优）需要以引擎补丁或
   静态调用形式重做；`HslLanMultiplayer` 若要在 AOT 版可用，同样要内置。
4. **启动器增加 `runtimeKind: "aot"` 分支**：不解包 zip、不加载 CoreCLR，直接 `dlopen`
   HAP 里的 `libgodot.so` + `sts2.so`；`runtime_manifest.json` 已有 `entryLib` /
   `loadOrder` 字段，可直接表达。
5. **重做发布形态**：手机用“引擎+AOT 镜像”合一的 HAP（≈ 220 MB，参考旧产物），
   平板/2in1 继续用现有“轻 HAP + 运行时 zip”。两者必须分开打包（`deviceTypes` 不同）。

## 5. 风险与验证顺序

| 风险 | 说明 | 先验证什么 |
|---|---|---|
| 性能 | AOT 无 tiering；粒子/动画密集场景可能比 CoreCLR 稳定态更慢 | 同一场景对比 AOT 与 CoreCLR 的帧时间与 hitch 分布 |
| 兼容 | 反射、泛型实例化、`Assembly.Load` 相关代码在 AOT 下需要提前裁剪/特化 | 启动到主菜单、进一场战斗、切一次场景 |
| 体积 | 手机包 ≈ 220 MB（旧产物实测），安装与更新成本高 | 是否接受，或按章节拆分 pck |
| 维护 | 每个游戏版本重编镜像 + 重做 mod 搬迁 | 游戏更新频率与人力 |

**建议顺序**：先做一台手机的 AOT 冒烟包（引擎 + AOT 镜像，无 mod），只验证“能进游戏、能打
一场带粒子特效的战斗”；跑通后再谈把 `HslVulkanWarmup` / `HslGcTune` 搬进引擎，最后才决定
是否作为手机正式形态发布。

## 6. 与“只发平板”方案的关系

- 平板 / 2in1：现有 CoreCLR 方案已验证可用，保留 mod 生态，无需 AOT。
- 手机：要么不发，要么走本文的 AOT 通道（无 DLL mod、pck 仅限替换型）。
- 两条线共用同一个 bundle 时必须按 `deviceTypes` 拆模块，否则所有人都会下到 220 MB。
