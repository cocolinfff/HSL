# Steam 联机中转

目标：MateBook 上的原版游戏能加入 Steam 好友的房间，**不改游戏 PCK**。

## 组成

| 部分 | 位置 | 作用 |
|---|---|---|
| AOT 补丁 | `build/dist/sts2.stripped.so`（patches/STS2Ohos） | 把 ENet 加入地址从硬编码的 `127.0.0.1:33771` 改为读 `HSTS_MP_HOST` |
| 宿主导出 | `runtime/src/main/cpp/crash_guard.cpp` | 启动时读 `<files>/mp_host.txt`，`setenv("HSTS_MP_HOST", ...)` |
| 启动器 | `GameStorage.publishMods` + `Store.writeMpHost` | 实例的 `mpHost` 写到 `/data/storage/el2/base/files/mp_host.txt` |
| PC 中继 | `tools/hsts-relay` → `scripts/pack_relay.py` → `build/relay/HstsRelay-win-x64.zip` | PC 上登录 Steam，加入好友大厅并做 P2P 桥接 |

## 数据流

```
手机游戏 --HSTS_MP_HOST--> mp_host.txt --(host boot)--> 环境变量
   ENet/Steam 加入 --> 中转地址 --> HstsRelay.exe (PC, Steam) --> 好友大厅
```

## 已实测

- 启动器里给实例填 `mpHost=192.168.31.138:33772`，从 UI 启动；
- 宿主日志：`lan multiplayer host=192.168.31.138:33772 (from /data/storage/el2/base/files/mp_host.txt)`；
- 同一份 `sts2.so` 含 `HSTS_MP_HOST` 字符串（补丁已织入 AOT 载荷）；
- PC 中继包：`build/relay/HstsRelay-win-x64.zip`（29.6 MB，含 Steamworks.NET）。

## 注意

- 中继必须在**登录了该游戏账号的 Steam** 的 PC 上运行，手机与 PC 需网络可达；
- 手机端只负责导出地址，不做 Steam 协议；
- 换游戏版本要重新 `scripts/weave-and-aot.sh` 生成带补丁的 `sts2.so`。
