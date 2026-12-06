# 联机

HSL 的联机走游戏自带的 **LAN / ENet** 路径，不伪造 Steam 身份：运行时用
`--force-steam=off` 启动（游戏自身的离线开关，`PlatformType.None`），Steam 相关功能关闭，
但把所有 peer 指向同一个地址即可正常加入。

两种用法：

| 方式 | 适用 | 需要 |
|---|---|---|
| 局域网直连 | 两台设备同一网段 | 都在 HSL 里，地址互相可达 |
| `HstsRelay` 中转 | 跨网络 / 想借 Steam 好友大厅 | 一台登录游戏账号的 PC 跑 `HstsRelay.exe` |

## 1. 地址链路

```
启动器（实例设置里的「联机中继」输入框）
   → launch.json 的 mpHost / mpPort / mpClientId
   → napi_init.cpp: HSL_MP_HOST / HSTS_MP_HOST（并写 <instance>/save/mp_host.txt）
   → HslLanMultiplayer 的 Harmony prefix：改写 ENet join 目标
   → 127.0.0.1:33771 变成 <ip>[:port]
```

- 游戏原版 `NJoinFriendScreen.FastMpJoin()` 硬编码
  `new ENetClientConnectionInitializer(netId, "127.0.0.1", 33771)`，在设备上永远连自己。
- 唯一的 Harmony 补丁就是这一个构造函数的前缀（`mods/hsl-lan-mp/`，见 §4）。
- 3.0 没有第二个运行时频道，所以不需要为联机切换任何东西。

`mp_host.txt` 是兜底路径，读取顺序：

| 顺序 | 位置 |
|---|---|
| 1 | 环境变量 `HSL_MP_HOST` / `HSTS_MP_HOST`（`ip` 或 `ip:port`） |
| 2 | `<instance>/save/mp_host.txt`、`<instance>/mp_host.txt`（`HSL_USER_DATA_DIR` 与 `HSL_EXEC_PATH` 推导） |
| 3 | 沙箱 `<filesDir>/mp_host.txt`（`crash_guard.cpp` 写的） |
| 4 | `cwd/mp_host.txt` |

端口与 net id 可单独覆盖：

| 变量 | 作用 |
|---|---|
| `HSL_MP_HOST` / `HSTS_MP_HOST` | join 目标，`host[:port]` |
| `HSL_MP_PORT` / `HSTS_MP_PORT` | 端口覆盖（默认 `33771`）；也用于 Host 侧 `StartENetHost` |
| `HSL_MP_CLIENT_ID` / `HSTS_MP_CLIENT_ID` | 非 Steam peer 的 net id（默认 `1000`，`1` 保留给 Host） |

## 2. `HstsRelay` 中转（借 Steam 好友大厅）

| 部分 | 内容 |
|---|---|
| PC 端 | Releases 的 `HstsRelay-win-x64.zip`（需要**登录了该游戏账号**的 Steam） |
| 设备端 | 实例「联机中继」填 PC 的地址 + 中继端口（惯例 `33772`） |
| 游戏内 | 主菜单「加入好友」 |

数据流：设备 ENet 客户端 → `HstsRelay.exe`（Steam P2P 桥接）→ 好友大厅 → 对方。
中继只做地址桥接，不改包体；两端网络需可达（同一 NAT 外的场景由 Steam 处理）。

端口速查：

| 端口 | 谁在听 | 说明 |
|---|---|---|
| `33771` | 游戏 Host（`NetHostGameService.StartENetHost`） | 原版默认端口，局域网直连用它 |
| `33772` | PC 上的 `HstsRelay.exe` | 只是惯例值，填 `ip:33772` 即可 |

## 3. `release_info.json` 与版本门禁

游戏在 Join 时校验双方版本，信息来自实例根目录的 `release_info.json`：

```
Download/HSL/instances/<id>/release_info.json
```

它同时参与 mod 一致性校验，**两台设备的这个文件必须来自同一游戏版本**，否则握手阶段就会
拒绝。缺文件时表现为"加入失败且日志没有明显错误"。

## 4. mod 一致性（双端 mod 规则）

`HslLanMultiplayer` 的设计目标是**对握手零影响**，这不是巧合而是三条硬约束：

1. 清单里 `"affects_gameplay": false` → 游戏把它归入 non-gameplay-relevant 桶，对方没装这个
   mod 时只 warning，不会返回 `HandshakeStatus.ModMismatch`；
2. `ModelIdSerializationCache.Init()` 计算哈希时跳过非 gameplay mod 的模型，且本 mod
   **不注册任何 `ModelDb` 条目**，所以 `EntryIdBitSize` / `CategoryIdBitSize` 与原版完全一致，
   线上格式逐字节相同；
3. 不改任何 `PeerVersionInfo` 字段（version / idDatabaseHash / mod 列表都由游戏原样生成），
   ENet 改写只影响"拨号到哪个 UDP 地址"。

由此得到双端规则：

| 场景 | 结果 |
|---|---|
| 双方都只装 `HslLanMultiplayer`（或都没装） | ✅ 正常 |
| 一方装有 `affects_gameplay: false` 的 mod，另一方没有 | ✅ 正常（只 warning） |
| 双方都装了 **`affects_gameplay: true`** 的 mod，且 `id`+`version` 集合一致 | ✅ 正常（`ModelIdSerializationCache.Hash` 一致） |
| 双方 gameplay mod 集合不一致 | ❌ 握手拒绝（`ModMismatch`）——对齐 mod 列表，或把 mod 标成非 gameplay |
| 双方 `release_info.json` 版本不同 | ❌ 握手拒绝 |

改 mod 集合后建议重启两端进程（manifest 扫描发生在启动阶段）。

## 5. 排错

| 现象 | 排查 |
|---|---|
| 加入后立即断开 / 连自己 | `mpHost` 是否真的到了运行时：日志里找 `HSL_MP_HOST` 或 mod 的 `[HslLanMultiplayer]` 初始化行；检查实例 `save/mp_host.txt` |
| 一直"连接中" | 地址/端口是否可达（先用同网段直连排除中继问题）、PC 防火墙放行 UDP |
| `ModMismatch` | 对齐双方 gameplay mod 的 `id`+`version`，或改用非 gameplay mod |
| 版本不一致 | 两端 `release_info.json` 是否同一游戏版本 |
| 中转连不上 | `HstsRelay.exe` 是否登录了**该游戏账号**的 Steam、是否与设备网络可达 |

日志位置：`Download/HSL/instances/<id>/logs/`（`stderr.log`、`stdout.log`、`crash.txt`），
启动器的「日志」页也会列出这些文件。
