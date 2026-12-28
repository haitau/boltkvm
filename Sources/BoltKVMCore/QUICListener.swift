import Foundation
import Network
import Security
import CryptoKit

// MARK: - QUICListener（服务端监听，T2 拆分）

/// 服务端 QUIC 监听句柄：证书与 NetworkListener 只装配一次；每条接入的连接
/// 创建**全新** QUICEngine——sendCiphers/recvCiphers/registeredLanes/connection
/// 随实例会话私有，跨会话污染从结构上消失。四条流标签登记完毕的引擎进 FIFO
/// 队列并 signal，waitConnection 在信号量上取队首（T2：删掉 acceptGeneration
/// + usleep(20 ms) 轮询）。监听级 close 只结束监听任务；会话级 QUICTransport
/// .close() 只关本连接的引擎——首个客户端断开不再永久杀死监听（T2 修复：
/// 同一 QUICListenerHandle 可反复重连）。
@available(macOS 26.0, *)
final class QUICListener: QUICListenerHandle, @unchecked Sendable {
    private var listener: NetworkListener<QUIC>?
    private nonisolated(unsafe) var listenerRunner: Task<Void, Never>?
    private let ready = DispatchSemaphore(value: 0)
    private let acceptLock = NSLock()
    private nonisolated(unsafe) var listenerFailed: Error?
    /// 接入中（四条流未登记完）的会话引擎：监听在此持有强引用直到就位或
    /// 废弃——连接处理器返回后，连接由 adopt 任务与这份引用共同保活（与
    /// 单引擎时代「监听句柄全程持有引擎」的存活保证等价；处理器提前返回
    /// 会被框架拆连接，T8 探针记录）。
    private var adopting: [QUICEngine] = []
    /// 已就位等待取走的会话引擎，FIFO。
    private var readyQueue: [QUICEngine] = []
    private let acceptSignal = DispatchSemaphore(value: 0)

    /// 实际绑定的 UDP 端口（port 0 = 内核分配；回环测试用它拿端口）。
    var boundPort: UInt16? { listener?.port?.rawValue }

    /// 装配并启动监听（Bonjour TXT 可选）。证书与监听只装配一次，waitConnection
    /// 可按小超时反复调用（auto 模式的轮询切片）。
    func startListener(port: UInt16, bindSpec: String, identity: sec_identity_t,
                       txtRecord: [String: String]?) throws {
        let params = NWParameters()
        params.requiredLocalEndpoint = try QUICEngine.endpoint(for: try resolveBindAddress(bindSpec), port: port)
        // 不设 allowLocalEndpointReuse：实测它与 QUIC 连接的路径选择冲突
        // （accept 出来的连接 waiting(ENETDOWN)，握手 ETIMEDOUT）。端口占用
        // 让监听直接失败（auto 模式按瞬时错误重试）。
        let made: NetworkListener<QUIC>
        if let txtRecord {
            var serviceTXT = NWTXTRecord()
            for (k, v) in txtRecord { serviceTXT.setEntry(.string(v), for: k) }
            made = try NetworkListener<QUIC>(
                for: .bonjour(name: nil, type: DiscoveryConstants.serviceType, txtRecord: serviceTXT),
                using: .parameters(initialParameters: params) { QUICEngine.makeOptions(identity: identity, trustPeer: false) })
        } else {
            made = try NetworkListener<QUIC>(
                for: nil,
                using: .parameters(initialParameters: params) { QUICEngine.makeOptions(identity: identity, trustPeer: false) })
        }
        // NetworkListener 默认 newConnectionLimit=1（承袭 NWListener 语义）：
        // 一条连接在途——包括拆除尚未完成——时，后续连接只完成传输握手、
        // 不派发连接处理器。上一会话拆除偏慢的系统（macos-26 runner 的
        // 回环重连用例）上表现为：重连握手成功但应用层 authChallenge 永远
        // 不来，客户端 recv 等满超时。放宽到 16 以匹配会话排队/重连风暴
        // 模型（引擎侧 readyQueue 本就有界）。
        made.newConnectionLimit(16)
        listener = made
        made.onStateUpdate { [weak self] _, state in
            if let self {
                QUICTrace.emit("listener \(ObjectIdentifier(self).hashValue) state=\(state)")
            }
            switch state {
            case .ready: self?.ready.signal()
            case .failed(let e): self?.markListenerFailed(e)
            default: break
            }
        }
        // 连接处理器为每条连接造一个全新 QUICEngine 并登记进 adopting（监听
        // 持有强引用），await adopt 保持处理器存活至会话结束或 close()——
        // 处理器提前返回会被 NetworkListener 拆连接（T8 探针记录：~100ms
        // 后两端 ETIMEDOUT）。就位/废弃回调由监听侧收敛。
        let runner = Task { [weak self] in
            do {
                try await made.run { [weak self] conn in
                    guard let self else { return }
                    let engine = QUICEngine(isClient: false)
                    let lid = ObjectIdentifier(self).hashValue
                    QUICTrace.emit("listener \(lid) accept handler invoked engine=\(ObjectIdentifier(engine).hashValue)")
                    self.registerAdopting(engine)
                    await engine.adopt(connection: conn) { [weak self] session in
                        self?.sessionBecameReady(session)
                    } onAbandoned: { [weak self] session in
                        self?.sessionAbandoned(session)
                    }
                }
            } catch {
                self?.markListenerFailed(error)
            }
        }
        listenerRunner = runner
        guard ready.wait(timeout: .now() + 5) == .success, listenerFailed == nil else {
            runner.cancel()
            throw listenerFailed ?? QUICTransportError.streamSetupFailed("listener not ready")
        }
    }

    private func markListenerFailed(_ error: Error) {
        acceptLock.lock()
        if listenerFailed == nil { listenerFailed = error }
        acceptLock.unlock()
        ready.signal()
        acceptSignal.signal()   // 唤醒可能正挂在 waitConnection 上的调用方
    }

    /// 连接处理器（async 上下文）登记接入中的引擎；锁收在同步方法内。
    private func registerAdopting(_ engine: QUICEngine) {
        acceptLock.lock()
        adopting.append(engine)
        acceptLock.unlock()
    }

    /// 四条流标签登记完毕：从接入中名单移入 FIFO 就位队列并 signal。
    private func sessionBecameReady(_ engine: QUICEngine) {
        acceptLock.lock()
        adopting.removeAll { $0 === engine }
        readyQueue.append(engine)
        acceptLock.unlock()
        QUICTrace.emit("listener \(ObjectIdentifier(self).hashValue) ready engine=\(ObjectIdentifier(engine).hashValue) queued=\(pendingReadyCount)")
        acceptSignal.signal()
    }

    /// 注册中途出错：从接入中名单释放（引擎自身已 noteSessionEOF）。
    private func sessionAbandoned(_ engine: QUICEngine) {
        acceptLock.lock()
        adopting.removeAll { $0 === engine }
        acceptLock.unlock()
        QUICTrace.emit("listener \(ObjectIdentifier(self).hashValue) abandoned engine=\(ObjectIdentifier(engine).hashValue)")
    }

    /// 已就位但等待取走的会话数（单测观测）。
    internal var pendingReadyCount: Int {
        acceptLock.lock(); defer { acceptLock.unlock() }
        return readyQueue.count
    }

    /// 等一条连接 + 四条流就位；nil = 超时或监听已失败（监听继续活着，可
    /// 再等）。在信号量上等队首就位连接，无轮询、无固定唤醒间隔。
    /// 出队时跳过已关闭/已 EOF 的引擎（排队期间对端断开或引擎被 close），
    /// 并回收它们留下的 acceptSignal 计数，避免把死会话交付出去或让后续
    /// 等待被陈旧信号空转唤醒。
    func waitConnection(timeoutSeconds: Double) throws -> QUICTransport? {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0.05, timeoutSeconds) * 1e9)
        while true {
            acceptLock.lock()
            var next: QUICEngine?
            var dead: [QUICEngine] = []
            while !readyQueue.isEmpty {
                let candidate = readyQueue.removeFirst()
                if candidate.isAcceptableForListener() {
                    next = candidate
                    break
                }
                dead.append(candidate)
            }
            let failed = listenerFailed != nil
            let adoptingCount = adopting.count
            let readyCount = readyQueue.count
            acceptLock.unlock()
            for engine in dead { engine.close() }
            if let next {
                QUICTrace.emit("waitConnection -> engine=\(ObjectIdentifier(next).hashValue) adopting=\(adoptingCount) queuedBefore=\(readyCount)")
                return QUICTransport(engine: next)
            }
            if failed {
                QUICTrace.emit("waitConnection failed adopting=\(adoptingCount) queued=\(readyCount)")
                return nil
            }
            // 每条死引擎入队时各 signal 过一次，只回收 dead.count 个陈旧信号。
            // 不能无条件抽干：从释放 acceptLock 到这里之间到达的新有效连接
            // 也会 signal 一次，抽干会把它的唤醒一起吞掉，让 readyQueue 里
            // 明明已有可交付连接却阻塞到超时。
            if !dead.isEmpty {
                for _ in 0..<dead.count { _ = acceptSignal.wait(timeout: .now()) }
                // 回到循环头重查 readyQueue：新连接可能就在上述窗口内入队。
                continue
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline {
                QUICTrace.emit("waitConnection timeout adopting=\(adoptingCount) queued=\(readyCount)")
                return nil
            }
            _ = acceptSignal.wait(timeout: .now() + Double(deadline - now) / 1e9)
        }
    }

    /// 幂等关闭监听：结束监听任务、关闭尚未交付的接入中/排队中会话引擎。
    /// 已交付出去的会话引擎归各自 QUICTransport 所有，不受影响。
    func close() {
        acceptLock.lock()
        let runner = listenerRunner
        listenerRunner = nil
        let unadopted = adopting
        let queued = readyQueue
        adopting = []
        readyQueue = []
        acceptLock.unlock()
        QUICTrace.emit("listener \(ObjectIdentifier(self).hashValue) close adopting=\(unadopted.count) queued=\(queued.count)")
        runner?.cancel()
        for engine in unadopted { engine.close() }
        for engine in queued { engine.close() }
    }
}
