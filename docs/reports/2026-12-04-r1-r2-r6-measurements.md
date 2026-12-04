# R-1/R-2/R-6 双端实测与 0.16.0 部署（2026-12-04）

## 背景与执行

外部评审登记的 R-1/R-2/R-5/R-6 四项双端实测原计划当晚执行；因被控端（mini，M4 Pro）与主控端（Pro，M5 Pro）当晚将不在同一网络环境，提前到当日 14:08–15:05 同环境窗口完成。0.16.0 (300) 已本地部署两端（用户裁决：不推 tag，tag 推送另行确认）。

拓扑与链路：mini ⇄ Pro 雷雳桥直连（传输实测路径）；两机另接同一有线 LAN，mini 网口协商 1000baseT（1GbE 实锤，`networksetup -getMedia`）。测量用服务端代码均为 0.16.0（含硬编探针与 IDR 请求链路）；测量插桩：`audio.win` 到达间隔统计、`BOLTKVM_CLIENT_DROP_EVERY_N` 注入钩子、`keyframe arrived X ms after request` 日志（提交 8e7695e / ae5805f）。

测试内容发生器：`scripts/agent/fullmotion`（满动态全屏动画，gitignore 不入库；R-2 起支持 `--display-id` 定向虚拟屏）。R-2/R-6 拓扑为反向接线：Pro 跑 CLI 服务端（dev 二进制在本机有 TCC；mini 上 `/tmp` 裸二进制没有），采集 Pro 的**内置虚拟屏**（空桌面/动画，不碰真实桌面），mini 跑无头客户端。

## R-1 满动态字节率（雷雳桥，ProRes 422，6016×3384 广色域 P3 10-bit）

命令：客户端 `boltkvm client --host <雷雳桥地址> --seconds 180 --render`，静态窗口与满动态窗口各一轮；服务端侧读 `stats` 行，客户端读 `loop.win` 的 `kbFrame`/`mbps`。

| 窗口 | SCK 投递 | 每帧大小 | 吞吐 | 服务端 dropped |
|---|---|---|---|---|
| 静态桌面（空闲） | 20.2 fps | **~4.8 MB**（kbFrame=4788） | ~748 Mbps | 部署以来累计 75 |
| 满动态（全屏动画） | 56 fps | ~1.2 MB（kbFrame=1203） | ~590 Mbps | 该窗口 +6 |

结论：

- 【事实】ProRes 全 I 帧码流的帧大小由**空间复杂度**主导而非运动量：静态高细节桌面 4.8 MB/帧 ≫ 动画大色块 1.2 MB/帧。评审「运动 → 2.9 Gbps」的方向性推断对纯动画内容不成立。
- 【推断】静态高细节桌面若按 60 fps 投递折算 ≈ 748/20×60 ≈ **2.2 Gbps**，与评审按 Apple 目标码率公式的 ~2.9 Gbps 估算同量级。「1GbE/Wi-Fi 容量不足」结论不变（需求超容量 2 倍以上）。
- 【事实】8 MB 发送字节帽在 4.8 MB/帧时仅容 1 帧排队（4 帧 = 19 MB），突发即丢帧；ProRes 帧独立，丢帧语义正确。
- 本轮测量走广色域模式（被控端当前主机配置，10-bit 4:2:2），帧大于 ADR-0003 的 8-bit 基线；ADR 注记已说明。

## R-2 HEVC 客户端丢帧 → IDR 恢复延迟

命令：Pro `boltkvm server --virtual-display builtin --virtual-display-size 3008x1692 --bind <雷雳桥地址> --codec hevc --key <临时口令>`；mini `BOLTKVM_CLIENT_DROP_EVERY_N=30 boltkvm-cli client --seconds 150`。首轮虚拟屏无内容仅 86 帧（0.6 fps），补满动态内容后重跑。

- 恢复延迟（客户端丢帧 → 服务端强制关键帧 → 客户端收到）：**n=293，p50=30 ms，p95=33 ms，max=49 ms**【事实】。
- 对照：旧实现下客户端丢 P 帧后花屏持续到下一个 IDR，MaxKeyFrameInterval=60 即 ~1 s【推断，旧代码行为推演】。修复把该窗口压缩约 20–30 倍。
- 【事实，重要新数据点】M5 Pro 上 6K HEVC 硬编 **58.8 fps / 61.4 Mbps / encLat 20.6 ms**（服务端 stats；ADR-0002 当年 M1 上 6K HEVC 仅 23 fps）。HEVC 低延迟管线转正（B 方案）的性能前提在当代芯片上已显著改善。
- 服务端 296 次响应 `keyframe requested by client`，会话 sent=8790/8793、dropped=2。

## R-6 音频抖动（单 TCP，48 kHz int24 2.30 Mbps，gap = 音频包到达间隔）

命令：两端各自 `--bind <雷雳桥或 LAN 地址> --codec hevc --audio`，无头客户端 `--audio`；拥塞注入为双路 `dd | ssh <LAN IP> 'cat > /dev/null'`（合计 ~12 GiB）。注入有效性以 dd 计时为准：8 GiB/72.9 s + 4 GiB/110.4 s ≈ **合计 ~1.2 Gbps 持续 ~110 s，1GbE 线速饱和**【事实】。

| 场景 | 窗口数 | gap p50 | gap p95 | gap max |
|---|---|---|---|---|
| 雷雳桥干净基线 | 4 | 21.3 ms | 21.7 ms | ≤42.6 ms |
| LAN(1GbE) 干净基线 | 2+2 窗（两轮复测） | 21.3 ms | 21.6–21.8 ms | ≤42.7 ms |
| **LAN(1GbE) 满载拥塞** | 3（贯穿注入期） | 21.3 ms | 21.8 ms | ≤42.6 ms |

结论：

- 【事实】1GbE 线速饱和 ~110 s 期间，音频包到达间隔 p95 与干净基线**无差异**（21.8 ms vs 21.6–21.8 ms）。TCP 按流公平共享下，HEVC（61 Mbps）+ 音频（2.3 Mbps）的轻流量不受重流挤压。
- 【事实 ⇒ 修正评审推断】评审命题 2 的「同一 TCP 上 3 MB 视频帧排在前面、音频必然抖动」在 HEVC 低码率路径上不成立。ProRes 路径不可用 LAN 的真实原因是**容量**（静态高细节 @60fps ≈ 2.2 Gbps > 1 GbE），不是调度；容量不足时不是「抖动」而是直接不可用。
- 【事实】雷雳桥意外洪泛实测合计 ~5 Gbps（两路 8 GiB/16 s + 4 GiB/25 s 同时跑通），桥容量余量充分。
- 边界：部分窗口 rms=-120 dBFS——常驻测试音循环中断，但 SCK 在系统无声时仍持续产包（n≈3000/窗稳定），间隔度量不受内容影响；「单 TCP 大剪贴板文件挤压视频」未单独立项复测，机理与本次相同（流公平共享），保留为 R-3 议题。

## PBKDF2 升级后真机认证往返

- 部署对（256 位静态密钥路径，不经拉伸）：两端指纹 `67AA 1E18 F2DD E3EF` 一致，认证 + X25519 前向保密成功【事实】。
- 口令拉伸路径（临时 8 位口令，两端各自 PBKDF2-SHA256 60 万次迭代）：两端指纹 `F8FF 47D7 1FD2 80D5` 一致，认证成功【事实】。
- 单次拉伸成本未单独计时；`KeygenTests`/`ProtocolTests` 套件（含 6 次以上 stretch 调用）总时长 0.4 s，不构成交互卡顿。

## 部署

- mini：`deploy-app.sh` → 0.16.0 (300)，签名身份未变、TCC 保留；日志出现 `encoder: hardware ProRes 422 encoder confirmed`（新探针在真机命中硬件分支）；测后恢复应用模式服务正常监听。
- Pro：`install-app.sh` → 0.16.0 (300)，`BoltKVM Local` 签名，TCC 保留。
- 部署后冒烟：CLI 客户端 10 s 会话 auth ok、解码 270 帧 0 失败。

## 边界与事故记录

- R-5（基础款芯片探针失败路径）：无对应硬件，**blocked**，维持登记。
- 满动态内容发生器在修正 `--display-id` 前曾两次全屏跑在**用户主显示器**上（约 160 s×2，黑色背景动画覆盖，无交互影响，自动退出）；已修正为定向虚拟屏并在后续运行验证未再发生。
- TB 桥洪泛对照轮因脚本链式优先级错误连续三次未成功注入；不再重试——LAN 满载（决定性场景）已完成，TB 侧有干净基线 + 意外洪泛实测容量，结论不受影响。
- 静态基线的 20 fps 投递为空闲桌面损伤驱动所致，非 60 fps 目标失守；满动态窗口 SCK 投递 56 fps、客户端解码 53.9 fps、GUI SLO 3/3 达标（capture→present p95 27.6 ms<50 ms）。
- 原始日志未入库；复跑命令见上文各节（地址以「雷雳桥 / LAN」指代）。
