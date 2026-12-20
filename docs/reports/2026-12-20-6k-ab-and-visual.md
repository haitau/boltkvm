# 2026-12-20 6K 性能 A/B（QUIC 丢帧 / sendByteCap / hybrid encLat）与真机截图目视

- 环境：mini（M4 Pro，macOS 27.2.1）跑 BoltKVM.app server（build 483 + `BOLTKVM_SEND_BYTE_CAP_MB` 阀门提交 `2a44054`），laptop（M5 Pro）跑 `.build/release/boltkvm client --render --input`；雷雳桥 `10.0.20.2`，虚拟屏 3008×1692 逻辑 / 6016×3384 背板。
- 负载：`scripts/agent/fullmotion --display-id <vd>`（全屏滚动条纹+大色块）或 `boltkvm pattern /tmp/noise.png`（随机噪声底图 + 384px 红块 X 10s / Y 7s 往返）。
- 口径：server `stats.win win=2s`（dropped / encLat / send / inFlight）与 client `render.win` / `decode decoded` / `SLO windows`。
- 未 push；数字来自一次 60s / 300s 轮，非长稳结论。

## 1. QUIC vs TCP（6K ProRes 60fps）

| 负载 | 传输 | 时长 | fps | Mbps | encLat p50 | send p50 | dropped（整段） | client render p50 / p95 | SLO |
|---|---|---|---|---|---|---|---|---|---|
| fullmotion | TCP | 60 s | 60.0 | 591 | 13.74 ms | 1.02 ms | 0 | 23.8 / 24.1 ms | 0/0 窗（60s 段无 SLO 窗） |
| fullmotion | QUIC | 60 s | 60.0 | 591 | 13.17 ms | 8.31 ms | 0 | 24.6 / 27.7 ms | 0/0 窗 |
| noise | TCP | 300 s | 60.0 | 2625 | 11.64 ms | 5.30 ms | 1 / 17984 | 41.2 / 42.2 ms | 5/5 |
| noise | QUIC | 300 s | 60.0 | 2625 | 11.77 ms | 11.03 ms | 2 / 17971 | 26.1 / 41.7 ms | 5/5 |

- **历史 17.6% vs 8.6% 的 QUIC 丢帧差在同负载下没有复现**：两档负载（0.59 / 2.6 Gbps）TCP/QUIC 均 60 fps、SLO 5/5、整段 dropped ≤2 帧（≤0.02%）。
- QUIC `send p50` 约为 TCP 2 倍（11.0 vs 5.3 ms，2.6 Gbps 档），但仍小于 16.7 ms 帧间隔，未形成队列积压（`inFlight=1/2`、`queue=0`）。
- 与 12-11 归因的区别：那 17.6% 来自 12-10 的真实桌面会话日志（fps 42.6、encLat 15.2、长窗口），本轮是合成满动态/噪声 60fps。**不能据此宣称历史问题已修**，但当前 main 在合成重负载下不再以「QUIC 丢帧」形态出现；若真实桌面仍复现，需要带 `stats.win` 的新日志再归因。

## 2. sendByteCap 8 vs 16 MiB（QUIC，noise 2.6 Gbps，300 s）

通过新增的 `BOLTKVM_SEND_BYTE_CAP_MB`（`2a44054`，`open -a ... --env BOLTKVM_SEND_BYTE_CAP_MB=16`）在同一二进制上做 A/B：

| cap | dropped 稳态 | dropped 启动/收尾 | encLat p50 | send p50 | render p95 |
|---|---|---|---|---|---|
| 8 MiB（默认） | 2（两个窗各 1） | 收尾窗 10 | 11.77 ms | 11.03 ms | 41.7 ms |
| 16 MiB | 0 | 启动窗 25 | 10.49 ms | 10.95 ms | 46.5 ms |

- 稳态丢帧都在 0–2 帧/300 s（0.01% 级），差异被启动/收尾瞬态与运行间噪声掩盖；**没有证据表明 8 MiB 在 6K 下造成显著丢帧**。
- 决定：**不改默认常量**（不按估算改 16 MiB）；阀门保留给后续复测。两次 render p95 差 4.8 ms（41.7→46.5）与 cap 无关（send 分布几乎一致），属运行间波动，未归因。

## 3. hybrid HEVC 子模式编码成本（fullmotion 60fps，6K）

| codec | 模式 | fps | encLat p50 | dropped / captured | client render p50 / p95 |
|---|---|---|---|---|---|
| prores | video | 60.0 | 13.7 ms | 0 | 23.8 / 24.1 ms |
| auto-hybrid-prores | ProRes fallback | 53.5 | 15.9 ms（p95 25.0） | 0（收尾 10） | 22.1 / 31.5 ms |
| hybrid-prores | video（ProRes 422） | 59.9 | 13.8 ms | 27 / 2116 | 32.7 / 49.3 ms |
| **hybrid（hybrid444）** | **video（HEVC LL）** | **15.0** | **52.5 ms** | **2696 / 3600（75%）** | **60.8 / 61.9 ms** |
| hevc | video（HEVC，inFlight=4） | 43.2 | 84.0 ms | 1017 / 3602 | 90.1 / 97.2 ms |
| hybrid（hybrid444） | tiles（noise 小脏区） | 60.0 | 0.11 ms | 0 | 30.7 / 33.9 ms |

- 6K HEVC 整帧编码在满动态下约 52–84 ms；hybrid444 的 `inFlight=1` 把它压到 15 fps（1/0.0526≈19），`dropped=2696` 是 inFlight 满额丢帧，不是发送队列。
- 纯 HEVC 的 `inFlight=4` 用 84 ms 编码也拿到 43 fps（吞吐≈4/0.084），说明**吞吐杠杆主要是 inFlight 预算**；把它调大是延迟/吞吐取舍（`drainEncoderBeforeTileSend` 的排空语义也依赖 budget=1），本轮未改。
- hybrid444 在 60fps 噪声小脏区（tiles 模式）下 encLat 0.11 ms、60 fps、0 丢；**默认 auto-hybrid-prores 在满动态下走 ProRes fallback（15.9 ms / 53.5 fps），不存在 15 fps 问题**。
- 结论：hybrid444 的「低延迟」档在 6K 满动态 video 子模式下不可用（15 fps）；保持默认 auto-hybrid-prores，或后续单独做 inFlight 自适应。

## 4. 真机截图目视（CLI `--render` 窗口，6016×3384 截图）

每场景截 1 张（`screencapture -x -t jpg`，缩到 1600×900 目视）：

| 场景 | codec / 模式 | 结果 |
|---|---|---|
| noise + 红块 | prores video | 无洋红块/行切半 |
| noise + 红块 | auto-hybrid-prores tiles（tiles 2096 sent / 1 dropped） | 无异常 |
| Terminal 高速滚动（700 行 / 20 ms） | auto-hybrid-prores（tiles 331 + ProRes 136） | 无异常 |
| noise + 红块 | gpu-raw raw tiles（99427 sent / 48 dropped，proresFallback=2） | 无异常 |
| fullmotion | hybrid444 video（15 fps） | 无异常 |
| fullmotion | hybrid-prores video | 无异常 |

- 覆盖了 12-18 三处渲染 P1 的目视场景（tiles/终端/ProRes fallback）与 `--render` 窗口级、`hybrid444`/`hybridProRes` 的 forceVideoMode、gpu-raw 真机路径。
- gpu-raw 的 `rawTiles dropped=48` 后出现 `gpu-raw: send queue congested, tile chunks dropped; re-anchoring on next frame`，但这条出现在**客户端断开后**（收尾），**未在会话中途观察到重锚定完成**；`proresFallback` 未因此增加。
- 局限：每场景单张截图，不是连续目视；未见异常不等于长期无异常。

## 5. 复跑命令

```bash
# 服务端（mini）：defaults write io.github.boltkvm server.codec <codec>; pkill -f 'MacOS/boltkvm-serve[r]'
# 负载：fullmotion 或 boltkvm pattern /tmp/noise.png
.build/release/boltkvm client --host 10.0.20.2 --port 7474 --transport <tcp|quic> \
  --render --input --reconnect --seconds <60|300> --request-size 3008x1692 --request-quality 1
# 16 MiB：open -a /Applications/BoltKVM.app --env BOLTKVM_SEND_BYTE_CAP_MB=16
```
原始日志在 `/tmp/ab/`（未入库）。本轮已把 mini 的 codec 恢复为 auto-hybrid-prores。
