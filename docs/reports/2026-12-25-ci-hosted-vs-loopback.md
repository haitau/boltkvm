# 2026-12-25 GitHub 托管 CI 与真实回环用例分工

## 结论【事实】

- GitHub-hosted `macos-26` 的 `.github/workflows/ci.yml` 只跑：release 构建、确定性 XCTest、`selftest`/`cryptotest`、打包与 artifact 上传。**11 个真实回环 QUIC / real-socket helper 用例不再在 GitHub 托管 CI 或定时 nightly 中运行。**
- 这 11 项改由本机 `./scripts/test-loopback.sh` 或自托管手动 workflow `.github/workflows/loopback-selfhosted.yml` 执行。仓库当前未注册自托管 runner（`gh api repos/haitau/boltkvm/actions/runners` 返回 `total_count: 0`），所以该 workflow 只保留为手动模板，不会自动运行。
- 原 `nightly-loopback.yml` 的每日 schedule 已删除并改名；不再有 GitHub-hosted nightly 反复报红。

## 为什么改

2026-12-21 至 12-24 的 nightly 连续失败，等待预算 ×4 没有治好：

| Run | Commit | 失败用例（用例数） |
|---|---|---|
| [50702013914](https://github.com/haitau/boltkvm/actions/runs/50702013914) | `302a439` | handshake 60.639s；stale-cleanup 104.967s（round 3/5 各等满 32.0s）；wrongKey 30.158s（3/11） |
| [50942241604](https://github.com/haitau/boltkvm/actions/runs/50942241604) | `e93e0b9` | handshake 60.634s；stale-cleanup 73.262s（round 2 等满 32.0s）；listenerSurvives 31.258s（3/11） |
| [51199985474](https://github.com/haitau/boltkvm/actions/runs/51199985474) | `061b92b` | handshake 60.566s；listenerSurvives 31.218s（2/11） |
| [51685475463](https://github.com/haitau/boltkvm/actions/runs/51685475463) | `d7cb056` | handshake 60.641s；ConcurrentControl 30.068s；listenerSurvives 30.178s；wrongKey 30.072s（4/11） |

关键证据：

- `51685475463` 的 handshake 用例在 `QUICTransportTests.swift:1135` 报 `server handshake failed: POSIX 60 ETIMEDOUT`，是服务端 `waitConnection(15×4=60s)` 等满返回 nil；后续 7 条断言是 `serverConfig=nil` 的级联。
- 其余三个 30s 失败都在 `QUICEngine.swift:445` 抛 `POSIX 54 ECONNRESET`；失败块没有任何 `auth:` 日志，30s 与 `QUICEngine.swift:716` 的 `idleTimeout(30_000)` 对齐。通过的回环用例都有 3 行 `auth:` 日志。即应用层握手没开始，客户端在 idleTimeout 被断。
- `50422757939`（CI，`5ccd0e1`）的唯一失败是 `testQUICListenerDoesNotStarveConnectionArrivingDuringStaleCleanup`：round 1 等满 8.0417s，`XCTAssertNotNil` 失败；这正是后来补入 `--skip` 的两条 QUICListener 冷启动用例之一。该 run 的 release 构建成功，不是编译或作业超时。
- 本地同提交 `d7cb056`，`BOLTKVM_TEST_TIMEOUT_SCALE=4` 定向跑 4 个失败用例：4/4 passed，3.145s。临时 worktree 把 `adopt` 的 `inboundStreams` 订阅延迟 50ms 和 1s，两个失败用例仍 pass，说明不是简单的「客户端先开流、服务端订阅晚」竞态。
- runner 是 macOS 26.7.3 / Swift 6.3.3；本机是 macOS 27.2.1 / Swift 6.4。具体卡在 accept handler 未触发、`inboundStreams` 少流、listener `.waiting` 还是 `waitConnection` 信号，现有日志不足以区分，根因仍未确认。

因此把「确定性的 Swift 构建/测试」与「依赖宿主 macOS Network.framework 真实回环的用例」分开：GitHub-hosted CI 保留前者，后者由真实 Mac 或自托管 runner 兜底，避免把环境性失败混进每次 push 的 CI 红灯。

## 改动【事实】

- `.github/workflows/ci.yml`：
  - `permissions: contents: read`；job `timeout-minutes: 30`，构建/测试/打包步骤各有超时；
  - `actions/checkout@v7`、`actions/upload-artifact@v7`（消除 Node.js 20 弃用警告）；
  - 测试步骤调用 `./scripts/test-ci.sh`，`NSUnbufferedIO=YES`，`set -o pipefail` 后 `tee ci-test.log`；
  - 无论成功失败都上传 `ci-test.log`（保留 14 天）。
- `scripts/loopback-tests.sh`：11 项用例的唯一名单（regex），`ci.yml` 与本地回环脚本都 source 它，避免两处漂移。
- `scripts/test-ci.sh`：GitHub-hosted 确定性套件入口，排除上述 11 项。
- `scripts/test-loopback.sh`：本机/自托管回环入口，默认 `BOLTKVM_TEST_TIMEOUT_SCALE=4`。
- `.github/workflows/nightly-loopback.yml` → `.github/workflows/loopback-selfhosted.yml`：删除 schedule；仅 `workflow_dispatch`；`runs-on: [self-hosted, macOS, ARM64, boltkvm-loopback]`；记录并上传回环日志。
- 文档：`docs/plans/open-items.md`、`docs/releasing.md`、`docs/adr/0005-quic-four-stream-transport.md` 同步；报告索引加入本文件。

## 验证【事实】

复跑命令：

```bash
cd ~/shawn-git/boltkvm
ruby -ryaml -e 'ARGV.each { |f| YAML.load_file(f); puts "#{f}: OK" }' \
  .github/workflows/ci.yml .github/workflows/loopback-selfhosted.yml
bash -n scripts/loopback-tests.sh scripts/test-ci.sh scripts/test-loopback.sh
./scripts/test-ci.sh
./scripts/test-loopback.sh
swift build -c release
./scripts/check-docs.sh
```

结果：

```text
.github/workflows/ci.yml: OK
.github/workflows/loopback-selfhosted.yml: OK
bash -n: OK
Executed 453 tests, with 1 test skipped and 0 failures (0 unexpected) in 34.357 (34.384) seconds
Executed 11 tests, with 0 failures (0 unexpected) in 14.833 (14.835) seconds
Build complete! (34.60秒)
docs check OK: 408 relative links, 76 reports, 7 ADRs
```

`./scripts/test-ci.sh` 与 `./scripts/test-loopback.sh` 的并集覆盖本地全量 464 项（1 项环境 skip），与本地 `./scripts/test.sh` 口径一致。`swift build -c release` 与 `./scripts/check-docs.sh` 均通过。

## 未验证【未经核实】

- 未 push，因此新 `ci.yml` / `loopback-selfhosted.yml` 尚未在 GitHub Actions 实际跑过；验证依赖上述本地命令与 YAML 语法。
- 仓库没有自托管 runner；`loopback-selfhosted.yml` 需要用户先接入带 `boltkvm-loopback` 标签的 macOS 26+ Apple Silicon runner 才能手动触发。
- 根因未确认：本次只是 CI 分工，不是修复 macOS 26.7.3 Network.framework 或 listener 交付问题。后续如要继续查，按 `docs/plans/open-items.md` 的记录补 listener 阶段日志。
- `macos-26-large` 未验证可用（当前为 GitHub Free 个人仓库，`actions/hosted-runners` 端点 404）。
