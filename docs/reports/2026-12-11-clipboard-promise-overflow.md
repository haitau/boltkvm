# 剪贴板大条目粘贴必失败（Offer totalBytes 与实际传送字节不符）

- 日期：2026-12-11
- 触发：用户反馈"Pro 复制内容贴不到 mini"，~1 MB 图片双向失败，文本正常
- 影响：v0.20.x（自 12-08 `ccaf9f8` promise 方言上线起），TCP/QUIC 同路径
- 修复：`273e609`（v0.20.3 发布）

## 现象与根因

对端日志失败链（两端一致，累计 7 次）：

```text
clipboard: applied offer N, 0 inline + 1 on demand (998251 B)
clipboard: requesting transfer N on paste
clipboard: promise N overflowed its declared size; cancelling
clipboard: lazy fetch of transfer N failed or timed out
```

发送端同一传输的实际日志：`promise N delivered, 998269 B`——**多出恰好 18 字节**。

【事实】根因是声明与传送用了两个不同的"大小"：

- Offer 的 `totalBytes` = 各 promised 条目**裸数据之和**（`entries.reduce { $0 + $1.data.count }`）；
- `fulfilDataPromise` 实际传送的是这些条目的 **`ClipboardBundle` 编码**（2 B 版本/计数头 + 每条目 2 B UTI 长度 + UTI 字符串 + 4 B 数据长度）；
- 接收端 `IncomingPromise` 以声明值为重组上限（`append` 超限即 false → cancel）。

字节数验证：`public.png`（10 字符）→ 2 + 2 + 10 + 4 = **18**；`public.utf8-plain-text`（22 字符）→ 2 + 2 + 22 + 4 = **30**。与日志差值逐一吻合。

【事实】文本类一直正常：小表示走 inline（≤256 KiB），不经懒拉取，所以该不一致自 12-08 引入后未被发觉。与 TCP/QUIC 无关（promise 方言骑 `.clipboard` 包，代码同路径）；用户切 TCP 后首次粘贴大图才暴露。

## 修复

`sendItemPromise` 一次性编码 promised bundle，`Offer.totalBytes`、data 帧 `total`、`promisedItems` 存量三处同源：

```swift
let promisedBundle = promisedEntries.isEmpty ? nil
    : ClipboardBundle(entries: promisedEntries).encode()
let offer = PromiseFrame.Offer(..., totalBytes: Int64(promisedBundle?.count ?? 0), ...)
if let promisedBundle { promisedItems[id] = PromisedItem(source: .bundleData(promisedBundle)) }
```

与旧接收端互通：旧接收端只把 `totalBytes` 用作重组上限，新发送端声明变准后旧接收端同样恢复正常（单向部署即可修单方向粘贴）。

## 验证

复现/验证命令（两端 0.20.3、TCP 会话、真实雷雳桥）：

```bash
# Pro → mini：620,000 B 文本（> 256 KiB 内联阈值，必走懒拉取）
python3 -c "open('/tmp/clip-a.txt','w').write(('X-'+'0123456789abcdefghijklmnopqrstuvwxyz'*18000)[:620000])"
pbcopy < /tmp/clip-a.txt && sleep 3
ssh mini 'pbpaste | wc -c; pbpaste | md5'          # pbpaste 触发对端懒拉取
# mini → Pro 反向：630,000 B，同法
```

【事实】结果：

| 方向 | 发送 | 接收 | MD5 | 对端日志声明值 |
|---|---|---|---|---|
| Pro → mini | 620,000 B | 620,000 B | `3f1c86b4…` 一致 | `620030 B`（含 30 B bundle 头），无 overflowed |
| mini → Pro | 630,000 B | 630,000 B | `428d0dd5…` 一致 | `630030 B`，无 overflowed |

测试强化（`ClipboardTests.testOversizedItemGoesAsPromiseOfferWithoutBytes`）：断言从裸数据之和改为 bundle 编码字节数，并按真实接收路径用 `IncomingPromise(id:totalBytes:)` 逐片重组，断言每片不溢出、完成时与 bundle 逐字节一致——旧代码在该断言下必然变红。

## 未经核实

- 图片表示（PNG/TIFF 载荷）与 QUIC 面未单独实测：与已验证的大文本同走 `bundleData → data 帧 → IncomingPromise` 路径，仅 UTI 字符串不同【推断】。
