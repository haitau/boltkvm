# 发布流程（GitHub Actions + Releases）

推送版本标签后，GitHub Actions 会自动编译 `BoltKVM.app`、运行 `selftest` / `cryptotest`（完整 XCTest 由 `ci.yml` 在 `main`/PR 上执行）、打包带 SHA-256 校验和的 zip，并创建 GitHub Release。

## 日常发布

```bash
# Info.plist 中的版本号仅为默认值，CI 与本地构建都会盖章
git tag v0.20.3
git push origin v0.20.3   # 换成实际版本
```

`.github/workflows/release.yml` 执行步骤：

1. 运行 `swift build -c release`；
2. 运行 `boltkvm selftest` 与 `boltkvm cryptotest`（纯协议与加解密自测，无需系统 TCC 权限）；
3. 将 `BOLTKVM_VERSION`（标签去掉 `v`）与 `BOLTKVM_BUILD`（`GITHUB_RUN_NUMBER`）传给 `Packaging/build-app.sh`，由脚本写入 `Packaging/Info.plist` 的 `CFBundleShortVersionString` / `CFBundleVersion`；
4. 调用 `Packaging/build-app.sh` 组装 `dist/BoltKVM.app`，使用 `ditto` 压缩为 zip 并生成 `.sha256` 校验文件；
5. 若仓库配置了 `MACOS_CERT_P12` 密钥则使用 Developer ID 签名，否则回退 ad-hoc 签名；
6. 通过 `softprops/action-gh-release` 创建 Release，上传 zip 与 `.sha256` 并自动生成变更说明。

也可在 GitHub Actions 页面选择 Release 工作流手动触发（`workflow_dispatch`）。

发版前检查：

- `main` 的 CI 全绿；
- 本地构建的版本号已盖章：`build-app.sh` 默认使用 `Packaging/Info.plist` 的数值版本（当前本地开发版本 `0.30.1`）与提交数 `git rev-list --count HEAD`，CI 用 `BOLTKVM_VERSION`（标签）与 `BOLTKVM_BUILD`（运行号）覆盖；本地不再把 `git describe` 的 `0.20-29-g...` 直接写进 `CFBundleShortVersionString`，因为它不是合法的数值版本；
- 只给要发布的提交打 `v*` 标签，不要在普通提交上打标签。

**只推送 `main` 不会发布**：`release.yml` 只监听 `v*` 标签，普通提交只触发 `ci.yml`。因此日常合并、文档修正都不需要担心误发版；要发版时先确认 `main` 的 CI 全绿，再打标签。

## 版本号规则

- Git 标签：`v0.20.3`（发布名显示为 `0.20.3`，示例；实际按发布版本替换）；
- `CFBundleShortVersionString`：发布时用标签去掉 `v`（如 `0.30.0`）；本地开发默认随 `Packaging/Info.plist`（当前 `0.30.1`）；
- `CFBundleVersion`：CI 使用 `GITHUB_RUN_NUMBER`，本地使用提交数 `git rev-list --count HEAD`；两者不要求相同，比较版本时只看 `CFBundleShortVersionString`；
- 本地构建用 `CFBundleVersion`（提交数）区分最新代码；工作树有未提交改动时不会改变 `CFBundleShortVersionString`，避免产生 macOS 不接受的版本串。

## 持续集成（CI）

`.github/workflows/ci.yml` 在每次推送 `main` 或发起 PR 时执行：

1. `swift build -c release` 编译；
2. `scripts/test.sh` 跑全部 XCTest 单元测试（不写死数量；没有音频输出设备的机器会跳过
   音频回归项，GitHub 的 macOS runner 就属于这种）；
3. 运行 `selftest` 与 `cryptotest`；
4. 执行 `Packaging/build-app.sh` 组装应用并上传为构建产物（Artifact）。

CI 运行全部确定性 XCTest 套件（本地 `./scripts/test.sh` 全量执行；2026-12-20 当前基线 **464 项 / 1 skip / 0 失败**，没有音频输出设备的机器会跳过 1 条音频回归项，无 GUI 会话（锁屏）时另有 8 条 `InputChromeRoutingTests` 因无法设 key window 而 skip — 见 [音频设备报告](reports/2026-10-26-audio-no-output-device.md) 与 [open-items](plans/open-items.md)）。受共享 `macos-26` runner 高负载调度抖动影响，`ci.yml` 当前按家族临时 `--skip` **11 个**真实回环/真 socket 时敏用例（QUIC 真实回环 10 项 + helper 帧化 1 项，名单见 [open-items](plans/open-items.md)）；这 11 项由独立的 **`.github/workflows/nightly-loopback.yml`** 每日低峰定时复跑并支持 `workflow_dispatch` 发版前手动触发，避免长期退化为盲区，本地开发机仍全量执行。nightly 测试步骤带 `BOLTKVM_TEST_TIMEOUT_SCALE=4`（放大等待预算，不改行为断言）：2026-12-19 run `50544504738` 的 5 条失败全是等待预算超时，本地 scale=1/4 均 11/11 通过；**2026-12-21 push 后手动 dispatch run `50702013914` 仍 3/11 失败（等待预算 ×4 未治好，根因未确认）**，详见 [报告](reports/2026-12-20-quic-identity-and-nightly-budget.md) §4。

## 开发环境与工具链

CI（`.github/workflows/ci.yml`）与 Release（`.github/workflows/release.yml`）均使用 **`macos-26` runner**（因 T10 QUIC 引擎依赖 macOS 26 SDK 编译；应用部署目标仍为 macOS 15+）。本地开发机工具链可能更新（例如 Swift 6.4 / SDK 27），两者在类型检查与运行时行为上仍可能存在差异：

- 历史踩坑（旧 `macos-15` / Swift 6.1.2 时期）：`Sources/BoltKVMCore/InputCapture.swift` 的 14 项事件掩码或链在 6.1.2 上触发 `the compiler is unable to type-check this expression in reasonable time`，本地 6.4 不复现；改为事件类型列表 + `reduce` 折叠后通过，掩码值不变。详见 [报告](reports/2026-10-26-input-event-mask.md)。

实践建议：

- 不要写长串整数字面量的按位或/算术表达式，尤其是把 `1 << …` 与枚举转换混在一起；先收集到数组再用 `reduce` 折叠；
- 本地编译通过不代表 CI 通过；遇到只在 CI 出现的类型检查超时，可下载对应的 swift.org 工具链加最小类型桩复现，避免盲改；
- 以 CI 结果作为发布门槛，本机 SDK 较新时尤其如此。

## 签名与公证限制

| 签名方式 | 前提条件 | 运行表现 |
|---|---|---|
| ad-hoc（无稳定证书时回退） | 无需配置密钥 | 下载后带有隔离属性，首次需右键「打开」或执行 `xattr -dr com.apple.quarantine /Applications/BoltKVM.app` |
| Developer ID | 配置证书相关 Secrets | 具备开发者签名身份，但仍未公证 |
| Apple 公证（Notarization） | 需开启 Hardened Runtime | **当前不支持** |

**不支持公证的原因**：Apple 公证强制要求开启 Hardened Runtime（`--options runtime`），但实测开启 Hardened Runtime 后，进程调用私有 `CGVirtualDisplay` 接口创建虚拟显示器会被系统拒绝。为保证无头被控端正常创建虚拟屏，打包脚本默认关闭 Hardened Runtime（可通过 `BOLTKVM_HARDENED_RUNTIME=1` 显式开启）。

## 本地重编译与 TCC 权限保持

macOS 的 TCC 权限（屏幕录制、辅助功能、本地网络）绑定应用的签名身份。使用 ad-hoc 签名时，每次重编译都会改变二进制的 `cdhash`，导致系统将其视为新应用并要求重新授权。

本地开发时，建议生成稳定的自签名代码签名证书：

```bash
./scripts/make-signing-identity.sh
BOLTKVM_CODESIGN_IDENTITY="BoltKVM Local" ./Packaging/build-app.sh
```

使用固定证书签名后，重新编译不会丢失已授予的 TCC 权限。

## 可选仓库密钥（Secrets）

| Secret 名称 | 用途 |
|---|---|
| `MACOS_CERT_P12` | Base64 编码的 Developer ID 证书（`.p12`） |
| `MACOS_CERT_PASSWORD` | 证书导入密码 |
| `MACOS_SIGN_IDENTITY` | 签名标识名，默认 `Developer ID Application` |

未配置上述密钥时，发布流水线自动回退为 ad-hoc 签名；本地 `build-app.sh` 优先使用 `BoltKVM Local` 稳定证书，找不到才回退。
