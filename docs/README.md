# 文档索引

## 用户与运维指南

| 文档 | 内容 |
|---|---|
| [user-guide.md](user-guide.md) | 应用模式、权限与本地稳定签名、色彩模式、远端快捷键、音频隔离、剪切板同步与排障 |
| [cli-and-ops.md](cli-and-ops.md) | `boltkvm` CLI 参数、诊断自测命令、长跑脚本与重启故障恢复 |
| [known-limitations.md](known-limitations.md) | 已知限制、网络/带宽边界、硬件编码要求与安全模型说明 |
| [releasing.md](releasing.md) | 发布流程、CI、签名与公证机制及工具链注意事项 |

## 设计、决策与实测记录

| 目录 | 内容 |
|---|---|
| [`design/`](design/) | 目标、约束、已验证事实、方案空间与里程碑；入口是 [project-charter.md](design/project-charter.md) |
| [`plans/`](plans/) | 当前 [未完成事项](plans/open-items.md) 与已完结历史计划归档（[`plans/archive/`](plans/archive/)） |
| [`adr/`](adr/) | 架构决策记录（ADR 0001–0007），一次决策一篇；入口是 [ADR 索引](adr/README.md) |
| [`reports/`](reports/) | 验证报告与各版本发布记录；入口是 [报告索引](reports/README.md) |
| [`assets/`](assets/) | 架构图（中英文 2× PNG + 对应 SVG 源）与图标资源 |
| `_scratch/` | 本地草稿与 agent 运行产物，已加入 `.gitignore`，不入库 |

根目录入口：[README.md](../README.md) · [README_EN.md](../README_EN.md) · [AGENTS.md](../AGENTS.md) · [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md)

## 写作约定

- 公开文档写给贡献者看：不写个人语气、内部代号、机器地址、密钥或安全配置细节。
- 一次决策一条 ADR；原始讨论与对话日志不入库。
- 验证报告必须包含可复跑的命令与原始输出；结论区分【事实】【推断】【未经核实】。
- 架构图的源文件是 `assets/architecture-zh.svg` / `architecture-en.svg`；改内容后运行 `scripts/render-architecture.sh`（需 `rsvg-convert`）重生成同名 2× PNG，不要只改 PNG。
- 改完文档运行 `./scripts/check-docs.sh`：检查相对链接、报告索引、ADR 索引与架构图源文件是否齐全。
- 2026-10-26 之前的历史报告在文档审计中补了「证据分级」；原始日志未入库的项标为【未经核实】，不补写无法复跑的命令。
