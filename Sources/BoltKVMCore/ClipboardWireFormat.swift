import Foundation

/// 剪贴板线格式与清单结构：PromiseFrame、IncomingPromise、FilePhase、ClipboardBundle、StreamManifest。
/// 从 Clipboard.swift 拆出（硬伤 1 大文件拆分，纯搬移）。

// MARK: - promise 线格式

/// capability 协商对端之间的懒拉取方言，骑在 `.clipboard` / `.clipboardRequest` 包上。首字
/// 节恒为 promiseMarker（legacy 分片首字节为小号顺序 transferID 高位，永不相同）。
enum PromiseFrame {
    enum Kind: UInt8 {
        case offer = 1
        case request = 2
        case data = 3
        case cancel = 4
    }

    struct Offer {
        struct AdvertisedUTI {
            let uti: String
            let promised: Bool
        }
        let transferID: UInt32
        let name: String              // 自由文本标签，仅日志用，永不路径
        let totalBytes: Int64
        let utis: [AdvertisedUTI]
        let inline: [ClipboardBundle.Entry]
        /// 完整 bundle 的 SHA-256。旧端忽略 Offer 尾部新增字段；旧 Offer 没有该字段时
        /// 仍回退到元数据指纹。懒拉取内容不能只靠 UTI 去重，否则不同的大条目会碰撞。
        let contentSHA256: Data?

        init(transferID: UInt32, name: String, totalBytes: Int64,
             utis: [AdvertisedUTI], inline: [ClipboardBundle.Entry], contentSHA256: Data? = nil) {
            self.transferID = transferID
            self.name = name
            self.totalBytes = totalBytes
            self.utis = utis
            self.inline = inline
            self.contentSHA256 = contentSHA256
        }

        /// 防回环指纹：优先使用完整内容哈希，不含易变 transferID。
        func contentFingerprint() -> Data {
            if let contentSHA256, contentSHA256.count == 32 {
                return Data("BKVM-SHA256".utf8) + contentSHA256
            }
            var d = Data()
            // 旧 Offer 没有内容哈希。总字节数至少能区分大多数不同内容；
            // 新发送端一律携带 SHA-256，不再依赖这种有损回退。
            d.appendInt64BE(totalBytes)
            d.appendUInt32BE(UInt32(utis.count))
            for uti in utis {
                d.append(Data(uti.uti.utf8)); d.append(uti.promised ? 1 : 0)
            }
            d.appendUInt32BE(UInt32(inline.count))
            for entry in inline {
                d.append(Data(entry.uti.utf8)); d.appendUInt32BE(UInt32(entry.data.count)); d.append(entry.data)
            }
            d.append(Data(name.utf8))
            return d
        }

        func encode() -> Data {
            var d = Data([ClipboardSync.promiseMarker, Kind.offer.rawValue])
            d.appendUInt32BE(transferID)
            d.appendInt64BE(totalBytes)
            let nameBytes = Data(name.utf8)
            d.appendUInt16BE(UInt16(clamping: nameBytes.count)); d.append(nameBytes)
            d.appendUInt16BE(UInt16(clamping: utis.count))
            for uti in utis {
                let bytes = Data(uti.uti.utf8)
                d.appendUInt16BE(UInt16(clamping: bytes.count)); d.append(bytes); d.append(uti.promised ? 1 : 0)
            }
            d.appendUInt16BE(UInt16(clamping: inline.count))
            for entry in inline {
                let bytes = Data(entry.uti.utf8)
                d.appendUInt16BE(UInt16(clamping: bytes.count)); d.append(bytes)
                d.appendUInt32BE(UInt32(clamping: entry.data.count)); d.append(entry.data)
            }
            // 追加在末尾：旧接收端按原字段解码后忽略尾随字节，新接收端据此
            // 区分两个「UTI 相同但内容不同」的懒拉取条目。
            if let contentSHA256, contentSHA256.count == 32 { d.append(contentSHA256) }
            return d
        }

        static func decode(_ data: Data) -> Offer? {
            guard data.count >= 2, data[data.startIndex] == ClipboardSync.promiseMarker,
                  data[data.startIndex + 1] == Kind.offer.rawValue else { return nil }
            var r = WireReader(data, data.startIndex + 2)
            guard let id = r.u32(), let total = r.i64(), total >= 0,
                  total <= Int64(ClipboardSync.defaultMaxItemBytes) * 4,
                  let name = r.string(maxBytes: 512), let utiCount = r.u16(), utiCount <= 64 else { return nil }
            var utis: [AdvertisedUTI] = []
            for _ in 0..<utiCount {
                guard let uti = r.string(maxBytes: 256), let flag = r.byte() else { return nil }
                utis.append(.init(uti: uti, promised: flag == 1))
            }
            guard let inlineCount = r.u16(), inlineCount <= 64 else { return nil }
            var inline: [ClipboardBundle.Entry] = []
            for _ in 0..<inlineCount {
                guard let uti = r.string(maxBytes: 256), let len = r.u32(),
                      len <= ClipboardSync.promiseInlineBytes, let payload = r.bytes(Int(len)) else { return nil }
                inline.append(.init(uti: uti, data: payload))
            }
            let digest = r.bytes(32)
            return Offer(transferID: id, name: name, totalBytes: total, utis: utis, inline: inline,
                         contentSHA256: digest)
        }
    }

    static func encodeRequest(id: UInt32) -> Data {
        var d = Data([ClipboardSync.promiseMarker, Kind.request.rawValue]); d.appendUInt32BE(id); return d
    }

    struct DataChunk {
        let id: UInt32
        let total: Int64
        let offset: Int64
        let chunk: Data
    }

    static func encodeData(id: UInt32, total: Int64, offset: Int64, chunk: Data) -> Data {
        var d = Data([ClipboardSync.promiseMarker, Kind.data.rawValue])
        d.appendUInt32BE(id); d.appendInt64BE(total); d.appendInt64BE(offset)
        d.appendUInt32BE(UInt32(clamping: chunk.count)); d.append(chunk)
        return d
    }

    static func decodeData(_ data: Data) -> DataChunk? {
        guard data.count >= 26, data[data.startIndex] == ClipboardSync.promiseMarker,
              data[data.startIndex + 1] == Kind.data.rawValue else { return nil }
        let b = data.startIndex
        let len = Int(data.readUInt32BE(b + 22))
        guard len >= 0, len <= TCPConnection.maxPayload, data.count >= 26 + len else { return nil }
        return DataChunk(id: data.readUInt32BE(b + 2), total: data.readInt64BE(b + 6),
                         offset: data.readInt64BE(b + 14), chunk: data.subdata(in: (b + 26)..<(b + 26 + len)))
    }

    static func encodeCancel(id: UInt32) -> Data {
        var d = Data([ClipboardSync.promiseMarker, Kind.cancel.rawValue]); d.appendUInt32BE(id); return d
    }

    /// BE 字段顺序读取助手；任何越界返回 nil（fail closed）。
    private struct WireReader {
        let data: Data
        var offset: Int
        init(_ data: Data, _ offset: Int) { self.data = data; self.offset = offset }
        mutating func byte() -> UInt8? {
            guard offset < data.endIndex else { return nil }
            defer { offset += 1 }
            return data[offset]
        }
        mutating func u16() -> UInt16? {
            guard let hi = byte(), let lo = byte() else { return nil }
            return UInt16(hi) << 8 | UInt16(lo)
        }
        mutating func u32() -> UInt32? {
            guard let a = byte(), let b = byte(), let c = byte(), let d = byte() else { return nil }
            return UInt32(a) << 24 | UInt32(b) << 16 | UInt32(c) << 8 | UInt32(d)
        }
        mutating func i64() -> Int64? {
            guard let high = u32(), let low = u32() else { return nil }
            return Int64(bitPattern: (UInt64(high) << 32) | UInt64(low))
        }
        mutating func bytes(_ count: Int) -> Data? {
            guard count >= 0, offset + count <= data.endIndex else { return nil }
            defer { offset += count }
            return data.subdata(in: offset..<(offset + count))
        }
        mutating func string(maxBytes: Int) -> String? {
            guard let len = u16(), len > 0, len <= maxBytes, let raw = bytes(Int(len)),
                  let s = String(data: raw, encoding: .utf8) else { return nil }
            return s
        }
    }
}

/// promised 整包的接收侧重组。
final class IncomingPromise {
    let id: UInt32
    let totalBytes: Int64
    private(set) var buffer = Data()
    init(id: UInt32, totalBytes: Int64) { self.id = id; self.totalBytes = totalBytes }
    var isComplete: Bool { totalBytes >= 0 && Int64(buffer.count) >= totalBytes }

    /// false = 超出声明大小。
    func append(_ chunk: Data) -> Bool {
        guard Int64(buffer.count + chunk.count) <= totalBytes else { return false }
        buffer.append(chunk)
        return true
    }
}

// MARK: - 线结构

enum FilePhase: UInt8 {
    case begin = 1
    case chunk = 2
    case end = 3
    case abort = 4
    /// promise 路径：接收端粘贴了，发送端此刻流式直传。只在 capability 协商对端之间出现。
    case request = 5
}

struct ClipboardBundle {
    struct Entry {
        let uti: String
        let data: Data
    }
    var entries: [Entry]

    func encode() -> Data {
        var d = Data(capacity: 2 + entries.reduce(0) { $0 + 2 + $1.uti.utf8.count + 4 + $1.data.count })
        d.append(1)  // version
        d.append(UInt8(clamping: entries.count))
        for entry in entries {
            let uti = Data(entry.uti.utf8)
            d.appendUInt16BE(UInt16(clamping: uti.count))
            d.append(uti)
            d.appendUInt32BE(UInt32(clamping: entry.data.count))
            d.append(entry.data)
        }
        return d
    }

    static func decode(_ data: Data) -> ClipboardBundle? {
        guard data.count >= 2, data[data.startIndex] == 1 else { return nil }
        let count = Int(data[data.startIndex + 1])
        var offset = data.startIndex + 2
        var entries: [Entry] = []
        for _ in 0..<count {
            guard offset + 2 <= data.endIndex else { return nil }
            let utiLen = Int(data.readUInt16BE(offset))
            offset += 2
            guard utiLen > 0, offset + utiLen + 4 <= data.endIndex,
                  let uti = String(data: data.subdata(in: offset..<(offset + utiLen)), encoding: .utf8) else {
                return nil
            }
            offset += utiLen
            let len = Int(data.readUInt32BE(offset))
            offset += 4
            guard offset + len <= data.endIndex else { return nil }
            entries.append(Entry(uti: uti, data: data.subdata(in: offset..<(offset + len)))); offset += len
        }
        return entries.isEmpty ? nil : ClipboardBundle(entries: entries)
    }
}

/// 目录树流式清单：每个条目是相对传输根的路径，目录与文件同一列表，文件带 size 与 SHA-256。
/// 懒清单只在 capability 协商对端之间出现：旧对端解不了这份 JSON，begin 直接被拒收。
struct StreamManifest: Codable {
    struct Entry: Codable {
        var path: String
        var isDirectory: Bool
        var size: Int64
        var sha256: String
    }
    static let currentVersion = 1
    static let maxRoots = 64
    static let maxEntries = 16384
    static let maxPathBytes = 1024
    static let maxDepth = 64

    var version: Int = StreamManifest.currentVersion
    var rootNames: [String]
    var entries: [Entry]
    var totalBytes: Int64

    func encode() throws -> Data { try JSONEncoder().encode(self) }
    static func decode(_ data: Data) -> StreamManifest? {
        try? JSONDecoder().decode(StreamManifest.self, from: data)
    }

    /// 单个路径组件，无任何穿越花样。`:`/`\` 无意义且 Finder 渲染异常。
    static func isValidComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".."
            && !component.contains("/") && !component.contains("\\")
            && !component.contains("\0") && component != ":"
    }

    static func isValidPath(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= maxPathBytes, !path.hasPrefix("/") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.count <= maxDepth else { return false }
        return components.allSatisfy { isValidComponent(String($0)) }
    }

    static func isSafe(_ manifest: StreamManifest, maxTransferBytes: Int64 = 0) -> Bool {
        guard manifest.version == currentVersion, !manifest.rootNames.isEmpty,
              manifest.rootNames.count <= maxRoots, manifest.entries.count <= maxEntries else { return false }
        let roots = Set(manifest.rootNames)
        guard roots.count == manifest.rootNames.count,
              manifest.rootNames.allSatisfy({ isValidComponent($0) }) else { return false }
        var seen = Set<String>()
        var total: Int64 = 0
        for entry in manifest.entries {
            guard isValidPath(entry.path), let first = entry.path.split(separator: "/").first,
                  roots.contains(String(first)), !seen.contains(entry.path), entry.size >= 0,
                  entry.sha256.count == 64, entry.sha256.allSatisfy({ $0.isHexDigit }) else { return false }
            seen.insert(entry.path)
            if entry.isDirectory && entry.size != 0 { return false }
            let (sum, overflow) = total.addingReportingOverflow(entry.size)
            if overflow { return false }
            total = sum
        }
        // Every declared root must be backed by at least one entry (itself or a
        // descendant). A root with zero entries is the empty-manifest shape an
        // unreadable source produces; it cannot be pasted and must be rejected
        // before it becomes a phantom file promise on the receiver.
        for root in manifest.rootNames {
            guard seen.contains(root) || seen.contains(where: { $0.hasPrefix(root + "/") }) else {
                return false
            }
        }
        guard total == manifest.totalBytes else { return false }
        let diskLimit = ClipboardSync.freeDiskBytes() - ClipboardSync.diskReserve
        let limit = maxTransferBytes > 0 ? min(maxTransferBytes, diskLimit) : diskLimit
        return total <= limit
    }
}
