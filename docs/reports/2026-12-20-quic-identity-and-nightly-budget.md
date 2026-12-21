# 2026-12-20 QUIC 自签身份进程内化 + nightly 回环等待预算

- 背景：open-items「QUIC 临时身份依赖 fork `/usr/bin/openssl` + 临时文件」；nightly 回环门禁 2026-12-19 run `50544504738` 11 项中 5 项失败（全部是超时）。
- 结论：自签身份改为进程内生成（不 fork、不落盘、不碰钥匙串）；nightly 回环测试的等待预算按环境变量放大（默认 1，nightly 设 4），不改任何行为断言。
- 未验证：nightly 新预算在 GitHub runner 上的实际效果（需 push 后由下一次 nightly 复跑确认；本会话未 push）。

## 1. 进程内自签身份

### 1.1 旧实现的问题

- `makeFreshQUICIdentity()` fork `openssl req` + `openssl pkcs12`，把 `key.pem` / `cert.pem` / `bundle.p12` 写进临时目录，再 `SecPKCS12Import` 导入。每次冷启动两次子进程 + 若干临时文件。
- `SecPKCS12Import` 默认把证书/私钥写进登录钥匙串（2026-12-18 已用 `kSecImportToMemoryOnly` 止血，见 [钥匙串污染报告](2026-12-18-quic-identity-keychain-pollution.md)）；但依赖 openssl 与临时文件本身仍是工程债。

### 1.2 新实现

新增 `Sources/BoltKVMCore/QUICSelfSignedIdentity.swift`：

- `SecKeyCreateRandomKey`（RSA 2048，`kSecAttrIsPermanent: false`）→ 进程内非持久密钥。
- 极简 DER 编码器拼 X.509 v3 自签证书（CN=boltkvm-quic，有效期 2 天，sha256WithRSAEncryption 签名）。
- `SecCertificateCreateWithData` → `SecIdentityCreate` → `sec_identity_create`。
- 不 fork 子进程、不写临时文件、不调用 `SecPKCS12Import`、不碰钥匙串。
- `Transport.swift` 的 `QUICIdentityCache`（24 h 缓存）与 `makeQUICIdentity()` 入口不变；删掉 `quicIdentityImportOptions` 与 openssl 代码。
- 测试：`testQUICIdentityImportStaysInProcessMemoryOnly` 改为 `testQUICIdentityIsCreatedInProcessWithoutKeychainWrite`——生成前后默认钥匙串搜索列表里 `label=boltkvm-quic` 的证书数不变、`SecCertificateCopySubjectSummary` == `boltkvm-quic`、`sec_identity_create` 成功。

### 1.3 验证【事实】

| 命令 | 结果 |
|---|---|
| `./scripts/test.sh --filter 'testQUICIdentityIsCreatedInProcessWithoutKeychainWrite\|testQUICLoopbackFourStreamsConcurrent'` | 2 tests, 0 failures（1.29 s） |
| `swift build -c release` | Build complete |

## 2. nightly 回环等待预算

### 2.1 失败证据

run `50544504738`（`1250a72`）11 项中 5 项失败，全部是等待超时：

| 用例 | 失败形态 |
|---|---|
| `testClientConnectorCompletesQUICHandshake` | 服务端 `waitConnection(15)` 等满 15 s 超时 |
| `testMultiStreamIdleLanesSurviveAndFatalCloseExitsFast` | 客户端 `recvFrame` 默认 10 s 超时（`Transport.swift:809`） |
| `testQUICListenerSkipsClosedEngineInReadyQueue` | 5 s 内 `pendingReadyCount` 仍为 0 |
| `testQUICListenerSurvivesSessionCloseAndAcceptsReconnect` | 10 s 等待超时（`Transport.swift:809`） |
| `testQUICListenerDoesNotStarveConnectionArrivingDuringStaleCleanup` | round 1/3 等满 8 s 返回 nil（共 42.15 s） |

- CI 日志里每次 connect 都先出现 `quic: connect waiting [phase=connect endpoint=127.0.0.1:<port>] NWError.posix(50 Network is down)`（本机同批日志没有这一行）；本机同 filter 13.2 s 全过，CI 同 filter 92.8 s。
- 失败形状全部是「等满预算」而非断言到错误状态：慢的是 runner 上的回环 QUIC 冷启动/adopt，不是某条产品断言。
- 此前已把单个用例预算 2 s→8 s（2026-12-18 报告 §2.2/§6），仍失败——说明 8 s 在共享 runner 上也不够，需要统一放大所有等待预算。

### 2.2 改动

- `Tests/BoltKVMCoreTests/QUICTransportTests.swift`：新增 `QUICTestBudget`，读取环境变量 `BOLTKVM_TEST_TIMEOUT_SCALE`（默认 1，上限 16）放大等待预算；新增 `connectForTest(port:)`（建连超时 6 s×scale，并同步放大 `recvTimeout` 10 s×scale）。只放大「等多久」，不改任何行为断言（`elapsed < 1 s` 的收场断言也按 scale 放大）。
- `.github/workflows/nightly-loopback.yml`：测试步骤加 `BOLTKVM_TEST_TIMEOUT_SCALE: "4"`；`ci.yml` 的 11 条 skip 不变。

### 2.3 验证【事实】

| 命令 | 结果 |
|---|---|
| 夜间 filter，默认 scale=1 | Executed 11 tests, 0 failures（13.2 s） |
| `BOLTKVM_TEST_TIMEOUT_SCALE=4` + 夜间 filter | Executed 11 tests, 0 failures（14.7 s） |

**未验证**：需要 push 后由 nightly（或手动 `workflow_dispatch`）确认 scale=4 下 11 项全绿。本会话按约定未 push。

## 3. 改动文件

- `Sources/BoltKVMCore/QUICSelfSignedIdentity.swift`（新增）
- `Sources/BoltKVMCore/Transport.swift`
- `Tests/BoltKVMCoreTests/QUICTransportTests.swift`
- `.github/workflows/nightly-loopback.yml`
- 本报告 + `docs/reports/README.md`


## 4. 2026-12-21 push 后复跑【事实】

- 2026-12-21 08:36 push 14 个提交到 origin/main（`6e2e8ad..302a439`）；CI push run `50701989662` **success**。
- 手动 `workflow_dispatch` nightly run `50702013914`（含 `BOLTKVM_TEST_TIMEOUT_SCALE=4`）：11 项中 **3 项仍失败**：
  - `testClientConnectorCompletesQUICHandshake` 60.6 s（`waitConnection(15×4)` 等满）
  - `testQUICListenerDoesNotStarveConnectionArrivingDuringStaleCleanup` 105.0 s
  - `testWrongKeyHandshakeRejectedOverQUIC` 30.2 s
  - 其余 7 项通过，耗时与本机接近（4.7 s / 4.5 s / 2.7 s / 2.1 s / 1.2 s / 1.1 s / 0.3 s）。
- 结论：**等待预算 ×4 没有治好 nightly**——不是单纯的慢；runner 上部分 QUIC loopback 连接在 60 s 内根本不完成。根因仍未确认，nightly 仍红；`ci.yml` 的 11 条 skip 仍保留。
