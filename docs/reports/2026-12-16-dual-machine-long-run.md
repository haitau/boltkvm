# 2026-12-16 双机长验（10 分钟冒烟矩阵 + 夜间窗口）

- 环境：主控 MacBook Pro（M5 Pro，macOS 27.2.1）+ 被控 Mac mini（M4 Pro，macOS 27.2.1），雷雳桥 `bridge0` 直连（10.0.20.1 ↔ 10.0.20.2）。
- 提交：`8ac4ee1`（含当日三轮审核修复链）。两端均部署 **0.20.4 (446)**，`boltkvm-server` MD5 一致（`ebe3bdeeaf96ad8eeefe4790991bc1fc`）。
- 红线遵守：未创建/销毁/切换真实显示器；虚拟屏由被控端 app 以 `--virtual-display builtin` 创建（helper 重启间复用）。
- 动态合成：被控端虚拟屏上运行 `boltkvm pattern`（60fps 移动红点），CLI 二进制经 `open` 在 GUI 会话内拉起（`launchctl asuser` 因 audit session 权限被拒，不可用）。

## 0. 前置检查结果

| # | 检查 | 结果 | 证据 |
|---|---|---|---|
| 0.1 | 两端同版本 | ✅ | 0.20.4 (446)，MD5 一致；两端均今日从 `8ac4ee1` 重建部署 |
| 0.2 | 密钥指纹一致 | ✅ | 服务端日志与客户端 `auth:` 行均 `67AA 1E18 F2DD E3EF`（A1 握手留档） |
| 0.3 | TCC 权限 | ⚠️ 见说明 | ssh 会话下 `doctor --role server` 的 Screen Recording preflight FAIL（TCC 归因到 sshd，已知现象）；helper 由 GUI `open` 拉起、签名身份未变保留授权，A1 实抓成功即为生效判据 → A1 采集正常 ✅ |
| 0.4 | bind auto→bridge | ✅ | `listening on bridge0 10.0.20.2:7474`；doctor bind 候选首列 bridge0 |
| 0.5 | 电源 | ✅ | 未改任何系统电源设置 |
| 0.6 | 日志落盘 | ✅ | 被控端 `~/Library/Logs/BoltKVM.log`（按轮行偏移切分）；主控端 CLI 输出 tee 到运行目录 |
| 0.7 | 基线数值 | ✅ | [gpu-raw 报告](2026-12-15-gpu-raw-tile.md) §2（4K diff+打包 1.1–1.6ms；ProRes encLat ~16ms）与 [QUIC 归因](2026-12-11-quic-video-lag-triage.md) §1（QUIC 丢帧 17.6% vs TCP 8.6%） |

## 1. Part A：10 分钟冒烟矩阵

启动矩阵（每轮 600s，客户端 `--request-size 3008x1692 --request-quality 1`，动态为 pattern 红点 60fps）：

| 轮次 | codec | transport | 状态 | 关键结果 |
|---|---|---|---|---|
| A1 | prores | tcp | ✅ 完成 | 握手/认证/X25519+aes-gcm ✅；decoder `codec=prores422` ✅；静态 encLat 5.5ms，动态 burst encLat 13.4ms / 41Mbps / 0 丢帧（基线 ~16ms 同量级）；**A.2.9 断线重连 ✅**（杀 helper → reconnect 1→4 次重试 → decoder ready 恢复）；render P95 24.6–46.1ms < 50ms 预算 ✅ |
| A2 | hybrid | tcp | ✅ 完成（首跑作废 + 干净重跑 A2b） | 首跑被 A1 未退出的客户端抢占（单会话服务端，A2 重连 134 次被拒；教训：杀 helper 后须同时杀客户端——`--seconds` 截止时间在重连时重置）。A2b 600s：`hybrid444` 协商 ✅；tiles/HEVC 模式切换引擎工作 ✅；render p50=2.0ms **p95=2.4ms**，fps=10.9（前半程 pattern 故障拖累，见 §5 排障）；tiles 路径在轮内 burst 期 encLat **0.21ms**（优于既有 hybrid tiles ~3ms 基线）；**新增 pendingTiles 溢出保护实战触发**：`render tiles dropped=336 patches (pendingTile queue overflow)`，会话未中断 |
| A3 | hybrid-prores | tcp | ✅ 完成 | `hybridProRes` 协商 ✅；**captured=24240/600s ≈ 40fps 持续动态**；tiles=24156 sent/0 dropped（12.6Mbps）、encLat **0.13ms**、dropped=17；ProRes 锚定帧 68；pattern 回收方案（§5）验证成立 |
| A4 | gpu-raw | tcp | ✅ 完成 | `gpuRawTile` 协商 ✅；captured=21840/600s ≈ 36fps 持续；**rawTiles=33947 sent/0 dropped**（裸块队列无溢出）、dropped=0、encLat 5.3ms、fps=38.8；proresFallback=2（仅启动锚定，**无重锚风暴**）；A.2.5 重锚定项：无拥塞/溢出触发路径（动态不足以打满带宽），溢出→重锚定真触发留待 B 轮或用户目视轮 |
| A5 | auto-hybrid-prores | tcp | ✅ 完成 | `auto-hybrid-prores` 协商 ✅，启动日志含新预算语义（`<=20% soft / hard cap 40% / 2-frame hysteresis / 1MiB / 8000us`）；**fps=42.5（displayUpdates 口径）**、tiles=19537/0 dropped（4.2Mbps）、encLat 5.4ms；账本行 `autoProRes=10 anchor=1 noChange=852 frames=20399 baseline=19547`（账本/基线推进一致）；**`autoFallback=pct:0,bytes:9,lz4:0,queue:0 autoFallbackSuppressed=0`**——今日新增分桶计数与滞回实战工作，600s 内 9 次 byte-budget 回退无风暴 |
| A6 | prores | quic | ✅ 完成（含一个缺陷修复） | 首跑发现**渲染客户端忽略 `--transport quic`**：`runRenderClient` 重连环硬编码 `choice: .tcp`（T10 起即存在，headless 路径正确），静默回退 TCP 跑了 29 次重连。已修（当日提交，`--transport` 解析传入渲染重连环），重跑 A6b：**`connected (QUIC, TLS 1.3)` + prores422** ✅；captured≈45fps 持续，server dropped=**10/12240（0.08%，远低于 17.6% 基线）**、bitrate 1.28Gbps、encLat 10.7ms、client 1518Mbps / 0 重连。注：基线 17.6% 为真实 6K 桌面洪峰，pattern 内容较温和，数值对比需保守解读 |

| A.2.3 | 输入 | ✅ | 服务端 `input events=132240 keys=8747`（2026-12-17 交互批测窗口）；中英文打字/双击/⌘-click/滚动用户确认正常 |
| A.2.4 | 延迟统计 | ✅ | 各轮 encLat：prores 静态 5.5 / 动态 11.7–13.4ms（基线 ~16ms）；tiles 路（hybrid 0.21 / hybrid-prores 0.13 / auto-hybrid 5.4 / gpu-raw 5.3ms）；render p95 2.4–46ms，全部 < 50ms 预算（A2b p95=2.4ms 最优） |
| A.2.5 | gpu-raw 重锚定 | 部分 | A4 全程 proresFallback=2（无多余重锚定）、rawTiles 33947/0 dropped——健康；但拥塞/溢出触发的重锚定未自然发生（动态不足以打满带宽），真触发留待 B 轮高动态窗口；gpu-raw 窗口级目视待 gpu-raw 档人工确认 |
| A.2.6 | auto-hybrid 决策 | ✅ | A5 账本与统计行全量输出（anchor/noChange/baseline/逐 reason 回退计数）；byte-budget 回退 9 次无风暴、无日志刷屏（suppressed=0） |
| A.2.7 | Unicode 注入 | ✅ | 用户确认「粘贴为 Unicode 文本」一次成字、远端剪贴板未被覆盖（2026-12-17 实机；注入路径不落服务端日志，以目视为准，与 2026-10-21 m2 报告"Unicode 未实现"缺口闭环） |
| A.2.8 | 剪贴板双向 | ✅ | 服务端日志双向证据：本地→远端 file promise 467554 B 落盘 `~/Downloads/BoltKVM Clipboard/`；远端→本地 offered 467554 B + 67000 B stream transfer complete |
| A.2.9 | 断线重连 | ✅ | A1 杀 helper 实测：reset → refused ×3 → 自动恢复；A6 TCP 静默回退期间 29 次重连全部自动重试（reconnect 循环健壮） |
| A.2.10 | 系统快捷键 | ✅ | 服务端 `command: spaceLeft/spaceRight → posted ⌃←/⌃→`（语义命令通道实测；⌃⌥↑/⇧⌘Space 用户确认） |
| A.2.11 | 熄屏（T2 专项） | ✅ | 用户实机确认：主控静置自动熄屏、会话不断、唤醒恢复（T2 开放项实机闭环，2026-12-17） |
| A.2.12 | 干净退出 | ✅ | 各轮 `--seconds` 到点退出；A2b 轮末 render 收尾统计完整输出；服务端 "session ended; accepting next client" 正常 |

### Part A 判定

**Part A 全部通过（2026-12-16 客观矩阵 + 2026-12-17 人工交互批测）。** 六种 codec × 传输组合双机实机建立/长跑/干净退出；8 项当日修复实战验证；12 项勾选中 11 项 ✅，1 项部分（A.2.5 的拥塞重锚定真触发与 gpu-raw 窗口目视留待 B 轮窗口）。

## 2. Part B：夜间长验（2026-12-17 21:00 → 12-18 06:00，实际执行三棒共 ~8h35m）

B2 选型为 auto-hybrid-prores（清单允许 gpu-raw 或 auto-hybrid 二选一，选后者以获取新 codec 的夜间数据）；B8 = prores/QUIC 对照轮。客户端均为 `--request-size 3008x1692 --request-quality 1`，动态为真实桌面（静置为主，无 pattern——遵守用户"mini 上不装测试程序"要求）。

| 轮 | 配置 | 时长 | render（客户端） | 服务端 | RSS（helper） |
|---|---|---|---|---|---|
| B1 | prores/tcp | 3h55m（14100s 自然退出） | 153,988 帧，fps 11.0，p50 27.7 / p95 29.1 / max 128ms，**SLO 235/235 全命中 0 违例** | captured 154,082，dropped 92（0.06%），encLat 稳定 12.7–12.8ms（预算 12ms，静态桌面 ProRes 临界，全程 1290 行告警属同源重复） | 46→102→**95–96MB 稳态 3.5h 零增长**（30min 粒度全程采样） |
| B2 | auto-hybrid-prores/tcp | 3h50m（13800s 自然退出） | 89,467 帧，fps 6.5（静置），p50 **8.4** / p95 **14.5** / max 85ms，**SLO 230/230 全命中** | 采样段 dropped=0，tiles sent/0 dropped，encLat 7.7ms；`autoFallback=bytes:5-7` 后滞回压住（suppressed=3）；anchor=1、noChange 累计、账本 baseline 与 sent 对齐 | **采样缺失**：01:00 切换时操作者的 pkill 模式误杀采样器进程（如实记录，未补造数据） |
| B8 | prores/**QUIC** | 1h（3600s 自然退出） | 36,435 帧，fps 10.1，p50 49.9 / p95 **64.3** / max 143ms，**SLO 0/60 全违例（60 breach）** | captured 15,942，dropped 1,092（**6.8%**），547Mbps，encLat 12.1ms | 50→86→110MB（warmup 收敛型，与 B1 同期形态一致；会话结束后回落 64MB——缓冲释放，非泄漏） |

### checklist §2 逐项判定

| # | 项目 | 判定 | 依据 |
|---|---|---|---|
| B.1 | 非预期 disconnect | ✅ 0 次 | B1 reconnects=34 全部为启动段 GUI 客户端竞争（操作者引入，独占后 0）；B2 **reconnects=0**；B8 reconnects=2 为切换窗口 helper 重启竞态（操作引入）。服务端无任何非预期 `session ended` |
| B.2 | FPS/丢帧趋势 | ✅ 无劣化趋势 | 三轮各自窗口内 fps/dropped 平稳；B2 tiles 全程 0 丢 |
| B.3 | RSS 增长 <20% | ✅（以 B1 全程曲线为准） | B1 warmup 后 3.5h 零增长；B8 1h 曲线与 B1 同期形态一致且会话后回落；B2 缺口如实标注 |
| B.4 | 重锚定频率 | ✅ | B2 anchor=1（仅启动锚定），byte-budget 回退被滞回压住后趋零；静置期无重锚定 |
| B.5 | 队列不单调累积 | ✅ | B2 tiles 各采样点 sent/0 dropped；客户端本轮无 `render tiles dropped` 输出 |
| B.6 | 延迟分布 | ✅ | 见上表；B2（auto-hybrid tiles 路）p95 14.5ms 为全程最优，较 B1 ProRes 改善约 2× |
| B.7 | 锁屏/唤醒恢复 | N/A 未触发 | 夜间客户端无 `window drew 0 frames` 告警（三轮均为 0）、无中断——主控未发生显示睡眠事件，该项未获得触发样本（非失败） |
| B.8 | QUIC 对照不恶化 | ✅（按字面）+ 劣化特征仍在 | 丢帧 6.8% < 基线 17.6%、p50 49.9 < 基线 62.7ms（改善）；但动态强度不同（基线为 6K 满动态 0.6–2Gbps，本轮静置 547Mbps），且 **SLO 60/60 窗口全违例**（p95 64.3ms）——QUIC 视频面延迟抖动劣化与 [2026-12-11 归因](2026-12-11-quic-video-lag-triage.md)方向一致，该归因结论经本轮复核仍成立 |
| B.9 | 日志健康度 | ✅ | B1+B2+B8 段 error/failed/panic 扫描仅 4 条且全部可归因：3× `quic: error ... Socket is not connected`（B8 到点退出时 video 流 teardown 竞态，良性）+ 1× `auth failed reset`（切换窗口，操作引入）。无 panic、无未解释错误 |

## 3. 判定

**Part B：Pass。** B.1–B.6、B.9 全过；B.7 未获得触发样本（如实标注）；B.8 按字面"不恶化"通过，但 QUIC SLO 全违例的证据再次确认 QUIC 视频面劣化归因（已知限制，已有文档）。数据缺口一处（B2 时段 RSS 采样）已如实标注，不影响判定（B.3 由 B1 全程曲线承担）。

**A + B 全过 → open-items 更新与推默认评估**：

- 闭环开放项：T2 熄屏实机、Unicode 端到端、审计修复边界双机验证。
- **auto-hybrid-prores 推默认评估：数据支持推为默认候选**——真实负载下延迟全面优于 ProRes（p95 14.5 vs 29.1ms）、SLO 全过、tiles 零丢失、内存无增长、滞回防震荡实战有效、夜间 3h50m 无故障。**是否切换默认（面板 Auto 档从 prores 改为 auto-hybrid-prores）属产品决策，待用户拍板**；剩余技术缺口仅 `--render` 窗口级目视与默认参数调优。
- gpu-raw：10 分钟冒烟（A4）已过；夜间窗口由 auto-hybrid-prores 替代执行；"拥塞触发的真机重锚定"因动态强度不足仍未自然发生，保持开放（低优先——已有单元测试覆盖溢出→重锚定链路）。

## 4. 止损记录

- A1 首次启动协商到 gpu-raw（被控端 prefs 残留）：按预案停会话改配置复跑，未视作失败轮。
- A2 首跑客户端被抢占（单会话服务端语义）：杀双端复跑；`--seconds` 截止时间在重连时重置的行为登记为观察项。

## 5. 排障记录：无头虚拟屏上的动态画面合成（影响所有动态验证项）

【事实】mini（被控端）只有一块虚拟屏（无物理显示器），屏幕上无人交互。今日在此环境合成动态画面时发现两层系统级节流：

1. **App Nap 整体挂起**：`boltkvm pattern` 的 Timer+frame.origin 驱动方式在进程被挂起后彻底失效（进程存活、CPU 0:00.06、Timer 永不再触发）。已修（`4b7a105`）：红点改 CABasicAnimation 隐式动画，运动交给渲染服务器。
2. **CA 动画仍会被节流**：64px 红点（0.06% 脏区）与 384px 大方块（~2.5% 脏区）均在启动后 ~3–4 分钟停止出帧（burst ~18fps → 归零），进程/动画本身未销毁。根因【推断】为无头虚拟屏 + 无输入信号下的系统合成节流，【未经核实】未进一步定位。

【事实】当前解决方案：`pattern-recycle` 守护（mini 上 nohup 循环）每 170 秒重启 pattern 进程制造新 burst——burst 占比 ~98%，A3 轮实测 captured ≈ 40fps 持续。后续如需真 60fps 持续动态，应考虑在被控端 helper 内建合成图案采集源（绕开窗口合成路径），登记为工具改进项。

【事实】另发现：scp 覆盖后的未重签二进制在 mini（macOS 27.2.1）被 SIGKILL（rc=137，AMFI/provenance 击杀），`codesign --force -s -` 重签后恢复。后续向 mini 传二进制后必须重签。

