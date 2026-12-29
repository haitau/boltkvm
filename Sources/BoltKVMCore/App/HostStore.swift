import Foundation

/// One saved remote Mac, as shown in the connection list (R1).
///
/// Secrets are never stored here: `pskAccount` is only the *name* of the file in
/// `keys/` (see `HostSecrets`), nil meaning "use ~/.boltkvm-key".
struct SavedHost: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var host: String
    var port: UInt16
    var pskAccount: String?
    /// nil means "whatever the server starts with".
    var width: Int?
    var height: Int?
    /// nil keeps the old global preference; the editor sets these explicitly.
    var forwardInput: Bool?
    var audio: Bool?
    /// Capture this controller's microphone and return it to the controlled
    /// Mac. nil keeps the global preference; default off.
    var mic: Bool?
    /// 0 = standard BT.709 8-bit, 1 = wide-gamut 10-bit P3. nil keeps the
    /// default, so hosts written by older builds keep working.
    var color: UInt8?
    var lastConnected: Date?
    /// 最近一次握手成功时派生密钥的指纹前缀（前 8 hex，与被控端 Bonjour 广播
    /// 的 TXT `fp` 同源同格式）。列表用它做「发现行 vs 保存行」的同机对账：
    /// mDNS 解析出的接口 IP 与保存的 IP 不一致时，指纹仍能并成一行。nil =
    /// 还没成功连过（旧列表升级后也是 nil）。
    var lastSeenFingerprint: String?
    /// 每主机传输选择："tcp"（默认）/ "quic"（严格，失败不回退）/" auto"
    /// （QUIC 优先回退 TCP）。nil = 旧行为（env 覆盖 → tcp）。QUIC 会话的
    /// 视频帧不经 SessionCipher（T3 单层加密），2026-12-10 定位的卡顿病理
    /// （大帧解密页错误风暴）不适用；实验 B 实测其控制面隔离优 3.7×。
    var transport: String?

    init(id: UUID = UUID(), name: String, host: String, port: UInt16 = 7474,
         pskAccount: String? = nil, width: Int? = nil, height: Int? = nil,
         forwardInput: Bool? = nil, audio: Bool? = nil,
         mic: Bool? = nil,
         color: UInt8? = nil, lastConnected: Date? = nil,
         lastSeenFingerprint: String? = nil, transport: String? = nil) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.pskAccount = pskAccount
        self.width = width
        self.height = height
        self.forwardInput = forwardInput
        self.audio = audio
        self.mic = mic
        self.color = color
        self.lastConnected = lastConnected
        self.lastSeenFingerprint = lastSeenFingerprint
        self.transport = transport
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, host, port, width, height, forwardInput, audio, mic, color, lastConnected
        case pskAccount
        case lastSeenFingerprint
        case transport
        /// Written by the earlier Keychain-backed build; read once, then re-encoded
        /// under the new name.
        case legacyPSK = "pskKeychainAccount"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decode(UInt16.self, forKey: .port)
        width = try c.decodeIfPresent(Int.self, forKey: .width)
        height = try c.decodeIfPresent(Int.self, forKey: .height)
        forwardInput = try c.decodeIfPresent(Bool.self, forKey: .forwardInput)
        audio = try c.decodeIfPresent(Bool.self, forKey: .audio)
        mic = try c.decodeIfPresent(Bool.self, forKey: .mic)
        color = try c.decodeIfPresent(UInt8.self, forKey: .color)
        lastConnected = try c.decodeIfPresent(Date.self, forKey: .lastConnected)
        pskAccount = try c.decodeIfPresent(String.self, forKey: .pskAccount)
            ?? c.decodeIfPresent(String.self, forKey: .legacyPSK)
        lastSeenFingerprint = try c.decodeIfPresent(String.self, forKey: .lastSeenFingerprint)
        transport = try c.decodeIfPresent(String.self, forKey: .transport)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(host, forKey: .host)
        try c.encode(port, forKey: .port)
        try c.encodeIfPresent(width, forKey: .width)
        try c.encodeIfPresent(height, forKey: .height)
        try c.encodeIfPresent(forwardInput, forKey: .forwardInput)
        try c.encodeIfPresent(audio, forKey: .audio)
        try c.encodeIfPresent(mic, forKey: .mic)
        try c.encodeIfPresent(color, forKey: .color)
        try c.encodeIfPresent(lastConnected, forKey: .lastConnected)
        try c.encodeIfPresent(pskAccount, forKey: .pskAccount)
        try c.encodeIfPresent(lastSeenFingerprint, forKey: .lastSeenFingerprint)
        try c.encodeIfPresent(transport, forKey: .transport)
    }
}

/// Persistence for the connection list. Small enough that a JSON file rewritten
/// on every change is simpler than a database, and it keeps the file inspectable.
final class HostStore {
    static let shared = HostStore()

    private let fileURL: URL
    private var items: [SavedHost] = []

    /// 全部可变入口（reload/persist/改列表）都约定在主线程执行——items 与两个
    /// 错误标记无锁，主线程约定就是唯一的同步保护。调用点核实（2026-12-16）：
    /// HostListModel 的 UI 动作、ClientSession 认证成功后的主线程 hop
    /// （ClientSession.swift onAuthenticated）、AppMain 角色启动/会话收尾、
    /// CLI doctor（同步跑在 @main async 的起始主线程，实测）均在主线程。
    private func assertMainThread(_ function: String = #function) {
        assert(Thread.isMainThread, "HostStore.\(function) 必须在主线程调用（无锁，主线程约定是唯一同步保护）")
    }

    /// - Parameter directory: overridable so tests do not touch the real list.
    init(directory: URL? = nil) {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory,
                                                         in: .userDomainMask)[0]
            .appendingPathComponent("BoltKVM", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        fileURL = base.appendingPathComponent("hosts.json")
        reload()
    }

    var hosts: [SavedHost] { items }
    /// 最近一次 reload 失败原因（文件损坏/不可读）；nil = 正常。损坏的原件会
    /// 保留为同目录 `hosts.corrupt.json`，避免下一次 persist 覆盖后无从排查。
    private(set) var lastLoadError: String?
    /// 最近一次 persist 失败原因。
    private(set) var lastPersistError: String?

    func reload() {
        assertMainThread()
        lastLoadError = nil
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            items = []
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            // Must mirror the encoder below, otherwise every date fails to decode and
            // the whole list silently reloads as empty.
            decoder.dateDecodingStrategy = .iso8601
            items = try decoder.decode([SavedHost].self, from: data)
        } catch {
            items = []
            lastLoadError = error.localizedDescription
            let backup = fileURL.deletingLastPathComponent().appendingPathComponent("hosts.corrupt.json")
            try? FileManager.default.removeItem(at: backup)
            if (try? FileManager.default.copyItem(at: fileURL, to: backup)) != nil {
                log("hosts: cannot load list: \(error.localizedDescription); original kept at \(backup.path)")
            } else {
                log("hosts: cannot load list: \(error.localizedDescription)")
            }
        }
    }

    @discardableResult
    func add(_ host: SavedHost) -> SavedHost {
        assertMainThread()
        items.append(host)
        persist()
        return host
    }

    func update(_ host: SavedHost) {
        assertMainThread()
        guard let index = items.firstIndex(where: { $0.id == host.id }) else { return }
        items[index] = host
        persist()
    }

    func remove(id: UUID) {
        assertMainThread()
        items.removeAll { $0.id == id }
        persist()
    }

    /// Records a successful connection so the list can sort by recency.
    func touch(id: UUID, at date: Date = Date()) {
        assertMainThread()
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].lastConnected = date
        persist()
    }

    /// 握手成功后由会话回填（主线程调用，与列表其余读写同队列）：把派生密钥
    /// 指纹前缀记到匹配的保存主机上。归属口径与列表去重一致——host:port 相等，
    /// 或已记过同一指纹（IP 换了但仍认得出同一台机器）。找不到可归属的保存行
    /// （附近直连还没存过主机、CLI 会话没有列表）就静默丢弃。
    func rememberFingerprint(_ prefix: String, endpointHost: String, endpointPort: UInt16) {
        assertMainThread()
        guard !prefix.isEmpty else { return }
        let index = items.firstIndex { host in
            if host.host == endpointHost, host.port == endpointPort { return true }
            return host.lastSeenFingerprint == prefix
        }
        guard let index, items[index].lastSeenFingerprint != prefix else { return }
        items[index].lastSeenFingerprint = prefix
        persist()
    }

    /// First launch after the upgrade: turn the old single host/port into one
    /// record, then forget the old keys so they cannot drift apart again.
    /// Returns true when a record was created.
    @discardableResult
    func migrateLegacySingleHost(_ host: String, port: UInt16) -> Bool {
        assertMainThread()
        guard items.isEmpty, !host.isEmpty else { return false }
        add(SavedHost(name: host, host: host, port: port))
        return true
    }

    private func persist() {
        assertMainThread()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(items)
            try data.write(to: fileURL, options: .atomic)
            lastPersistError = nil
        } catch {
            lastPersistError = error.localizedDescription
            log("hosts: cannot save list: \(error.localizedDescription)")
        }
    }
}
