# 2026-12-20 同帧跨进程逐帧 trace：服务端分段 + 客户端分段按 pts join

- 背景：open-items P3「服务端与客户端的采集→编码→入队→传输→解码→上屏仍是各自独立样本，未做同帧跨进程串联」。
- 已核实（前一轮）：客户端 `recvLatency` / `decodeLatency` / renderer latency 已经基于同一帧的服务端采集 pts（`ptsMicros` + timeSync offset），但服务端的编码/入队/发送分段只有窗口分位数，无法按帧对齐。
- 本轮：新增 `BOLTKVM_FRAME_TRACE=<path>` 环境变量，服务端/客户端把同一帧（pts = 服务端采集 wall time，微秒）的分段耗时写成 JSONL，`scripts/frame-trace-join.py` 按 pts join。**默认关闭**（静态 shared 为 nil 即返回）。

## 实现

- `Sources/BoltKVMCore/FrameTrace.swift`：`FrameTrace`（O_APPEND 单行 write，两进程可写同一文件；JSONSerialization 逐行）。
- 服务端事件：
  - `encoded`（`encode_ms` = 采集→VT 回调、`bytes`、`key`）——`Server+VideoOutput.onEncoded`；
  - `sent`（`qwait_ms`、`send_ms`、`bytes`）——整帧发送闭包；
  - `tile_sent`（`kind`=lz4/raw、`qwait_ms`、`send_ms`、`bytes`）——`sendTileChunks` / `enqueueAutoTileChunks` / `enqueueRawTileChunks`；
  - `dropped`（`reason`）——发送队列准入丢弃。
- 客户端事件：
  - `recv`（`recv_ms` = 采集→收包、`offset_us`、`tiles`）——`decodeInPool` / `handleTileFrame` / `handleRawTileFrame`；
  - `decoded`（`decode_ms` = 采集→解码完成）——`handleDecoded`；
  - `present`（`present_ms` = 采集→上屏，pts 为本地 captureLocalMicros）——`Renderer.recordFrameMetrics`。
- `scripts/frame-trace-join.py <merged.jsonl> [--csv out.csv]`：按 pts join；`present` 的本地 pts 用 `recv` 事件的 `(pts, offset_us)` 映射回服务端 pts（offset 随 timeSync 微调，不能用中位数）；输出各段 n/p50/p95/max 与可选逐帧 CSV。
- 测试：`FrameTraceTests` 2 条（关闭时不写；开启写 JSONL 字段）。

## 验证【事实】

`./scripts/test.sh` → **464 项 / 1 skip / 0 失败**；`swift build -c release` 通过。

真机 trace（mini 6K，noise+384px 红块，TCP，`--render --input`）：

| 会话 | frames | encode_ms p50/p95 | qwait p50 | send p50/p95 | recv p50/p95 | decode p50/p95 | present p50/p95 |
|---|---|---|---|---|---|---|---|
| prores 15 s | 894 | 11.57 / 12.06 | 0.03 | 4.36 / 8.15 | 17.94 / 23.95 | 20.81 / 26.20 | 21.48 / 26.27 |
| auto-hybrid-prores 20 s | 1192 | 19.02（1 帧 ProRes fallback） | — | tile_send 0.33 / 0.69 | 11.30 / 14.18 | 1 帧 122.25 | 21.69 / 21.89 |

- 两段 trace 的帧数、各段样本数基本对齐（ProRes 891 encoded / 884 sent / 884 recv / 884 decoded / 882 present；auto-hybrid 1191 tile_sent / 1191 recv / 1183 present）。
- 用法：服务端 `open -a /Applications/BoltKVM.app --env BOLTKVM_FRAME_TRACE=/tmp/trace.jsonl`；客户端 `BOLTKVM_FRAME_TRACE=/tmp/client-trace.jsonl .build/release/boltkvm client ...`；`cat server.jsonl client.jsonl > all.jsonl && scripts/frame-trace-join.py all.jsonl`。

## 局限

- tile 路径只 trace 了 `tile_sent`（发送）+ 客户端 recv/decode/present；服务端 tile 编码耗时未单独打点（`encode_ms` 只对整帧 ProRes/HEVC 有）。
- `present` 的 pts 经本地 captureLocalMicros 换算，映射依赖同帧 `recv` 事件；极少数帧（~0.1%）无 recv 时不成对。
- trace 是逐帧 JSONL，开启时每帧若干行（仅用于诊断，默认关闭）。
