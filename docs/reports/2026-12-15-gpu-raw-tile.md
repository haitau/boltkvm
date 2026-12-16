# gpu-raw：GPU 裸块直传（T1–T5）实现与实测

- 日期：2026-12-15
- 状态：实现完成，二轮 AUDIT 的 2×P1 + 1×P2 已修复；已随审计修复链本地提交（`1042190`–`8ddde49`，未 push）；T8/T9 审计修复见 §7
- 基线：main @ 4e5292f + hybrid-prores 前序改动
- 机器：Apple M5 Pro（统一内存），macOS 27.2.1，Swift 6.4
- 任务集：`.ai/tasks/20261215-gpu-raw-tile/T1…T5`

## 1. 方案

`--codec gpu-raw` 会话：服务端 Metal compute shader（`diffAndPackTiles`）对**当前捕获帧 vs 已确认 GPU 基线**做 64×64 BGRA 差分，只把脏块**无压缩**直写 4 槽 `.storageModeShared` 环形 MTLBuffer（每槽 = `ceil(maxRawTiles/255)` 个 4,178,944 B 分片段，布局即线格式），以 `PacketType.rawTileFrame`（type 20）零拷贝发出；脏区超预算（`BOLTKVM_GPU_RAW_MAX_PCT`，默认 35%）或槽满时回退 ProRes 422 整帧。客户端在同一 `MTLCommandBuffer` 内先跑视频 pass、`endEncoding()` 后逐块 `MTLBlitCommandEncoder.copy` 进持久 `baseTexture`、再呈屏——GPU 按编码器顺序执行，ProRes 回退帧（旧）绝不覆盖裸块（新），单帧完成（CPU `replace(region:)` 做不到这一点，hybrid LZ4 路因此必须拆两帧）。

### 防漏块 / 防残影不变量（T5 收口后的最终语义）

- 基线只在两种情况推进：① 回退 ProRes **且该整帧经 `onEncoded` 确认真正入队 `sendQueue`**（`GpuRawEncodeBox.admitted`；被 sendCap/sendByteCap 拥塞丢弃或 VT 失败都不算）→ `seedBaseline(本帧)`/置 `gpuRawHasBaseline = true`；② 一帧裸块的**全部分片**成功入队 `sendQueue` → `commitBaseline()`。
- 分片被 `closed`/`sendByteCap` 拒绝 → 置 `gpuRawHasBaseline = false`，下一帧改走 ProRes 整帧重锚定（T7 起不再保留旧基线累积重发）；整帧未被确认投递 → 基线不推进，下一帧重试整帧。
- 客户端裸块队列超限（32 帧 / 32 MiB，丢最旧帧）→ 经 300 ms 限流的 `requestKeyframe` 让服务端整帧重锚定。
- `.ringBusy` 下不用 `commitBaseline()`（`diff()` 在抢槽阶段返回，`pendingPB` 停在旧帧，commit 会把旧帧刷进 prevTex 与客户端错位）。
- 客户端 `RawTileBlitUploader.apply` 失败 → 失败帧及后续帧 requeue + 完成回调泵重试，绝不静默丢块。

## 2. 实测数据

### gputest（4K 3840×2160，IOSurface BGRA，n=20 均值/中位，含 `waitUntilCompleted` 全程）

| 场景 | 耗时 | 校验 |
|---|---|---|
| 全同帧 `.noChange` | 1.99 / 1.84 ms | 20/20 noChange |
| 1% 脏区（20 块） | **1.44 / 1.32 ms** | 1 片 327,764 B，逐字节一致 |
| 10%（204 块） | **1.42 / 1.36 ms** | 1 片 3,343,156 B，逐字节一致 |
| 35%（714 块） | **1.12 / 1.12 ms** | 3 片 [4,178,944, 4,178,944, 3,343,156]，逐字节一致 |
| 45%（918 块）→ `.overflow` | 1.51 ms（单次） | dirtyCount=918 精确 |
| 4 槽占满第 5 次 → `.ringBusy` | 0.0003 ms | 非阻塞；释放后恢复 |

线程组形状（4K@35% 中位）：16×16 线程 × 每线程 4×4 像素 = **0.73 ms** vs 8×8 × 8×8 = 2.17 ms，两者载荷逐字节一致 → 默认 16×16。P2 修复（单次 `curTex.read`）后 35% 档由 ~0.95 降至 1.12 ms 区间的波动内无退化（同轮 1.12/1.12）。

### 真实回环会话（127.0.0.1，1920×1080，本机双进程）

- 服务端：`stats captured=74 encoded=2 sent=51 dropped=1 key=2 ... rawTiles=314 sent/1905 dropped/4.0Mbps proresFallback=2 gpu-raw`
- 客户端：`decoder ready 1920x1080 codec=gpuRawTile` → `tiles=314 applied`（GPU 产出的线格式载荷被真实客户端全量校验通过）
- `rawTilesDropped=1905` 是启动期 ProRes 在途时 50ms 排空窗超时的正常丢块 + 基线保持 + 后续重发（防漏块不变量在真实时序下的行为证据）。

### 回归

- `swift build -c release`：0 错误；新增/修改文件零新增 warning。
- `./scripts/test.sh`：**382 tests, 0 failures**（1 skip 为既有 `AudioRouteChangeTests` 环境开关；新增 RawTileCodecTests 12 + GpuDirtyTileDifferTests 11 + RawTileRendererTests 7 + GpuRawServerTests 8）。
- `selftest`（gpuRawTile/rawTileFrame 7 项 PASS）、`cryptotest` PASS、`gputest` PASS。
- T1 反向验证：`validate` 尾随字节检查临时改 `>=` → selftest/XCTest 精准变红，还原后全绿。
- T5 反向验证：临时还原修复前基线推进逻辑 → `testRingBusyFallbackSeedsBaselineToCurrentFrame` / `testOverflowEncodeDroppedHoldsBaseline` / `testAnchorRefusedWhenEncodeNotDelivered` 全部变红（错误信息与审计描述一一对应），还原后全绿。
- 5s 冒烟 `server --codec gpu-raw --seconds 5`：建屏、监听、干净退出、无残留进程。注意：内置虚拟屏创建需 ~35s，`--seconds` 只约束监听窗口，短冒烟跑不到客户端接入属预期（回环 e2e 用 80s 窗口覆盖了完整会话）。

## 3. 二轮 AUDIT 处置记录

| 级别 | 问题 | 处置 |
|---|---|---|
| P1 | ringBusy/overflow 回退 ProRes 时基线推进存在错帧/丢帧双漏洞 | `encodeWithVideoToolbox` 返回投递结果做门禁；回退改 `seedBaseline(本帧)`；+3 回归用例（含反向验证） |
| P1 | `drawHybrid` 忽略 `apply` 失败 → 静默丢块永久残影 | 失败即 requeue 当前+剩余帧并置 `redrawOnComplete`；+1 故障注入用例（`testForceStagingFailure` 仅测试缝） |
| P2 | shader 同一像素 4 次 `curTex.read` | 单次 read 后按分量打包；gputest 复测无退化、逐字节一致 |

## 4. 已知边界 / 未验证

- 仅 M5 Pro 单机实测；双机雷雳桥 60fps 长跑未做（建议 10 分钟冒烟 + 夜间窗口）。
- GUI `--render` 的 `submitRawTiles` 窗口级渲染未验证（测试红线禁 MTKView/NSWindow；排序按 Metal「编码器按编码顺序执行」契约 + 离屏纹理逐像素往返覆盖）。
- Intel/独显 Mac 的 `.managed` 回读路径仅单测覆盖；CI（GitHub macOS runner 虚拟 GPU）上 ProRes 走软编，gputest/GpuDirtyTileDifferTests 依赖 Metal compute 可用。
- T2 设计取舍：不满 255 块的尾段在 CPU 侧一次 `memmove` 压紧（满段零成本）；`RawTileCoord: Equatable → Hashable`（T2 测试需 Set 比对坐标）。
- gpu-raw 保持 opt-in；默认 codec 未动（`Prefs.swift` 不在范围）。

## 5. 真机使用期追加修复（T6，2026-12-15 晚）

二轮 AUDIT 收口后把 gpu-raw 切到 6K mini 真机使用，用户截图显示整屏「旧窗/新窗混帧 + 灰色空洞」。日志铁证：该会话 `rawTiles=7,864,151 sent / 8,196,319 dropped`、`dropped=22` 整帧、流量 1.8 Gbps。根因是 T5 门禁仍漏了一层：`encodeWithVideoToolbox` 返回 true 只表示 **VT 接受了**，整帧真正入队发生在异步 `onEncoded`，那里还有 `pending > sendCap || queuedBytes > sendByteCap` 的拥塞丢弃。被丢弃的 ProRes 锚定/回退帧仍推进了 GPU 基线 → 客户端从未收到那幅整屏，后续裸块只补新变化 → 旧内容永久残留并与新内容混杂。

修复：
- `GpuRawEncodeBox` 信箱：`handleGpuRawFrame` 在锚定/回退 encode 前登记（按 pts.value），`onEncoded` 在真正入队时回报 `admitted=true`（被 sendCap/sendByteCap 丢弃、closed、VT 失败均 false），`encodeGpuRawProResFrameAndWait` 等回报（250ms 超时按未投递）后才 `seedBaseline` / 置 `gpuRawHasBaseline`。
- 顺带修掉编码慢时裸块先发、旧整帧后发盖新内容的顺序窗口（等 onEncoded 回报即保证整帧先入 sendQueue）。
- 拆解时清空信箱并唤醒等待者；`inFlight.signal()` 提到回报之前避免下一帧撞许可超时。
- 新增回归：`testAnchorDroppedByCongestionDoesNotSeedBaseline`、`testOverflowFallbackDroppedByCongestionHoldsBaseline`；反向验证（临时还原只看 VT 返回值的旧逻辑）两条均变红后还原全绿。

验证：`swift build -c release` 0 错误；`./scripts/test.sh` **384 tests 0 failures**（1 skip 既有环境开关）；selftest/cryptotest/gputest 全 PASS（4K 1%/10%/35% diff+pack 0.92/0.82/0.73 ms 均值）。

使用期结论（供后续决策）：6K 桌面持续动画（Chrome/WorkBuddy 等）时 raw 裸块无压缩，即使脏区仅 ~10% 也会产生 ~数百 MB/s 流量，远超可用带宽；gpu-raw 适合打字/小更新等低动态场景，高动态应回退 ProRes（`BOLTKVM_GPU_RAW_MAX_PCT` 调低可更早回退，或直接用 `--codec hybrid`）。上述修复只解决永久混帧，不改变裸块带宽性质。

## 6. 第二轮真机残影修复（T7，2026-12-15 晚）

T6 部署后 6K 真机复测仍见整屏白色块/旧内容残留（用户截图）。日志显示新会话 `rawTiles=2.88M sent / 4.50M dropped`、`dropped=0`、`proresFallback=7`、尝试流量 ~6.3 Gbps：整帧不再被丢，但裸块在持续拥塞下被整批丢弃，同时暴露两个新根因：

1. **客户端解码时序竞态（永久残影）**：ProRes 回退整帧经 VT 异步解码；期间到达的更新裸块先落进 baseTexture，迟到的整帧随后整幅覆盖它们。服务端基线已推进，这些裸块不会再补发 → 永久白块。修复：`Renderer` 增加在途整帧登记（`videoFrameDecodeStarted/Finished`，Client.decode 在 VT 提交前登记、handleDecoded 注销）；draw 用纯函数 `partitionRawTiles` 划分裸块：比在途整帧更新的整帧在途 → 裸块等待随整帧同 buffer `videoThenRawBlit` 落屏；被更新整帧覆盖 → 丢弃；无在途整帧 → 立即落屏。
2. **拥塞下基线保留导致流量放大**：丢分片后保留旧基线让下一帧重发累积脏块，在 6K 高动态下脏块集合逐帧累积 → 数 Gbps 尝试流量。按任务书允许的替代改为：分片被丢弃时置 `gpuRawHasBaseline=false`，下一帧整帧 ProRes 锚定重同步（经 T6 投递门禁；丢弃则继续重试），不再重发累积脏块。

验证：`swift build -c release` 0 错误；`./scripts/test.sh` **385 tests 0 failures**（1 skip 既有环境开关）；selftest/cryptotest/gputest 全 PASS；新增 `testPartitionRawTilesBehindPendingVideo` 与 `testCongestionDropReanchorsNextFrame`。部署 build 428 到 mini/pro（签名未变，TCC 保留）。

使用期结论不变：6K 桌面持续动画（本机桌面背景/应用渲染）下 raw 裸块无压缩，即使 1% 脏区、60fps 也是数百 Mbps；gpu-raw 适合低动态场景。高动态建议 `--codec hybrid`（LZ4 压缩脏块 + HEVC）或调低 `BOLTKVM_GPU_RAW_MAX_PCT` 使大动态更早回退 ProRes。

## 7. 审计修复链（T8/T9，2026-12-16）

本报告所述 gpu-raw 改造随 2026-12-16 全项目审计修复链提交（本地 6 个提交，未 push）：

- `1042190` 剪贴板：修复大条目指纹碰撞与 Promise 仅可粘贴一次；
- `ebd1ee2` 剪贴板：多根流传输改为整批提交并拒绝重复根名；
- `6002fdd` 客户端：缺少密钥时释放会话 activity 并通知 `onEnd`；
- `b991fcc` 主机管理：持久化错误可观测、密钥保存失败不落引用、附近主机保存保留 `auto`；
- `1be16eb` hybrid/TCP：修复排空超时伪造许可与 `bind` 失败泄漏 fd；
- `8ddde49` 运行时（gpu-raw 相关）：`Server.stop()` 先停采集并同步队列屏障再拆资源；`.requestKeyframe` 对 gpu-raw 触发整帧重锚定；客户端裸块队列 32 帧 / 32 MiB 双上限溢出后经 300 ms 限流 `requestKeyframe` 重锚定；服务端 `displayUpdates` 与客户端 `Window.updates`（tileFrame/rawTileFrame 按 pts 去重）修正 hybrid/gpu-raw FPS 口径；`QUICListener` 跳过并清理已关闭/EOF 的 readyQueue 引擎；补对应回归测试。

当前测试函数总数 397（`grep -c "func test" Tests/BoltKVMCoreTests/*.swift` 合计；历史段落中的 382/384/385 为当时快照）。全量实测结果以后续审计收尾报告为准。
