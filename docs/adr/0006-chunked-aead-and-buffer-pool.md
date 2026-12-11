# ADR 0006：硬件 AES-256-GCM 协商与 T12 分片 AEAD + 池化接收缓冲

- 状态：已接受（双端能力协商启用，向旧端自动回退 ChaCha20-Poly1305 与整帧格式）
- 日期：2026-12-10
- 相关：[性能门禁报告](../reports/2026-12-08-perf-slimming-gate.md)、[T12 分片 AEAD 报告](../reports/2026-12-10-chunked-aead.md)、[v0.20.2 发布记录](../reports/2026-12-10-v0.20.2-release.md)

## 背景

TCP 会话默认使用 [ADR-0004](0004-psk-over-pairing-code.md) 确立的 X25519 + ChaCha20-Poly1305 加密。在 6K ProRes 422（单帧 4–5.7 MB @ 60 fps）高吞吐场景下，暴露出两层独立的性能病理：

1. **算法吞吐瓶颈**：Apple Silicon 具备专用 AES 硬件指令，纯软件 ChaCha20-Poly1305 对 4 MiB 单帧加解密合计耗时 **8.825 ms**（占 16.6 ms 帧周期过半）；
2. **大帧整块分配引发的页错误风暴**：在主控端内存紧张（实测 RSS 2.4–3.8 GB、系统 swap 14 GB）时，CryptoKit `AES.GCM.open` 为每帧新分配数 MB 的输出 `Data`，首次触碰新页导致泵线程 **98.7%** 时间阻塞在 `Data.append → memmove`（真解密仅占 0.1%），帧率跌至 ~0.3 fps 并触发服务端 8 MB 发送队列整帧丢弃。同时实测证实 macOS CLT/Xcode SDK 均不导出 C 级 `CommonCryptorGCM` / `corecrypto` 零拷贝一次性接口，无法绕过 CryptoKit。

## 决策

在 X25519 密钥升级握手中引入两项向后兼容的能力协商：

1. **硬件 AES-256-GCM 协商（T2，v0.20.0）**：
   - `authOk` 能力位广播 + `authExchange` 尾字节交集确认；双端支持时切换为硬件加速 `AES.GCM`，任一端不支持自动回退 `ChaCha20-Poly1305`；20 字节大端帧头继续作为 AAD。
2. **256 KiB 分片 AEAD + `FrameBufferPool` 池化接收缓冲（T12，v0.20.2）**：
   - 新增能力位 `FLAG_SUPPORTS_CHUNKED_AEAD = 8`；双端协商通过后，明文 ≥ 256 KiB 的大帧按定长 256 KiB 分片独立密封（末块为余量），帧头置 `FLAG_ENCRYPTED | FLAG_CHUNKED`（0x4）；
   - 线上不增加逐块长度前缀，几何布局由 `payloadLength = 明文 + 16 × 块数` 唯一 O(1) 反解；
   - 每块使用单调递增的独立计数器 nonce，AAD 绑定 `帧头 ‖ chunkIndex(4 BE) ‖ chunkCount(4 BE)`，防止换块、截断、跨帧重放与整帧冒充分片；
   - 接收侧对 ≥ 256 KiB 的 `.frame`/`.tileFrame` 从 `FrameBufferPool`（上限 8 块，覆盖 VideoToolbox 异步解码在途深度）租用暖缓冲直写解密输出，通过 `Data(bytesNoCopy:deallocator:.custom)` 将所有权移交下游，最后持有者释放时自动回池；池耗尽时安全退化为普通分配。

## 实测依据

本机 Apple M5 Pro（`boltkvm cryptotest`，4 MiB 帧 30 轮均值）：

| 方案 | `seal` 耗时 | `open` 耗时 | 相对 ChaCha20 基线 / 说明 |
|---|---|---|---|
| ChaCha20-Poly1305（旧整帧） | 4.122 ms（1.02 GB/s） | 4.703 ms（0.89 GB/s） | 基线（合计 8.825 ms） |
| AES-256-GCM（T2 整帧） | **0.499 ms**（8.41 GB/s） | **0.520 ms**（8.06 GB/s） | **8.66× 提速**（合计 1.019 ms） |
| AES-256-GCM（T12 256 KiB 分片） | **0.59 ms** | **0.68 ms** | 亚毫秒级额外开销（+11%/+17%），换取单次分配上界从 ~6 MB 降至 256 KiB |

安全与兼容性验证：

- `cryptotest` 与 XCTest 共覆盖 12 类分片篡改/边界拒绝用例（块内翻转、换块、截断、整帧冒充分片、零长回池、异步留存延迟回收等），全量 344 项测试通过（1 skip，0 failures）；
- 线格式向旧端逐字节兼容：任一端缺席能力位即自动回退整帧格式，双端可任意顺序升级；未协商端收到 `FLAG_CHUNKED` 帧直接以 `EBADMSG` 断开。

## 后果

- **分配尺寸有界**：发送与接收两侧在稳态 60 fps 6K 视频流下不再产生多 MB 级单次临时分配，从根源规避大帧解密触发的页错误风暴；
- **亚毫秒代价可控**：相比整帧 AES-GCM 仅增加 ~0.16 ms/帧（17 块设置开销），远低于 16.6 ms 帧周期；
- **待补实机窗口**：高内存压力下双端 6K 实跑 RSS 曲线与新旧版本实机混连互操作仍登记在 [未完成事项](../plans/open-items.md) 待实机窗口复测。
