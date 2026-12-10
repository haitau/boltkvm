# 分片 AEAD（T12）：消除解密路径整帧分配的页错误风暴

- **日期**：2026-12-10
- **关联**：[2026-12-08 性能门禁报告](2026-12-08-perf-slimming-gate.md) §5「卡顿根因定位与修复受阻」

---

## 1. 问题（【事实】，引自门禁报告 §5 现场采样）

6K ProRes 大帧（~5.7 MB）经 `SessionCipher` 解密时，CryptoKit `AES.GCM.open`
为每帧新分配一个多 MB 的输出 `Data`；内存压力下（实测窗口：客户端 RSS
2.4–3.8 GB、系统 swap 14 GB）首次触碰这些新页的开销远超解密本身——`sample`
显示泵线程 **98.7%** 时间在 `Data.append → memmove`，真解密仅 0.1%。客户端
收水速率跌至 ~0.3 fps → 服务端 sent 冻结 → 8 MB 发送帽整帧丢弃 → 用户可见
卡顿。此前结论：C 级 GCM 零拷贝路线被工具链证伪（CLT/Xcode SDK 均无
`CommonCryptorGCM.h`，oneshot 运行期恒返 `kCCDecodeError`），剩余缓解只有
QUIC（已产品化）与 HEVC/降规格。

## 2. 方案：分片 AEAD + 池化接收缓冲

关键观察：卡顿病理不在算法、在**单次分配尺寸**。把单帧多 MB 的一次
CryptoKit 调用拆成 256 KiB 分片，每次调用输出落在 malloc 小/中尺寸池内，
跨帧复用暖页；接收侧视频帧再经 `FrameBufferPool` 直接解入租用的暖缓冲，
稳态下整段 60 fps 视频流不再产生多 MB 级新分配。

### 线格式（协商启用，零破坏）

- 新能力位 `FLAG_SUPPORTS_CHUNKED_AEAD = 8`：authOk flags 广播 +
  `authExchange` 尾字节交集确认（与 T2 AES-GCM 同一模式）。任一端缺席该位
  → 保持 T4 整帧密封格式逐字节不变。
- 分片帧：帧头 flags 置 `FLAG_ENCRYPTED | FLAG_CHUNKED`（0x4，原空闲位），
  `payloadLength = 明文 + 16×块数`；载荷为 `[ct₀][tag₀]…[ctₙ₋₁][tagₙ₋₁]`，
  定长 256 KiB 分片（末块为余量），**线上无逐块长度前缀**——几何由
  `payloadLength` 唯一反解（16 ≪ 256 KiB，方程至多一解）。
- 每块独立计数器 nonce（计数器按线序逐块推进，与整帧帧序语义一致）；
  每块 AAD = 帧头 ‖ chunkIndex(4 BE) ‖ chunkCount(4 BE)：换块、截断、
  跨帧重放、整帧冒充分片全部认证失败（cryptotest/XCTest 共 12 个拒绝用例）。

### 接收侧缓冲池（`FrameBufferPool`）

- 仅 `.frame`/`.tileFrame` 且明文 ≥256 KiB 的帧走池化：解密直写租用缓冲，
  `Data(bytesNoCopy:deallocator:.custom)` 把缓冲所有权随 Data 移交，最后的
  持有者（VideoToolbox 经 `FrameBytes` 异步持有也在其列）释放时缓冲自动回池。
  **所有权逐帧独占，消费方留存只延迟回收、不构成越界**——无需审计消费方。
- 池上限 8 块（覆盖 VT 异步解码在飞深度），耗尽退化为普通分配，只损性能
  不损正确性。
- 发送侧同益：分片密封使服务端每帧密文分配同样从多 MB 降到 256 KiB 级。

### 吞吐量实测（本机 M5 Pro，cryptotest 4 MiB 帧 30 轮均值）

| 算法 | 整帧 seal / open | 分片 seal / open | 变化 |
| --- | ---: | ---: | --- |
| AES-256-GCM | 0.53 ms / 0.58 ms | 0.59 ms / 0.68 ms | seal +11%、open +17%（17 块设置开销） |
| ChaCha20-Poly1305 | 4.70 ms / 5.71 ms | 5.11 ms / 9.00 ms* | 持平量级（*open 读数本机噪声大，5.6–9.0 波动） |

结论：分片不追求更快（AES-GCM 硬件路径单帧本来就近零开销），追求的是
**分配尺寸有界**；实测吞吐损失在 AES-GCM 默认路径上为亚毫秒级，可接受。

## 3. 验证

- 【事实】`swift build -c release` 通过（警告集与基线一致）。
- 【事实】`./scripts/test.sh`：selftest 全 PASS；cryptotest PASS（2000 帧
  往返、6 整帧篡改 + 分片往返 + 8 分片篡改用例、4 MB 双格式基准）。
  分片用例覆盖：非对齐 5.3 MB 往返、分片后紧跟整帧的计数器交错、块内
  翻转/换块/截断/整帧冒充分片四类拒收。
- 【事实】XCTest 新增 `testChunkedAEADRoundTripAndTamperRejection`（块边界
  几何三尺寸 × 双算法、destination 复写等价、四类拒收、几何函数边界）。
  【已复验 2026-12-10 晚：license 解锁后 Xcode 工具链全量 335 tests /
  1 skipped / 0 failures（含本用例，`046fff9` 修好用例自身计数器复用后）。】
- 【未经核实】双端 6K 实跑：内存压力下客户端 RSS 曲线与 sent 冻结是否
  消除，需在当初复现窗口（双端雷雳桥 + 满动态源 + 内存压力）复测；
  本机回环验证因与在役 GUI 服务端共享机器（单实例锁、虚拟屏冲突）未执行。
- 【未经核实】新旧混连互操作（0.20.0 ↔ 本版）：线格式按设计逐字节兼容
  （能力位缺席即旧行为），但未经实机握手对跑。

## 4. 兼容矩阵（设计推演，未经实机）

| 服务端 \ 主控端 | ≤0.20.0 | 本版 |
| --- | --- | --- |
| ≤0.20.0 | 整帧（原行为） | 整帧（客户端收不到 bit 8，永不置 chunkedAEAD） |
| 本版 | 整帧（客户端尾字节无 bit 8，服务端永不发 FLAG_CHUNKED） | 分片（视频大帧），控制帧仍整帧 |

QUIC 会话：视频帧本就不经 SessionCipher（T3 单层），分片协商位存在但休眠；
控制流帧远小于阈值，永不触发分片。

## 5. 发布前复核（2026-12-10 晚，push 前审计）

- 【事实】v0.20.1..HEAD 全量审计：18 个拆分提交经「逐提交增删行多重集抵消
  + 符号级比对」双重复核，全部为纯搬移（仅 import / extension 包裹 /
  private→internal / 注释差异），T12 为唯一行为变更。
- 【事实】安全不变量复核通过：逐块 nonce 计数器单调不重置（跨帧重放必败）、
  AAD 绑定帧头（含 FLAG_CHUNKED 位与总长）‖块序号‖块数、几何反解 O(1) 且
  拒绝一切不一致布局；16 MiB 帧上限与 v0.20.1 相同，无新增 DoS 面。
- 【推断（源码级推演，仍未经实机）】新旧混连：对 v0.20.1 双端源码逐行核对，
  authOk 尾字节对旧端透明、旧端协商回执按位掩码永不置 bit 8，双向回退到与
  v0.20.1 逐字节一致的整帧格式；未协商端收到 FLAG_CHUNKED 帧直接 EBADMSG
  拆会话。升级任一端先后顺序均安全。
- 【事实】审计发现并修复 1 处边缘缺陷：`recvFrame` 分片解密抛出路径上租借
  缓冲未回池（认证失败帧 → 会话即拆，至多滞留 1 块/连接，有界）；修复为
  错误路径 `makeData(length: 0)` 包裹交还，新增 `FrameBufferPoolTests`
  钉死零长回池与留存延迟回收两个所有权语义，修复后全量
  337 tests / 1 skipped / 0 failures。
