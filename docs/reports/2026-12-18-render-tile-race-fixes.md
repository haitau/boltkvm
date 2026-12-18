# 2026-12-18 默认 auto-hybrid-prores 洋红块/行切半：客户端渲染三处 P1 修复

来源：2026-12-18 对 `main`（`ce0749f`，clean）的审计结论「需修复 P1 后再收口」（P0: 0 · P1: 3 · P2: 0）。
现象：terminal 高频刷新处出现 4×4/8×8 洋红小块，`Tip:` 行被水平切半、交界残留洋红/灰色小块。现场客户端/服务端日志未取得，画面与三处代码缺陷的因果关系仍属**推断**；本报告只记录代码层已消除的竞态不变量与无头验证。

## 1. 修复内容

### 1.1 TilePatch 的 CPU `replace(region:)` → GPU staging + blit（本提交）

- `Renderer.drawHybrid` 不再在 `.patchesOnly` 路径由主线程直接 `baseTexture.replace(region:)`。新增 `TilePatchBlitUploader`：共享的 `.storageModeShared` staging 池、逐贴片 `MTLBlitCommandEncoder.copy(from:…)`、在 command buffer 的完成回调里归还 staging（与 `RawTileBlitUploader` 同构）。
- 编码顺序固定为 视频 pass → tile blit → raw blit → present，全部在同一个 command buffer：`inFlight=2` 的在途命令不再可能与本帧 CPU 写并发；整帧与更新贴片同帧落屏，不再拆两帧。
- `TilePatch` 矩形宽度任意（`bytesPerRow = w*4`，不同于 raw tile 恒为 256B 的 64×64 块）：staging 的每行跨度与每个贴片起点都按 256 字节对齐（`TilePatchBlitUploader.plan` 为纯函数）；越界/长度不符的贴片沿用旧路径的跳过语义。
- `HybridPassOrder` 改为 `.videoThenTileBlit` / `.videoOnly` / `.tileBlitOnly`，删除旧的 `.videoThenPatches` 串行重排队路径与 `.managed` 的 CPU→GPU `synchronize` 分支（`baseTextureManaged` 不再需要）。

### 1.2 解码帧与 `CVMetalTexture` 的生命周期（`e28a5da`）

- `drawHybrid` 与旧的 `draw(in:)` 的所有 completion handler 显式捕获 `pb`、`yRef`、`cRef`（含 render pass 创建失败仍 commit 的提前返回路径），GPU 完成采样后引用才释放，避免像素缓冲归还 VideoToolbox 池后被复写。
- `drawHybrid` 中的 `yRef`/`cRef` 提升到函数作用域，供两个 completion handler 捕获。

### 1.3 持久纹理编码丢整帧后的重锚定（`8940c72`）

- `VideoDecoder.configure` 的 `needsKeyframes` 从 `videoSubCodecIsHEVC` 扩展为 `videoSubCodecIsHEVC || usesTiles || usesGpuRawTiles`，覆盖 `autoHybridProRes` / `hybridProRes` / `hybrid444` / `gpuRawTile`；纯 `prores422` 仍不触发。
- 解码队列满 / VT 失败的 `noteFrameLost` 因此会走既有 300 ms 限流器上行 `requestKeyframe`，由服务端整帧重锚定。

## 2. 验证【事实】

| 命令 | 结果 |
|---|---|
| `swift build -c release` | Build complete |
| `./scripts/test.sh --filter "RawTileRendererTests\|DirtyRectCodecTests"` | Executed 55 tests, 0 failures |
| `./scripts/test.sh --filter HybridReanchorChainTests` | Executed 2 tests, 0 failures |
| `./scripts/test.sh` | Executed 450 tests, with 1 test skipped and 0 failures |
| `MTL_DEBUG_LAYER=1 ./scripts/test.sh --filter RawTileRendererTests.testTilePatch` | 3 tests passed，日志出现 `Metal API Validation Enabled`，无 validation 报错 |

新增无头回归：

- `TilePatchBlitUploader.plan`：行跨度/块起点 256 字节对齐、越界与长度不符贴片被跳过。
- `TilePatchBlitUploader` 真实 Metal 设备离屏往返：5×3、33×17、80×30、203×21 等任意宽度矩形逐像素一致；同一 command buffer 内后批覆盖前批重叠区；completion 后复用 staging 再写仍正确；staging 分配失败返回 false 且零写入、此前已编码批保留。
- `HybridPassOrder` 三分支 + 相等时间戳断言更新为 `.videoThenTileBlit` / `.tileBlitOnly`。
- `HybridReanchorChainTests.testDecodeFailureRequestsKeyframeForPersistentBaseCodecs`：`handleDecoded(status: -1)` 丢帧后 `autoHybridProRes` / `hybridProRes` / `gpuRawTile` 请求一次 `requestKeyframe`，窗内第二次丢帧被限流；`prores422` 不请求。

## 3. 未验证 / 限制【未经核实】

- 未取得现象发生时的客户端/服务端实时日志，无法确认当时是否刚发生 ProRes 回退或解码丢帧；被控端终端 App 自身渲染/ScreenCaptureKit 采集源瞬时异常无法排除。
- 无头测试不能实例化 `MTKView` / `NSWindow`（仓库红线），`drawHybrid` 的接线与 completion handler 生命周期、`fmain → blit → fcopy` 的实际呈现顺序只能由源码位置 + 纯函数钉住，未在真机窗口级跑通。
- 真机 `auto-hybrid-prores` 高频终端（含滚屏触发 ProRes 回退 → 小脏区切换）与 6K ProRes 连续滚动 + `MTL_DEBUG_LAYER=1` 压测未执行；现场洋红块/切半是否消失仍待真机确认。
