# HSL 1.0 发布清单

产物落在 `build/release/`（git 忽略），校验值在同目录 `SHA256SUMS.txt`。

| 文件 | 大小 | 说明 |
|---|---|---|
| `hap/hsl-shell-<versionCode>.hap` | ~3 MB | 唯一模块：启动器 UI + `GameAbility`（`:game`）+ `hsl_elf` loader |
| `runtime/runtime-sts2-lan-*.zip` | ~75 MB | 运行时 pack：引擎 + NativeAOT 载荷 + FMOD/Spine + libc++ |
| `runtime/runtime-sts2-lan-1.0.0.zip` | 74.4 MB | 可导入运行时包 `sts2-lan`（引擎 + 载荷，含局域网联机补丁） |
| `game/SlayTheSpire2.diet.pck` | 1039.2 MiB | 瘦身游戏数据（ASTC，资源路径与原版一致） |
| `game/SlayTheSpire2.diet.zip` | 677.6 MB | 同一 PCK 的压缩包，便于导入/拖拽 |
| `relay/HstsRelay-win-x64.zip` | 29.6 MB | PC 端联机中转（需要 Steam 在线） |

## 组装步骤（可复现）

```bash
# 1. 壳 + 运行时 HAP（beta payload = 稳定引擎 + mod 全局类表保护）
HSL_PAYLOAD=build/payload-beta HSL_HOST_TEMPLATE=<hvigor 工程> \
  py -3 -I scripts/build_launcher.py --with-devhost

# 2. 签名（两个 HAP 用同一个 versionCode）
for h in hsl-shell hsl-runtime; do
  HOKIT_P12_PWD=... py -3 scripts/sign_hap_hokit.py \
    --hap build/hsl/launcher/${h}-unsigned.hap \
    --bundle com.sts2ohos.hsl \
    --profile build/hokit-provision/com.sts2ohos.hsl.p7b
done

# 3. 可导入运行时包（LAN 版载荷）
HSL_PAYLOAD=build/payload-beta py -3 -I scripts/build_runtime_pack.py \
  --id sts2-lan --version 1.0.0 --out build/release/runtime/runtime-sts2-lan-1.0.0.zip

# 4. 游戏数据
py -3 -I scripts/pck_diet.py --pck "<Steam>/SlayTheSpire2.pck"
python -c "import zipfile;z=zipfile.ZipFile('build/pck/SlayTheSpire2.diet.zip','w',zipfile.ZIP_DEFLATED,6)"
```

第 4 步的 zip 用 `SlayTheSpire2.pck` 作为 arcname，与启动器导入逻辑一致；
1 GiB 的 PCK 在公共 `Download` 里对 app 不可见（≥1 GiB 被媒体库隐藏），
所以导入时壳会把它复制进沙箱，`Download/HSL/games/<id>/` 只留元数据。

## 安装

两个 HAP 必须**成对**安装，`versionCode` 必须一致：

```bash
hdc shell "bm install -r -g -p \
  /data/local/tmp/hsl/hsl-shell-7000045.hap \
  /data/local/tmp/hsl/hsl-runtime-7000045.hap"
```

只给一个 HAP 时 `bm` 会把另一个模块当作“删除”，运行时模块消失后游戏无法启动。
想只更新壳又不重传 220 MB：把设备上已有的同版本 runtime HAP 一起作为第二个参数。

## 验收（发布前必过）

1. 安装后桌面只有 HSL，启动进入实例页。
2. 导入 `SlayTheSpire2.diet.zip` → 新建实例 → 启动到主菜单，`Project FPS: 60`。
3. `Download/HSL/mods/` 放「劣人TV」（`LieRenTVmod.pck` + `.json`）→ 日志出现
   `HSL mod: content pack mounted`，角色选择界面立绘/场景换新。
4. 联机：PC 跑 `HstsRelay.exe`，实例填 `IP:33772`，游戏内「加入好友」成功。
5. 已知噪声（无害）：Sentry GDExtension 缺失、`[sts2 ERROR] culture is en-US`。
