# 2026-12-30 Release runner 排队失败与自托管修复

## 1. 结论

`v0.31.0` 的 GitHub Release 两次失败**不是本机与远端 CI 的编译环境差异**，也不是代码/签名错误：

- 两次 Release job 都是 `runner_name=""`、`steps=0`，在 GitHub-hosted `macos-26` 队列等待 15 分钟后被取消，**根本没有分配到 runner**；
- 同一时间窗口的 main CI 在 `macos-26` 上成功（4m23s）。

根因是 GitHub-hosted macOS runner 容量/排队；与仓库代码无关。为避免复发，本次做了三件事：

1. 在 Pro 开发机上注册自托管 runner（标签 `boltkvm-release,boltkvm-loopback,boltkvm-ci`），固定使用本机 Xcode 27.3 工具链；
2. Release/CI 工作流支持仓库变量 `RELEASE_RUNNER` / `CI_RUNNER` 切换到自托管 runner（默认仍可回退 hosted `macos-26`）；当前已设为 `boltkvm-release` / `boltkvm-ci`；
3. 新增 `scripts/release.sh` 本地发布脚本（构建、测试、打包、tag、push、`gh release`），完全不依赖 GitHub-hosted macOS runner。

同时修掉自托管 runner 暴露出的一个真实环境差异：runner 在本机时 `Packaging/build-app.sh` 会自动选中 `BoltKVM Local` 证书，但 LaunchAgent 无法访问登录钥匙串，报 `errSecInternalComponent`。CI/Release 打包步骤已显式固定 `BOLTKVM_CODESIGN_IDENTITY=-`（ad-hoc）；Release 的可选 Developer ID 步骤仍可在配置证书时重新签名。

## 2. 失败证据

```text
run 52651571664 (v0.31.0, push tag)
  attempt 1: job 162937843531, labels=["macos-26"], runner_name="", steps=0,
             queued 01:06:03Z -> cancelled 01:21:05Z
  attempt 2: job 162945330216, labels=["macos-26"], runner_name="", steps=0,
             queued 01:21:40Z -> cancelled 01:36:42Z
run 52650875990 (main CI, 22e16a8, macos-26): success, 4m23s
```

同一提交 `22e16a8` 的 main CI 已通过 build、确定性 XCTest、selftest、cryptotest 与打包，说明 Release 不是编译/测试失败。

## 3. 修复与配置

### 3.1 自托管 runner

- 位置：Pro 开发机 `~/actions-runner`（用户级 LaunchAgent，`./svc.sh install && ./svc.sh start` 常驻）。
- 标签：`boltkvm-release`、`boltkvm-loopback`、`boltkvm-ci`（另有 GitHub 自动标签 `self-hosted, macOS, ARM64`）。
- 工具链：`~/actions-runner/.env` 固定 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`（Xcode 27.3 / Swift 6.4.4），与本机 `scripts/test.sh`、`Packaging/build-app.sh` 使用的工具链一致。
- 安全边界：只跑可信的 tag/manual 工作流；`CI_RUNNER` 设为自托管后，fork PR 被 `ci.yml` 的 job 条件跳过，不会在本机执行不受信 PR 代码。删除仓库变量即可回退 GitHub-hosted。

注册命令（token 不入库）：

```bash
gh api -X POST repos/haitau/boltkvm/actions/runners/registration-token --jq .token
cd ~/actions-runner
./config.sh --unattended --url https://github.com/haitau/boltkvm \
  --token <token> --name shawn-pro --work _work \
  --labels boltkvm-release,boltkvm-loopback,boltkvm-ci --runnergroup Default
printf '%s\n' 'DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer' > .env
./svc.sh install && ./svc.sh start
```

### 3.2 仓库变量与工作流

```bash
gh variable set RELEASE_RUNNER -b boltkvm-release -R haitau/boltkvm
gh variable set CI_RUNNER -b boltkvm-ci -R haitau/boltkvm
```

- `release.yml`：`runs-on: ${{ vars.RELEASE_RUNNER || 'macos-26' }}`；
- `ci.yml`：`runs-on: ${{ vars.CI_RUNNER || 'macos-26' }}`，自托管模式下跳过 fork PR；
- 两个工作流的打包步骤都显式 `BOLTKVM_CODESIGN_IDENTITY: "-"`；
- `loopback-selfhosted.yml` 的注释更新为 Pro runner 已注册。

回退命令：

```bash
gh variable delete RELEASE_RUNNER -R haitau/boltkvm
gh variable delete CI_RUNNER -R haitau/boltkvm
```

### 3.3 本地发布脚本

`scripts/release.sh <version>`：

- 要求工作树干净、`main` 与 `origin/main` 同步、`Packaging/Info.plist` 版本匹配、tag 不存在；
- 执行 release 构建、`./scripts/test-ci.sh`、`selftest`、`cryptotest`；
- 用 `BOLTKVM_VERSION` / `BOLTKVM_BUILD` 盖章并打包 `out/BoltKVM-<version>.zip` + `.sha256`（默认 ad-hoc，可用 `BOLTKVM_CODESIGN_IDENTITY` 覆盖）；
- 打 tag、push main/tag、`gh release create --generate-notes`；
- `--dry-run` 只构建/测试/打包；`--skip-tests` 仅供非正式包。

## 4. 验证

| 验证 | 结果 |
|---|---|
| 自托管 CI（`52657059565`） | **成功 1m55s**：build、确定性 XCTest、selftest、cryptotest、ad-hoc 打包全部通过；`runner_name=shawn-pro` |
| 自托管 loopback（`52657367414`） | **成功 49s**：11 项真实回环/socket 用例通过 |
| 自托管 Release（`52657545809`，`workflow_dispatch version=0.31.0`） | **成功 57s**：构建、自测、打包、上传、发布全部通过；替换了此前手动发布的 v0.31.0 资产 |
| 最终 Release 资产 | `BoltKVM-0.31.0.zip` 2,411,318 B，SHA-256 `2f287c37dc423bc4f0433454aa1e95cc6476f4cf4ded3de68996a34da389f865`；下载后 `shasum -c` OK |
| 本地发布脚本 `scripts/release.sh 0.31.0 --dry-run` | **成功**：Xcode 27.3 工具链，确定性套件 461 项 / 2 skip / 0 失败，selftest/cryptotest 通过，打包 `0.31.0 (524)` ad-hoc zip（仅 dry-run，未 push/release） |
| 最终 main CI（`52657978923`，`e8a98b1`） | **成功 1m59s**：自托管 Pro runner，build/测试/自测/ad-hoc 打包全部通过 |

第一次自托管 CI（`52656722466`）在打包步骤失败，错误为 `errSecInternalComponent`：本机 `BoltKVM Local` 证书被自动选中但 LaunchAgent 无法访问登录钥匙串；固定 ad-hoc 后复跑通过（`52657059565`）。

## 5. 后续规则

- 发布优先用 `scripts/release.sh <version>`；需要 GitHub Actions 发布时确认 Pro runner 在线（`gh api repos/haitau/boltkvm/actions/runners`）。
- 需要真实 macOS 环境/回环的验证继续走本地或自托管；hosted `macos-26` 只做确定性套件（当前默认回退，不再作为 Release 的唯一路径）。
- 自托管 runner 的 `.env` 是工具链一致性的关键；升级 Xcode 后同步修改并重启 `svc.sh`。
