# 2026-12-16 审计修复链三轮审核（0c8e1b4..1be7108）

- 审核时点：`1be7108`（fix(client): GUI 会话不再持有 display-sleep 断言），共 11 个本地提交、56 文件 +2226/−125。
- 方法：全量复跑验证（编译/测试/自检）+ 四分区并行深审（剪贴板与主机持久化、传输与运行时、编码管线、输入与 GUI），每条 finding 均核对当前完整代码而非仅 diff；关键 P1/P2 由主审二次复核证据。
- 本报告只记录审核结论与证据，**不包含任何代码修复**；待修清单见 §3。

## 1. 复跑验证【事实】

| 命令 | 结果 |
|---|---|
| `swift build -c release` | Build complete（仅既有 warning：`main.swift:69` 未使用变量、CLT 链接路径） |
| `./scripts/test.sh` | `Executed 423 tests, with 1 test skipped and 0 failures`（55.4s，与 `1be7108` 提交正文声称的 423/0/1 一致） |
| `.build/release/boltkvm selftest` | `SELFTEST OK`（含 format 9/12/13/100 截断拒绝） |
| `.build/release/boltkvm cryptotest` | `PASS`（2000 帧 + 6/8 篡改用例；aes-gcm seal 0.475ms/4MB） |

合规检查【事实】：

- 提交规范 11/11：`类型(范围): 中文摘要`，正文均有「为什么 / 验证了什么 / 未验证」。
- 泄密扫描：diff 中仅有测试用 TEST-NET 文档地址（192.0.2.x），无真实机器地址、密钥、token。
- 文档同步：user-guide / known-limitations / cli-and-ops / ADR-0004 / open-items 声明与代码抽查一致（旧 ditto zip/flat 清单路径在 Sources/ 中确为零命中；Info.plist 与 releasing.md 均为 0.20.4）。

## 2. 已验证为正确的核心修复【事实】

1. **剪贴板（1042190 / ebd1ee2 / b991fcc / 6002fdd）**：指纹改 bundle SHA-256 + `BKVM-SHA256` 域分隔、不含 transferID；Promise 闸门在等待结束无条件释放 + `completedDataPromises` 缓存 + 新 Offer 全清，无永久锁死路径，全部访问点在剪贴板串行队列内；多根两阶段 rename 全程同卷、缺失根预检先于落位、失败回滚；`HostSecrets.set` 六个失败分支旧密钥均完好、applyEditor 失败不落引用；附近主机 `nearbySavedHost` 两调用点语义一致；缺密钥早退补 `endSessionActivity`+主线程 `onEnd`。三个有测试的修复均可回退变红。
2. **传输/运行时（1be16eb / 8ddde49 / 5cf58c9 传输部分）**：drain 许可「仅 `.success` 才 signal」修复了许可从 1 膨胀到 2 的编码顺序门禁破坏，测试构造「占用→超时→归还后仅能再取一次」真钉住；bind `initialized`+defer 覆盖 socket() 后一切抛出，BindRetryTests 64 次真实 EADDRINUSE + fd 扫描；`stop()` 顺序（旗标→stopCapture→采样队列 `sync {}` 屏障→拆资源）屏障确实等在途回调退出，VT onEncoded 触达的状态均活得比 stop() 长；QUIC `waitConnection`「回收 dead.count 个 + continue 重查」不变式成立（锁外 signal ⇒ 吃掉许可蕴含 append 可见），signal 有界。
3. **编码主线（d6ad385 / 9ea257f / 5cf58c9 编码部分）**：整帧 seed 门禁与脏块原子入队的不变量在常规路径全部成立；`gpuRawHasBaseline`/`autoHybridHasBaseline` 5cf58c9 后全仓 grep 无裸读写；feedTimes 只在确定走 tiles 时消费（有真实 Metal+VT 测试）；`sendTileChunks` 分片全丢不虚增 FPS（有测试）；线格式 append-only 属实（codec 6、`unicodeText(13)` 仅追加，旧 codec 0–5 与 PacketType 17 语义零改动，旧端忽略 Offer 尾随 digest——`WireReader.bytes` 越界返回 nil 保证旧 Offer 解码不失败）；内存分配点逐个核对，LZ4 scratch 由 Server 级 `DirtyRectEncoder` 池化，无泄漏路径。
4. **输入/GUI（80adffc / 1be7108 / 5cf58c9 输入部分）**：UTF-16 分块单步回退数学上绝不切开代理对（[HS,LS] 交替已推演）；fail-closed parse 双侧对称（拒绝不截断，无越界 trap、无崩溃路径）；注入授权与既有 action 同面（`.cghidEventTap` + PostEvent 门禁 + 60s 监控），`unicodeTextInjector` 无线上暴露点；GUI 写回拆分后 `settingsChanged` 只写尺寸/端口，`SessionProfileTests.testPortChangeNeverOverwritesAdvancedCodec` 用真实 UserDefaults 钉住；`reload()` 在 `showWindow` 之前执行，面板打开不会误触发 `profileChanged` 重启；display-sleep 三处保留点注释与代码一致，`.userInitiated` 语义（防 App Nap + 防系统睡眠、允许显示睡眠）声明成立。

## 3. 审核结论（待修清单）

严重度：P1=合入前必修（用户可见缺陷或静默数据级故障）；P2=应修/合入前补强；P3=后续清理。

### P1（2 项）

| # | 位置 | 问题 | 建议 |
|---|---|---|---|
| P1-1 | `AppMain.swift:317` | 主控「Remote」菜单新入口 `menu.remote.pasteUnicode` 在 en/zh 两个 `Localizable.strings` 均无此 key，`L.t` 回退返回裸 key，菜单栏直接显示 `menu.remote.pasteUnicode` 字面量（中英文皆然，用户首屏可见） | en 加 `Paste as Unicode Text`、zh 加「粘贴为 Unicode 文本」 |
| P1-2 | `Server+AutoHybridProRes.swift:196-215` | auto-hybrid 的 `.tiles` 接受路径缺 `inFlight` 排空守卫——姊妹路径 gpu-raw 有显式防乱序守卫（`Server+GpuRaw.swift:129-140`，超时丢块保基线）。250ms 信箱超时后迟到的 ProRes 整帧 onEncoded 仍会真实入队，插到已发出的脏块分片之后 → 客户端旧整幅覆盖新贴片，属静默持久残影（正是本 codec 要消灭的故障类），客户端 T7 门禁无法自愈。概率低（需 ProRes 编码慢 30 倍以上）但后果持久，且与 gpu-raw 不对称 | 照抄 gpu-raw 的 drain 三行：`inFlight.wait` 失败则丢本帧脏块、保基线重试，仅 `.success` 才 signal |

### P2（8 项 + 1 存疑）

| # | 位置 | 问题 | 建议 |
|---|---|---|---|
| P2-1 | `ClientController+Toolbar.swift:53-59` | 「粘贴为 Unicode 文本」不检查 `isForwardingInput`：`forwardInput:false` 的主机配置或转发开关关闭时，菜单粘贴仍会把文本注入被控端，与同文件 `showMissionControl` 的 needInput 门禁不一致 | 加同款门禁 |
| P2-2 | `ServerAppController.swift:308-315` | 菜单栏 Quality 子菜单直写 `serverQuality` 不写/不清 `serverSessionProfile`，档位面板显示与真实配置脱节（如面板显示 Latency 实为 hybrid+pixel）；且与 `profileChanged`「只有这条路径能改 codec/quality」注释矛盾 | `pickQuality` 同步改写或删除 `serverSessionProfile`，或菜单 Quality 直接改为选档位 |
| P2-3 | `Server+AutoHybridProRes.swift:59-74,184-232` | 预算决策全为单帧瞬时值，无滞回/冷却；byte-budget 与 tiles 逐帧交替时每回退帧都打日志（最高 30–60 行/s）并产生 ProRes 整帧码率尖峰；LZ4 先编完再判预算，被否帧白付双份成本。长验前会污染回退频率与码率数据 | 连续 K 帧超预算才回退（或回退后冷却 N 帧）；fallback 日志限频 + 统计行输出回退原因计数；可用 `dirtyTiles×16KB` 先验短路 LZ4 |
| P2-4 | `Tests/AutoHybridProResTests.swift:229-258` | `tileCoords()` 大端解码零测试覆盖（现有用例涂 tx=0,ty=0，字节序写反测试照样绿，真机即静默错位花屏）；auto-hybrid 缺「拥塞全拒→基线清零→重锚定」与 byte-budget/encode-time 回退的端到端用例（gpu-raw 侧均有） | 补涂 tx=1,ty=1 并用 `DirtyRectCodec.decode` 断言矩形内容；补三条端到端 |
| P2-5 | `Renderer.swift:312` | hybrid444/hybridProRes 的 `pendingTiles` 无上限也无溢出回调——与本提交修掉的 gpu-raw 裸块无限堆积属同类故障的不对称残留 | 镜像同一 trim（hybrid 有 refine 定时器可修复缺块，纯丢弃即可） |
| P2-6 | `HostStore.swift:121-123,208-211` | `lastLoadError`/`lastPersistError` 全仓零消费点（仅赋值+日志），persist 失败时内存已改、磁盘未写、重启即丢且无 UI 提示；两属性无同步保护，主线程约定未固化 | 接到主机列表/`doctor` 呈现，或删属性只留日志；至少加队列断言或文档化线程约定 |
| P2-7 | `ClipboardWireFormat.swift:105` | 旧 Offer（无尾随 digest）解码回退是新旧端互操作的唯一支点，但无任何 fixture 测试钉住；一次把 digest 改成强制的重构会静默砍断 v0.19/v0.20 兼容且测试全绿 | 补 fixture：无 digest 尾部 payload 解码成功、`contentSHA256==nil`、指纹走含 totalBytes 的回退式 |
| P2-8 | `ClientSession.swift:179-186` | 缺密钥早退分支无测试（提交正文自述），GUI 主入口回归无钉。可测：清 `BOLTKVM_KEY` + HOME 指空目录即走 nil 分支，断言 onEnd 触发且无 activity 断言 | 补测 |
| P2-9【存疑】 | `Server+GpuRaw.swift:58-72` | `completeGpuRawEncodeAdmission` 的 `count==1` 兜底未限定 `ptsValue==0`：F1 超时移除→F2 注册→F1 迟到回调可错用 F2 信箱结案，admitted 值错配，最坏「基线指向客户端没收到过的帧」（既有代码，非本轮引入；后果为变化区长期不重发而非花屏，违反 T6 字面不变量） | 兜底加 `ptsValue == 0` 限定；单测注入 0ms 超时验证不错配 |

### P3（27 项，摘要）

- 输入/GUI：分块只保代理对不保组合标记/ZWJ/国旗（字形退化而非 FFFD，可登记为已知限制）；IME composition 与真实被控端注入未端到端验证（open-items 已登记，验证方法见 §5）；injector flags 注释与实现不符（线上恒 0）；parse 对非法 UTF-8 注入 U+FFFD 而非拒收（与 fail-closed 定位不符，可改 `String(validating:)`）；doctor 的 profile 行未走 resolver 真实推断、`unicode text injection: available` 无条件输出与 `mark(post)` 可能 FAIL 矛盾；>64KiB 文本静默拒绝无 UI 反馈；面板档位改动立即重启断会话且与菜单栏热更路径语义不一致（文档已声明，建议面板行注明）；activity 保留点 grep 护栏无自动化。
- 剪贴板/主机：`hosts.corrupt.json` 备份覆盖旧备份（第二次损坏可能毁掉唯一可抢救快照）；旧发送端同尺寸同 UTI 大条目回退指纹仍碰撞（协议固有上限，known-limitations 未记录）；已 fulfilled 的重复拉取不发 cancel → 粘贴满等 10s；request 发送失败仍注册 waiter 满超时；`finish()` 回滚 `try?` 静默；清密钥先删旧文件后 persist（顺序倒置，后果为零但属卫生问题）；密钥保存失败重试会二次弹分辨率对话框；decode 不校验 digest 后尾随垃圾；流传输失败对主控端仅 log 无 UI（旧行为）。
- 编码：`BOLTKVM_AUTO_TILE_MAX_BYTES` 超过 `sendByteCap` 8MB 时 queue-pressure 恒真、静默永久回退（env 无告警）；`_MAX_PCT=0/负值` 等效关闭 tiles 无提示、`=100` 在 6K 约 334MB shared 内存无上界告警；静屏会话每 ~4s 打 `capture throttle` 告警（日志噪音污染长验数据）；旧主控连 auto-hybrid 服务端静默黑屏（建议 format 解码失败打 unknown-codec 日志 + 兼容矩阵写明现象）；帧账本 `baselineID` 与真实 GPU 基线可漂移（仅统计层，无门禁职责）。
- 传输/运行时：`captureQueue`/`audioQueue` 写读全程无锁与同批 `stoppingCapture` 上锁纪律不一致（当前调用图不可达，理论竞态）；`stop()` 无幂等护栏，双重 stop 对重复 `stopCapture` 的 SCK 行为未验证；`QUICListener.close()` 之后才完成的 adopt 仍 append+signal，泄漏引擎+假醒（窄窗口）；`maxPendingRawFrames=32` 实为分片计数（255 块/分片），实际整帧深度 4~32 浮动，命名口径不符；300ms 限速窗内第二次溢出的窄窗口残影【存疑】（首锚定后二次溢出且不再溢出时缺块区静默 stale，自愈概率高）；fps 仍为会话累计均值而非窗口均值（旧口径同病）。

### 流程类发现

- `docs/plans/open-items.md` 曾引用「收尾报告」但报告不存在（本次审核报告即补上，引用已同步修复）。
- `docs/plans/dual-machine-long-run-checklist.md` 完成后未提交，处于未跟踪状态，建议单独提交入库。
- 面板对 gpu-raw / auto-hybrid-prores 等高级 codec 显示「Auto」档位文案有误导性（改端口不会覆写高级值，修复本身正确，仅文案）。

## 4. 总体判断

- **无 P0、无安全问题、无泄密、全量测试全绿**；11 个提交中 9 个（剪贴板×4、传输×2、runtime、docs、display-sleep）达到可交付状态。
- 输入/GUI 建议修完 P1-1 + P2-1/P2-2 再交付；`auto-hybrid-prores` 修 P1-2 并补 P2-3/P2-4 后可进入双机长验（P2-3 不修也能跑，但会污染回退频率与码率数据）。
- 二轮 AUDIT 的六项修复（5cf58c9）经逐项复核**全部属实**且有回归测试钉住；未发现修复引入的新回归。

## 5. 边界与未验证项【未经核实】

- 双机长验全矩阵（雷雳桥 10 分钟冒烟 + 夜间 8h）：gpu-raw/auto-hybrid-prores/Unicode/T2 熄屏/T12 内存复测均未执行，执行清单见 `docs/plans/dual-machine-long-run-checklist.md`。
- 真实被控端 CGEvent 注入端到端：被控端切系统拼音 IME 聚焦 TextEdit，主控粘贴中文/emoji/验证码确认一次成字且不进候选条；再在 composition 进行中粘贴观察行为。
- `Server.stop()` 真机 SCK 停止竞态、裸块溢出→重锚定的真机表现、SCK 对重复 `stopCapture` 的行为。
- `completedDataPromises` 内存上界依赖「NSPasteboard 只保留最后一批内容」的系统行为，长会话反复粘贴后需 VM tracker 实测（理论上界 ≈ maxItemBytes×2）。
- QUIC 并发到达测试依赖时序放大窗口（5 轮 elapsed<2s），属概率性回归测试，保留但知悉其性质。

## 6. 修复记录（同日收口）

§3 的全部待修项（P1×2 + P2×8 + P2 存疑 1）已落地为四个提交：

| 审核项 | 提交 | 定向验证 |
|---|---|---|
| P1-1 菜单裸键名 / P2-1 粘贴门禁 / P2-2 档位同步 | `3b090d8` | LocalizationTests 4、SessionProfileTests 9 全绿 |
| P1-2 inFlight 排空 / P2-3 震荡治理 | `afced45` | AutoHybridProResTests 15/15（真实 Metal+VT，新增 5 例） |
| P2-5 贴片队列上限 / P2-9 信箱兜底限定 pts==0 | `5a4fc35` | RawTileRendererTests 13/13、GpuRawServerTests 13/13 |
| P2-6 存储错误上浮 / P2-7 旧 Offer fixture / P2-8 缺密钥测试 | `48de181` | HostListDedupTests 16/16、ClipboardTests 34/34、ClientSessionActivityTests 2/2 |

- 全量 `./scripts/test.sh`：**439 tests / 0 failures**（基线 423 + 新增 16）；9 skipped 中 1 个为既有音频环境门控，8 个为 InputChromeRouting 需 GUI key window（后台运行环境无法满足，该文件未触碰、非本轮引入）。
- 取舍记录：auto-hybrid differ 硬顶放宽为 2× 软预算（默认 20%→40%），环形槽内存上限随之翻倍，opt-in 原型可接受（`afced45` 正文）；贴片 32MiB 上限对 6K 全帧 Refine 不足（约 79MiB，停顿期按序丢最旧 Refine 带，`5a4fc35` 正文）。
- P3 项未在本轮处理，留待后续 AUDIT；P2-9 的兜底行为变化已由方法级双分支用例钉住。
