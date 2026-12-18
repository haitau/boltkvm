# 2026-12-18 QUIC 临时身份污染登录钥匙串（725 张 boltkvm-quic 证书）

- 触发：用户排查链评估 22.7 万次失败时发现登录钥匙串不是 20 张证书而是 759 张，里面塞满 `boltkvm-quic` / `probe` 测试证书。
- 结论：**是项目代码的缺陷，且当天的测试运行确实又新增了 18 张**。`makeFreshQUICIdentity()` 用 `SecPKCS12Import` 导入临时自签身份；macOS 上该 API **默认把证书和私钥写进默认（登录）钥匙串**，代码只删了临时目录里的 PEM/P12，从未删除导入项。注释「用完即删，不落盘不入库」是错的。

## 1. 证据（本机实测，2026-12-18 22:09–22:15）

- `security find-certificate -a -p ~/Library/Keychains/login.keychain-db | grep -c BEGIN CERTIFICATE` → 756（用户报 759，量级一致；可能口径/时点略异）。
- 按标签：`boltkvm-quic` 714 + `boltkvm-quic-bench` 11 = **725 张**；`probe` 6 张；其余 25 张为系统/Apple 证书。
- 725 张的 notBefore 分布：Dec 7 105、Dec 8 341、Dec 9 78、Dec 10 119、Dec 11 32、Dec 14 1、Dec 15 17、Dec 16 14、**Dec 18 18**。
- 12-18 的 18 张 notBefore 为 12:44:29–12:46:36 UTC = 20:44:29–20:46:36 CST，**与本会话当天修 CI 时敏测试、重复跑 `./scripts/test.sh` 的时间逐秒对得上**，是这些测试运行造成的。
- 私钥同样残留：登录钥匙串共 781 个 key item，其中 **732 个 label=`Imported Private Key`**（PKCS#12 导入的默认标签）。
- SDK 头文件 `Security/SecImportExport.h` 注释明确：「The normal behavior of this function is to import items into process memory on iOS, and into the default keychain on macOS」；macOS 15+ 可用 `kSecImportToMemoryOnly` 跳过钥匙串。
- 用户排查时已删除大量过期证书（22:09 725 张 → 22:11 370 张 → 22:13 18 张，probe 归零）。**删除证书后 732 个 `Imported Private Key` 私钥仍在**（证书删了、key 没删）。截至报告时点剩 18 张 `boltkvm-quic` 证书（即 12-18 当天的 18 张）。

## 2. 修复

- `Sources/BoltKVMCore/Transport.swift`：新增 `quicIdentityImportOptions(passphrase:)`，在 `SecPKCS12Import` 选项中加 `kSecImportToMemoryOnly = true`（项目最低部署目标 macOS 15，无需可用性门控）。导入结果只留进程内存，不再写登录钥匙串。修正注释。
- `Tests/BoltKVMCoreTests/QUICTransportTests.swift`：新增 `testQUICIdentityImportStaysInProcessMemoryOnly`，钉住该选项存在，防止回退。
- 未删除任何钥匙串项目（用户的清理在并行进行）。

## 3. 验证【事实】

| 命令/观测 | 结果 |
|---|---|
| `swift build -c release` | Build complete（16.90 s） |
| `./scripts/test.sh` | Executed **451 tests, with 1 test skipped and 0 failures**（62.523 s；新增 1 条用例） |
| 修复后跑 `testQUICListenerSkipsClosedEngineInReadyQueue`（真实 QUIC 回环、会调 `makeQUICIdentity`） | 通过；登录钥匙串 boltkvm-quic 证书数不变、最新 notBefore 仍是 12:46:36 UTC（没有新增） |
| 修复后全量测试前后 | boltkvm-quic 证书数 18 → 18（不再新增） |

## 4. 仍待处理（需用户确认后再动钥匙串）

- 剩余 18 张 `boltkvm-quic` 证书（12-18 20:44–20:46 我跑测试产生的）及其私钥可用 `security delete-identity -Z <SHA-1>` 一并删除。
- 已删证书对应的 732 个 `Imported Private Key` 私钥是孤儿私钥，`security delete-identity` 已无法按证书匹配；需要按 label 枚举后用 `SecItemDelete` 清掉（先确认没有非本项目导入的 `Imported Private Key`）。
- 用户自验「过期 vs 签名真坏」的分类：本报告未做签名有效性分类；只确认 725 张里 707 张 created Dec 7–16、已过期，18 张 created Dec 18、未到期（不表示签名正确）。

## 5. 教训

`SecPKCS12Import` 的 macOS 默认行为是入库；「临时文件删除」不等于「钥匙串项删除」。今后测试涉及钥匙串/信任评估时，跑后要核对登录钥匙串条目数（`security find-certificate -a` / `security find-key -a`）。另：只删证书不会删对应私钥。
