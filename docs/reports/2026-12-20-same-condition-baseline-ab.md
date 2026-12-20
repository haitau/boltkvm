# 2026-12-20 同条件 60fps A/B：12-18 渲染修复前后（render p95 36.7 vs 14.5 的尾巴）

- 背景：8h soak 的 render p95 36.7 ms 与 3h50m 静置基线 14.5 ms 负载不同（屏幕亮+60fps pattern vs 锁屏静置 6.5fps），不能宣称同条件不劣。
- 做法：用 **同一条件**（屏幕亮、6K、auto-hybrid-prores、TCP、`--render --input`、noise+384px 移动红块 60fps、120 s）顺序跑两版：
  - 基线 `ce0749f`（12-18 三处渲染 P1 修复之前：TilePatch staging blit / 持帧到命令完成 / 丢整帧重锚定）；
  - 当前 `3c75b09`（含 12-18 修复、滚动统计、QUIC 身份、面板、剪贴板 UI 等）。
- 两边都是同一台 mini（M4 Pro）server + laptop（M5 Pro）client，同一条雷雳桥，`caffeinate -isud` 保持屏幕点亮。

## 结果【事实】

| 版本 | 时长 | render p50 | render p95 | max | SLO | server encLat p50 / send p50 |
|---|---|---|---|---|---|---|
| 基线 `ce0749f` | 120 s | 17.5 ms | 17.9 ms | 45.6 ms | 2/2 | （旧版无 stats.win；legacy 行） |
| 当前 `3c75b09` | 120 s | 17.6 ms | 18.0 ms | 136.6 ms | 2/2 | 10.6 ms / 0.42 ms |

- 同条件下**没有回归**：p50 17.5→17.6 ms、p95 17.9→18.0 ms（+0.1 ms），SLO 2/2 两边都通过；client 帧数 7181 / 7183，fps 59.5。
- 与 8h soak 的 36.7 ms 差距来自运行状态而非版本回归：本次两个版本都在 18 ms 档；此前同版本 35 s 运行也见过 31.6/32.4 ms（[6k-ab-and-visual](2026-12-20-6k-ab-and-visual.md) §4），说明绝对值随状态波动，单次绝对值不足以判定优劣——**A/B 同条件同状态才有意义**。
- 局限：120 s、单轮顺序 A/B（非交错重复）；max 136.6 ms 的尖峰出现在当前版（基线 45.6），未归因，p95 与 SLO 不受影响。

## 复跑

```bash
git worktree add /tmp/boltkvm-baseline ce0749f && (cd /tmp/boltkvm-baseline && swift build -c release)
/tmp/boltkvm-baseline/scripts/deploy-app.sh mini
/tmp/boltkvm-baseline/.build/release/boltkvm client --host 10.0.20.2 --port 7474 --transport tcp \
  --render --input --reconnect --seconds 120 --request-size 3008x1692 --request-quality 1
# 恢复当前版：./scripts/deploy-app.sh mini；再跑同一命令（当前 .build/release/boltkvm）
```
原始日志在 `/tmp/ab/baseline-noise-120-*.log` 与 `/tmp/ab/current-noise-120-*.log`（未入库）。
