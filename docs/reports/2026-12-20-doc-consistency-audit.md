# 2026-12-20 文档一致性审计与系统架构图重绘

- 基线：`1250a72`（2026-12-20 10:18 工作树干净，origin 同步）。
- 方法：以当前代码（`Sources/` 与 `Tests/`、`.github/workflows/`）为准，逐篇通读根 README 中英、`docs/README`、`user-guide`、`cli-and-ops`、`known-limitations`、`releasing`、`design/project-charter`、`adr/README`、`open-items`、`reports/README` 与全部相对链接；重画中英文架构图。
- 验证命令：`./scripts/check-docs.sh`（新增：相对链接存在性、报告/ADR 索引覆盖、架构图 SVG 源齐全）；`swift build -c release`；`./scripts/test.sh`。

## 1. 修正的问题

| 位置 | 原问题 | 修正 |
|---|---|---|
| `docs/releasing.md` | 本地测试基线写「v0.30.1 基线 446 项」；CI `--skip` 写「9 个」「QUIC 8 项」 | 改为 **458 项 / 1 skip / 0 失败**（2026-12-20 实测）；skip 名单 **11 个**（QUIC 真实回环 10 + helper 帧化 1）；补 nightly 门禁当前也失败（run `50544504738`） |
| `docs/plans/open-items.md` | 顶部更新日期/表头仍 12-18；「当前 457 项」；缺 nightly 现状；§1.1 末句「本轮只跑了 10 分钟冒烟」 | 日期→12-20；458 项；新增 **nightly 回环门禁稳定化（仍红）** 行并写 3 个失败用例；覆盖范围改成 300s + 8h；历史行「450 项」标为当时基线 |
| `README.md` / `README_EN.md` | 「8h 完整窗口见 open-items」已过期；把 `14.5 ms` 与 25–27 ms 解码列在一起未区分；未提滚动 stats | 稳定性行替换为 8h auto-hybrid 结果（28800.79s、SLO 480/480、0 重连、RSS +13.5%/−57%、运行期 0 丢）并链接 8h 报告；p95 14.5 标为静置长验；加 `stats.win` / `BOLTKVM_STATS_JSONL` 指引；GUI 渲染补 `displaySyncEnabled` 默认开 |
| `docs/design/project-charter.md` | 状态行仍把 8h 列为待办；§7 解码延迟行/帧率/稳定性未含 8h；§6 技术事实第 4 条的「6K HEVC 无法 60fps」与 ADR-0003 的 2026-12-04 注记冲突；§8 渲染未提 TilePatchBlitUploader、监控仍写旧「每 2 秒均值」 | 状态→12-20 并标 8h 完成；§7 拆分「解码 25.4–27.0 ms（10-23）」与 `render.win` 的 14.5/36.7 ms（更正归行）；补 8h 帧率/稳定性；HEVC 事实补 M5 Pro 58.8fps/20.6ms 注记；渲染补 `TilePatchBlitUploader`；监控改 `stats.win` 2s/60s + JSONL |
| `docs/reports/README.md` | 缺 4 篇新报告的索引行 | 补 `ci-flake-fixes`、`night-rolling-stats-and-rendering-validation`、`quic-identity-keychain-pollution`、`auto-hybrid-8h-soak` |
| `docs/user-guide.md` | Auto 档证据只有 3h50m 15 ms | 补 8h 60fps 动态 p95 36.7 ms / SLO 480/480 |
| `docs/known-limitations.md` | gpu-raw 高动态建议只提 `--codec hybrid` | 补默认 `auto-hybrid-prores` |
| `docs/reports/2026-12-18-ci-flake-fixes.md` | 正文「当前 9 条 skip」与 §6 的 11 矛盾 | 两处加「本文写就时为 9；12-19 补至 11（§6）」，只改归属不改结论 |
| `docs/reports/2026-12-20-auto-hybrid-8h-soak.md` | 末尾仍写 drop-ratio「待开修复」；缺复跑命令 | 标明 `1250a72` 已修；新增 §8 可复跑 grep/awk 命令（含 `grep -c '^render\.win elapsed='` 480 窗等） |

## 2. 系统架构图（重画）

旧图为 2880×1728 PNG 且无源文件，内容与现状不符：渲染框写「无 vsync 等待」、只列 `RawTileBlitUploader`，页脚只有 3h50m 14.5ms 与 65s 410.9MB。

- 新增 **`docs/assets/architecture-zh.svg` / `architecture-en.svg`** 作为源（1440×748 viewBox），由 `scripts/render-architecture.sh`（`rsvg-convert -w 2880 -h 1496`）重生成同名 2× PNG；`docs/README` 记明「不要只改 PNG」。
- 内容更新：
  - 渲染：`baseTexture + RawTileBlitUploader / TilePatchBlitUploader`；「到帧即时 draw() + displaySyncEnabled 默认开（防撕裂）」，删去「无 vsync 等待」；
  - 服务端编码策略：补「每 2 s 滚动窗 stats.win：encLat p50/p95/p99 · queue · inFlight」；
  - 页脚：加「8h 长跑（60fps 动态）SLO 480/480 / 0 重连 / p95 36.7 ms / 2026-12-20」「6K 内存（8h 长跑）RSS +13.5% / server −57% / 65s ProRes 峰值 410.9 MB」，版本 chip 改 `v0.30.1 · 2026-12-20`；
  - 其余模块（QUIC 四流、20B 帧头、TCP/T12、Clipboard、CGEvent 等）与代码逐项核对无误。

## 3. 验证输出（事实）

- `./scripts/check-docs.sh`：`docs check OK: 373 relative links, 64 reports, 7 ADRs`（加入本报告后）。
- `swift build -c release`：`Build complete! (15.74秒)`。
- `./scripts/test.sh`：`Executed 458 tests, with 1 test skipped and 0 failures (0 unexpected) in 51.704 (51.736) seconds`（GUI 解锁在线环境；锁屏时另有 8 条 InputChrome skip）。
- `scripts/render-architecture.sh`：两张 PNG 均 2880×1496，已目视检查中英文无溢出/重叠。

## 4. 未验证 / 后续

- 未逐个重测历史报告的数值；只做「与当前代码/最新报告冲突」的校订，快照类历史报告保留原文（如 12-18 之前的 9 skip、439/450/457 等历史基线属当时事实）。
- `docs/user-guide.md`、`cli-and-ops.md` 逐条标志/环境变量核对通过（脚本比对 env 名与 Sources 无缺），未做逐句文字润色。
- 还发现（未本轮改）：nightly 门禁 run `50544504738` 仍 3 项失败，已在 open-items 新行记录。
