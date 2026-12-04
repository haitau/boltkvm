# 外部评审逐条核对与修复（2026-12-04）

## 背景

外部评审将方案拆成 9 条可证伪命题，结论「3 条被推翻、3 条窄条件成立、3 条成立」，并给出 A–E 五档解法（A=守住架构补硬缺口，B=HEVC 低延迟转正，C=通道分离，D=虚拟屏风险对冲，E=WebRTC）。本轮任务：逐条核对评审与代码事实，落地 A 组中成立且可本地验证的项，其余登记 [open-items](../plans/open-items.md) 第 5 节。

**范围裁决**：局域网/Wi-Fi 不在正式支持范围（正式路径=雷雳桥直连）。理由：评审命题 2 的两层矛盾（带宽、单 TCP 音频抖动）核实成立，且 ADR-0003 本就写明 Wi-Fi 不适用；README 的「任意可达的局域网 IP」是文档承诺超出实现。该裁决使 A 组落地即可收敛，B/C/R 系列登记为触发条件明确的独立工作项。

## 逐条核对结论

| # | 命题 | 核对结论 | 处置 |
|---|---|---|---|
| 1 | ProRes 6K60 带宽 1.1–1.4 Gbps、占 2% | **部分成立**。1.1–1.4 Gbps 确为静态桌面测量（ADR-0003 实测表）；满动态 ~2.9 Gbps 是按 Apple 目标码率公式的推断【未经实测】。8 MB/4 帧队列在满动态下约容纳 1.3 帧，但 ProRes 帧独立、丢帧语义正确（代价是丢帧率，不是花屏） | 文档标注测量边界（ADR-0003 注记、README 色彩表）；实测登记 R-1 |
| 2 | 任意局域网 IP 也可用 | **推翻**。README 承诺与 ADR-0003、单 TCP 设计矛盾；音频/剪贴板与视频共链路的抖动推演成立【结构确认，未实测】 | README 收窄为「LAN 不在支持范围」+ 已知限制新条目；通道分离登记 R-3 |
| 3 | 服务端确认停止后才恢复输出 | **推翻**。`waitForMediaPause` 超时 1.5 s 返回 false 后仅再静音 500 ms 即照常恢复（Server.stop / RemoteActionPerformer）；README 主指标写成无条件承诺 | README 改「尽力确认 + 0.5 s 宽限」，与已知限制既有描述对齐；行为保持（长期静音对被控端用户是更差体验） |
| 4 | ProRes 路径适用任意 Apple Silicon | **推翻**。代码只传 Enable hint，不检测硬编；ProRes 引擎仅 M1 Pro/Max/Ultra 及之后 Pro 级芯片 | 服务端 Require 硬编探针 + 明确日志/notice + hint 回退；客户端同法探测硬解；README 环境要求写明芯片条件 |
| 5 | 8 位口令 + PBKDF2 足以支撑安全模型 | **窄条件成立**。固定盐、12 万迭代（<OWASP 60 万）、`randomNonce` 忽略 SecRandom 失败（全零 nonce 会冻结 HKDF 盐与计数器起点）、PBKDF2 失败静默降级单次 SHA-256 均属实 | nonce 与 stretch 改 fail-closed、迭代升 60 万；固定盐的握手传盐需协议改动，登记 R-4；口令格式不变（雷雳桥威胁模型下 40 位 + 60 万迭代足够，LAN 场景引导用 256 位密钥） |
| 6 | 剪贴板文件传输安全且不影响视频 | **部分推翻**。逐 chunk 不校验声明大小（磁盘 DoS）属实；zip symlink 解压后才检查属实；`usleep(500)` 让出为假设属实 | 逐 chunk 配额 + 超额回发 abort；解压前 `unzip -Zv` 拒收（实验见下）；发送让出改按 chunk 实际耗时 1/8 比例 |
| 7 | 指标达标 | **部分推翻**。解码吞吐 54.1–58.0 vs 目标 60 写「达标」确属夸大；B5 报告自证的证据边界（45–60 s 单窗口、日志未入库）属实 | README 表改「未完全达标」并加证据边界说明（中英） |

评审认可项（协议加密设计、输入状态机、零拷贝像素路径、工程诚实度）核对无误，未改动。

## 实验

### ditto symlink 行为（macOS 27.2.1，2026-12-04）

1. `ditto -c -k --sequesterRsrc` 创建含 symlink 的目录归档，`ditto -x -k` 解压：symlink 被还原为**真实链接**（含绝对路径指向解压目录外）——评审担心的能力存在。
2. 手工构造「symlink 条目 + 穿透该 symlink 的普通文件条目」（复刻 ditto 的 central directory 字段 0x0315/0xa1ed4000，及 python zipfile 变体，共 4 种构造）：当前版本 ditto **未发生跟随**——symlink 条目被写成普通文件（内容为链接目标字符串），穿透条目报 `Not a directory` 失败。
3. 结论：write-through 在本机未复现【事实：4 种构造均失败】，但 ditto 会还原真实 symlink 是事实，解压后才检查意味着检测时写盘已经发生——预扫描仍是必要防线，不能依赖「ditto 不跟随」这一未承诺行为。
4. `unzip -Zv` 对每个条目输出 `Unix file attributes (120755 octal): lrwxr-xr-x`，解压前可可靠识别 symlink 条目；对损坏 zip 非零退出。

### VideoToolbox 硬件探针（M5 Pro，macOS 27.2.1）

- `VTCopyVideoEncoderList` 列出 `com.apple.videotoolbox.videoencoder.appleproreshw.422`（hw=true）等；
- `RequireHardwareAcceleratedVideoEncoder` 参数下 6016×3384 ProRes 会话创建成功（status 0）——本机走「硬编确认」分支；
- `VTCopyVideoDecoderList` 在本工具链不可用，客户端改用同构的 Require 探针会话。

## 已落地

| 提交 | 内容 |
|---|---|
| a3466cb | `secureRandomNonce` throwing；PBKDF2 12 万→60 万、失败拒绝；README/EN 迭代数与同版要求 |
| f0d6af6 | 逐 chunk 配额 + 超额 abort 回发；zip symlink 解压前拒收（fail-closed）；发送按耗时让出；README/EN |
| ce5944c | 服务端编码硬编探针 + 回退提示；客户端 ProRes 硬解探针；README/EN 芯片要求 |
| 9df70a3 | `RemoteAction.requestKeyframe = 12`；客户端三处丢帧点限流请求 IDR；SessionPump 加密后发送；README/EN |
| 本批 | README/EN 指标降级、音频「尽力确认」、LAN 收窄、码率测量边界、B5 证据边界；ADR-0003 注记；open-items 第 5 节 |

## 验证

- `swift build -c release` 通过；
- `swift test`：126 项 / 1 skip / 0 failures（新增 8 项：secureRandomNonce 新鲜度、zip symlink 预扫描正/负/损坏三例、逐 chunk 配额两例、IDR 限流策略、未加密静默、requestKeyframe 置位一次性 + rawValue==12）；
- 本机探针：Require 硬编会话 6016×3384 ProRes 创建成功（命令见「实验」节，探针脚本未入库，逐字复现可用 `swift -e` 级别的 VideoToolbox 三行调用）。

**未验证 / 边界**：

- 满动态 ProRes 字节率、HEVC 客户端丢帧花屏时长、1GbE 音频抖动、基础款芯片探针失败路径——均需双端/特定硬件，登记 R-1/R-2/R-5/R-6；
- 服务端回退 notice 在真实会话状态栏的展示未走通（本机 CLI 直跑被 SCStream 挂起，与 2026-10-25 报告同象限的残留进程/显示状态问题）；
- PBKDF2 迭代数变化需两端同版部署后做一次真机认证往返。
