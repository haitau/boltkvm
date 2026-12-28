# 2026-12-28 nightly 回环失败日志复核与 QUIC 阶段追踪

## 结论【事实】

- 重新读取 GitHub Actions 历史失败日志后，除 2026-12-25 报告已记录的 run 外，还发现 `51863130794`（2026-12-25T23:18:05Z，旧 nightly schedule 尚未失效）同样失败：handshake 等满 60 s、listener 两个用例分别等满 32 s / readyQueue 为 0、listener 重连 30 s 后 `ECONNRESET`。
- 失败形态仍是**服务端连接交付/四流登记之前卡住**：`testClientConnectorCompletesQUICHandshake` 的服务端 `waitConnection` 60 s 超时，失败块没有 `auth:` 日志；`testQUICListenerSkipsClosedEngineInReadyQueue` 等到超时仍 `pendingReadyCount == 0`。失败与通过的用例交错出现，不是整类测试连续失败。
- 本机回环测试加上 `BOLTKVM_QUIC_TRACE=1` 后，可看到完整的阶段链（listener ready → accept handler invoked → adopt start → inboundStreams begin → 四个 stream callback/tag/lane 登记 → readyQueue → waitConnection 返回）；11/11 通过，共输出 611 行 `quic-trace`。不设置环境变量时同一用例输出 0 行。
- 根因仍未确认：本机 macOS 27.2.1 无法复现 macOS 26.7.3 runner 的卡点；本次交付的是下一次复跑可直接定位卡点的阶段日志，而不是声称已修复 Network.framework 或 listener。

## 原始失败日志证据（gh 拉取）

```bash
gh run view 51685475463 --log-failed > failed-51685475463.log
gh run view 51863130794 --log-failed > failed-51863130794.log
```

关键片段：

```text
testClientConnectorCompletesQUICHandshake failed (60.578 seconds)
server handshake failed: Optional(Error Domain=NSPOSIXErrorDomain Code=60 "Operation timed out")

testQUICListenerDoesNotStarveConnectionArrivingDuringStaleCleanup
XCTAssertNotNil failed - round 1: 新连接必须被交付，而不是等满 32.0s 超时（耗时 32.006088583s）

testQUICListenerSkipsClosedEngineInReadyQueue
XCTAssertGreaterThan failed: ("0") is not greater than ("0") - 引擎应已进入 readyQueue

testQUICListenerSurvivesSessionCloseAndAcceptsReconnect failed (31.255 seconds)
failed: caught error: "Error Domain=NSPOSIXErrorDomain Code=54 "Connection reset by peer""
```

同一份日志里通过的用例也会出现 `quic: connect waiting [phase=connect endpoint=127.0.0.1:…] NWError.posix(50 Network is down)`，因此该行单独不能作为失败判据。失败用例在超时前没有 `auth:` 行，也没有 `quic: error [phase=adopt ...]` 行；可能停在 accept handler 未触发、`inboundStreams` 未回调、四条流标签未对齐，或 `waitConnection` 等待/排队环节，现有日志无法继续区分。

## 改动

- 新增 `Sources/BoltKVMCore/QUICStageTrace.swift`：`BOLTKVM_QUIC_TRACE=1` 时才输出 `quic-trace:` 行，关闭时零字符串构造、零日志。
- `QUICListener.swift`：追踪 listener state、accept handler 进入、`readyQueue` 入队/放弃、`waitConnection` 返回/失败/超时（带 `adopting` 与 `queued` 计数）、listener close。
- `QUICEngine.swift`：追踪客户端开始建连/四条流依次打开、服务端 `adopt` 进入/拒绝、`inboundStreams` 开始/回调、每个流 tag 收到与 lane 登记（fresh/complete）、end/错误、gate 结束、engine close。
- 同步更新 `docs/cli-and-ops.md` 的用法与 `docs/plans/open-items.md` 的下一动作。
- 另修正 `Clipboard+StreamTransfer.swift`：文件流启动前不再预置 `sending=true`，避免正常文件传输把 `send pump overlap` 诊断误报出来（提交 `edb9c90`）。

## 验证【事实】

```bash
swift build -c release
BOLTKVM_QUIC_TRACE=1 ./scripts/test-loopback.sh > /tmp/quic-trace-tests.log 2>&1
grep -c 'quic-trace:' /tmp/quic-trace-tests.log
./scripts/test.sh
```

```text
Build complete!
Executed 11 tests, with 0 failures (0 unexpected) in 14.898 (14.900) seconds
611
Executed 468 tests, with 1 test skipped and 0 failures (0 unexpected) in 52.460 (52.492) seconds
```

关闭追踪后的对照：

```bash
./scripts/test.sh --filter testQUICListenerSkipsClosedEngineInReadyQueue > /tmp/quic-trace-off.log 2>&1
grep -c 'quic-trace:' /tmp/quic-trace-off.log
```

```text
0
```

追踪输出示例（首条连接）：

```text
quic-trace: listener 5144607888597036464 state=ready
quic-trace: client engine … connect start 127.0.0.1:55204
quic-trace: listener 5144607888597036464 accept handler invoked engine=…
quic-trace: engine … adopt start
quic-trace: engine … inboundStreams begin
quic-trace: engine … inbound stream callback
quic-trace: engine … lane=control tag=0x43 received
quic-trace: engine … lane=control fresh=true complete=false
quic-trace: engine … lane=audio tag=0x41 received
quic-trace: engine … lane=video tag=0x56 received
quic-trace: engine … lane=bulk tag=0x42 received
quic-trace: engine … lane=bulk fresh=true complete=true
quic-trace: listener … ready engine=… queued=1
quic-trace: waitConnection -> engine=… adopting=0 queuedBefore=0
```

## 本机重复压力（2026-12-29 早）

新增可复用脚本 `scripts/quic-loopback-stress.sh`（提交 `160e3fc`）：重复执行 11 项真实回环用例，强制 `BOLTKVM_QUIC_TRACE=1`，逐轮保存日志并在首次失败时打印错误与追踪末尾。本机执行：

```bash
./scripts/quic-loopback-stress.sh --iterations 20
```

```text
iter 1 ok (22s) Executed 11 tests, with 0 failures (0 unexpected) in 15.084 (15.086) seconds
iter 2 ok (16s) Executed 11 tests, with 0 failures (0 unexpected) in 15.042 (15.044) seconds
...
iter 20 ok (16s) Executed 11 tests, with 0 failures (0 unexpected) in 14.963 (14.965) seconds
all 20 iterations passed
```

合计 220 个用例执行、0 失败，全部带阶段追踪；这是本机（macOS 27.2.1）无回归的证据，**不能替代** macOS 26.7.3 runner 的复现。

## 未完成 / 下一步【未经核实】

- 未在 macOS 26.7.3 GitHub runner/自托管 runner 上实际运行带追踪的版本，因此根因仍未定位；需要把这版提交 push 后由 runner 或自托管机带 `BOLTKVM_QUIC_TRACE=1` 复跑，或在能复现的 macOS 26 环境本地执行。
- 本机无法复现该超时；本次没有添加任何“避免失败”的重试或放宽断言，避免把环境问题掩盖成绿灯。
- 文件流诊断误报修正未做真机文件粘贴验证（只影响新增诊断日志，不影响协议行为）。
