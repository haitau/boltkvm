# 验证报告

存放可复现的验证结果：命令、原始输出、结论、失败项与下一步。

- 不包含原始 agent 对话、内部决策语气、机器地址或密钥；
- 结论区分【事实】【推断】【未经核实】；
- 报告文件名使用 `YYYY-MM-DD-主题.md`；
- 新增报告必须写清可复跑命令与原始输出；**2026-10-26 之前的历史报告**在本次文档审计中补了「证据分级」一节，原始日志多数未入库，复跑只能按文中命令重做，不能当作逐字原始记录。

## 索引

| 日期 | 报告 | 主题 | 结论 |
|---|---|---|---|
| 2026-10-21 | [m0-display](2026-10-21-m0-display.md) | 虚拟显示与雷雳链路基线 | 显示层通过；M0 整体未关闭（物理拔线/听音/延迟基准仍开放） |
| 2026-10-21 | [m1-encoder-probe](2026-10-21-m1-encoder-probe.md) | 6K/4K 编码可行性探针 | 6K HEVC 不满足 60 fps；M1 选 α′（ProRes） |
| 2026-10-21 | [m1-pipeline](2026-10-21-m1-pipeline.md) | 采集→编码→传输→解码→上屏 | SSIM 0.984，60 fps 链路成立 |
| 2026-10-21 | [m2-input](2026-10-21-m2-input.md) | 键鼠输入链路 | 快捷键、修饰键、滚动相位通过；Unicode 文本注入未实现 |
| 2026-10-21 | [m3-stability](2026-10-21-m3-stability.md) | 稳定性与恢复 | 重连、整机重启恢复通过 |
| 2026-10-22 | [app-conversion](2026-10-22-app-conversion.md) | 应用化（阶段 1–6） | 单应用双角色、内建虚拟屏、打包签名通过 |
| 2026-10-22 | [audio-option](2026-10-22-audio-option.md) | 可选音频转发 | 默认零字节；开启后 48 kHz PCM 正常到达 |
| 2026-10-22 | [m3-soak-8h](2026-10-22-m3-soak-8h.md) | 8 小时长稳 | 0 断连、0 解码失败；个别窗口 P95 超 50 ms |
| 2026-10-22 | [night-run](2026-10-22-night-run.md) | 夜间输入连续性（8h） | tap 失效 0、0 断连（CLI 客户端） |
| 2026-10-22 | [present-sync-fix](2026-10-22-present-sync-fix.md) | 呈现同步（`displaySyncEnabled`） | 48.8 → 59.5 fps |
| 2026-10-22 | [transport-encryption](2026-10-22-transport-encryption.md) | PSK/HMAC/X25519/ChaCha20-Poly1305 | 全部通过 |
| 2026-10-23 | [audio-and-gui-stability](2026-10-23-audio-and-gui-stability.md) | 音频 + GUI 12/13 分钟 | 1.54 Mbps，GUI P95 45–46 ms |
| 2026-10-23 | [b5-latency](2026-10-23-b5-latency.md) | B5 帧率与延迟 | 解码 P95 25.4–27.0 ms；GUI 33.2 ms；解码 54.1–58.0 fps |
| 2026-10-25 | [headless-resolution-loop](2026-10-25-headless-resolution-loop.md) | 无雷雳网桥时虚拟屏分辨率来回跳 | 已修：无桥保持虚拟屏并重试绑定 |
| 2026-10-26 | [client-reconnect-resolution](2026-10-26-client-reconnect-resolution.md) | 改分辨率后主控端像死机 | 已修：自动重连 + 状态栏重连次数 |
| 2026-10-26 | [dock-icon-double-click](2026-10-26-dock-icon-double-click.md) | server 双 Dock 图标 / 双击不转发 | 已修；远端窗口 zoom 待实机复核 |
| 2026-10-26 | [input-event-mask](2026-10-26-input-event-mask.md) | CI 报 Swift 6.1.2 类型检查超时 | 已修：列表 + `reduce`，掩码 `0x0E401CFE` |
| 2026-10-26 | [audio-no-output-device](2026-10-26-audio-no-output-device.md) | 无音频输出设备时 `--audio` 崩溃 | 已修：`@try/@catch` + 静音降级，CI 跳过音频回归 |
| 2026-10-26 | [audio-route-and-fullscreen-chrome](2026-10-26-audio-route-and-fullscreen-chrome.md) | 蓝牙耳机重连后无声 / 全屏工具栏压变形与点击穿透 | 已修：输出图重建 + 全屏画面整体下移 + 三层输入防护（v0.12.1）；物理蓝牙重连待复核 |
| 2026-10-26 | [v0.12-release](2026-10-26-v0.12-release.md) | v0.12 发布与产物校验 | 已发布；zip 1,048,851 字节、SHA-256 校验通过；校验和路径前缀已修 |
| 2026-10-26 | [v0.12.1-release](2026-10-26-v0.12.1-release.md) | v0.12.1 发布与工具栏点击穿透回归修复 | 已发布；zip 1,049,649 字节、SHA-256 校验通过；三层输入防护 + 80 项测试 |
| 2026-10-27 | [nightly-open-items](2026-10-27-nightly-open-items.md) | 夜间处理 A-1 音频隔离 / A-2 路由暂停 / A-3 剪切板 / A-4 全屏白线 | A-1/A-2/A-3 完成并通过 10 分钟冒烟；A-4 代码完成，2026-10-28 由用户实机确认；A-5 见 4.2 |
| 2026-10-28 | [permissions-and-tcc](2026-10-28-permissions-and-tcc.md) | 双权限入口与 TCC 重授权 | 两个入口与重置项已落地；mini 辅助功能待授权 |
| 2026-10-28 | [fullscreen-toolbar-first-reveal](2026-10-28-fullscreen-toolbar-first-reveal.md) | 全屏工具栏首次弹出无按钮 | 已修：改回原生标准工具栏项 + 首次显隐预热；放弃视觉不符的浮层 |
| 2026-10-28 | [audio-local-mute](2026-10-28-audio-local-mute.md) | mini 本地被莫名静音 | 历史记录；最终语义见 audio-route-mute：选中静音本地输出、不暂停源，关闭窗口/换设备才暂停 |
| 2026-10-28 | [audio-pause-only-when-selected](2026-10-28-audio-pause-only-when-selected.md) | 仅主控端选音频时才影响被控端播放 | 根因定位与语义收敛（后续修正见 audio-route-mute 与 v0.13 记录） |
| 2026-10-28 | [audio-route-mute](2026-10-28-audio-route-mute.md) | 音频选中静音、换设备停两端 | 代码/无音频单测通过，实机听感待验证 |
| 2026-10-28 | [code-audit-fixes](2026-10-28-code-audit-fixes.md) | 全量代码审计：认证前分配、明文降级、按键释放、44.1 kHz 转换、录制语义 | 10 项已修复；105 项测试通过（1 skip）；authOk flags/共享 marker/unmute 边界保留 |
| 2026-10-28 | [音频转换器复用回归](2026-10-28-audio-converter-reuse.md) | 0.13 (243) 每会话只剩首个音频包，Pro 无声；改为 `.noDataNow` 后 record-only 恢复 2.3 Mbps | 105 项测试通过（1 skip）；245 双端部署；用户复测音频无异常，随 v0.13 发布 |
| 2026-10-28 | [v0.13-release](2026-10-28-v0.13-release.md) | v0.13 发布：24-bit/48 kHz 协商、音频状态机、认证/生命周期修复 | 已发布；105 项测试通过（1 skip）；0.13 (245) 用户复测音频无异常；tag 已推送 |
| 2026-11-02 | [fullscreen-toolbar-stuck](2026-11-02-fullscreen-toolbar-stuck.md) | 全屏"菜单不自动隐藏"：全屏工具栏子窗口滞留 | 定案回退 245 原样；自绘条与零动态方案被否；27.2.1 下该前提失效见 11-18 |
| 2026-11-02 | [mini-input-injection-tcc](2026-11-02-mini-input-injection-tcc.md) | 全屏下远程点击/按键全部失效 | 已修：mini 重置辅助功能授权并重启进程 |
| 2026-11-13 | [clipboard-echo-and-hang](2026-11-13-clipboard-echo-and-hang.md) | 剪贴板对端回声与 stop 阻塞 | 已修：回声标记禁止回发、stop 改非阻塞（0.13.1/0.13.2） |
| 2026-11-15 | [lock-on-disconnect](2026-11-15-lock-on-disconnect.md) | 结束远程会话时被控端自动锁屏 | 已实现并通过双端 E2E 实测 |
| 2026-11-18 | [fullscreen-toolbar-macos272](2026-11-18-fullscreen-toolbar-macos272.md) | 27.2.1 全屏菜单栏卡死与 orderOut 方案证伪 | 根因系统级 wedge；`killall Dock` 解除；Feedback FB25636635 已提交 |
| 2026-11-29 | [fullscreen-menubar-wedge](2026-11-29-fullscreen-menubar-wedge.md) | 同族复发：killall Dock 失效，注销解除，UU 远程排除 | 运维梯子升级为 killall Dock → 注销；UU 四条证据排除；产品代码 0 改动 |
| 2026-12-02 | [space-switch-forwarding](2026-12-02-space-switch-forwarding.md) | ⌃⌥←/→ 切桌面、⌃⌥↑/↓ 调度中心/应用窗口、⇧⌘Space 聚焦搜索 | SecondaryFn 补位 + 语义命令通道 + 快捷键面板落地（v0.15.0），实测通过 |
| 2026-12-04 | [review-fixes](2026-12-04-review-fixes.md) | 外部评审 9 命题逐条核对与 A 组修复 | 6 项落地（安全 fail-closed、剪贴板配额/预扫描、硬编探测、客户端 IDR、文档降级）；ditto symlink 实验与 R-1~R-6 登记 |
| 2026-12-04 | [r1-r2-r6-measurements](2026-12-04-r1-r2-r6-measurements.md) | R-1/R-2/R-6 双端实测与 0.16.0 部署 | IDR 恢复 p50=30ms（旧 ~1s）；高细节桌面 @60fps ≈2.2Gbps；1GbE 满载下音频 gap 无变化；HEVC 6K 硬编 58.8fps；0.16.0 双端部署 |
| 2026-12-04 | [r4-handshake-salt](2026-12-04-r4-handshake-salt.md) | R-4 每部署随机盐随握手下发（v0.17.0） | 真机四组合兼容矩阵 + 错口令拒绝全部通过；静态密钥路径不受影响；0.17.0 双端部署 |
| 2026-12-06 | [wired-lan-fallback](2026-12-06-wired-lan-fallback.md) | 雷雳降级为有线（同一网段）兼容（v0.18.0） | auto 绑定回退有线以太网落地；实测 Wi-Fi 的 ifi_type 报 IFT_ETHER 的坑（改用 SIOCGIFMEDIA 媒体类）；151 单测 + 本机回归/loopback E2E 通过；0.18.0 双端部署、桥路径回归、有线网段传输/认证 E2E 通过；帧级有线流受 GUI 授权模型约束未取得（如实登记）；顺带修复 `--seconds` 不生效 |
| 2026-12-07 | [m3-spikes](2026-12-07-m3-spikes.md) | M3 QUIC 与脏矩形 Spike 实测（回环） | QUIC 机制层 Go：回环 9.95–10.57 Gbps，Bulk 打满下 Control P95 1.34–1.46 ms、Video 零迟发；脏矩形调整阈值后 Go：建议 15–20% + 迟滞（35% 初设偏高，typing 场景半数帧抖动）；macOS 27 帧附件 key 变更与 dirtyRects 像素空间两事实登记；雷雳桥/1GbE 双端复跑 pending |
| 2026-12-07 | [vd-modeswitch-panic](2026-12-07-vd-modeswitch-panic.md) | T5 虚拟屏模式切换压测事故：WindowServer wedge ×2 → 内核 panic | 压测式原生热切在 27.2.1 判 NO-GO（18:38–18:39 WindowServer watchdog spin ×2，18:40 panic 整机重启）；T5 设计改向：销毁重建为默认路径，热切 API 保留但 `BOLTKVM_VD_HOT_SWITCH=1` 才可达；单次热切安全性与会话内 reconfigureCapture 均未验证，人工复验流程见报告 |
| 2026-12-08 | [perf-slimming-gate](2026-12-08-perf-slimming-gate.md) | T4 性能门禁：实验 A 本机基准 + 实验 B 双端实测 + T5/T6 执行记录 | T1–T3 本机 4MiB 帧加解密 8.66×；实验 B：干净稳态两栈一致，1GbE 真饱和控制面 P95 QUIC 11.7ms vs TCP 46.2ms；T5/T6 部署后修复链（TAL 退出、光标卡死、巨型箭头、列表单击选中）与已知开放项 |
| 2026-12-10 | [v0.20.0-release](2026-12-10-v0.20.0-release.md) | v0.20.0 发布记录 | T1–T3 性能栈 + T5/T6 + 实机缺陷修复链；双端部署；已知开放项：卡顿（sent 冻结）根因未定、实验 C 移交用户、T6 行数门禁缺口 |
| 2026-12-10 | [v0.20.1-release](2026-12-10-v0.20.1-release.md) | v0.20.1 发布记录（卡顿修复版） | 根因修复：物理内存 15.9 GB → 410.9 MB、活堆降 685×；QUIC 会话产品化（每主机传输选择）；建连超时覆盖四流建流 + dial 重试可中断（评审 P2）；已知开放项：runner 回环 QUIC 抖动、长跑窗口 |
| 2026-12-10 | [chunked-aead](2026-12-10-chunked-aead.md) | 分片 AEAD（T12）：消除解密整帧分配的页错误风暴 | 大帧 256 KiB 分片密封 + 主控端池化接收缓冲；协商位缺席即旧线格式逐字节不变；cryptotest/XCTest 共 12 个拒绝用例全过；双端实跑与新旧混连未验证 |
| 2026-12-10 | [v0.20.2-release](2026-12-10-v0.20.2-release.md) | v0.20.2 发布记录（内存病理收尾 + 大文件拆分） | T12 分片 AEAD + 池化接收缓冲（旧端混连回退整帧）；五大文件 18 提交纯搬移拆分（三路审计验证零行为改动）；审计整改：错误路径回池、池策略加固、socketpair 三场景 E2E；344 tests 全绿；双端同升激活分片 |
| 2026-12-11 | [clipboard-promise-overflow](2026-12-11-clipboard-promise-overflow.md) | 大条目剪贴板粘贴必失败 | 已修（`273e609`）：Offer 声明 bundle 编码字节数；双端 620/630 KB 大文本双向字节数与 MD5 一致，无 overflowed |
| 2026-12-11 | [quic-video-lag-triage](2026-12-11-quic-video-lag-triage.md) | 远程全屏卡顿归因 | QUIC 视频面丢帧 8.6%→17.6%（近期主因）+ 6K ProRes encLat 零余量（结构性）；mini CPU/热无关、内存次要；TCP+hybrid 处置后打字 P50 ~3 ms |
| 2026-12-11 | [v0.20.3-release](2026-12-11-v0.20.3-release.md) | v0.20.3 发布记录（剪贴板大条目修复版） | Offer totalBytes 改声明 bundle 编码字节数；单方向升级即可修复该方向粘贴；双端大文本 E2E 双向 MD5 一致；同日落地 TCP + hybrid 运行基线 |
| 2026-12-14 | [v0.20.4-release](2026-12-14-v0.20.4-release.md) | v0.20.4 发布记录（全屏胶囊触发区域收窄版） | 触发带收窄为居中胶囊同宽；顶边两端不再误弹/不拦截远端菜单栏点击；344 tests 全绿；用户实机手感确认；双端部署 |
| 2026-12-15 | [gpu-raw-tile](2026-12-15-gpu-raw-tile.md) | gpu-raw：GPU 裸块直传（Metal diff + `rawTileFrame` + 客户端 Blit） | 4K diff+打包 1.1–1.6 ms（M5 Pro 实测）；382 tests 为当时快照（现 397 个测试函数）+ gputest/selftest/cryptotest/回环 e2e；二轮 AUDIT 2×P1+1×P2 已修复并反向验证；已随审计修复链本地提交（`1042190`–`8ddde49`） |
| 2026-12-16 | [audit-fixes-review](2026-12-16-audit-fixes-review.md) | 审计修复链三轮审核（`0c8e1b4..1be7108`，11 提交） | 全量 423/0/1 全绿 + selftest/cryptotest PASS；无 P0 无安全问题；二轮 AUDIT 六项修复逐项复核属实；待修：P1×2（菜单裸 key、auto-hybrid 缺 inFlight 排空）+ P2×8 |
| 2026-12-16 | [dual-machine-long-run](2026-12-16-dual-machine-long-run.md) | 双机长验（A 矩阵 6 轮 + 夜间 B 轮三棒） | A 矩阵全过（含 gpu-raw 10 分钟 33947 块 0 丢、auto-hybrid-prores 冒烟）；B1/B2 夜间 3h50m 长验 p95 14.5 ms / SLO 230/230 / RSS 稳态无增长，支撑 v0.30.1 默认编码切换 |
| 2026-12-18 | [v0.30.0-release](2026-12-18-v0.30.0-release.md) | v0.30.0 发布记录（审计闭环 + 双机长验通过 + 单人部署简化版） | 439/0/1 全绿 + selftest/cryptotest PASS；双机长验 A 矩阵 6 轮 + 夜间三棒全过（B1/B2 SLO 全命中）；BREAKING：pre-0.17 互认逃生舱移除，双端须 ≥0.17.0 |
| 2026-12-18 | [v0.30.1-release](2026-12-18-v0.30.1-release.md) | v0.30.1 发布记录（默认编码切换版） | auto-hybrid-prores 推为默认（ADR-0007：Auto 档/CLI/Prefs 三处切换，旧存储不改写）；439/0/1 全绿 |
| 2026-12-18 | [pipeline-extraction-review](2026-12-18-pipeline-extraction-review.md) | VideoEncodingPipeline 抽取评审与收尾 | 方向正确但交付不完整：测试编译失败（删了 `GpuRawEncodeBox` 仍被用例引用）、提取遗漏、协议默认实现削弱约束；已收尾并复跑 446/0/1、selftest/cryptotest PASS；新增贴片溢出→重锚定→重入 tiles 无头全链用例；默认 auto-hybrid-prores/TCP 双机 10 分钟冒烟通过（59.8fps、p95 31.5ms、SLO 10/10、0 重连） |
| 2026-12-18 | [render-tile-race-fixes](2026-12-18-render-tile-race-fixes.md) | 默认 auto-hybrid-prores 洋红块/行切半审计三处 P1 修复 | TilePatch 改 GPU staging+blit（256B 对齐、同 command buffer 视频→blit→present）；completion 强持有 pb/CVMetalTexture；持久纹理编码丢整帧 requestKeyframe 重锚定；无头 450/0/1 全绿，真机待验 |
| 2026-12-18 | [ci-flake-fixes](2026-12-18-ci-flake-fixes.md) | GitHub CI 三条时敏用例改确定性同步 + 隔离名单 9→11 | SessionPump 窗计数注入时钟、QUIC stale-cleanup 等待预算 2s→8s、HelperIPC 重连先等 helper 接受连接；本地 458/1/0 全绿；push 后 CI 仍红，2 条真实回环 QUIC listener 漏隔离补入 `--skip`（共 11），nightly 门禁仍待稳定 |
| 2026-12-18 | [night-rolling-stats-and-rendering-validation](2026-12-18-night-rolling-stats-and-rendering-validation.md) | 服务端 2s/60s 滚动窗口 stats + 6K auto-hybrid 300s 动态真机 | `stats.win` encLat p50/p95/p99、queue/inFlight、qwait/send、`BOLTKVM_STATS_JSONL`；300s 60fps 动态、tiles 18036 applied、MTL validation 无 error；屏幕锁定无法目视洋红块 |
| 2026-12-18 | [quic-identity-keychain-pollution](2026-12-18-quic-identity-keychain-pollution.md) | QUIC 临时身份污染登录钥匙串 | `SecPKCS12Import` 默认入库致 725 张 boltkvm-quic + 6 probe 证书与 732 个私钥残留；改 `kSecImportToMemoryOnly`；本机 + mini 清理并核对 `BoltKVM Local` 签名仍有效 |
| 2026-12-20 | [auto-hybrid-8h-soak](2026-12-20-auto-hybrid-8h-soak.md) | 6K auto-hybrid-prores/tcp 8h 动态长跑 | 28800.79s、SLO 480/480、0 重连、client RSS +13.5%、server −57%、运行期 0 丢；render p95 36.7 ms（60fps 动态，负载不同于 14.5 ms 静置基线） |
| 2026-12-20 | [doc-consistency-audit](2026-12-20-doc-consistency-audit.md) | 文档一致性审计与系统架构图重绘 | 修正 458/1/0、11 skip、8h 结果、统计与渲染描述的漂移；新增 SVG 源 + render/check 脚本；`./scripts/check-docs.sh` 通过；README 中英/设计文档/索引同步 |
| 2026-12-20 | [quic-identity-and-nightly-budget](2026-12-20-quic-identity-and-nightly-budget.md) | QUIC 自签身份进程内化 + nightly 等待预算 | 去掉 openssl fork / 临时文件 / SecPKCS12Import，进程内 RSA + 自签 X.509；nightly 测试等待预算按 `BOLTKVM_TEST_TIMEOUT_SCALE=4` 放大；本地两档全过，runner 复跑待 push |
| 2026-12-20 | [advanced-codec-panel](2026-12-20-advanced-codec-panel.md) | 被控端面板高级 codec 不再显示成「自动」 | 以实际 codec/quality 反推档位；三档外显示「高级模式：codec / quality」+「改回自动档」；460 项 / 1 skip / 0 失败；面板目视未验证 |
| 2026-12-20 | [autonomous-closeout](2026-12-20-autonomous-closeout.md) | 用户离场后的自主收口 | 2 个本地提交（QUIC 身份进程内化 + nightly 等待预算、高级 codec 面板）；460 项 / 1 skip / 0 失败；需用户参与条目按指示关闭；未 push |
| 2026-12-20 | [6k-ab-and-visual](2026-12-20-6k-ab-and-visual.md) | 6K 性能 A/B（QUIC 丢帧 / sendByteCap / hybrid encLat）与真机截图目视 | QUIC 历史 17.6% 未复现（0.59/2.6Gbps 均 0–2 丢/300s）；8 vs 16 MiB 无显著差异；hybrid444 video 52.5ms/15fps（inFlight=1），auto-hybrid fallback 15.9ms/53.5fps；6 场景截图无异常 |
| 2026-12-20 | [clipboard-failure-ui](2026-12-20-clipboard-failure-ui.md) | 剪贴板失败接到客户端状态行 | `ClipboardSync.onFailure` → `ClientSession.onNotice`（主线程、过期会话丢弃）；覆盖发送失败/粘贴超时/数据异常等；462 项 / 1 skip / 0 失败 |
| 2026-12-20 | [same-condition-baseline-ab](2026-12-20-same-condition-baseline-ab.md) | 同条件 60fps A/B：12-18 渲染修复前后 | `ce0749f` vs 当前：p50 17.5 vs 17.6 ms、p95 17.9 vs 18.0 ms、SLO 2/2 两边；无回归；8h 的 36.7 与 14.5 属不同条件 |
| 2026-12-20 | [transport-renderer-split](2026-12-20-transport-renderer-split.md) | Transport / Renderer 模块拆分 | 纯搬移：Transport→QUICEngine/QUICListener 3 文件；Renderer→RendererUploaders/RenderSession 3 文件；唯一可见性调整 init(engine:) internal；462/1/0 通过 |
| 2026-12-20 | [t12-mixed-version-interop](2026-12-20-t12-mixed-version-interop.md) | T12 新旧混连互操作实测 | v0.20.0 ↔ 当前 main 双向 TCP 6K ProRes：auth ok、解码 53/54 帧 0 失败、渲染 53 帧；分片 AEAD 双向回退到整帧成立 |
| 2026-12-20 | [stats-snapshot-per-strategy](2026-12-20-stats-snapshot-per-strategy.md) | VideoPipelineStatsSnapshot 改每策略枚举 | 15 字段并集 struct → enum(.none/.hybrid/.gpuRaw/.autoHybrid)；输出不变；462/1/0 通过；同帧 capture→recv/decode/present 口径核实已存在 |
| 2026-12-20 | [gpuraw-congestion-reanchor](2026-12-20-gpuraw-congestion-reanchor.md) | gpu-raw / auto-hybrid 会话中途拥塞重锚定（真触发） | SIGSTOP 客户端 2s 制造背压：gpu-raw proresFallback 2→4 后 rawTiles 恢复；auto-hybrid fallback queue-pressure + keyframe 重锚；qwait p95 ~1.8s，恢复后 60fps |
| 2026-12-20 | [frame-trace-join](2026-12-20-frame-trace-join.md) | 同帧跨进程逐帧 trace（BOLTKVM_FRAME_TRACE + join 脚本） | 服务端 encoded/sent/tile_sent/dropped + 客户端 recv/decoded/present 按 pts join；真机 prores 894 帧 / auto-hybrid 1192 帧；464/1/0 通过 |
| 2026-12-25 | [ci-hosted-vs-loopback](2026-12-25-ci-hosted-vs-loopback.md) | GitHub 托管 CI 与真实回环用例分工 | GitHub-hosted `macos-26` 只跑确定性 XCTest/构建/打包；11 个真实回环 QUIC / real-socket 用例改本地 `test-loopback.sh` 或自托管手动 workflow；删除 nightly schedule，CI 增加超时/日志 artifact，actions 升级 v7；453 + 11 = 464 项本地验证通过 |
| 2026-12-27 | [clipboard-stale-hash-sync-fix](2026-12-27-clipboard-stale-hash-sync-fix.md) | 长时运行剪贴板双向同步卡死 | 真机复现并修复三个缺陷/加固点：过期内容指纹闸门；重复 Offer 未重绑 promise transferID；轮询游标吞掉粘贴板瞬时态。468 项 / 1 skip / 0 失败；真机 12/12 冒烟通过；8 小时 481 轮 / 5772 项检查全部通过、0 失败、0 断开 |
| 2026-12-28 | [quic-nightly-stage-trace](2026-12-28-quic-nightly-stage-trace.md) | nightly 回环失败日志复核与 QUIC 阶段追踪 | 补看 `51863130794` 失败 run；失败停在 accept/adopt/四流登记之前；新增默认关闭的 `BOLTKVM_QUIC_TRACE=1` 阶段日志并在本机验证（loopback 11/11、611 行；关闭 0 行）；本机 20 轮 × 11 项带追踪压力全过；根因仍待 macOS 26 runner 复跑定位 |
| 2026-12-28 | [clipboard-media-soak](2026-12-28-clipboard-media-soak.md) | 剪贴板 8 小时媒体长跑（文本 + PNG） | 0.30.1 (510) 双端 GUI 会话；`--images` 481 轮 / 6734 项全部通过（含双向 PNG 962 项），0 失败、0 断开 |
| 2026-12-29 | [microphone-return](2026-12-29-microphone-return.md) | 主控端麦克风回传（Pro → mini 腾讯会议） | 新增 `micAudio` 协议与客户端采集/服务端固定输出播放；472 项 / 2 skip / 0 失败；本机与 Pro→mini 帧数一致，BlackHole 录到 440 Hz；真实麦克风/TCC 与腾讯会议端到端待用户验收 |
| 2026-12-30 | [v0.31.0-release](2026-12-30-v0.31.0-release.md) | v0.31.0 发布记录（主控端麦克风回传） | 新增 `micAudio = 21`、`--mic` / GUI 主机开关、服务端 `--mic-output` 与多输出聚合保护；472 项 / 2 skip / 0 失败；双端 0.30.1 (517) 验证后按 v0.31.0 标签发布 |
| 2026-12-30 | [release-runner-queue](2026-12-30-release-runner-queue.md) | Release runner 排队失败与自托管修复 | 两次 Release job 在 hosted macos-26 队列等 15 分钟被取消（runner_name 空、steps 0）；迁移到 Pro 自托管 runner（RELEASE_RUNNER/CI_RUNNER 变量），自托管 CI 1m55s、loopback 49s、Release 57s 全过；补本地发布脚本与 ad-hoc 签名固定 |
| 2026-12-30 | [low-latency-mic-capture](2026-12-30-low-latency-mic-capture.md) | 麦克风回传采集低延迟（AUHAL 512 帧） | `AVAudioEngine` tap 4,800 帧（≈100 ms）→ HAL 输入单元 512 帧回调：本机回环真实麦克风 gap p50 96.0→10.7 ms、p95 106.7→10.9 ms，两端帧数 266,752 一致；全量 473 项 / 3 skip / 0 失败；新构建 10 分钟本机回环两端 28,782,080 帧一致；部署 0.31.0(529) 后 Pro→mini 实测 gap p50 10.7 ms、默认输入切换重建通过 |
| 2026-12-30 | [clipboard-unreadable-file-offer](2026-12-30-clipboard-unreadable-file-offer.md) | 文件剪贴板：不可读源文件产生 1-root/0-entry 空清单 | 白天会话 4 次微信临时 jpg 复制粘贴失败；`buildStreamManifest` 在 size/SHA 读取失败时仍追加 root → 空清单只在粘贴时才暴露；现跳过不可读文件、全不可读时 `onFailure` 提示，接收端 `isSafe` 拒绝空根；全量 474 项 / 3 skip / 0 失败；已随 0.31.0(529) 部署双端，未做微信文件复贴 |
| 2026-12-30 | [mic-return-8h-soak](2026-12-30-mic-return-8h-soak.md) | 主控端麦克风回传 8 小时长跑（v0.31.0 / 525，实时 GUI 会话被动观测） | 19:02:51→03:02:51 采样 473 行（7h58m54s）：双端全程存活、0 断连、0 错误；Pro/mini 每 60 s 约 288 万帧，整段 16h48m 双端总帧差 0.002%；旧采集 gap p50 96.1 ms / p95 106.8 ms 稳定；夜间虚拟屏静止（非高负载视频）；白天 4 次文件剪贴板空清单已另行修复；长跑后已部署 0.31.0(529) 并完成 Pro→mini 短测 |
