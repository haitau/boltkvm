# 架构决策记录（ADR）

一次决策一篇，状态写在每篇开头（已接受 / 提议中 / 已取代）。

| 编号 | 决策 | 状态 |
|---|---|---|
| [0001](0001-thin-self-built-layer.md) | 自研薄层，不采用 WebRTC/商业远控 | 已接受 |
| [0002](0002-pixel-path-deferred.md) | 像素等价路径：α′（4K 缩放）与 β（2× 背板原画），M1 落 α′，应用化阶段 β 为默认 | 已接受（2026-10-22 更新） |
| [0003](0003-prores-422-primary.md) | 默认 ProRes 422，HEVC 作为可选回退 | 已接受（2026-12-18 被 ADR-0007 部分取代，保留为显式选项与回退路径） |
| [0004](0004-psk-over-pairing-code.md) | 用预共享口令而非配对码 | 已接受 |
| [0005](0005-quic-four-stream-transport.md) | 可选 QUIC 四流传输（macOS 26+，TLS 1.3 单层加密，与 TCP 双栈并存） | 已接受 |
| [0006](0006-chunked-aead-and-buffer-pool.md) | 硬件 AES-256-GCM 协商与 T12 256 KiB 分片 AEAD + 池化接收缓冲 | 已接受 |
| [0007](0007-auto-hybrid-prores-default.md) | 默认编码切换为 auto-hybrid-prores（双机长验数据支持） | 已接受（2026-12-18） |

新增 ADR 请沿用 `NNNN-短横线主题.md`，并在上表登记。
