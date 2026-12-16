# 双机长验清单（10 分钟冒烟 + 夜间窗口）

- 日期：2026-12-16
- 目的：收口审核报告第 5 步——在拿到双机实测证据前，不把 `auto-hybrid-prores` 推为默认。
- 对应开放项：`docs/plans/open-items.md` 的 gpu-raw 双机冒烟/夜间、`--render` 窗口级、T12 内存复测、QUIC 高码率丢帧、hybrid HEVC 编码成本、T2 熄屏实机、Unicode 端到端。
- 环境：主控 MacBook Pro（M5 Pro）+ 被控 Mac mini（M4 Pro），雷电桥 `bridge0` 直连；两端 macOS 15+/26+（QUIC 需 26+）。
- 红线：验证期间不得创建/销毁/切换真实显示器（2026-12-07 WindowServer wedge/panic）；虚拟屏由被控端 `--virtual-display builtin` 正常创建，禁止热切模式。

## 0. 前置条件（两端逐项确认）

| # | 检查 | 命令 / 方法 | 通过标准 |
|---|---|---|---|
| 0.1 | 两端同版本二进制 | `boltkvm doctor` / `AppVersion.display` | 提交 `1be7108`（或更新版本）一致 |
| 0.2 | 两端密钥指纹一致 | 主控主机编辑器显示 vs 被控面板指纹 | 两端相同；不要打印密钥本身 |
| 0.3 | TCC 权限 | `boltkvm doctor --role server` / `--role client` | Screen Recording / Input Monitoring / PostEvent 全 PASS |
| 0.4 | 雷电桥地址 | `boltkvm doctor --role server` | `bind auto → bridge*`，不是 Wi-Fi / 未知 media |
| 0.5 | 电源与网络 | 系统设置关闭自动睡眠？**否** | 被控端不熄屏由自身断言保证；不要额外改系统电源设置 |
| 0.6 | 日志落盘 | 两端分别重定向 stderr 到带时间戳文件 | 文件可写、可回传 |
| 0.7 | 基线统计 | 记录 `docs/reports/2026-12-15-gpu-raw-tile.md` §2 与 `2026-12-11-quic-video-lag-triage.md` §1 数值 | 作为对比基线，不以瞬时值判成败 |

## 1. Part A：10 分钟冒烟（每 codec × 每传输各一轮）

### A.1 启动矩阵

对以下组合各跑一轮，每轮 10 分钟：

| 轮次 | codec | transport | 客户端形态 |
|---|---|---|---|
| A1 | `prores` | `tcp` | CLI `--render --input` + GUI 各一次 |
| A2 | `hybrid` | `tcp` | CLI |
| A3 | `hybrid-prores` | `tcp` | CLI |
| A4 | `gpu-raw` | `tcp` | CLI + GUI `--render` 窗口级目视 |
| A5 | `auto-hybrid-prores` | `tcp` | CLI |
| A6 | `prores` | `quic`（两端 26+） | CLI，需 `--advertise` |

命令模板（被控端）：

```bash
boltkvm server --bind auto --transport tcp --codec <codec> \
  --virtual-display builtin --virtual-display-size 3008x1692 \
  --port 7474 --seconds 0 2>&1 | tee server-<codec>-<transport>.log
```

命令模板（主控端）：

```bash
boltkvm client --host <bridge-ip> --port 7474 --transport tcp \
  --render --input --reconnect --seconds 600 \
  --request-size 3008x1692 --request-quality 1 2>&1 | tee client-<codec>-<transport>.log
```

### A.2 逐项勾选

| # | 项目 | 操作 | 通过标准 |
|---|---|---|---|
| A.2.1 | 握手与协商 | 启动双端，看 `format` 日志 | codec 与 `--codec` 一致；`codec=` 行打印预期预算 |
| A.2.2 | 画面与色彩 | HUD/日志看 fps、P3 标识 | 60 fps 目标；ProRes 路径 P3 标记正确 |
| A.2.3 | 输入 | 打字、点击、滚动、双击标题栏、⌘-click | 全部到达；双击/修饰键不丢 |
| A.2.4 | 延迟统计 | 服务端 `stats ... encLat=`、客户端 HUD | encLat 与既有基线同量级（ProRes ~16 ms；hybrid tiles ~3 ms） |
| A.2.5 | gpu-raw 重锚定 | 动态画面 + 静态切换，看 `rawTiles=... proresFallback=` | 拥塞/溢出后下一帧 ProRes 重锚定恢复，无永久花屏 |
| A.2.6 | auto-hybrid 决策 | 看 `autoProRes=... anchor=... noChange=... baseline=` | baseline 只在 admitted 帧推进；回退原因日志不刷屏 |
| A.2.7 | Unicode 注入 | 主控复制「中文😀验证码」→ 菜单「粘贴为 Unicode 文本」 | 远端一次成字，无 composition 中间态，远端剪贴板未被覆盖 |
| A.2.8 | 剪贴板双向 | 大文件 + 文件夹 + 纯文本，双向粘贴 | Promise 懒拉取成功；双端 v0.19+；无重复根名 |
| A.2.9 | 断线重连 | 主控 kill helper 后重启 | 自动重连，画面恢复，输入恢复 |
| A.2.10 | 系统快捷键 | ⌃⌥←/→ 切空间、⌃⌥↑、⇧⌘Space | 远端生效，主控本机不误触发 |
| A.2.11 | 熄屏（T2 专项） | GUI 客户端连远端后静置 ≥10 分钟不碰键鼠 | 主控自动熄屏；会话不断；唤醒 1–2 s 恢复；被控端持续供帧 |
| A.2.12 | 干净退出 | `--seconds` 到点 / GUI 停止 | 无残留 helper、无虚拟屏残留、无死锁 |

## 2. Part B：夜间长验（≥8 小时）

选两轮代表性配置：**B1 = prores/tcp**（默认路径）、**B2 = gpu-raw/tcp 或 auto-hybrid/tcp**（实验路径）；QUIC 另做一轮 6K 高码率（验证 17.6% 丢帧基线是否仍成立）。

| # | 项目 | 方法 | 通过标准 |
|---|---|---|---|
| B.1 | 会话连续性 | 每 30 min 记录 `stats` 行与心跳 | 0 次非预期 disconnect；无 rekey 失败 |
| B.2 | FPS / 丢帧 | 从日志提取 `fps` / `dropped` 时间序列 | 不劣于 A 轮同配置；无持续下降趋势 |
| B.3 | 内存 RSS | 每 30 min `ps -o rss` 采样双端 helper | 8 h 增长 < 20%（T12 复测重点） |
| B.4 | 重锚定频率 | 统计 `proresFallback=` / `anchor=` 增量 | 静态期趋零；动态期不失控增长 |
| B.5 | 裸块队列 | `tilesDropped` / `rawTilesDropped` 趋势 | 稳态为零或周期归零；无单调累积 |
| B.6 | 延迟分布 | 客户端 HUD p50/p95（若日志有） | 不劣于 A 轮；无阶梯式劣化 |
| B.7 | 唤醒恢复 | 中途锁屏/解锁一次（**不切虚拟屏模式**） | 会话恢复、画面正确、输入可用 |
| B.8 | QUIC 高码率 | 6K ProRes 满动态，记录丢帧率与 P50 | 与 17.6% / 62.7 ms 基线对比，不恶化 |
| B.9 | 日志健康度 | 全文搜 `error` / `failed` / `panic` | 无未解释错误；已知 benign 日志注明 |

## 3. 判定与证据

- 每轮结束把结果写入 `docs/reports/YYYY-MM-DD-dual-machine-long-run.md`，包含：日期、两端机器与系统版本、提交 hash、配置矩阵、A/B 各项勾选、关键 `stats` 行原文、RSS 曲线摘要、失败项与截图路径。
- **Pass**：A 轮全部勾选且 B 轮无 B.1/B.3/B.9 失败；B.2/B.4/B.5 不劣于既有基线。
- **Fail**：任一 A 项关键失败、或 B.1/B.3/B.9 失败、或出现窗口卡死/花屏无法恢复。
- 只有 A+B 全过，才把 `open-items` 中 gpu-raw / auto-hybrid-prores / Unicode / T2 熄屏 / T12 条目改为「已验证」，并评估是否把 `auto-hybrid-prores` 推为默认 Auto。

## 4. 止损与回滚

- 出现 WindowServer wedge / 显示器异常：立即停止，不再尝试任何虚拟屏模式切换，按 2026-12-07 事故流程处理。
- 出现永久花屏：切回 `--codec prores --transport tcp` 复现路径；保留日志与客户端最后一帧截图。
- 出现持续重连风暴：停服务端，检查 `bind` 候选与密钥指纹，不要盲目切 QUIC。
- 任一验收连败 3 次即停并如实汇报，禁止放宽标准或跳过项次过检。
