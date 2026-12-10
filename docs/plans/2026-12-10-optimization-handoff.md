# 2026-12-10 优化会话交接：T12 已落地，硬伤 5 断在探针中途

> 交接目的：本会话上下文被压缩/换环境时，完整保留「已完成的、未完成的、断在哪」三层状态。
> 关联报告：[T12 分片 AEAD](../reports/2026-12-10-chunked-aead.md)、[T4 性能门禁](../reports/2026-12-08-perf-slimming-gate.md)

---

## 0. 会话指令与已裁决边界

- 用户指令一：「项目整体是否还能再优化 10 倍」——分析结论见 §5。
- 用户指令二：执行变更 + 修复 5 个「教科书级」硬伤（大文件耦合 / 并发反模式 / 多栈并存 / 测试链路 / 底层胶水）。
- 已裁决冻结项（不得擅动）：
  - **传输/编码栈收敛（T5 删栈）**：维持 2026-12-09 用户拍板「暂保留双栈/三栈」；实验 C 数据未回填前不删。
  - **实验 C**（Hybrid444 vs ProRes 422 对照）：需双端真人在场，AI 环境无法执行，维持移交用户线下自验（命令在门禁报告 §3）。
  - **120Hz 端到端**：P2 独立改造单元，本会话未动。

## 1. 已完成并提交（本会话 2 个提交）

- **`3752de0` fix(test)**：test.sh 的 CLT 回退被未授权 Xcode 毒化而静默失效——Xcode license 未同意时 `xcrun`/`swift` 以 69 退出，`set -e` 直接终结脚本，selftest/cryptotest 从未执行（日常回归链路名存实亡）。修复：探测失败且 DEVELOPER_DIR 非空时，识别 license 类失败并打印解锁命令，unset DEVELOPER_DIR 回 CLT 工具链重探；另修 pipefail 吞提示（捕获输出再匹配）。
- **`0c49bfe` feat(crypto)**：分片 AEAD（T12）+ 池化接收缓冲，消除解密整帧分配的页错误风暴。
  - 线格式：`FLAG_SUPPORTS_CHUNKED_AEAD=8`（authOk flags 广播 + authExchange 尾字节交集确认，同 T2 模式）；分片帧置 `FLAG_CHUNKED=0x4`，载荷 `[ct][tag]` 逐块排列、无长度前缀（几何由 payloadLength 唯一反解）；逐块计数器 nonce；AAD=帧头‖序号‖块数——换块/截断/跨帧重放/整帧冒充全部认证失败。任一端缺席能力位则保持 T4 整帧格式逐字节不变。
  - 实现：[Protocol.swift](../../Sources/BoltKVMCore/Protocol.swift)（sealChunked / openChunked / openChunked(destination:) / 几何函数）、[FrameBufferPool.swift](../../Sources/BoltKVMCore/FrameBufferPool.swift)（新增：`Data(bytesNoCopy:deallocator:.custom)` 回池，池上限 8 块，所有权逐帧独占，消费方留存只延迟回收）、Support.swift 协商链路、ClientConnector.swift 调用点。
  - 验证：`./scripts/test.sh` 全绿——cryptotest 新增分片往返（非对齐 5.3 MB）+ 计数器交错 + 4 类拒收用例，双算法 4 MB 基准（AES-GCM 分片 seal 0.59 ms / open 0.68 ms，亚毫秒级开销换分配有界）。
  - 未验证：双端 6K 实跑（内存压力下的 RSS/卡顿消除是否复验）、新旧混连互操作实机（设计推演见 T12 报告兼容矩阵）。
- 文档：T12 报告 + 报告索引 + README 架构段更新，均随 `0c49bfe` 入库。

## 2. 审计结论：硬伤 2（并发反模式）——无需改码，已关闭

- 用户点名的两个反模式在 HEAD 已被 `424fd1b`（fix(quic): 消除错误吞没、修复 auto 竞态与协作线程池阻塞）修复：
  - 「async 上下文里直接调 NSLock.lock()」：严格模式全量扫描（`-strict-concurrency=complete`）**无** "forbidden from asynchronous context" 告警——`awaitLaneSpace` 的锁在非 async 上下文，编译器认可。
  - 「`queue.sync { Task {…}; sem.wait() }` 阻塞 GCD 线程」：该形态在 HEAD 已不存在——[Transport.swift](../../Sources/BoltKVMCore/Transport.swift) 每流常驻 AsyncStream writer（`Task.detached` 内 for-await 循环，零协作线程池信号量阻塞）。
- 残留评估（均保留，理由在案）：
  - `QUICTransport.connect` 的 `sem.wait()`（Transport.swift:329 附近）：同步协议 API 的必要桥接，有界；异步替代路径 `connectAsync` 已存在且零阻塞。
  - 12 处 `try!`（全部在 seal 路径，[Protocol.swift](../../Sources/BoltKVMCore/Protocol.swift)）：nonce 就地 12 字节构造属不变量保护，签名改动只引入风险。
- 未做：Swift 6 严格并发模式全量迁移（严格模式下数百条告警：非 Sendable 捕获、全局可变状态等）——独立工程，涉及全仓 API 签名，需单独立项。

## 3. 断点：硬伤 5（makeQUICIdentity 去 openssl 子进程）——探针进行到一半

- 现状：openssl CLI 子进程生成临时 PKCS#12 → SecPKCS12Import；`QUICIdentityCache` 缓存 24 h。
- 探针目标：纯进程内（SecKeyGeneratePair 临时 key → 手工 DER 自签证书 → PFX → SecPKCS12Import），零外部依赖。
- 探针文件：`/tmp/quic-identity-probe/main.swift`（**不在仓库内，换环境即丢失**；关键事实已抄本节）。
- 探针实测【事实，本机 M5 Pro / macOS 27.2.1】：
  - SecKeyGeneratePair（RSA 2048 临时）+ 手工 DER 自签证书：成功（cert DER 683 字节）。
  - `SecKeyCopyExternalRepresentation(priv)`：成功（PKCS#8，1,192 字节）——私钥可导出。
  - `SecItemExport(formatPKCS12)`：key-only / cert-only / key+cert 三种组合**全部 status=-50（errSecParam）**。
  - `SecItemExport(formatPEMSequence)`：status=0（2,660 字节）——PEM 导出可用，但 `SecPKCS12Import` 只吃 PFX，PEM 路线走不通。
- 未完成的下一步（断点处，按序）：
  1. 手工构造 PFX（RFC 7292 Appendix B：PKCS12-KDF 派生 20 字节 → HMAC-SHA1 算 macData → certBag + keyBag + localKeyId 配对）。
  2. 探针 KDF 草稿有一处已知 bug：`I_{j+1} = (I_j + B + 1) mod 2^(8v)` 的「+1」进位漏了（草稿只加 B 未 +1），重写时必须带上；草稿里还有一段「只对最后块进位」的死代码，一并清掉。
  3. openssl 可用性问题【本会话已核实，本机】：`/usr/bin/openssl`（LibreSSL 3.3.6）与 `/opt/homebrew/bin/openssl`（OpenSSL 4.1.1）均存在，`/usr/local/bin/openssl` 不存在——「stock macOS 无 openssl CLI」**不成立**（至少 macOS 27.2.1 如此；更早/更晚版本未核实，不臆断）。因此去 openssl 的真实收益只剩「减少外部依赖与子进程窗口」，不是「否则 QUIC 不可用」。
- 决策选项（换环境后先给用户选，遵守「先给选项」规则，不预设结论）：【2026-12-10 用户拍板：直接关闭硬伤 5，维持 openssl + 缓存现状，不再讨论。本节目档备查。】
  - A. 维持 openssl + 缓存（现状，零工作量；失败模式明确：CLI 缺失 → QUIC 不可用 → auto 自动回退 TCP）。
  - B. 手工 PFX 全替换（~200 行自持加密代码，KDF 错一位 = identity 失败 = QUIC 不可用，调试成本高）。
  - C. 混合：有 openssl 用之，缺失才手工 PFX（兜底路径平时不执行，测试覆盖难）。
  - 我的倾向：A。B/C 的收益仅是「少一个子进程 + 24 h 缓存窗口缩短」，而 PFX 手工路径自持加密代码的风险与调试成本不对称；且现状失败模式已有明确降级路径（TCP）。待用户拍板。

## 4. 未开始：硬伤 1（大文件拆分）

- 现状清单（T12 提交后行数已增长）：Server.swift ~1,591 行、Protocol.swift ~1,700+ 行、Clipboard.swift 1,282 行、ClientController.swift 1,273 行、CLI.swift ~1,300 行——前 5 文件占全仓 36%。
- 拆分原则（对齐 AGENTS.md「外科手术式修改」）：Protocol.swift 按「线格式 / 加密 / socket 收发 / 网卡枚举」四职责分文件；每文件单独提交、单独验证；不改行为。

## 5. 10x 问题的最终答案（会话第一轮分析，供引用）

- **延迟/帧率维度：物理地板已到**。60 Hz 采集节奏平均等待 8.3 ms/帧 + VT 管道 + 上屏，全链理论极限 12–15 ms，上限 2–2.5×；帧率 54–58→60 fps 只是 1.05× 的临门一脚。
- **真实 10× 候选（按维度）**：
  - 带宽 10–100×：hybrid 4:4:4 脏矩形 LZ4（代码已在库，[DirtyRectCodec.swift](../../Sources/BoltKVMCore/DirtyRectCodec.swift)），实验 C 数据未回填、未默认化——**全项目唯一真实「整体 10×」候选**，价值在把 1GbE/Wi-Fi 从不可用变可用。
  - 内存病理：T12 分片 AEAD + FrameBufferPool（本会话已落地，`0c49bfe`）。
  - 120Hz 端到端：P2 独立单元，两端均已留口（虚拟屏描述符 / `BOLTKVM_PREFERRED_FPS`）。
- 一句话：「更快」打完了，同维度再投是负 ROI；「更省」（hybrid 带宽）和「更稳」（解密内存病理）里还各躺着一个数量级。

## 6. 换环境后的执行清单（按优先级）

1. 复验基线：`./scripts/test.sh` 应全绿（`3752de0` 修复后回退路径可用）。【已复验 2026-12-10：license 阻塞已解除，首次全量 XCTest 抓出 T12 用例自身的计数器错位——destination 复写路径复用了已消耗计数器的解密端，另起独立解密端后 335 测试全绿。】
2. ~~硬伤 5 决策~~【2026-12-10 用户拍板关闭，维持现状】。
3. ~~硬伤 1 拆分（外科式，每文件单独提交）~~【已完成 2026-12-10，详情与全量提交/行数表见 [2026-12-10-refactor-session-handoff.md](2026-12-10-refactor-session-handoff.md)：Protocol.swift / Server.swift / Clipboard.swift / App/ClientController.swift / CLI.swift 五个大文件全部拆分收尾。后 10 个提交（`aadba65`→`80d8dd3`）在沙盒内逐次验证了 `swift build --disable-sandbox -c release` + `selftest` + `cryptotest` 全绿；本地终端补跑一次 `./scripts/test.sh` 复验 335 XCTest 后即可 push。】
4. 实验 C 12 轮双端实测（需真人在场，命令在门禁报告 §3）。

## 7. 环境与工具链备忘

- 本机：CLT + Xcode 并存；Xcode license 已于 2026-12-10 解除阻塞，test.sh 走 Xcode 工具链全量跑 XCTest（335 测试）。CLT 直连 `swift test` 仍无 XCTest 模块。
- 回环双端握手验证因单实例锁（在役 GUI 服务端占 7749 前的端口/虚拟屏）未执行；T12 线格式验证全部走 cryptotest 内存往返，未过真实 socket。
