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

## 2. 实验 B：QUIC（T3 去双重加密）vs TCP（T1+T2 AES-GCM）双端对照（【事实】2026-12-09 双端实测）

- **拓扑（反向接线，R-2/R-6 先例）**：被控端角色由 **Pro（M5 Pro）** 承担——采集内置虚拟屏 6016×3384 + ProRes 422 推流；**mini（M4 Pro）** 跑无头客户端。原因【事实】：mini 经 SSH 拉起的裸二进制 TCC 四项全 FAIL（`boltkvm doctor --role server` 实测记录），无法在 SSH 上下文采集；Pro 的 dev 二进制 TCC 全 PASS。
- **内容发生器**：`scripts/agent/fullmotion --display-id <虚拟屏 id>`（R-1 同款满动态源，gitignore 不入库），6K 满动态 ProRes 422 需求 ~590 Mbps（与 R-1 一致）。
- **打满方法（R-6 先例）**：同链路 2 路 `dd if=/dev/zero | ssh 'cat > /dev/null'` 洪泛注入，SIGINT 取 dd 汇总结算注入速率。
- **Control RTT 口径**：客户端 3s `timeSync` 心跳的往返 RTT（`time sync rtt=` 日志行），P50/P95 为会话内全部样本（干净轮 n=9，打满轮 n=15/16）。
- **认证**：一次性 64-hex 测试密钥（--key 会话级传入，不入库）；双端 fingerprint 一致，QUIC TLS 1.3 单层（T3 后不叠加应用层 seal）+ 内层 aes-gcm 能力协商成功；mini 侧 `cryptotest` PASS（T2 代码就位）。
- **原始日志**：服务端 `/tmp/expB/<cell>-server.log`（Pro）、客户端 `/tmp/expB/<cell>-client.log`（mini），未入库；复跑脚本 `scripts/agent/expb-matrix.sh`（gitignore）。

复跑命令（地址占位符化）：

```bash
# 服务端（Pro，反向接线；--transport 二选一，--bind 指向雷雳桥/有线本端地址）
.build/release/boltkvm server --transport quic --codec prores --width 6016 --height 3384 \
  --seconds 57 --bind <雷雳桥地址> --key <一次性测试密钥>
scripts/agent/fullmotion --display-id <虚拟屏 id>   # 服务端创建虚拟屏后定向注入满动态内容

# 客户端（mini，无头）
.build/release/boltkvm client --host <Pro 雷雳桥地址> --transport quic --seconds 45 --key <一次性测试密钥>

# 打满注入（同链路两路并发，35 s 后 SIGINT 取速率）
dd if=/dev/zero bs=1m count=48000 | ssh <对端该链路地址> 'cat > /dev/null'
```

| 链路 | 传输栈 | 视频吞吐（干净稳态） | Control RTT P50/P95（干净，n=9） | Control RTT P50/P95（打满） | 打满注入量 | 打满时视频投递 sent/cap（dropped） | CPU% 服务端/客户端（ps 衰减均值采样，方向性） |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 雷雳桥 | QUIC（TLS 1.3 单层） | 590.8 Mbps @ 59.9 fps | 0.9 / 17.1 ms | **0.4 / 1.3 ms** | ~5.5 Gbps（2.80+2.78） | 2687/2717（26） | 稳态~20–24 / 18–20；1GbE 打满冲 41–45（见下） |
| 雷雳桥 | TCP（writev + AES-GCM） | 590.4 Mbps @ 59.9 fps | 0.5 / 19.2 ms | **0.2 / 0.6 ms** | ~5.5 Gbps（2.75+2.70） | 2683/2698（14） | 稳态~8–19 / 15；打满 ~3–15 |
| 有线 1GbE | QUIC（TLS 1.3 单层） | 590.8 Mbps @ 60.0 fps | 8.8 / 25.3 ms | **10.1 / 11.7 ms** | 781 Mbps（390×2） | 1701/2699（**997**） | 服务端打满 31–45 |
| 有线 1GbE | TCP（writev + AES-GCM） | 590.1 Mbps @ 59.8 fps | 6.8 / 16.4 ms | **37.4 / 46.2 ms** | 587 Mbps（294×2） | 2256/2705（448） | 服务端打满 ~15 |

结论：

- 【事实】干净链路上两栈吞吐完全一致（590.1–590.8 Mbps，需求受限口径），encLat 6.7–8.7 ms，dropped ≤27——传输栈不是稳态吞吐的瓶颈。
- 【事实】**1GbE 真饱和时（洪泛+视频贴线），控制面 P95：QUIC 11.7 ms vs TCP 46.2 ms（≈3.7×）**。TCP 控制帧与 bulk 视频同 socket 队头阻塞（46 ms ≈ 数个 1.2 MB 帧在 1GbE 上的串行化时间），QUIC 多流隔离生效——T8「bulk 打满不拖住 control」的设计意图首次拿到双端实测支撑。
- 【事实】雷雳桥打满（~5.5 Gbps 注入，与 R-6 的桥容量实测一致）后两栈控制面都不饿死（P95 0.6–1.3 ms）：桥容量远大于视频需求，bulk 无需牺牲。
- 【事实】打满时投递策略差异符合设计：QUIC 牺牲 bulk（dropped 997，发送队列帽按帧独立丢弃）保住 control；TCP 少丢帧（448）但 control 队头阻塞。两种取舍无对错，对应不同 SLA 侧重。
- 【推断】QUIC 栈 CPU 高于 TCP（同一链路同一负载下服务端 ~2–3×；1GbE 打满时 QUIC 服务端冲 41–45% vs TCP ~15%，重传/流控 churn 所致）。ps %cpu 为衰减均值、采样 2–3 点，只做方向对比，不作精确结论。
- 【事实】干净轮 control P95（16–25 ms）明显高于打满轮（0.6–1.3 ms）的异常来自握手后解码预热期样本（n=9 的 P95 即次大值），非稳态差异；两栈干净轮之间无显著差异。

---

## 3. 实验 C：6K 原生（6016×3384）Hybrid444 vs ProRes 422 对照（【未经核实 / 用户接管，未执行】）

- **状态（用户裁决 2026-12-09）**：不在场窗口暂不执行，此项移交用户线下自验；无实测数据回填，本节表格维持 PENDING。编码栈收敛据此维持现状（三栈并存），T5 编码栈删减冻结直至另行拍板。
- **阻塞原因**：需双端 6K 虚拟显示实跑真实 IDE 打字、长文档滚动与全屏视频三场景——三个场景都需要真人在主控端操作（2026-12-09 复核：mini 经 SSH 拉起的裸二进制无 TCC，服务端必须在 mini 的 Terminal.app 里人工启动才有 Screen Recording 权限；主控端输入转发走 Pro 现场操作）。
- **待办**：用户在场窗口执行（每场景 60 s × 2 编码栈 × 2 链路，共 12 轮），命令：

```bash
# mini（Terminal.app 手动启动，TCC 来自 Terminal；地址用本端雷雳桥/有线地址）
.build/release/boltkvm server --codec hybrid --width 6016 --height 3384 --seconds 75 --bind <本端地址> --key <一次性测试密钥>
# 或 --codec prores
# Pro（主控端，--input 人工驱动 IDE 打字/长文档滚动/全屏视频三场景）
.build/release/boltkvm client --host <mini 地址> --render --input --seconds 60 --key <一次性测试密钥>
```

| 场景（6016×3384） | 编码栈 | `capture→present` P50 / P95 | 带宽（Mbps） | FPS | 静态文字画质 | 状态 |
| --- | --- | --- | --- | --- | --- | --- |
| IDE 打字 | Hybrid444 | PENDING | PENDING | PENDING | PENDING | 待用户在场实测 |
| IDE 打字 | ProRes 422 | PENDING | PENDING | PENDING | PENDING | 待用户在场实测 |
| 长文档滚动 | Hybrid444 | PENDING | PENDING | PENDING | PENDING | 待用户在场实测 |
| 长文档滚动 | ProRes 422 | PENDING | PENDING | PENDING | PENDING | 待用户在场实测 |
| 全屏视频 | Hybrid444 | PENDING | PENDING | PENDING | PENDING | 待用户在场实测 |
| 全屏视频 | ProRes 422 | PENDING | PENDING | PENDING | PENDING | 待用户在场实测 |

---

## 4. Go / No-Go 架构裁决表（T5 前置门禁）

| 决策项 | 候选项 | 当前裁决 | 备注 |
| --- | --- | --- | --- |
| 加密算法默认协商 | 硬件 `AES-256-GCM`（兼容回退 `ChaChaPoly`） | **GO（已通过实测）** | 4 MiB 帧实测提速 **8.66×**（8.825 ms → 1.019 ms） |
| 传输栈收敛方向（T5 输入） | A. 收敛为纯 QUIC（删 TCP） / B. 收敛为纯 TCP（删 QUIC） / C. 暂保留双栈 | **C. 暂保留双栈（用户拍板 2026-12-09）** | 实验 B 实测（§2）：QUIC 在 1GbE 饱和下控制面 P95 优 3.7×（11.7 vs 46.2 ms）但 CPU 偏高；TCP CPU 轻、承担 macOS<26 兼容回退。后续若收敛，数据支持「QUIC 为主、TCP 兜底」方向，删栈需另行拍板 |
| 编码栈收敛方向（T5 输入） | A. 收敛为 Hybrid444 + HEVC（删 ProRes） / B. 保留 ProRes + HEVC（删 Hybrid444） / C. 暂保留三栈 | **C. 暂保留三栈（用户拍板 2026-12-09：实验 C 移交用户线下自验，不再作为前置）** | 实验 C 无实测数据（§3）；T5 编码栈删减冻结，删减需另行拍板 |

---

## 5. T5/T6 执行记录与部署后修复链（2026-12-09）

- **T5 无争议部分**（提交 `b8a770c`）：删除已退役热切验证链（`parseSwitchTarget`、`afterHandshake` 钩子、headless 赋值块）与 `showDesktop` set 死代码 `setDesktopShown`，净减 50 行（+7/-57）；传输/编码栈按 §4 裁决 C 保持不动。`git grep` 反向验证零残留。
- **T6 SwiftUI 迁移**（提交 `4ed0b21`）：`RoleChooser`/`ServerSettingsController`/`HostListController` 迁 SwiftUI + `NSHostingController` 托管，窗口外壳与对外接口不变，AppMain/ServerAppController 接线零改动；`ClientController`/`Renderer`/`InputCapture` 未触碰。行数 973 → 962（-1.1%），**未达任务书 -35% 门禁**——CLT 工具链无 SwiftUI 宏插件（`@State`/`@Binding` 宏编不过，改用 `ObservableObject` + `@Published` + 手工 `Binding`）抵消了布局行收益，且为保行为等价保留了 Bonjour 对账/指纹规则逻辑原样；门禁口径待用户裁决。验证：debug/release 构建、`./scripts/test.sh`（321 tests 0 failures）、`./Packaging/build-app.sh` 全绿；用户 2026-12-09 日常使用完成冒烟（发现并驱动了下方修复链的三个缺陷）。
- **部署后实测修复链**（T1–T3 随 362 起部署到双端后，用户实机使用暴露并当日修复）：
  - **切 Space 后应用静默退出 → 362 已修**（提交 `9f1003c`）：全屏会话中 ⌃← 切回本机桌面，应用被 AppKit TAL 自动终止（无崩溃报告、无 RunningBoard 强杀记录、被控端收到协作式断开）。修复：启动即禁用 TAL/突然终止，会话期挂 activity assertion。【事实】修复后用户切 Space 未再退出。
  - **光标卡死 → 363 已修**（提交 `dc901c4`）：光标包与 5.7MB 视频大帧共享 TCP，视频背压时光标小包 SO_SNDTIMEO 误伤超时，旧逻辑一次失败即永久停摆跟踪器（被控端日志多次 `cursor: send failed; tracker stopped`；`showsCursor=false` 下光标全靠 T7 通道）。修复：丢包零语义损失，限频 500ms 重发当前形态。
  - **巨型箭头 → 364 已修**（提交 `8d6bd6f`）：被控端探针实测光标位图与 image.size 比例达 **10:1**（28×40pt 箭头返回 280×400px），两端旧 scale 上限 4 把 ratio 钳成 4 → 客户端按 70×100pt 渲染。修复：scale 由位图自身 px/pt 比例自描述、上限只防 UInt8 溢出（255）。12-08 的 1...4 钳制（displayScale 替代方案）被 ratio=10 证伪。
  - 【事实】用户 2026-12-09 19:17 确认：364 上日常使用未再复现上述问题。此前观察到的 sent 冻结卡顿在本次验证窗口未复现（是否覆盖高负载工况未定，停摆探测器继续在岗，根因待实机数据）。
- **卡顿根因定位与修复受阻**（2026-12-10，探测器现场采样）：
  - 【事实】停摆瞬间对主控端 `sample` 3s：泵线程 **98.7% 时间在 `SessionCipher.open`（CryptoKit AES-GCM）内部的 `Data.append → memmove` 搬运，真解密（corecrypto）仅 0.1%**；冻结瞬间客户端 RSS 2.4–3.8GB，系统 swap 14GB。大帧（5.7MB）× 内存压力 → 页错误风暴 → 客户端收水速率跌至 ~0.3fps → 服务端 sent 冻结 → 8MB 发送帽整帧丢弃 → 卡顿；客户端 10s 读超时 → 自动重连（恢复）。
  - 【事实】修复尝试受阻于工具链：CommonCrypto/corecrypto 一次性 GCM 直写复用缓冲的路线无法编译运行——CLT SDK 不随附 `CommonCryptorGCM.h` 与 corecrypto 头文件；oneshot 符号运行期恒返 `kCCDecodeError`（连加密也一样）；通用 `CCCryptorCreateWithMode` 对 GCM 返回 `kCCUnimplemented`。相关未验证改动已回滚，恢复 0.20.0 绿树。
- **缓解落地：每主机传输选择——QUIC 会话产品化**（提交 `89a2e27`，双端 370）：
  - 【事实】QUIC 会话的视频帧不经 SessionCipher（T3 单层加密，由 Network.framework 解密），卡顿病理不适用；实验 B 实测其控制面隔离优 3.7×。T3 当时留口「压测通过后落设置面板」——实验 B 数据即为该压测，本次落地。
  - SavedHost 增加可选 `transport` 字段（"tcp"/"quic"/"auto"，nil = 旧行为零迁移）；主机编辑器加传输 Picker；连接链路优先级：每主机设置 > env > tcp。本地化中英补齐。
- **QUIC 设置静默丢失修复**（提交 `da01068`，双端 371）：用户实测编辑器选 QUIC 保存后重开仍为 TCP——`SavedHost` 手写 `encode(to:)` 漏掉新字段（init(from:) 与 CodingKeys 都更新了，唯独编码器没跟上），persist 时静默丢弃，`hosts.json` 实查无 transport 键证实。补编码器 + 往返测试钉住。教训入库：Codable 新字段必须同时过 CodingKeys、init(from:)、encode(to:) 三处。
- 缓解选项登记修正：方案 c（装 Xcode 解锁 C 级 GCM）经核实**不可行**——Xcode 已在 /Applications（test.sh 的 XCTest 即来自它），但其 SDK 与 CLT 同样不随附 GCM 头文件，oneshot 运行期恒返 kCCDecodeError，corecrypto 符号不经过任何 tbd 导出（无法链接）。剩余路径：QUIC（已落地）与 HEVC/降规格（编码侧）。
  - 缓解选项：(a) 被控端改 `--codec hevc` 或降分辨率/标准色（帧缩小 30×，不触发病理，立即缓解）；(b) 会话走 QUIC（T3 后视频帧不经会话密码，且实验 B 显示其控制面隔离更优；主控端设 `BOLTKVM_CLIENT_TRANSPORT=quic`）；(c) 安装完整 Xcode（SDK 带头文件后落地零拷贝路径）。(a)/(b) 无需改码；选定后执行。
