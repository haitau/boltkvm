# BoltKVM 性能优化与代码瘦身实测门禁报告（T4）

- **日期**：2026-12-08
- **基线提交**：`c8f2c0c`（`main`）
- **实测提交**：`e15bf84`（含 T1 `030bebe`、T2 `7d16367`、T3 `e15bf84`）
- **本机硬件**：Apple M5 Pro，18 CPUs，64 GB RAM，macOS 27.2.1 (26B131)（Command Line Tools 环境）

---

## 1. 实验 A：T1 / T2 热路径零拷贝与硬件 AES-GCM 实测

### 1.1 4 MB 帧加解密吞吐对比（【事实】本机实测）

复跑命令：

```bash
swift build -c release --product boltkvm
.build/release/boltkvm selftest
.build/release/boltkvm cryptotest
```

原始输出（`e15bf84` release 构建，30 轮 4 MiB 帧循环均值）：

```text
bench 4MB [chacha20-poly1305]: seal=4.122ms (1.02 GB/s) open=4.703ms (0.89 GB/s)
bench 4MB [aes-gcm]: seal=0.499ms (8.41 GB/s) open=0.520ms (8.06 GB/s)
cryptotest PASS (2000 frames, 6 tamper cases, 4MB bench)
```

| 指标（4 MiB 单帧） | ChaCha20-Poly1305（旧默认） | AES-256-GCM（T2 新协商） | 实测变化 |
| --- | ---: | ---: | ---: |
| `seal` 耗时 / 吞吐 | 4.122 ms（1.02 GB/s） | 0.499 ms（8.41 GB/s） | **8.26× 提速**（-3.623 ms） |
| `open` 耗时 / 吞吐 | 4.703 ms（0.89 GB/s） | 0.520 ms（8.06 GB/s） | **9.04× 提速**（-4.183 ms） |
| 单帧加解密合计 | 8.825 ms | 1.019 ms | **8.66× 提速**（-7.806 ms） |

- **结论（【事实】）**：在 Apple M5 Pro 上，硬件加速 `AES.GCM` 相对 `ChaChaPoly` 将 4 MiB 帧（6K ProRes 422 典型帧量级）的端到端加解密耗时从 `8.83 ms` 压至 `1.02 ms`，达到 T2 验收门禁（显著优于 ChaChaPoly），保持双向协商启用，老端无 `FLAG_SUPPORTS_AES_GCM` 时自动回退 `ChaChaPoly`。

### 1.2 6K ProRes 60s 稳态 `render.win` / 堆分配对照（【未经核实 / PENDING】）

- **阻塞原因**：当前执行沙箱无 Screen Recording / Accessibility 权限（`boltkvm doctor` 报 `FAIL`），无法在本沙箱内启动真实虚拟显示采集与渲染。
- **双端/本机终端复跑命令**：

```bash
# 被控端
.build/release/boltkvm server --codec prores --transport tcp --seconds 75

# 主控端
.build/release/boltkvm client --host <雷雳桥地址> --render --seconds 60
```

| 指标 | 基线（`c8f2c0c`） | 优化后（`e15bf84`） | 状态 |
| --- | --- | --- | --- |
| 6K ProRes `capture→present` P50 / P95 | 31.0 ms / 33.2 ms（历史报告 `2026-10-23-b5-latency.md`） | PENDING | 待实测 |
| `decodeLatency` P95 / FPS | 25.4–27.0 ms / 54.1–58.0 fps | PENDING | 待实测 |
| 单端 CPU% / 内存分配速率 | PENDING | PENDING | 待实测 |

---

## 2. 实验 B：QUIC（T3 去双重加密）vs TCP（T1+T2 AES-GCM）双端对照（【未经核实 / PENDING】）

- **阻塞原因**：当前沙箱禁止网络/SSH 访问对端 Mac，需在真实双端雷雳桥与有线 1GbE 链路执行。
- **双端复跑命令**：

```bash
# 1) QUIC（T3 已移除 TLS 1.3 上层重复 ChaChaPoly 加密）
# 被控端：
.build/release/boltkvm server --transport quic --codec prores --seconds 75
# 主控端：
.build/release/boltkvm client --host <雷雳桥地址> --transport quic --render --seconds 60

# 2) TCP（T1 writev 零拷贝 + T2 AES-GCM）
# 被控端：
.build/release/boltkvm server --transport tcp --codec prores --seconds 75
# 主控端：
.build/release/boltkvm client --host <雷雳桥地址> --transport tcp --render --seconds 60
```

| 场景 | 传输栈 | 吞吐（Mbps） | Bulk 打满 Control P95（ms） | 双端 CPU% | 状态 |
| --- | --- | --- | --- | --- | --- |
| 雷雳桥 | QUIC（TLS 1.3 单层） | PENDING | PENDING | PENDING | 待实测 |
| 雷雳桥 | TCP（writev + AES-GCM） | PENDING | PENDING | PENDING | 待实测 |
| 有线 1GbE | QUIC（TLS 1.3 单层） | PENDING | PENDING | PENDING | 待实测 |
| 有线 1GbE | TCP（writev + AES-GCM） | PENDING | PENDING | PENDING | 待实测 |

---

## 3. 实验 C：6K 原生（6016×3384）Hybrid444 vs ProRes 422 对照（【未经核实 / PENDING】）

- **阻塞原因**：需双端 6K 虚拟显示实跑真实 IDE 打字、长文档滚动与全屏视频三场景。
- **双端复跑命令**：

```bash
# Hybrid444：
.build/release/boltkvm server --codec hybrid --width 6016 --height 3384 --seconds 75
.build/release/boltkvm client --host <雷雳桥地址> --render --input --seconds 60

# ProRes 422：
.build/release/boltkvm server --codec prores --width 6016 --height 3384 --seconds 75
.build/release/boltkvm client --host <雷雳桥地址> --render --input --seconds 60
```

| 场景（6016×3384） | 编码栈 | `capture→present` P50 / P95 | 带宽（Mbps） | FPS | 静态文字画质 | 状态 |
| --- | --- | --- | --- | --- | --- | --- |
| IDE 打字 | Hybrid444 | PENDING | PENDING | PENDING | PENDING | 待实测 |
| IDE 打字 | ProRes 422 | PENDING | PENDING | PENDING | PENDING | 待实测 |
| 长文档滚动 | Hybrid444 | PENDING | PENDING | PENDING | PENDING | 待实测 |
| 长文档滚动 | ProRes 422 | PENDING | PENDING | PENDING | PENDING | 待实测 |
| 全屏视频 | Hybrid444 | PENDING | PENDING | PENDING | PENDING | 待实测 |
| 全屏视频 | ProRes 422 | PENDING | PENDING | PENDING | PENDING | 待实测 |

---

## 4. Go / No-Go 架构裁决表（T5 前置门禁）

| 决策项 | 候选项 | 当前裁决 | 备注 |
| --- | --- | --- | --- |
| 加密算法默认协商 | 硬件 `AES-256-GCM`（兼容回退 `ChaChaPoly`） | **GO（已通过实测）** | 4 MiB 帧实测提速 **8.66×**（8.825 ms → 1.019 ms） |
| 传输栈收敛方向（T5 输入） | A. 收敛为纯 QUIC（删 TCP） / B. 收敛为纯 TCP（删 QUIC） / C. 暂保留双栈 | **PENDING（待实验 B 双端实测或人工拍板）** | T5 在此裁决确定前不得删除任何传输栈 |
| 编码栈收敛方向（T5 输入） | A. 收敛为 Hybrid444 + HEVC（删 ProRes） / B. 保留 ProRes + HEVC（删 Hybrid444） / C. 暂保留三栈 | **PENDING（待实验 C 双端实测或人工拍板）** | T5 在此裁决确定前不得删除任何编码栈 |
