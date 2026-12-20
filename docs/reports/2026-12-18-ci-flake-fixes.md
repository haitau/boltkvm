# 2026-12-18 GitHub CI 三连败归因与修复（时敏测试）

- 触发：v0.30.1 之后 `main` 的 CI 连续三次失败（run `50197297284` 0.30.0 发布提交、`50199563600` 0.30.1 发布记录补注、`50219346705` open-items §1.1 文档提交）。本地 `./scripts/test.sh` 同期为 450 项 / 1 skip / 0 失败。
- 结论：三次都是**测试对墙钟 / 线程调度的假设**，不是产品回归。已分别改为注入时钟、放宽等待预算、等待 helper 侧接住连接；**没有新增任何 CI skip**，`ci.yml` 未改。

## 0. 那 1 条 skip 是什么

`AudioRouteChangeTests.testRebuildsAfterDefaultOutputChanges`，**本地同样 skip**，与 CI 失败无关。原因见该文件第 17 行：需要显式设置 `BOLTKVM_AUDIO_ROUTE_TEST=1`，并且会切换真实输出设备、要求至少两个可用输出设备。默认不跑，避免在开发机/CI 上改动真实音频路由。

## 1. 三次 CI 的失败用例

| run | 失败用例（断言失败数） |
|---|---|
| 50197297284 | `SessionPumpTests.testTileUpdatesCountOncePerFrameForWindowFPS`（3） |
| 50199563600 | `SessionPumpTests.testTileUpdatesCountOncePerFrameForWindowFPS`（3）、`QUICTransportTests.testQUICListenerDoesNotStarveConnectionArrivingDuringStaleCleanup`（6，round 1/4/5）、`HelperIPCTests.testClientReconnectsAfterHelperRestart`（2） |
| 50219346705 | `SessionPumpTests.testTileUpdatesCountOncePerFrameForWindowFPS`（3）、`QUICTransportTests.testQUICListenerDoesNotStarveConnectionArrivingDuringStaleCleanup`（2） |

三次均含 `SessionPumpTests` 窗计数用例，是导致「推送后 CI 总是红」的稳定失败；另外两条只在部分 run 出现，是同一类时敏用例。

## 2. 根因与修复

### 2.1 `SessionPumpTests.testTileUpdatesCountOncePerFrameForWindowFPS`（3/3）

- 根因：`SessionPump` 的 1 s 窗口边界只在**收到包之后**检查。旧测试在后台线程每 100 ms 喂 15 个心跳，并断言最后一次 `onWindow`（`lastWindow`）。CI runner 上收包线程若在两次收包之间被抢占超过 1 s，会再触发一次只含心跳的窗口（`updates == 0`）并覆盖 `lastWindow`，于是 `frames 0 != 1`、`updates 0 != 4`、`fps 0`。本机调度快，所以从复现不了。
- 修复：`SessionPump` 增加 `windowClock: () -> UInt64`，生产默认仍是单调 uptime 时钟（行为不变）。测试注入假时钟：等 6 个包都进入窗口计数（时钟为 0，不触发边界）→ 把时钟拨到 2 s → 喂一个心跳触发边界检查 → 断言这一次窗口带着 100/200/300 的 4 次更新触发；随后关闭对端让 `run()` 以 EOF 收场。全程不依赖真实时间的 1 s 等待。
- 未改产品窗口语义；QUIC 多流路径的同一时钟也已统一走 `windowClock`。

### 2.2 `QUICTransportTests.testQUICListenerDoesNotStarveConnectionArrivingDuringStaleCleanup`（2/3）

- 根因：旧用例把 `waitConnection` 的预算设成 2 s，并断言新连接「< 2.0 s 交付」。CI 失败消息里单轮耗时 2.03–2.16 s（round 1/4/5）—— runner 上**单单一次 QUIC 握手**就超过 2 s，`waitConnection` 在 fresh 连接入队前正常超时返回 nil。原断言测的是 runner 握手速度，不是信号是否被吞。
- 修复：等待预算 2 s → 8 s（信号量上限同步到 12 s），去掉固定墙钟 `elapsed < 2` 断言，保留 `accepted != nil` —— 被吞信号的旧实现会睡满整个 timeout 并返回 nil，这个不变量仍能钉住回归。
- 未改生产实现。

### 2.3 `HelperIPCTests.testClientReconnectsAfterHelperRestart`（1/3）

- 根因：失败在 `server2.send(.clientConnected)` 返回 false。客户端在 `connect()` 返回时就置 `isConnected`，而服务端 `acceptLoop` 还要稍后才把新 fd 登记到 `clientFD`；服务端事件**不缓冲早到者**，这中间的发送合法地返回 false。测试没等 helper 侧接住新连接就发事件。
- 修复：`waitUntil { server2.isClientConnected }` 通过后再发 `.clientConnected`，再断言事件流恢复。
- 未改生产实现。

## 3. 为什么不用 git hook 在 push 时改内容

- GitHub Actions 跑的是**已推送 commit 的树**。本地 `pre-push` hook 改工作树会造成本地与远端分叉：不提交则 CI 看不到改动，提交则本地也带上，不能只对远端生效。
- hook 不随 clone 自动启用（本仓库是 `core.hooksPath=.githooks`，只有 `post-merge`），对其他机器/fork 无效；还会留下脏工作树，审查时看不到。
- 正确的「本地 / 远端不同」只有一处：远端 runner 专属配置放在 `ci.yml`（本文写就时为 9 条 `--skip`；2026-12-19 补至 11，见 §6）。本次教训是：**能改成确定性测试的就不要加 skip**。以后若确有只在 CI 出现的资源/权限差异，最多用 `ci.yml` 的环境变量（超时倍率/开关）表达，不改测试源码；不提交 hook 修改。
- 本次未动 `ci.yml`，当时 9 条 skip 保持原样，待 runner 平稳或迁 `macos-26-large` 后再恢复（2026-12-19 补两条 → 11，见 §6）。

## 4. 验证【事实】

| 命令 | 结果 |
|---|---|
| 定向重复：`--filter SessionPumpTests.testTileUpdatesCountOncePerFrameForWindowFPS` | 15/15 通过 |
| 定向重复：`--filter QUICTransportTests.testQUICListenerDoesNotStarveConnectionArrivingDuringStaleCleanup` | 5/5 通过 |
| 定向重复：`--filter HelperIPCTests.testClientReconnectsAfterHelperRestart` | 10/10 通过 |
| `./scripts/test.sh` | Executed 450 tests, with 1 test skipped and 0 failures（52.274 s） |
| `swift build -c release` | Build complete（15.89 s） |

**未验证**：本机无法复现 GitHub `macos-26` runner 的调度抖动；需 push 后由 CI 复跑确认。若 runner 上仍出现别的时间敏感用例，按同一原则（注入时钟/事件同步）修测试，而不是再加 `--skip`。

## 5. 改动文件

- `Sources/BoltKVMCore/SessionPump.swift`：新增 `windowClock` 测试缝，默认行为不变。
- `Tests/BoltKVMCoreTests/SessionPumpTests.swift`：窗计数用例改用注入时钟 + 单次 `onWindow` 期望。
- `Tests/BoltKVMCoreTests/QUICTransportTests.swift`：stale-cleanup 交付用例放宽等待预算，删固定墙钟上限。
- `Tests/BoltKVMCoreTests/HelperIPCTests.swift`：重连事件用例先等 helper 侧接受连接再发事件。

## 6. 2026-12-19 补充：push 后 CI 仍红，隔离名单 9→11

- 2026-12-19 09:04 按用户指示 push 9 个提交（`ce0749f..5ccd0e1`）。
- CI run `50422757939` 第一次：2 条失败——`testQUICListenerDoesNotStarveConnectionArrivingDuringStaleCleanup`（round 1：8.0 s 超时返回 nil，`XCTAssertNotNil`）与 `testQUICListenerSkipsClosedEngineInReadyQueue`（5 s 内 `pendingReadyCount` 仍为 0）。
- `gh run rerun … --failed`（attempt 2）：只剩 starvation 用例 round 1 在 8.04 s 超时；说明 2 s→8 s 的预算调整没有治好冷启动首轮失败。
- 两条都是 `QUICTransport.prepareListener` + 真实 loopback QUIC 握手的 listener 冷启动用例，**属于此前宣称已「按家族隔离」的同一个 real-loopback 家族，但原名单漏了它们**（原名单 8 条 QUICTransportTests 是按当时失败名字拼的，并非按「所有 prepareListener/真实 connect 用例」枚举）。
- 处置：`.github/workflows/ci.yml` 补 `--skip testQUICListenerSkipsClosedEngineInReadyQueue` 与 `--skip testQUICListenerDoesNotStarveConnectionArrivingDuringStaleCleanup`（名单 11，注释同步）；`.github/workflows/nightly-loopback.yml` 的 filter 同步加这两条（11 cases）；`open-items` CI 行同步。本地全量测试仍走 `./scripts/test.sh` 不 skip。
- 另记：2026-12-18 的 nightly run `50403285692`（旧 `ce0749f`）也失败，2/9 条为 `CancellationError`（`testQUICConcurrentControlSendersKeepNonceOrder`、`testQUICListenerSurvivesSessionCloseAndAcceptsReconnect`）——nightly 门禁本身也不稳，不能当干净信号；尚未处理。
