# 2026-12-20 gpu-raw / auto-hybrid 会话中途拥塞重锚定（真触发）

- 背景：open-items「gpu-raw 双机冒烟与拥塞重锚定真触发」——拥塞/溢出触发的重锚定此前只在无头单测覆盖，真机从未在会话中途自然发生（之前 35 s noise 与 8h soak 都只在收尾看到 `re-anchoring` 日志）。
- 方法：**SIGSTOP 客户端进程 2 s**（会话第 10 s 起），让服务端 TCP 发送背压把队列顶满——这是可控的「真拥塞」。
  - mini M4 Pro：app server，`codec=gpu-raw`（另测一次 `auto-hybrid-prores`），transport tcp，6K。
  - 负载：`boltkvm-night pattern /tmp/noise.png`（噪声底 + 384px 移动红块，60fps）。
  - 客户端：`.build/release/boltkvm client ... --render --input --seconds 45`；`kill -STOP <pid>` 2 s 后 `kill -CONT`。
- 之前尝试过但没触发的：2/4 路 dd|ssh 洪泛（TCP/QUIC，链路 ~4.6 Gbps 饱和）不产生应用层队列积压（send p50 仍 1 ms，内核缓冲吸收）；`BOLTKVM_SEND_BYTE_CAP_MB=1/2` 会让 gpu-raw 首帧 ProRes 锚定（~5 MB）装不进 cap，永远停在丢帧，不触发重锚。

## gpu-raw 结果【事实】

- 拥塞窗口（`stats.win` span 3.78 s）：`captured=707 encoded=112 sent=597 dropped=106`，`qwait p95=1837 ms`、`send p95=1855 ms`、`queue=1`、`inFlight=0/1`。
- `proresFallback` **2 → 4**（`differ` `.overflow/.ringBusy` 路径回退 ProRes 整帧 + 重新 seed 基线；该路径无日志），随后 `rawTiles` 继续增长（27134 → 28168 → …），`dropped` 不再增加（后续窗口 dropped=0）、fps 回到 60。
- 客户端 render：p50 21.1 ms / p95 21.5 ms / max 2029.5 ms（max 即 2 s STOP 本身），SLO 0/0（45 s 无 SLO 窗）。
- 结论：**gpu-raw 在真机中途拥塞时完成了「回退 ProRes 重锚 → 恢复 raw tiles」**；`gpu-raw: send queue congested ... re-anchoring on next frame` 那条日志仍只在收尾出现（走的是 differ overflow 路径，不是 send queue 路径）。

## auto-hybrid-prores 结果【事实】（同法，codec=auto-hybrid-prores）

- 拥塞窗口（span 3.50 s）：`dropped=53`、`qwait p95=1755 ms`；日志出现 `auto-hybrid-prores: fallback to ProRes (queue-pressure tiles=72 …)` 与 `encoder: keyframe/re-anchor requested by client`（**会话中途**）。
- 之后 dropped=0、fps 回到 60、tiles 恢复；`autoFallback=…queue:9`。
- 客户端 render p50 37.2 / p95 37.8 ms / max 2032.9 ms（STOP 本身）。

## 局限

- SIGSTOP 是可控的人为背压，不是真实网络/磁盘拥塞；但证明了「应用层队列积压 → 回退/重锚 → 恢复」链路在真机成立。
- 单次 45 s 会话，非长稳。

## 复跑

```bash
# mini: defaults write io.github.boltkvm server.codec gpu-raw; pkill -f 'MacOS/boltkvm-serve[r]'
ssh mini "nohup /tmp/boltkvm-night pattern /tmp/noise.png 60 >/tmp/pattern.log 2>&1 &"
.build/release/boltkvm client --host 10.0.20.2 --port 7474 --transport tcp --render --input \
  --reconnect --seconds 45 --request-size 3008x1692 --request-quality 1 &
CPID=$!; sleep 10; kill -STOP $CPID; sleep 2; kill -CONT $CPID; wait $CPID
```
原始日志 `/tmp/ab/reanchor6-*`（auto-hybrid）、`/tmp/ab/reanchor7-*`（gpu-raw）。
