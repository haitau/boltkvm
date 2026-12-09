import AppKit
import CoreGraphics
import Foundation

// MARK: - T7 硬件光标同步
//
// 被控端 30 Hz 比对硬件光标 seed，形态变化才抓位图编码成 `.cursor` 包；主控端
// 重建 NSCursor 在指针位于远端画面内时原生应用。CGS 私有符号 dlsym 运行时解析；
// `CGSGetGlobalCursorData` 一族有栈溢出前科、从不调用（事故复盘见
// docs/reports/2026-12-07-vd-modeswitch-panic.md）：位图一律走
// NSCursor.currentSystem，seed 解析不到时降级为 NSCursor 指纹轮询。

/// `PacketType.cursor` 载荷（大端）：seed(4) width(2) height(2) hotX(2) hotY(2)
/// scale(1) visible(1) pngLength(4) + png。
struct CursorPacket: Equatable {
    /// 被控端硬件光标代数（CGSCurrentCursorSeed），按它去重与缓存。
    let seed: UInt32
    let width: UInt16
    let height: UInt16
    /// 热点（位图坐标系，y 向下）；客户端按 scale 折回 pt。
    let hotX: UInt16
    let hotY: UInt16
    /// 位图后备缩放（1 = 1x，2 = Retina 2x）。
    let scale: UInt8
    /// false = 远端此刻隐藏光标（主控端还原箭头）。
    let visible: Bool
    let png: Data

    static let headerSize = 18
    /// 真实光标 ≤128 px；1024 上限只防畸形/恶意包（超大宽高拒收）。
    static let maxDimension: UInt16 = 1024
    /// 光标 PNG 实际 1–8 KB；1 MiB 上限只为防御畸形包。
    static let maxPNGBytes = 1 << 20

    func encode() -> Data {
        var d = Data(capacity: Self.headerSize + png.count)
        d.appendUInt32BE(seed)
        d.appendUInt16BE(width)
        d.appendUInt16BE(height)
        d.appendUInt16BE(hotX)
        d.appendUInt16BE(hotY)
        d.append(scale)
        d.append(visible ? 1 : 0)
        d.appendUInt32BE(UInt32(png.count))
        d.append(png)
        return d
    }

    /// 解码即校验：任何字段不合法都返回 nil，由调用方按坏包丢弃——绝不让一个
    /// 损坏的载荷把会话或客户端 UI 带崩。
    static func decode(_ raw: Data) -> CursorPacket? {
        guard raw.count >= headerSize else { return nil }
        let b = raw.startIndex
        let seed = raw.readUInt32BE(b)
        let width = raw.readUInt16BE(b + 4)
        let height = raw.readUInt16BE(b + 6)
        let hotX = raw.readUInt16BE(b + 8)
        let hotY = raw.readUInt16BE(b + 10)
        let scale = raw[b + 12]
        let visible = raw[b + 13] != 0
        let pngLength = raw.readUInt32BE(b + 14)
        guard width <= maxDimension, height <= maxDimension, pngLength <= maxPNGBytes else { return nil }
        // 长度必须严丝合缝：recvFrame 给出的载荷没有尾随字节，多或少都是错帧。
        guard raw.count == headerSize + Int(pngLength) else { return nil }
        let png = raw.subdata(in: (b + headerSize)..<(b + headerSize + Int(pngLength)))
        if visible {
            guard width >= 1, height >= 1, !png.isEmpty, hotX < width, hotY < height else { return nil }
        } else {
            // 隐藏光标：无位图、几何字段必须归零，防止半残状态进客户端缓存。
            guard width == 0, height == 0, hotX == 0, hotY == 0, png.isEmpty else { return nil }
        }
        return CursorPacket(seed: seed, width: width, height: height, hotX: hotX, hotY: hotY,
                            scale: scale, visible: visible, png: png)
    }
}

// MARK: - CGS 符号解析

/// dlsym 解析 SkyLight 的 `CGSCurrentCursorSeed`（位图抓取 API 已停用，见文件头）。
/// 解析结果进程内缓存一次；解析不到逐级降级，任何一步都不会让进程崩溃。
enum CGSCursorSupport {
    typealias SeedFn = @convention(c) () -> UInt32
    typealias MainCIDFn = @convention(c) () -> Int32

    enum Mode: Equatable {
        /// seed 解析到：seed 轮询真实，位图一律走 NSCursor。
        case skyLightSeedNSCursorBitmap
        /// 没有 seed 符号：NSCursor 指纹轮询（低频降级路径）。
        case nsCursorFallback
    }

    private struct Symbols {
        let seed: SeedFn
        let mainConnectionID: MainCIDFn?
    }

    /// 进程内解析一次（static let 自带线程安全 lazy）。GUI 进程通常已加载
    /// SkyLight，RTLD_LAZY dlopen 只是幂等拿句柄。
    private static let symbols: Symbols? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let seedPtr = dlsym(h, "CGSCurrentCursorSeed") else { return nil }
        // CGSGetGlobalCursorData 不解析、不调用（见文件头 2026-12-08 事故）。
        return Symbols(seed: unsafeBitCast(seedPtr, to: SeedFn.self),
                       mainConnectionID: dlsym(h, "CGSMainConnectionID").map { unsafeBitCast($0, to: MainCIDFn.self) })
    }()

    /// 当前降级档位（Server.start 用它决定是否装 tracker 并写日志）。判定只用
    /// dlsym 结果，不碰 NSCursor：AppKit 光标查询不该发生在会话任务线程上。
    static var mode: Mode { symbols != nil ? .skyLightSeedNSCursorBitmap : .nsCursorFallback }

    /// 给启动日志与测试输出的一句话描述。
    static func describe() -> String {
        switch mode {
        case .skyLightSeedNSCursorBitmap: return "CGS seed resolved; bitmap via NSCursor.currentSystem"
        case .nsCursorFallback:
            return "CGS symbols missing; NSCursor fingerprint polling fallback (silent if no cursor)"
        }
    }

    /// 组装 tracker 的钩子：seed 来自 CGS（0 = 无 GUI 上下文，探针实测恒 0，
    /// 不可信），缺失时落到 NSCursor 实例身份 + 几何指纹（AppKit 形态变化时
    /// 通常返回不同实例；万一不变只是降级不够灵敏，不影响主路径）。
    static func trackerHooks() -> ServerCursorTracker.Hooks {
        let seedFn = symbols?.seed
        let fallbackSeed = { () -> UInt32? in
            guard let cursor = NSCursor.currentSystem else { return nil }
            var hash = ObjectIdentifier(cursor).hashValue
            hash = hash &* 31 &+ Int(cursor.hotSpot.x)
            hash = hash &* 31 &+ Int(cursor.hotSpot.y)
            hash = hash &* 31 &+ Int(cursor.image.size.width)
            hash = hash &* 31 &+ Int(cursor.image.size.height)
            return UInt32(truncatingIfNeeded: hash)
        }
        return ServerCursorTracker.Hooks(
            currentSeed: {
                if let fn = seedFn {
                    let value = fn()
                    if value != 0 { return value }
                }
                return fallbackSeed()
            },
            snapshot: { captureWithNSCursor(seed: $0) })
    }

    /// NSCursor 回退位图：`currentSystem` 图像 + hotspot。scale 取位图自身的
    /// px/pt 比例——不用 NSScreen.backingScaleFactor 推断（helper 进程里它报 1
    /// 时 2x 位图在主控端放大一圈）；位图自带比例是自描述的，与屏幕无关。
    /// 2026-12-09 实测：后台/守护上下文里 28×40pt 的箭头返回 280×400px 位图
    /// （ratio=10）——旧的 min(4,…) 钳制把 scale 压到 4，客户端按 70×100pt
    /// 渲染出巨型箭头。UInt8 容量 255 足够，钳制只防溢出不改真值。
    private static func captureWithNSCursor(seed: UInt32) -> ServerCursorTracker.Frame? {
        guard let cursor = NSCursor.currentSystem else { return nil }
        let image = cursor.image
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              rep.pixelsWide >= 1, rep.pixelsHigh >= 1,
              let png = rep.representation(using: .png, properties: [:]), !png.isEmpty else { return nil }
        let pixelW = Double(rep.pixelsWide), pixelH = Double(rep.pixelsHigh)
        let sx = pixelW / max(1, Double(image.size.width))
        let sy = pixelH / max(1, Double(image.size.height))
        let scale = UInt8(max(1, min(255, ((sx + sy) / 2).rounded())))
        let hotX = max(0, min(Int(pixelW) - 1, Int((Double(cursor.hotSpot.x) * sx).rounded())))
        let hotY = max(0, min(Int(pixelH) - 1, Int((Double(cursor.hotSpot.y) * sy).rounded())))
        return ServerCursorTracker.Frame(seed: seed, width: Int(pixelW), height: Int(pixelH),
                                         hotX: hotX, hotY: hotY, scale: scale, visible: true, png: png)
    }
}

// MARK: - 服务端光标追踪

/// 被控端 30 Hz seed 轮询：常态只有一次整数比对；seed 变化才走 snapshot
/// （位图抓取 + PNG 编码），按 seed 去重——失败的那颗 seed 不在 30 Hz 里重试
/// （重试只会烧 CPU），下一颗 seed 恢复发送。
final class ServerCursorTracker {
    struct Frame {
        let seed: UInt32
        let width: Int
        let height: Int
        let hotX: Int
        let hotY: Int
        let scale: UInt8
        let visible: Bool
        let png: Data

        /// UInt16 放不下的几何拒绝构造（解码侧同样拒收）。
        var packet: CursorPacket? {
            func fits(_ v: Int) -> Bool { v >= 0 && v <= Int(UInt16.max) }
            guard fits(width), fits(height), fits(hotX), fits(hotY) else { return nil }
            return CursorPacket(seed: seed, width: UInt16(width), height: UInt16(height),
                                hotX: UInt16(hotX), hotY: UInt16(hotY), scale: scale, visible: visible, png: png)
        }
    }

    struct Hooks {
        /// 轻量 seed 读取；nil = 当前没有可信来源（本 tick 跳过）。
        var currentSeed: () -> UInt32?
        /// 重量抓取，仅在 seed 变化后调用；nil/失败 = 这颗 seed 不发包。
        var snapshot: (UInt32) -> Frame?
    }

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var lastSentSeed: UInt32?
    private var lastSendFailureAt: UInt64 = 0
    private var stopped = false
    private var timer: DispatchSourceTimer?
    let hooks: Hooks
    /// 生产路径发 `.cursor`；测试注入收集器。发送失败不终止跟踪：光标包是
    /// latest-wins 状态，丢一包零语义损失。视频大帧在共享 TCP 上背压时，
    /// SO_SNDTIMEO 会误伤小包——2026-12-09 实测一次超时曾让跟踪器永久停摆
    /// （`var sendFailed` 闩），客户端光标卡死在旧形态直到会话结束。
    var sendHandler: ((CursorPacket) -> Void)?
    /// 测试/日志自省（锁内更新）。
    private(set) var snapshotCalls = 0
    private(set) var sentPackets = 0

    /// 测试与注入入口。
    init(hooks: Hooks, queue: DispatchQueue = DispatchQueue(label: "boltkvm.cursor")) {
        self.hooks = hooks
        self.queue = queue
    }

    /// 生产入口：真实钩子 + 真实发送。面向 SessionTransport——TCP 与 QUIC 会话
    /// 走同一构造器（send 语义一致），不再有按 tcpConnection 的降级分支。
    convenience init(transport: SessionTransport) {
        self.init(hooks: CGSCursorSupport.trackerHooks())
        sendHandler = { [weak self] pkt in
            guard let self else { return }
            do {
                try transport.send(packet(type: .cursor, payload: pkt.encode()))
                self.noteSent()
            } catch {
                // 丢弃本包并清掉该 seed 的已发标记，让下一次 30 Hz tick 重发；
                // 断管（会话已拆）同样安全——pollOnce 的 alive 检查兜底。
                let armed = self.noteSendFailure(seed: pkt.seed)
                if armed {
                    log("cursor: send failed (\(error.localizedDescription)); dropped, resending on next seed poll")
                }
            }
        }
    }

    /// 发送失败后的恢复：清掉该 seed 的 lastSentSeed，让 30 Hz tick 重发；
    /// 限频 500 ms（背压持续时最多 ~2 次/秒的快照+发送尝试，不烧 CPU）。
    /// 返回 true 表示本次触发了重发（调用方可据此限频打日志）。
    func noteSendFailure(seed: UInt32) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let due = now &- lastSendFailureAt >= 500_000_000
        if due {
            lastSendFailureAt = now
            if lastSentSeed == seed { lastSentSeed = nil }
        }
        lock.unlock()
        return due
    }

    private func noteSent() {
        lock.lock(); sentPackets += 1; lock.unlock()
    }

    /// 一次轻量检查（30 Hz 由 start() 驱动；测试直接调用）。锁只护状态读写、
    /// 不护抓取：snapshot 是毫秒级操作，握着锁会卡住 stop()。
    func pollOnce() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        let seed = hooks.currentSeed()
        // 常态路径：seed 未变（整数比对）→ 立即返回，不碰位图。
        guard let seed, seed != lastSentSeed else { lock.unlock(); return }
        // 先记 seed 再抓取：抓取失败不在 30 Hz 里重试同一颗 seed。
        lastSentSeed = seed
        snapshotCalls += 1
        lock.unlock()

        let frame = hooks.snapshot(seed)
        guard let frame, let pkt = frame.packet else { return }
        lock.lock()
        let alive = !stopped
        lock.unlock()
        if alive { sendHandler?(pkt) }
    }

    func start() {
        lock.lock()
        guard !stopped, timer == nil else { lock.unlock(); return }
        lock.unlock()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.2, repeating: 1.0 / 30.0, leeway: .milliseconds(5))
        t.setEventHandler { [weak self] in self?.pollOnce() }
        t.resume()
        lock.lock(); timer = t; lock.unlock()
    }

    func stop() {
        lock.lock()
        stopped = true
        let t = timer
        timer = nil
        lock.unlock()
        t?.cancel()
    }
}

// MARK: - 客户端光标应用

/// 主控端：把 CursorPacket 重建为 NSCursor，按 seed 缓存最近 32 个；指针在远端
/// 画面内且不悬在 HUD 上时主线程原生应用，移出画面/悬停 HUD/远端隐藏时还原
/// 箭头。NSCursor 是 push/pop 语义：同一 seed 不重复 push，换 seed 先 pop 再
/// push，光标栈永远只多一层。可变状态全部主线程专用；handle(packet:) 由 pump
/// 线程调用，内部跳主线程。
final class ClientCursorApplier {
    struct PointerContext: Equatable {
        /// 指针位于远端画面（letterbox 扣黑边后的 fitted 矩形）内。
        var inVideo = false
        /// 指针悬停在可见的 FullScreenHUDView 上。
        var overHUD = false

        static let outside = PointerContext()
    }

    static let cacheCapacity = 32

    /// 指针上下文来源（ClientController 注入）。缺省视为画面外（还原箭头）。
    var pointerContextProvider: (() -> PointerContext)?
    /// 包 → NSCursor；可注入，测试据此断言重建次数。
    var cursorBuilder: (CursorPacket) -> NSCursor? = ClientCursorApplier.makeCursor
    /// 远端光标上屏与还原的落点，默认走 NSCursor 的 push/pop 栈语义，与
    /// popHandler = { NSCursor.pop() } 严格配对。.set() 不入栈：配 pop()
    /// 既还原不了远端光标，还可能误弹 AppKit 自己的光标栈。
    var pushHandler: (NSCursor) -> Void = { $0.push() }
    var popHandler: () -> Void = { NSCursor.pop() }

    // 测试自省。
    private(set) var buildCount = 0
    private(set) var cacheHitCount = 0
    private(set) var pushCount = 0
    private(set) var popCount = 0

    // 以下全部主线程专用状态。
    private var cache: [UInt32: NSCursor] = [:]
    private var lruOrder: [UInt32] = []
    private var latestSeed: UInt32?
    private var latestCursor: NSCursor?
    private var appliedSeed: UInt32?
    private var pushed = false

    /// pump 线程入口：光标包只在新形态变化时到达，跳主线程开销可忽略。
    func handle(packet: CursorPacket) {
        DispatchQueue.main.async { [weak self] in self?.apply(packet) }
    }

    /// 主线程：缓存命中直接换，未命中才构建；坏 PNG 不缓存失败结果。
    func apply(_ packet: CursorPacket) {
        let seed = packet.seed
        if let cursor = cache[seed] {
            cacheHitCount += 1
            touch(seed)
            latestSeed = seed
            latestCursor = cursor
        } else if let cursor = cursorBuilder(packet) {
            buildCount += 1
            cache[seed] = cursor
            touch(seed)
            while lruOrder.count > Self.cacheCapacity {
                cache.removeValue(forKey: lruOrder.removeFirst())
            }
            latestSeed = seed
            latestCursor = cursor
        } else {
            latestSeed = nil
            latestCursor = nil
        }
        refresh()
    }

    /// 主线程：按指针上下文维护 push/pop 平衡。
    func refresh() {
        let ctx = pointerContextProvider?() ?? .outside
        let wantRemote = ctx.inVideo && !ctx.overHUD && latestCursor != nil
        if wantRemote {
            if pushed, appliedSeed == latestSeed { return }
            if pushed { popHandler(); popCount += 1 }
            pushHandler(latestCursor!)
            pushCount += 1
            pushed = true
            appliedSeed = latestSeed
        } else if pushed {
            popHandler()
            popCount += 1
            pushed = false
            appliedSeed = nil
        }
    }

    /// 会话结束（任何线程调用）：还原本地光标并清空缓存；已在主线程时同步
    /// 执行（disconnect() 正是主线程调用，箭头立即还原）。
    func endSession() {
        let work = { [weak self] in
            guard let self else { return }
            if self.pushed {
                self.popHandler()
                self.popCount += 1
                self.pushed = false
            }
            self.appliedSeed = nil
            self.latestSeed = nil
            self.latestCursor = nil
            self.cache.removeAll()
            self.lruOrder.removeAll()
        }
        Thread.isMainThread ? work() : DispatchQueue.main.async(execute: work)
    }

    private func touch(_ seed: UInt32) {
        lruOrder.removeAll { $0 == seed }
        lruOrder.append(seed)
    }

    /// PNG → NSCursor：scale 把位图 px 折回 pt（2x 位图显示成 1x pt 尺寸），
    /// hotspot 同步折算；位图实际像素以 representations 为准。
    static func makeCursor(_ packet: CursorPacket) -> NSCursor? {
        guard packet.visible, !packet.png.isEmpty, let image = NSImage(data: packet.png) else { return nil }
        // 与服务端 snapshot 的 scale 语义配对（位图像素 ÷ 点尺寸），上限同为
        // 255：钳在 4 会把 10× 超采样位图的箭头渲染成 2.5 倍巨型光标
        // （2026-12-09 实测）。
        let scale = Double(max(1, min(255, packet.scale)))
        let pixels = image.representations.first.map { NSSize(width: CGFloat($0.pixelsWide), height: CGFloat($0.pixelsHigh)) } ?? image.size
        guard pixels.width >= 1, pixels.height >= 1 else { return nil }
        image.size = NSSize(width: CGFloat(Double(pixels.width) / scale),
                            height: CGFloat(Double(pixels.height) / scale))
        return NSCursor(image: image,
                        hotSpot: NSPoint(x: CGFloat(Double(packet.hotX) / scale),
                                         y: CGFloat(Double(packet.hotY) / scale)))
    }

    /// 画面内「实际是远端画面」的矩形：与 WindowInputCapture 同一套 letterbox
    /// 数学（居中、等比、黑边不算画面）。
    static func fittedRect(in bounds: CGRect, aspect: CGFloat) -> CGRect {
        guard aspect > 0.01, bounds.width > 0, bounds.height > 0 else { return bounds }
        let viewAspect = bounds.width / bounds.height
        if viewAspect > aspect {
            let w = bounds.height * aspect
            return CGRect(x: bounds.midX - w / 2, y: bounds.minY, width: w, height: bounds.height)
        }
        let h = bounds.width / aspect
        return CGRect(x: bounds.minX, y: bounds.midY - h / 2, width: bounds.width, height: h)
    }
}
