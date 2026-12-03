# 引擎从 runtime pack 启动（方案 B 收尾）

目标：安装单元里不再有引擎。合并成**单个模块**后，一个 **3.3 MB** 的 HAP 同时包含
启动器 UI、`:game` 进程的 `GameAbility`（`"process": ":game"`，仍是独立进程）和
`hsl_elf` loader；引擎与游戏载荷在 74.8 MB 的 runtime pack 里。换引擎 = 换一个 zip，
不经过安装、不碰 `versionCode`，也不再有“两个 HAP 必须同版本成对安装”的坑。

## 结构

| 组件 | 大小 | 内容 |
|---|---|---|
| `hsl-shell.hap`（唯一模块） | 3.3 MB | ArkTS 启动器 + `GameAbility`（`:game` 进程）+ `libentry.so`（NAPI + 平台绑定 + hsl_elf loader）+ `libc++_shared.so` |
| runtime pack（zip） | 74.8 MB | `libs/{libGodotFmod,libc++_shared,libfmod,libfmodstudio,libgodot,libspine_godot}…` + `payload/sts2.so` |

打包命令：

```bash
# 1. 引擎（含 HSL 的两个 hook：GDExtension 走 loader、pack 目录查找）
py -3 -I engine/patches/elf_loader.py          # 幂等；HSL_ENGINE_SRC 指向引擎树
uv run --with scons==4.11.1 scons platform=openharmony arch=arm64 \
  target=template_release module_mono_enabled=yes vulkan=yes opengl3=no use_volk=yes \
  OPENHARMONY_SDK_PATH=… generate_bundle=no -j6
cp bin/libgodot.openharmony.template_release.arm64.so build/payload-beta/libgodot.so

# 2. 运行时包（loader 按 libs/ 与 payload/ 定位）
HSL_PAYLOAD=build/payload-beta py -3 -I scripts/build_runtime_pack.py \
  --id sts2-lan --version 1.1.0-pack --out build/release/runtime/runtime-sts2-lan-1.1.0-pack.zip

# 3. 单模块 HAP（entry 内含 GameAbility；CMake 打开 HSL_PACKED_ENGINE，不链接 libgodot）
HSL_PAYLOAD=build/payload-beta HSL_HOST_TEMPLATE=… \
  py -3 -I scripts/build_launcher.py --with-devhost --packed-engine

# 4. 打包前自检
py -3 -I scripts/check_runtime_pack.py --zip build/release/runtime/runtime-sts2-lan-1.1.0-pack.zip
```

## 载入流程

`hsl_elf`（`loader/elf/`）把 pack 里的 `.so` 映射进**匿名**内存（OHOS 拒绝文件页
可执行，实测 memfd/文件 RX 全是 `EACCES`，匿名 RWX 允许），三阶段：

1. **map & register**：`mmap` + `PT_LOAD` 拷贝（含段内页偏移）+ 动态表解析 +
   `PT_TLS` 槽位 + 立即登记导出符号（先入者优先，模拟 `RTLD_GLOBAL`）；`DT_NEEDED`
   递归，对象在依赖之后入 `g_order`。
2. **relocate & protect**：全部符号可见后统一跑 `RELA`/`JMPREL`
   （`RELATIVE`/`ABS64`/`GLOB_DAT`/`JUMP_SLOT`/`TLSDESC`），再统一
   `mprotect(段属性)` + `__builtin___clear_cache`。weak undefined 解析为 0（与系统
   链接器一致，libgodot 有 ~115 个这类 TLS thunk）。
3. **init**：依赖顺序执行 `DT_INIT` / `DT_INIT_ARRAY`
   （`libc++_shared → libfmod → libgodot → GDExtension → sts2`）。

TLS：所有对象共用一个 `__thread` 块 + `TLSDESC` 解析器 + GCC `emutls`
（`__emutls_get_address`），libgodot 就是 emutls 构建。
缺失平台符号（`__register_frame_info` / `__deregister_frame_info` / `__at_fini`）给空实现。

`engine_loader.cpp` 读 `runtime.json` 所在的 `active.json` 找到当前 pack，设置两个
环境变量后把控制权交给引擎：

- `HSL_ELF_LOADER=1` → 引擎补丁（`engine/patches/elf_loader.py`）在
  `OS_Unix::open_dynamic_library` / `close_dynamic_library` /
  `get_dynamic_library_symbol_handle` 里改调 `hsl_elf_*`（`dlsym` 取，没导出就走原生
  `dlopen`，所以普通 HAP 构建完全不受影响）；
- `HSL_PACK_LIBS=<pack>/libs` → 引擎按 basename 在 `libs/` 与 `libs/../payload/`
  里找 GDExtension（含去掉 `lib` 前缀的别名，覆盖 `libsts2.so` / `sts2.so` 两种写法）。

## 设备侧验证（待设备上线）

```bash
# 1. 装唯一的 HAP
hdc file send hap/hsl-shell-*.hap /data/local/tmp/hslp/
hdc shell "bm install -r -g -p /data/local/tmp/hslp/hsl-shell-unsigned-hokit-signed.hap"

# 2. 放 pack（也可以走 UI「运行时环境 → 导入 zip」）
unzip runtime-sts2-lan-1.1.0-pack.zip -d /storage/.../Download/HSL/runtimes/sts2-lan
cat > …/runtimes/active.json <<EOF
{ "id": "sts2-lan" }
EOF

# 3. 启动游戏，看日志
hdc shell aa start -a EntryAbility -b com.sts2ohos.hsl     # 然后再点启动
hdc hilog | grep -E "HSL engine from pack|HSL runtime pack unusable|LIB_GODOT|HSL mod"
```

期望：

- `HSL engine from pack sts2-lan`
- `LIB_GODOT` 初始化、`FMOD Sound System: Successfully initialized`
- `Project FPS: 60`，菜单/进局正常
- 失败时 `HSL runtime pack unusable: …` 会指出是“找不到 pack”还是“引擎没导出入口”

## 状态

- loader 已在真机验证：`libc++_shared → libgodot.so`（83.9 MB，`unsupported_relocs=0`）
  → `libspine`（`unresolved=0`），TLS/emutls 自测通过。
- 引擎补丁、pack 布局、2.4 MB runtime HAP、自检脚本均已完成构建。
- **尚未做整机验证**：华为测试机已离线，最后一次尝试 `bm install` 时 `hdc` 返回
  `E001005`。设备回来后按上面三步即可确认。
- 回退：不传 `--packed-engine` 构建，即得到旧形态（引擎在 HAP 里，210 MB runtime
  模块），稳定路径始终可用。
