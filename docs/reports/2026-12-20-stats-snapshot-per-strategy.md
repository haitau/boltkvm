# 2026-12-20 VideoPipelineStatsSnapshot 从全策略并集改为每策略枚举

- 背景：open-items P3「`VideoPipelineStatsSnapshot` 仍是全策略字段并集」。
- 改动：`struct VideoPipelineStatsSnapshot`（15 个扁平字段）→ `enum VideoPipelineStatsSnapshot`：
  - `.none`（PureVideoPipeline）
  - `.hybrid(tilesSent, tilesDropped, tilesBytes, modeSuffix)`
  - `.gpuRaw(rawTilesSent, rawTilesDropped, rawTilesBytes, proResFrames)`
  - `.autoHybrid(tilesSent, tilesDropped, tilesBytes, proResFrames, anchorFrames, noChangeFrames, frameID, baselineID, fallbackCounts, fallbackSuppressed)`
- 每个 `formatStats` 用 `guard case let ...` 解构自己的字段；输出字符串（stats 行）逐字节不变。
- 测试只通过 pipeline 的属性访问计数器（`tilesSent`/`rawTilesSent`…），未直接引用 snapshot 字段，无需改测试。

## 验证【事实】

| 命令 | 结果 |
|---|---|
| `swift build` | Build complete（18.0 s） |
| `swift build -c release` | Build complete（16.1 s） |
| `./scripts/test.sh` | Executed 462 tests, with 1 test skipped and 0 failures（54.1 s） |

## 同帧跨进程统计口径（核实，未改代码）

- 服务端 `onEncoded` 把采集 wall time 写进帧头 `ptsMicros`（tiles/gpu-raw 路径同）；客户端用 timeSync 的 `serverToLocalOffsetMicros` 换算后：
  - `recvLatency = now - (ptsMicros - offset)`（`Client.swift`）
  - `decodeLatency = localMicros - (serverMicros - offset)`（`Client.handleDecoded`）
  - renderer `latency = nowMicros - captureMicros`（`Renderer.recordFrameMetrics`，`captureLocalMicros` 来自同一帧 pts）
- 所以「采集→收包→解码→上屏」已经是**同一帧**的跨进程延迟（不是各自独立窗口聚合）。
- 仍缺的只是把服务端编码/入队/发送的逐帧分段与客户端样本按帧号 join（服务端 stats 仍是窗口分位数，无 per-frame 明细）；本轮未做。
