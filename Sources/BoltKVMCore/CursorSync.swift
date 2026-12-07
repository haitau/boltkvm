import AppKit
import CoreGraphics
import Foundation

// MARK: - T7 硬件光标同步
//
// 视频流里被控端的光标是刻意抹掉的（`SCStreamConfiguration.showsCursor = false`，
// 画进画面会拖出第二个滞后光标），所以主控端一直只有一根本地箭头。T7 把
// 「当前光标长什么样」拆成独立的轻量信道：被控端 30 Hz 比对硬件光标 seed
// （整数比对，常态 < 5 µs），形态变化时抓一次位图 + hotspot，编码成一个
// `PacketType.cursor` 包；主控端用像素重建 `NSCursor` 并在指针位于远端画面
// 内时原生应用——移动零滞后（光标是本地画的），形态实时切换（I-beam / 缩放
// / 手型只在变化时发一次包）。
//
// CGS 私有符号按任务书用 dlsym 运行时解析。2026-12-07 在本机（macOS 27.2，
// SDK 27.0）实测：
//   - `CGSCurrentCursorSeed` 解析并可用：GUI 上下文里返回稳定非零值
//     （~65400）；无 GUI 上下文的裸进程里恒为 0——后者按退化处理，自动
//     落到 NSCursor 指纹轮询（见 trackerHooks）；
//   - `CGSGetGlobalCursorData` 解析成功但本版行为已变：cid=0 报错
//     0x10000003，cid=CGSMainConnectionID() 返回 err=0 而 w/h/bps/comps 全
//     是无效值——对返回值做严格校验（宽高 1...1024、bps==8、comps==4）即可
//     识别并按任务书降级到 `NSCursor.currentSystem`；
//   - `CGSGetCursorData`（5 参）在本版直接段错误（探针实测，SLS 帧内空解
//     引），因此**从不**调用它；其余 SLS 变体（GetCursorScale 等）签名未
//     稳定，同样不碰。
// 也就是说：seed 轮询是真实的 30 Hz 硬件 seed（GUI 会话内）；位图在 CGS
// 校验不过时逐帧降级到 NSCursor，链路其余部分（协议、去重、客户端应用）
// 完全一致。seed 与形态变化的对应关系属雷雳桥双端实测的待验证项。

/// `PacketType.cursor` 的载荷。
///
/// 二进制布局（大端，与全线协议一致）：
/// `seed(4) width(2) height(2) hotX(2) hotY(2) scale(1) visible(1) pngLength(4) + pngBytes`
/// 全部是「形态变化才发」的稳态数据，通常 1–8 KB。
struct CursorPacket: Equatable {
    /// 被控端硬件光标代数（CGSCurrentCursorSeed）。按它去重与缓存。
    let seed: UInt32
    /// 位图尺寸（像素）。`visible == false` 时为 0。
    let width: UInt16
    let height: UInt16
    /// 热点（像素，位图坐标系，y 向下）。客户端按 scale 换算回 pt。
    let hotX: UInt16
    let hotY: UInt16
    /// 位图的后备缩放（1 = 1x，2 = Retina 2x）。客户端用它把像素尺寸折算成
    /// pt，避免 2x 光标在主控端放大一倍。
    let scale: UInt8
    /// 远端此刻是否显示光标（false：编辑器打字隐藏等场景，主控端还原箭头）。
    let visible: Bool
    let png: Data

    static let headerSize = 18
    /// 真实光标位图最大 ~128 px（2x Retina 的 I-beam/手型也不超过）；上限放宽
    /// 到 1024 仍远高于合法值——超过即按畸形/恶意包拒收（超大宽高拒收）。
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

    /// 解码即校验：任何字段不合法（超大宽高、pngLength 与实际不符、热点出界、
    /// visible 却没有位图）都返回 nil，由调用方按 unknown/坏包丢弃，绝不让
    /// 一个损坏的载荷把会话或客户端 UI 带崩。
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
        guard width <= maxDimension, height <= maxDimension else { return nil }
        guard pngLength <= maxPNGBytes else { return nil }
        // 长度必须严丝合缝：recvFrame 给出的载荷没有尾随字节，多或少都是错帧。
        guard raw.count == headerSize + Int(pngLength) else { return nil }
        let png = raw.subdata(in: (b + headerSize)..<(b + headerSize + Int(pngLength)))
        if visible {
            guard width >= 1, height >= 1, !png.isEmpty else { return nil }
            guard hotX < width, hotY < height else { return nil }
        } else {
            // 隐藏光标：无位图、几何字段必须归零，防止半残状态进客户端缓存。
            guard width == 0, height == 0, hotX == 0, hotY == 0, png.isEmpty else { return nil }
        }
        return CursorPacket(seed: seed, width: width, height: height, hotX: hotX, hotY: hotY,
                            scale: scale, visible: visible, png: png)
    }
}

// MARK: - CGS 符号解析

/// dlsym 解析 SkyLight 的 `CGSCurrentCursorSeed` / `CGSGetGlobalCursorData`
/// （见文件头的实测结论）。解析结果进程内缓存一次；解析不到或返回值校验
/// 不过就逐级降级：CGS 位图 → NSCursor 位图 → 完全不发包，任何一步都不会
/// 让进程崩溃。
enum CGSCursorSupport {
    typealias SeedFn = @convention(c) () -> UInt32
    typealias MainCIDFn = @convention(c) () -> Int32
    typealias GlobalDataFn = @convention(c) (
        Int32,                                          // cid
        UnsafeMutablePointer<UnsafeMutableRawPointer?>?, // data（caller free）
        UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?,  // width, height
        UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?,  // hotspot x, y
        UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>? // depth, bps, comps
    ) -> Int32

    enum Mode: Equatable {
        /// seed + CGS 位图都解析到（位图仍可能逐帧校验失败而降级）。
        case skyLightSeedAndBitmap
        /// seed 解析到、CGS 位图缺失：seed 轮询仍真实，位图走 NSCursor。
        case skyLightSeedNSCursorBitmap
        /// 没有 seed 符号：NSCursor 指纹轮询（低频降级路径）。
        case nsCursorFallback
    }

    private struct Symbols {
        let seed: SeedFn
        let globalData: GlobalDataFn?
        let mainConnectionID: MainCIDFn?
    }

    private static let resolveLock = NSLock()
    private static var resolvedSymbols: Symbols?
    private static var resolvedMode: Mode?

    /// 进程内解析一次。显式 dlopen 私有框架路径（已加载时是幂等的句柄获取）。
    /// 自带加锁，调用方不得再持有 resolveLock。
    private static func symbols() -> Symbols? {
        resolveLock.lock()
        defer { resolveLock.unlock() }
        if let resolvedSymbols { return resolvedSymbols }
        // GUI 进程通常已加载 SkyLight，RTLD_LAZY 显式 dlopen 只是幂等地拿到
        // 同一个句柄；失败说明环境里没有这个框架，走 NSCursor 降级。
        guard let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) else {
            resolvedSymbols = nil
            return nil
        }
        func sym(_ name: String) -> UnsafeMutableRawPointer? { dlsym(h, name) }
        guard let seedPtr = sym("CGSCurrentCursorSeed") else {
            resolvedSymbols = nil
            return nil
        }
        let seedFn = unsafeBitCast(seedPtr, to: SeedFn.self)
        let dataFn = sym("CGSGetGlobalCursorData").map { unsafeBitCast($0, to: GlobalDataFn.self) }
        let cidFn = sym("CGSMainConnectionID").map { unsafeBitCast($0, to: MainCIDFn.self) }
        let s = Symbols(seed: seedFn, globalData: dataFn, mainConnectionID: cidFn)
        resolvedSymbols = s
        return s
    }

    /// 当前降级档位。`Server.start` 用它决定是否装 tracker 并写日志。
    ///
    /// 判定只用 dlsym 结果，不在这里碰 NSCursor：start() 跑在会话任务线程
    /// 上，AppKit 光标查询不该发生在主线程之外。
    static var mode: Mode {
        if let s = symbols() {
            return s.globalData != nil ? .skyLightSeedAndBitmap : .skyLightSeedNSCursorBitmap
        }
        resolveLock.lock()
        defer { resolveLock.unlock() }
        if let resolvedMode { return resolvedMode }
        // 符号缺失才落到这条（仅判定一次）；真实可用性由 hooks 在抓取时
        // 决定——NSCursor 拿不到位图时 tracker 静默不发包。
        let m = Mode.nsCursorFallback
        resolvedMode = m
        return m
    }

    /// 给启动日志与测试输出的一句话描述。
    static func describe() -> String {
        switch mode {
        case .skyLightSeedAndBitmap:
            return "CGS seed + CGSGetGlobalCursorData resolved (bitmap falls back per-frame if invalid)"
        case .skyLightSeedNSCursorBitmap:
            return "CGS seed resolved; bitmap via NSCursor.currentSystem fallback"
        case .nsCursorFallback:
            return "CGS symbols missing; NSCursor fingerprint polling fallback (silent if no cursor)"
        }
    }

    /// 组装 tracker 的钩子。`scaleHint` 返回被控端主屏后备缩放（1–4），
    /// 仅用于客户端把位图折算回 pt。
    static func trackerHooks(scaleHint: @escaping () -> UInt8) -> ServerCursorTracker.Hooks {
        // 位图抓取按当前档位走：CGS 校验失败时逐帧降级 NSCursor。
        let s = symbols()
        let dataFn = s?.globalData
        let cid = s?.mainConnectionID?() ?? 0
        let fallbackSeedSource = { () -> UInt32? in
            // NSCursor 档位的"seed"：实例身份 + 几何指纹。AppKit 在形态变化
            // 时通常返回不同实例；万一不变，只是这一路降级不够灵敏，不影响
            // 主路径。只在 CGS seed 缺失的进程里才会走到（罕见）；读查询在
            // 后台线程可用，真正的 set/pop 一律在客户端主线程。
            guard let cursor = NSCursor.currentSystem else { return nil }
            var hash = ObjectIdentifier(cursor).hashValue
            hash = hash &* 31 &+ Int(cursor.hotSpot.x)
            hash = hash &* 31 &+ Int(cursor.hotSpot.y)
            hash = hash &* 31 &+ Int(cursor.image.size.width)
            hash = hash &* 31 &+ Int(cursor.image.size.height)
            return UInt32(truncatingIfNeeded: hash)
        }
        let seedFn = s?.seed
        return ServerCursorTracker.Hooks(
            currentSeed: {
                // seed == 0：本进程没有可用的全局光标代数（无 GUI 上下文时
                // 探针实测恒为 0），这一路不可信，落到 NSCursor 指纹源兜底；
                // 两次探测仍是整数比对，30 Hz 成本不变。
                if let fn = seedFn {
                    let value = fn()
                    if value != 0 { return value }
                }
                return fallbackSeedSource()
            },
            snapshot: { seed in
                if let dataFn, let frame = captureWithSkyLight(dataFn, cid: cid, seed: seed, scaleHint: scaleHint()) {
                    return frame
                }
                return captureWithNSCursor(seed: seed, scaleHint: scaleHint())
            }
        )
    }

    /// CGS 位图 → Frame。对返回值做严格校验：err、数据指针、宽高 1...1024、
    /// 8 bpc × 4 分量。任何一条不过（包括 macOS 27 的「err=0 但全是垃圾」）
    /// 都返回 nil，由调用方落到 NSCursor——绝不把无效位图编进包里。
    private static func captureWithSkyLight(_ fn: GlobalDataFn, cid: Int32, seed: UInt32,
                                            scaleHint: UInt8) -> ServerCursorTracker.Frame? {
        var data: UnsafeMutableRawPointer?
        var w: Int32 = 0, h: Int32 = 0, hx: Int32 = 0, hy: Int32 = 0
        var depth: Int32 = 0, bps: Int32 = 0, comps: Int32 = 0
        let err = fn(cid, &data, &w, &h, &hx, &hy, &depth, &bps, &comps)
        guard err == 0, let data else { return nil }
        defer { free(data) }
        let cap = Int(CursorPacket.maxDimension)
        guard w >= 1, w <= cap, h >= 1, h <= cap else { return nil }
        guard bps == 8, comps == 4, depth == 32 else { return nil }
        guard let ctx = CGContext(
            data: data, width: Int(w), height: Int(h),
            bitsPerComponent: 8, bytesPerRow: Int(w) * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let png = rep.representation(using: .png, properties: [:]), !png.isEmpty else { return nil }
        return ServerCursorTracker.Frame(
            seed: seed, width: Int(w), height: Int(h),
            hotX: max(0, min(Int(w) - 1, Int(hx))), hotY: max(0, min(Int(h) - 1, Int(hy))),
            scale: scaleHint, visible: true, png: png)
    }

    /// NSCursor 回退位图：`currentSystem` 的图像 + hotspot。hotspot 是 pt，
    /// 位图是 px，按实际像素宽折算。
    private static func captureWithNSCursor(seed: UInt32, scaleHint: UInt8) -> ServerCursorTracker.Frame? {
        guard let cursor = NSCursor.currentSystem else { return nil }
        let image = cursor.image
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              rep.pixelsWide >= 1, rep.pixelsHigh >= 1,
              let png = rep.representation(using: .png, properties: [:]), !png.isEmpty else { return nil }
        // NSBitmapImageRep 的尺寸是像素；NSCursor 图像的 size 是 pt。两者比例
        // 就是 hotspot 的折算系数（Retina 上 tiffRepresentation 给 2x 位图）。
        let pixelW = Double(rep.pixelsWide)
        let pixelH = Double(rep.pixelsHigh)
        let sx = pixelW / max(1, Double(image.size.width))
        let sy = pixelH / max(1, Double(image.size.height))
        let hotX = max(0, min(Int(pixelW) - 1, Int((Double(cursor.hotSpot.x) * sx).rounded())))
        let hotY = max(0, min(Int(pixelH) - 1, Int((Double(cursor.hotSpot.y) * sy).rounded())))
        return ServerCursorTracker.Frame(
            seed: seed, width: Int(pixelW), height: Int(pixelH),
            hotX: hotX, hotY: hotY,
            scale: max(1, scaleHint), visible: true, png: png)
    }
}

// MARK: - 服务端光标追踪

/// 被控端 30 Hz seed 轮询 + 形态变化时的一次性抓取与发送。
///
/// 常态路径只有 `currentSeed()`（一次 dlsym 后的函数调用 + 整数比对），seed
/// 未变直接返回；变化才走 `snapshot(seed)`（位图抓取 + PNG 编码，毫秒级）
/// 并把包交给 `sendHandler`。按 seed 去重：每颗 seed 至多发一个包，同一
/// seed 的重复轮询不再抓位图。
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

        var packet: CursorPacket? {
            guard width >= 0, width <= Int(UInt16.max),
                  height >= 0, height <= Int(UInt16.max),
                  hotX >= 0, hotX <= Int(UInt16.max),
                  hotY >= 0, hotY <= Int(UInt16.max) else { return nil }
            return CursorPacket(seed: seed, width: UInt16(width), height: UInt16(height),
                                hotX: UInt16(hotX), hotY: UInt16(hotY),
                                scale: scale, visible: visible, png: png)
        }
    }

    struct Hooks {
        /// 轻量 seed 读取；nil 表示当前没有可信来源（本 tick 直接跳过）。
        var currentSeed: () -> UInt32?
        /// 重量抓取，仅在 seed 变化后调用。nil/失败 = 这颗 seed 不发包，
        /// 等下一次形态变化再试。
        var snapshot: (UInt32) -> Frame?
    }

    /// 定时器队列：所有 tracker 状态只在它上面变动（测试直接调 pollOnce
    /// 时由锁保护）。
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var lastSentSeed: UInt32?
    private var stopped = false
    private var timer: DispatchSourceTimer?
    let hooks: Hooks
    /// 生产路径发 `PacketType.cursor`；测试注入收集器。发送失败由生产实现
    /// 停表（会话已在拆除，heartbeat 会先于它报错）。
    var sendHandler: ((CursorPacket) -> Void)?
    // 测试/日志自省（锁内更新）。
    private(set) var snapshotCalls = 0
    private(set) var sentPackets = 0

    /// 测试与注入入口。
    init(hooks: Hooks, queue: DispatchQueue = DispatchQueue(label: "boltkvm.cursor")) {
        self.hooks = hooks
        self.queue = queue
    }

    /// 生产入口：真实钩子 + 真实发送。
    convenience init(connection: TCPConnection) {
        self.init(hooks: CGSCursorSupport.trackerHooks(scaleHint: ServerCursorTracker.displayScale))
        let conn = connection
        var sendFailed = false
        sendHandler = { [weak self] pkt in
            guard let self, !sendFailed else { return }
            do {
                try conn.send(packet(type: .cursor, payload: pkt.encode()))
                self.noteSent()
            } catch {
                // 首次失败即停表：连接已在拆除，30 Hz 的报错没有意义。
                sendFailed = true
                log("cursor: send failed (\(error.localizedDescription)); tracker stopped")
                self.stop()
            }
        }
    }

    /// 被控端主屏后备缩放（光标位图按它渲染）。仅用于客户端 pt 折算。
    static var displayScale: () -> UInt8 {
        { UInt8(max(1, min(4, Int(NSScreen.main?.backingScaleFactor ?? 1)))) }
    }

    private func noteSent() {
        lock.lock()
        sentPackets += 1
        lock.unlock()
    }

    /// 一次轻量检查。30 Hz 由 start() 的定时器驱动；测试直接调用。
    ///
    /// 锁只护状态读写，不护抓取：snapshot 是毫秒级操作（位图 + PNG 编码），
    /// 握着锁会卡住 stop()。生产路径只有定时器一个线程会进来，锁天然无
    /// 争用；测试顺序调用，同样安全。
    func pollOnce() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        let seed = hooks.currentSeed()
        // 常态路径：seed 未变（整数比对）→ 立即返回，不碰位图。
        guard let seed, seed != lastSentSeed else { lock.unlock(); return }
        // 记下 seed 再抓取：抓取失败也不在 30 Hz 里重试同一颗 seed（抓取是
        // 毫秒级操作，失败通常意味着本环境拿不到位图，重试只会烧 CPU）。
        lastSentSeed = seed
        snapshotCalls += 1
        lock.unlock()

        let frame = hooks.snapshot(seed)
        guard let frame, let pkt = frame.packet else { return }
        lock.lock()
        let alive = !stopped
        lock.unlock()
        if alive {
            sendHandler?(pkt)
        }
    }

    func start() {
        lock.lock()
        guard !stopped, timer == nil else { lock.unlock(); return }
        lock.unlock()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.2, repeating: 1.0 / 30.0, leeway: .milliseconds(5))
        t.setEventHandler { [weak self] in self?.pollOnce() }
        t.resume()
        lock.lock()
        timer = t
        lock.unlock()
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

/// 主控端：把 `CursorPacket` 重建为 `NSCursor`，按 seed 缓存最近 32 个；指针
/// 在远端画面内且不悬在 HUD 上时在主线程原生应用，移出画面 / 悬停 HUD /
/// 远端隐藏光标时还原箭头。
///
/// NSCursor 是 push/pop 语义：进入画面 push 远端光标，离开 pop（回落到本地
/// UI 自己的箭头/I-beam），同一颗 seed 在画面内移动不重复 push。所有可变
/// 状态只在主线程变动；`handle(packet:)` 由 pump 线程调用，内部跳主线程。
final class ClientCursorApplier {
    struct PointerContext: Equatable {
        /// 指针位于远端画面（按图像宽高比扣掉黑边后的 fitted 矩形）内。
        var inVideo = false
        /// 指针悬停在可见的 FullScreenHUDView 上。
        var overHUD = false

        static let outside = PointerContext()
    }

    /// 任务书要求的缓存容量：最近 32 个 seed。
    static let cacheCapacity = 32

    /// 指针上下文来源（ClientController 注入）。缺省视为画面外（还原箭头）。
    var pointerContextProvider: (() -> PointerContext)?
    /// 包 → NSCursor。可注入以便测试统计重建次数。
    var cursorBuilder: (CursorPacket) -> NSCursor? = ClientCursorApplier.makeCursor
    /// push/pop 可注入（默认真 set/pop），测试据此断言光标栈行为。
    var pushHandler: (NSCursor) -> Void = { $0.set() }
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

    /// pump 线程入口：光标包只在新形态变化时到达，跳主线程的开销可忽略。
    func handle(packet: CursorPacket) {
        DispatchQueue.main.async { [weak self] in self?.apply(packet) }
    }

    /// 主线程：缓存命中直接换，未命中才解码构建；然后按指针上下文刷新。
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
                let evicted = lruOrder.removeFirst()
                cache.removeValue(forKey: evicted)
            }
            latestSeed = seed
            latestCursor = cursor
        } else {
            // 解码失败（坏 PNG 等）：这颗 seed 不可用，还原箭头且不缓存失败结果。
            latestSeed = nil
            latestCursor = nil
        }
        refresh()
    }

    /// 主线程：按指针上下文维护 push/pop 平衡。同一 seed 不重复 push；
    /// 换 seed 先 pop 旧的再 push 新的，光标栈永远只多一层。
    func refresh() {
        let ctx = pointerContextProvider?() ?? .outside
        let wantRemote = ctx.inVideo && !ctx.overHUD && latestCursor != nil
        if wantRemote {
            if pushed {
                if appliedSeed != latestSeed {
                    popHandler()
                    pushHandler(latestCursor!)
                    popCount += 1
                    pushCount += 1
                    appliedSeed = latestSeed
                }
            } else {
                pushHandler(latestCursor!)
                pushCount += 1
                pushed = true
                appliedSeed = latestSeed
            }
        } else if pushed {
            popHandler()
            popCount += 1
            pushed = false
            appliedSeed = nil
        }
    }

    /// 会话结束（任何线程调用）：还原本地光标并清空缓存。新会话从干净状态
    /// 开始，远端服务端会在首 tick 重新推送当前形态。已在主线程时同步执行
    /// （disconnect() 正是主线程调用，箭头立即还原，不等下一轮 runloop）。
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
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func touch(_ seed: UInt32) {
        lruOrder.removeAll { $0 == seed }
        lruOrder.append(seed)
    }

    /// PNG → NSCursor。`scale` 把位图 px 折算回 pt（2x 位图显示成 1x pt 尺寸），
    /// hotspot 同步折算。位图实际像素与声明的 width/height 以实际像素为准。
    static func makeCursor(_ packet: CursorPacket) -> NSCursor? {
        guard packet.visible, !packet.png.isEmpty else { return nil }
        guard let image = NSImage(data: packet.png) else { return nil }
        let scale = Double(max(1, min(4, packet.scale)))
        let pixels = image.representations.first.map { NSSize(width: CGFloat($0.pixelsWide), height: CGFloat($0.pixelsHigh)) } ?? image.size
        guard pixels.width >= 1, pixels.height >= 1 else { return nil }
        image.size = NSSize(width: CGFloat(Double(pixels.width) / scale),
                            height: CGFloat(Double(pixels.height) / scale))
        let hotX = CGFloat(Double(packet.hotX) / scale)
        let hotY = CGFloat(Double(packet.hotY) / scale)
        return NSCursor(image: image, hotSpot: NSPoint(x: hotX, y: hotY))
    }

    /// 画面内「实际是远端画面」的矩形：与 WindowInputCapture 同一套 letterbox
    /// 数学（居中、等比、黑边不算画面）。抽出来复用 + 可测。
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
