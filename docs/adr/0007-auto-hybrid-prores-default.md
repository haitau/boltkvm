# ADR-0007：auto-hybrid-prores 为默认编码

- 状态：已接受（2026-12-18）
- 背景决策：[ADR-0003](0003-prores-422-primary.md)（ProRes 422 为默认）确立于项目早期，当时只有整帧编码一条路。`auto-hybrid-prores`（codec id 6）在 0.20.4 后作为 opt-in 原型落地，本 ADR 记录其转为默认的决策。

## 决策

被控端默认编码由 ProRes 422 整帧改为 **auto-hybrid-prores**（GPU 精确差分 64×64 脏块 → LZ4 → `tileFrame`，超预算动态回退 ProRes 422 整帧重锚定）：

- GUI「会话档位」Auto 档映射 `auto-hybrid-prores` / 原生像素；`Prefs.serverCodec` 缺省与 CLI `--codec` 缺省同步切换。
- `--codec prores` 保留像素完美整帧路径（ADR-0003 场景不变）；旧安装已存储的显式档位/codec 不被升级改写，重选档位才落新默认。
- 回退语义不变：整帧经 `onEncoded` 确认入队才 seed 基线；脏块分片原子入队才 commit；溢出/拥塞走整帧重锚定。

## 依据（双机实测，[长验报告](../reports/2026-12-16-dual-machine-long-run.md)）

| 指标 | auto-hybrid-prores（B2，3h50m 夜间） | ProRes 422（B1，3h55m 夜间） |
|---|---|---|
| render p50 / p95 | **8.4 / 14.5 ms** | 27.7 / 29.1 ms |
| SLO 窗口 | 230/230 全命中 | 235/235 全命中 |
| 服务端丢帧 | 0（采样段） | 0.06% |
| tiles encLat | 7.7 ms | —（整帧 12.8 ms） |
| RSS | 稳态无增长 | 稳态无增长 |

10 分钟冒烟矩阵（A5）与夜间长验（B2）均通过；回退震荡治理（软超两帧滞回 + 日志限频 + 分桶统计）在同轮验证有效。

## 后果

- ProRes 硬编引擎要求不变（回退帧仍为 ProRes 422）：基础款 M1/M2/M3 维持 HEVC 建议路径。
- 旧客户端（解不出 codec 6 的 version）无法使用默认档：须升级双端；服务端可显式 `--codec prores` 暂回旧路径。
- 旧默认组合（prores+pixel）在面板仍显示 Auto 档（显示连续性），重新选档才写入新默认 codec。
- 码率特性变化：静态/低动态场景由 LZ4 贴片主导（较 ProRes 整帧降约 20 倍），大幅动态回退 ProRes 整帧——与 hybrid 系列一致。
- `hybrid-prores`（Quality 档，4:4:4 无损脏矩形）保留：色度/无损需求与 GPU 差分通路定位不同，不做合并。
