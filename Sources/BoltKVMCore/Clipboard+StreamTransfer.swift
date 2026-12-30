import Foundation
import CryptoKit

/// 文件与目录树流式 promise 传输：发送侧清单构建与分片激活、接收侧 staging 与 SHA-256 校验。
/// 从 Clipboard.swift 拆出（硬伤 1 大文件拆分，纯搬移）。
extension ClipboardSync {
    // MARK: - 目录树 promise（发送侧）

    /// 元数据 Offer：begin 帧携带相对路径清单（路径 + 大小 + SHA-256）与根名，零字节载荷；
    /// 对端粘贴后重发同一 begin（激活）并流式直传。
    func sendStreamOffer(_ urls: [URL]) {
        guard let built = Self.buildStreamManifest(urls: urls) else {
            log("clipboard: no readable file items; nothing offered")
            onFailure?("源文件不可读，未同步到对端")
            return
        }
        guard StreamManifest.isSafe(built.manifest, maxTransferBytes: maxTransferBytes) else {
            log("clipboard: refused folder copy; manifest rejected by safety checks"); onFailure?("文件夹清单未通过安全校验，未发送")
            return
        }
        let json: Data
        do { json = try JSONEncoder().encode(built.manifest) } catch { return }
        let id = allocTransferID()
        do { try sendBegin(id, json: json) }
        catch { log("clipboard: file offer failed: \(error)"); onFailure?("发送失败：\(error.localizedDescription)"); return }
        promisedItems.removeAll()
        promisedItems[id] = PromisedItem(source: .stream(manifest: built.manifest,
                                                         manifestData: json, roots: built.roots))
        let summary = "\(built.manifest.rootNames.count) item(s), \(built.manifest.totalBytes) B"
        log("clipboard: offered \(built.manifest.entries.count) entr(y/ies), \(summary) — bytes on paste")
        onSent?(summary)
    }

    /// 对端粘贴：先验证每个源文件此刻仍可读（不可读立即 abort 唤醒对端 Waiter），再发激活
    /// begin 并流式逐文件直传。
    private func fulfilStreamPromise(_ id: UInt32) {
        guard let item = promisedItems[id] else {
            log("clipboard: stream request for unknown transfer \(id); aborting")
            sendFileAbort(id); return
        }
        guard case .stream(let manifest, let manifestData, let roots) = item.source else {
            log("clipboard: stream request kind mismatch for transfer \(id)")
            sendFileAbort(id); return
        }
        guard !item.fulfilled else { return }
        promisedItems[id]?.fulfilled = true
        var slots: [(index: Int, url: URL)] = []
        for (index, entry) in manifest.entries.enumerated() where !entry.isDirectory {
            guard let url = Self.localURL(for: entry.path, roots: roots),
                  let handle = try? FileHandle(forReadingFrom: url) else {
                log("clipboard: source unreadable for \(entry.path); aborting transfer \(id)"); onFailure?("源文件不可读，已中止传输")
                sendFileAbort(id); return
            }
            try? handle.close()
            slots.append((index, url))
        }
        do { try sendBegin(id, json: manifestData) }
        catch {
            log("clipboard: stream activation failed: \(error)")
            sendFileAbort(id)
            return
        }
        pumpFileChunks(id, slots, manifest.totalBytes,
                       "stream transfer complete, \(manifest.entries.count) entr(y/ies), \(manifest.totalBytes) B", nil)
    }

    // MARK: - 接收文件

    func handleFile(_ payload: Data) { queue.async { [weak self] in self?.receiveFile(payload) } }

    private func receiveFile(_ payload: Data) {
        guard !stopped, payload.count >= 5 else { return }
        let phase = payload[payload.startIndex], id = payload.readUInt32BE(payload.startIndex + 1)
        switch phase {
        case FilePhase.begin.rawValue:
            guard payload.count >= 9 else { return }
            let length = Int(payload.readUInt32BE(payload.startIndex + 5))
            guard length > 0, payload.count >= 9 + length else { return }
            let json = payload.subdata(in: (payload.startIndex + 9)..<(payload.startIndex + 9 + length))
            let stream = StreamManifest.decode(json)
            guard let stream, StreamManifest.isSafe(stream, maxTransferBytes: maxTransferBytes) else {
                log("clipboard: rejected unsafe or unsupported file manifest"); onFailure?("文件清单未通过安全校验，已忽略")
                sendFileAbort(id); return
            }
            if let existing = incomingStreams[id] { existing.activate(); return }  // 激活，幂等
            while incomingStreams.count >= 8 {   // 约束从未激活的懒清单数量，防恶意对端堆积
                let oldest = incomingStreams.keys.sorted().first!
                incomingStreams[oldest]?.abort(); incomingStreams[oldest] = nil
                deliver(id: oldest, &streamWaiters, nil as [URL]?)
            }
            let transfer = IncomingStreamTransfer(id: id, manifest: stream, manifestData: json)
            incomingStreams[id] = transfer
            applyStreamPlaceholder(transfer)
            log("clipboard: file promise received, \(stream.entries.count) entr(y/ies), \(stream.totalBytes) B — bytes on paste")
        case FilePhase.chunk.rawValue:
            guard payload.count >= 7, let stream = incomingStreams[id] else { return }
            stream.append(index: Int(payload.readUInt16BE(payload.startIndex + 5)),
                          data: payload.subdata(in: (payload.startIndex + 7)..<payload.endIndex))
            // P1：每个到达的字节块都是进度，续期粘贴等待的无进度 deadline。
            for waiter in streamWaiters[id] ?? [] { waiter.renew(seconds: Self.fileFetchStallSeconds) }
            if stream.didFail {
                log("clipboard: stream transfer \(id) failed; aborting"); onFailure?("文件传输失败")
                sendFileAbort(id); completeStream(id: id, urls: nil)
            }
        case FilePhase.end.rawValue:
            guard let stream = incomingStreams[id] else { return }
            if let urls = stream.finish() {
                applyFileURLs(urls)
                log("clipboard: stream transfer applied, \(urls.count) item(s) in \(stream.destination.path)")
                completeStream(id: id, urls: urls)
            } else {
                log("clipboard: stream transfer failed verification; nothing pasted"); onFailure?("文件校验失败，未粘贴")
                stream.abort(); completeStream(id: id, urls: nil)
            }
        case FilePhase.request.rawValue:
            fulfilStreamPromise(id)   // 发送侧：对端用户粘贴了
        case FilePhase.abort.rawValue:
            incomingStreams[id]?.abort()
            completeStream(id: id, urls: nil)   // P1：无论流是否已注册，秒级唤醒粘贴 Waiter
            log("clipboard: peer aborted the file transfer"); onFailure?("对方中止了文件传输")
        default:
            log("clipboard: unknown file phase \(phase)")
        }
    }

    // MARK: - 助手

    static func contentDigest(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    static func hash(_ data: Data) -> String {
        contentDigest(data).map { String(format: "%02x", $0) }.joined()
    }

    static func fileHash(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func fileSize(_ url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
    }

    /// 接收目录。测试用 `BOLTKVM_CLIPBOARD_DIR` 覆盖，不碰真实下载文件夹。
    static func inboxURL() -> URL {
        if let path = ProcessInfo.processInfo.environment["BOLTKVM_CLIPBOARD_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return downloads.appendingPathComponent("BoltKVM Clipboard", isDirectory: true)
    }

    static func freeDiskBytes() -> Int64 {
        (try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
    }

    /// symlink 任何层级出现即拒绝：接收端无法安全表示指向接收目录外的链接。
    static func containsSymlink(_ url: URL) -> Bool {
        let keys: [URLResourceKey] = [.isSymbolicLinkKey]
        if (try? url.resourceValues(forKeys: Set(keys)))?.isSymbolicLink == true { return true }
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) else { return false }
        for case let child as URL in e {
            if (try? child.resourceValues(forKeys: Set(keys)).isSymbolicLink) == true { return true }
        }
        return false
    }

    /// 把复制的 URL 走成相对路径清单；树内任何 symlink 拒绝整棵树。
    static func buildStreamManifest(urls: [URL]) -> (manifest: StreamManifest, roots: [URL])? {
        var entries: [StreamManifest.Entry] = []
        var rootNames: [String] = []
        var roots: [URL] = []
        let fm = FileManager.default
        let zeroHash = String(repeating: "0", count: 64)
        func leaf(_ url: URL, _ rel: String) -> StreamManifest.Entry? {
            guard let size = fileSize(url), let hash = fileHash(url) else { return nil }
            return .init(path: rel, isDirectory: false, size: size, sha256: hash)
        }
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                log("clipboard: skipped symlink \(url.lastPathComponent)"); continue
            }
            let root = url.lastPathComponent
            guard StreamManifest.isValidComponent(root) else {
                log("clipboard: skipped \(root); name is not a safe path component"); continue
            }
            if isDir.boolValue {
                guard !containsSymlink(url) else {
                    log("clipboard: skipped folder \(url.lastPathComponent); symlinks are not supported")
                    continue
                }
                entries.append(.init(path: root, isDirectory: true, size: 0, sha256: zeroHash))
                var subtree: [StreamManifest.Entry] = []
                for (child, rel, isChildDir) in walkDirectoryTree(url) {
                    if isChildDir { subtree.append(.init(path: rel, isDirectory: true, size: 0, sha256: zeroHash)) }
                    else if let file = leaf(child, rel) { subtree.append(file) }
                }
                entries.append(contentsOf: subtree.sorted { $0.path < $1.path })
            } else if let file = leaf(url, root) {
                entries.append(file)
            } else {
                // size/hash unreadable (e.g. TCC-protected source): do NOT append a root
                // with zero entries — the receiver would paste nothing and fail later.
                log("clipboard: skipped unreadable file \(root)")
                continue
            }
            rootNames.append(root)
            roots.append(url)
        }
        guard !rootNames.isEmpty else { return nil }
        return (StreamManifest(version: StreamManifest.currentVersion, rootNames: rootNames, entries: entries,
                               totalBytes: entries.reduce(Int64(0)) { $0 + $1.size }), roots)
    }

    /// 磁盘枚举可能给出 symlink 解析后的前缀（/private/var/…），调用方 URL 是未解析形式
    /// （/var/…），Foundation 无法可靠互转（2026-12-07 实测）。因此只枚举名字、用我们自己
    /// 的根 URL 拼子路径，前缀结构一致；rel = 相对根名的清单路径。
    private static func walkDirectoryTree(_ root: URL) -> [(url: URL, rel: String, isDirectory: Bool)] {
        let fm = FileManager.default
        var result: [(url: URL, rel: String, isDirectory: Bool)] = []
        var pending: [(url: URL, rel: String)] = [(root, root.lastPathComponent)]
        while let dir = pending.popLast() {
            for name in ((try? fm.contentsOfDirectory(atPath: dir.url.path)) ?? []).sorted() {
                let child = dir.url.appendingPathComponent(name)
                let rel = dir.rel + "/" + name
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &isDir) else { continue }
                result.append((child, rel, isDir.boolValue))
                if isDir.boolValue { pending.append((child, rel)) }
            }
        }
        return result
    }

    /// 清单条目路径 → 发送侧捕获的根 URL 下的绝对路径。
    static func localURL(for path: String, roots: [URL]) -> URL? {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard let first = components.first, !components.isEmpty,
              let root = roots.first(where: { $0.lastPathComponent == String(first) }) else { return nil }
        var url = root
        for component in components.dropFirst() { url.appendPathComponent(String(component)) }
        return url
    }
}

// MARK: - 流式树接收器

/// 一次在途懒树传输：manifest begin 时注册（磁盘尚无字节），发送端字节到来时激活。文件直
/// 接写进 staging 树，逐条目流式 SHA-256——校验随字节到达进行而非事后。peer abort、校验
/// 失败、会话 teardown（stop）都删除 staging：半棵树绝不活过会话。
final class IncomingStreamTransfer {
    let id: UInt32
    let manifest: StreamManifest
    let manifestData: Data
    let destination: URL
    private let staging: URL
    private var handles: [FileHandle?]
    private var written: [Int64]
    private var hashers: [SHA256?]
    private var activated = false
    private var closed = false
    private(set) var failed = false
    /// 调用方决定是否 abort 时的可读名称。
    var didFail: Bool { failed }

    init(id: UInt32, manifest: StreamManifest, manifestData: Data = Data()) {
        self.id = id
        self.manifest = manifest
        self.manifestData = manifestData
        self.destination = ClipboardSync.inboxURL()
        self.staging = destination.appendingPathComponent(".incoming-\(UUID().uuidString)", isDirectory: true)
        self.handles = Array(repeating: nil, count: manifest.entries.count)
        self.written = Array(repeating: 0, count: manifest.entries.count)
        self.hashers = Array(repeating: nil, count: manifest.entries.count)
    }

    /// 创建 staging 树并打开每个文件条目的写句柄。
    func activate() {
        guard !activated, !failed else { return }
        activated = true
        let fm = FileManager.default
        try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
        try? fm.createDirectory(at: staging, withIntermediateDirectories: true)
        log("clipboard: staging \(staging.path) entries=\(manifest.entries.count)")
        // 目录条目先建树：空目录没有文件条目替它顺带建父目录——纯空文件夹会死在
        // finish() 的 missing root（整批失败），非空树内的嵌套空目录此前静默丢失。
        for entry in manifest.entries where entry.isDirectory {
            do {
                try fm.createDirectory(at: staging.appendingPathComponent(entry.path),
                                       withIntermediateDirectories: true)
            } catch {
                log("clipboard: cannot stage directory \(entry.path): \(error)")
                failed = true; abort(); return
            }
        }
        for (index, entry) in manifest.entries.enumerated() where !entry.isDirectory {
            let url = staging.appendingPathComponent(entry.path)
            guard (try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                           withIntermediateDirectories: true)) != nil,
                  fm.createFile(atPath: url.path, contents: nil),
                  let handle = try? FileHandle(forWritingTo: url) else {
                log("clipboard: cannot stage \(entry.path)")
                failed = true; abort(); return
            }
            handles[index] = handle
            hashers[index] = SHA256()
        }
    }

    func append(index: Int, data: Data) {
        guard !failed, index >= 0, index < handles.count else {
            log("clipboard: stream chunk for out-of-range entry \(index)")
            failed = true; abort(); return
        }
        if !activated { activate() }
        guard !failed, let handle = handles[index], var hasher = hashers[index] else {
            log("clipboard: no staging handle for entry \(index) (failed=\(failed))")
            failed = true; abort(); return
        }
        // 声明大小逐块强制，而非只在 finish 比对：对端声明 1 字节条目却流出 GB 字节，必须
        // 在这里就挡住（磁盘配额）。
        let incoming = written[index] + Int64(data.count)
        guard incoming <= manifest.entries[index].size else {
            log("clipboard: entry \(index) exceeds declared size (\(incoming) > \(manifest.entries[index].size) B); aborting transfer")
            failed = true; abort(); return
        }
        do {
            try handle.write(contentsOf: data)
            hasher.update(data: data)
            hashers[index] = hasher
            written[index] += Int64(data.count)
        } catch {
            log("clipboard: write failed for entry \(index): \(error)")
            failed = true
        }
    }

    /// 校验全部条目（size + 流式哈希），把根移入收件箱并返回 URL。nil = 校验失败；两种结
    /// 果 staging 都销毁。多根按整批提交：任一目标落位失败则回滚已落位根，收件箱绝不
    /// 留下半批文件。
    func finish() -> [URL]? {
        defer { try? FileManager.default.removeItem(at: staging) }
        guard !failed else { return nil }
        closeHandles()
        let fm = FileManager.default
        for (index, entry) in manifest.entries.enumerated() where !entry.isDirectory {
            guard written[index] == entry.size else {
                log("clipboard: size mismatch for \(entry.path) (\(written[index]) vs \(entry.size))")
                return nil
            }
            let digest = hashers[index].map { hasher -> String in
                hasher.finalize().map { String(format: "%02x", $0) }.joined()
            } ?? ""
            guard digest == entry.sha256 else {
                log("clipboard: checksum mismatch for \(entry.path)")
                return nil
            }
        }
        // 先确认所有根都在 staging 内，再动收件箱。
        for root in manifest.rootNames {
            let source = staging.appendingPathComponent(root)
            guard fm.fileExists(atPath: source.path) else {
                log("clipboard: missing root \(root) in staged transfer")
                return nil
            }
        }
        // 两阶段提交：先把每个根挪到收件箱内的隐藏临时名（与目标同卷，rename 原子），
        // 全部成功后再统一改成最终唯一名；任一阶段失败都回滚已落位根。
        let batch = UUID().uuidString
        var staged: [(temporary: URL, target: URL)] = []
        for (index, root) in manifest.rootNames.enumerated() {
            let source = staging.appendingPathComponent(root)
            let temporary = destination.appendingPathComponent(".placing-\(batch)-\(index)")
            do {
                try fm.moveItem(at: source, to: temporary)
            } catch {
                log("clipboard: could not stage \(root) in inbox: \(error)")
                for item in staged { try? fm.removeItem(at: item.temporary) }
                return nil
            }
            staged.append((temporary, Self.unique(root, in: destination)))
        }
        var result: [URL] = []
        for (index, item) in staged.enumerated() {
            do {
                try fm.moveItem(at: item.temporary, to: item.target)
            } catch {
                log("clipboard: could not place \(manifest.rootNames[index]): \(error)")
                try? fm.removeItem(at: item.temporary)
                for placed in result { try? fm.removeItem(at: placed) }
                for pending in staged[(index + 1)...] { try? fm.removeItem(at: pending.temporary) }
                return nil
            }
            result.append(item.target)
        }
        return result
    }

    func abort() {
        closeHandles()
        try? FileManager.default.removeItem(at: staging)
    }

    private func closeHandles() {
        guard !closed else { return }
        closed = true
        for handle in handles { try? handle?.close() }
        handles = Array(repeating: nil, count: handles.count)
    }

    private static func unique(_ name: String, in directory: URL) -> URL {
        let fm = FileManager.default
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = directory.appendingPathComponent(name)
        var n = 2
        while fm.fileExists(atPath: candidate.path) {
            let next = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            candidate = directory.appendingPathComponent(next)
            n += 1
        }
        return candidate
    }
}
