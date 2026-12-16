import Foundation

/// 统一帧生命周期模型（审计项 #4）：每捕获帧分配单调 `frameID`，只有内容
/// 被确认送达客户端（ProRes 整帧入队 sendQueue 或一帧脏块分片全部入队）时
/// 才推进 `baselineID`；同时记录 `kind` / `capturePTS` / `admission` 状态与
/// 累计计数。先由 opt-in 的 auto-hybrid-prores 与 gpu-raw 两条 GPU 帧通路使用，
/// 旧的 hevc/prores/hybrid 路径保持逐字节不变。
enum FrameKind: String, Equatable {
    case proresFrame
    case lz4Tiles
    case gpuRawTiles
    case noChange
}

enum FrameAdmission: String, Equatable {
    case admitted
    case dropped
    case noChange
}

struct FrameRecord: Equatable {
    let frameID: UInt64
    let baselineID: UInt64
    let kind: FrameKind
    let capturePTSMicros: Int64
    let admission: FrameAdmission
}

struct FrameLedger {
    let capacity: Int
    private(set) var nextFrameID: UInt64 = 1
    private(set) var baselineID: UInt64 = 0
    private(set) var records: [FrameRecord] = []
    private(set) var admittedCount = 0
    private(set) var droppedCount = 0
    private(set) var noChangeCount = 0
    private(set) var byKind: [FrameKind: Int] = [:]

    init(capacity: Int = 128) {
        self.capacity = max(1, capacity)
    }

    /// 为即将处理的一帧分配单调 frameID。
    mutating func beginFrame() -> UInt64 {
        let id = nextFrameID
        nextFrameID += 1
        return id
    }

    /// 记录一帧终态。`advanceBaseline` 为 true 表示该帧内容已确认送达并成为
    /// 新的参考/差分基线，推进 baselineID。
    @discardableResult
    mutating func complete(frameID: UInt64, kind: FrameKind, capturePTSMicros: Int64,
                           admission: FrameAdmission, advanceBaseline: Bool) -> FrameRecord {
        if advanceBaseline { baselineID += 1 }
        switch admission {
        case .admitted: admittedCount += 1
        case .dropped: droppedCount += 1
        case .noChange: noChangeCount += 1
        }
        byKind[kind, default: 0] += 1
        let record = FrameRecord(frameID: frameID, baselineID: baselineID, kind: kind,
                                 capturePTSMicros: capturePTSMicros, admission: admission)
        records.append(record)
        if records.count > capacity {
            records.removeFirst(records.count - capacity)
        }
        return record
    }
}
