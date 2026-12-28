# 2026-12-28 剪贴板 8 小时长跑（文本 + PNG 图片，0.30.1 / 510）

- 背景：2026-12-27 的 8 小时剪贴板长跑只覆盖文本；本次为 [clipboard-soak.sh](../../scripts/clipboard-soak.sh) 增加 `--images` 后补跑双向 PNG 图片路径。
- 结论【事实】：双端 0.30.1 (510)、GUI 会话在线；**481 轮 / 6734 项检查全部通过，0 失败**，其中图片检查 962 项（每轮双向各 1 张）；当前会话日志 0 断开。

## 改动

- `scripts/clipboard-soak.sh`（提交 `4849aa6`）：新增可选 `--images`。
  - 每轮本地生成两张 420×420 随机 PNG（约 530 KiB，>256 KiB，走 promise 懒拉取）；
  - 通过 `osascript` 写入系统剪贴板，对端读回后按 SHA-256 逐字节比对（覆盖双向）；
  - 文本检查保持原有 12 项（8 个方向/重复值 + 双向 300 KiB 文本 + 双向连续复制两次）。
- 本报告期间使用的安装包：`0.30.1 (510)`，对应提交 `4849aa6`（两端相同）；签名身份未变、TCC 授权保留。

## 验证【事实】

冒烟（部署 510 后）：

```bash
./scripts/clipboard-soak.sh --peer <SSH主机> --images --iterations 1 --interval 1
```

```text
iter=1 local image promise -> peer                          ok
iter=1 peer image promise -> local                          ok
pass=14 fail=0 total=14
```

8 小时长跑：

```bash
./scripts/clipboard-soak.sh --peer <SSH主机> --images --interval 60 --minutes 480
```

```text
started_utc=2026-12-28T13:15:17Z
local_build=510 peer_build=510 interval_s=60 minutes=480
finished_utc=2026-12-28T21:15:43Z
iterations=481
pass=6734
fail=0
total=6734
first_failure=none
```

- 运行时间约 8 小时 0 分 26 秒；每轮 14 项，合计 `481 × 14 = 6734`。
- 当前会话日志 `window: closed by user` / `session: … reconnecting` / `client disconnected` 计数为 **0**；长跑结束时两端进程与虚拟屏会话保持在线。
- 主控端 App RSS：长跑开始 258,032 kB → 结束 165,840 kB；未见随轮次单调增长。被控端 helper RSS 在约 187–250 MiB 间波动（视频编码负载混合，不是本报告的剪贴板独立观测目标）。
- 图片字节校验：每轮的 PNG 读回均与发送端源文件 SHA-256 完全一致（`pass=6734` 中包含 962 项图片校验）。

## 复跑注意事项

- 依赖本机 `python3`、`osascript` 以及对端 SSH 可执行 `osascript` 的登录会话粘贴板；脚本只记录长度与 SHA-256，不落剪贴板内容。
- 测试会写入/覆盖两端系统剪贴板；跑完后已清空两端剪贴板。
- 每轮 14 项检查、间隔 60 秒；可按需调整 `--minutes` / `--interval`。

## 未覆盖 / 后续【未经核实】

- 图片路径已真机长跑；**文件/目录剪贴板**仍只有单元测试覆盖（重复文件 Offer 重绑定、流式 SHA-256、整批落盘），未纳入本脚本。
- 未覆盖睡眠/唤醒、网络中断重连期间的剪贴板行为；未测旧版本对端兼容。
- 并发 send pump 的 `overlap` 诊断日志在本次运行中未出现。
