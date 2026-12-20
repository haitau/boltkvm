# 2026-12-20 T12 新旧混连互操作实测（v0.20.0 ↔ 当前 main）

- 背景：T12 分片 AEAD 的兼容矩阵只有源码级推演（[2026-12-10-chunked-aead](2026-12-10-chunked-aead.md) §4），「新旧混连互操作」一直未实机握手对跑。
- 环境：mini（M4 Pro，macOS 27.2.1）跑被控端 app；laptop（M5 Pro）跑客户端 CLI；雷雳桥 `10.0.20.2:7474`；6K 虚拟屏 3008×1692 / 6016×3384；codec `prores`（整帧 ~5–6 MB，足以触发分片阈值）；transport `tcp`。
- 旧版：tag `v0.20.0`（`fe14685`，T12 分片 AEAD 之前），独立 worktree `/tmp/boltkvm-v0200` 构建；当前版：`3c75b09`。

## 结果【事实】

| 方向 | 服务端 | 客户端 | 握手 | 解码 | 渲染 | 服务端 stats |
|---|---|---|---|---|---|---|
| A | v0.20.0（mini app） | 当前 main CLI | auth ok | decoded=53 failed=0 | render 53 帧 | captured=59 encoded=59 sent=53 dropped=6 |
| B | 当前 main（mini app） | v0.20.0 CLI | auth ok | decoded=54 failed=0 | render 53 帧 | captured=60 encoded=60 sent=54 dropped=6 |

- 两个方向都完成应用层 PSK 握手（`auth ok`）、视频帧解码 0 失败、客户端渲染 53 帧；每帧 ~5–6 MB，若新端对旧端误发 `FLAG_CHUNKED`，旧端会 EBADMSG 拆会话——实测没有。
- 即 T12 分片 AEAD 的双向回退（旧端无 bit 8 → 整帧；新端对旧端不置分片位）在真机 6K ProRes 大帧下成立。
- 旁路失败记录：本机（laptop）跑 CLI server 建虚拟屏后 `SCShareableContent` 不含新虚拟屏（`capture display N not in SCShareableContent; refusing to fall back`，新旧二进制都一样），所以改在 mini 上用 app 部署旧版来做对跑。

## 局限

- 只测了 TCP 视频帧路径；QUIC 会话视频本就不经 SessionCipher（分片位休眠），未测；剪贴板/文件传输未跨版本混测；短会话 20 s，非长稳。
- 未测 `v0.20.1`（与 v0.20.0 同代）。

## 复跑

```bash
# A：mini 部署 v0.20.0 app（codec=prores）后，用当前 main 客户端：
.build/release/boltkvm client --host 10.0.20.2 --port 7474 --transport tcp --render --input --reconnect \
  --seconds 20 --request-size 3008x1692 --request-quality 1
# B：mini 部署当前 app 后，用 v0.20.0 worktree 的客户端：
/tmp/boltkvm-v0200/.build/release/boltkvm client --host 10.0.20.2 --port 7474 --transport tcp --render --input \
  --reconnect --seconds 20 --request-size 3008x1692 --request-quality 1
```
原始日志 `/tmp/interop-A2-*.log`、`/tmp/interop-B2-*.log`（未入库）。
