import Foundation
import AppKit

/// 粘贴等待与系统粘贴板写入：Waiter 调度、NSPasteboardItemDataProvider 按需物化回调与防回环写入。
/// 从 Clipboard.swift 拆出（硬伤 1 大文件拆分，纯搬移）。
extension ClipboardSync {
    // MARK: - 粘贴等待（主线程阻塞点，P1）

    func deliver<T>(id: UInt32, _ table: inout [UInt32: [Waiter<T>]], _ value: T?) {
        for waiter in table.removeValue(forKey: id) ?? [] { waiter.resolve(value) }
    }

    /// 流传输的终态：把 URL（或失败）交给所有 waiter。
    func completeStream(id: UInt32, urls: [URL]?) {
        incomingStreams[id] = nil
        deliver(id: id, &streamWaiters, urls)
    }

    /// 主线程粘贴等待的公共体：注册 waiter、首次发 request（每传输一次），等结果或无进度超时。
    private func waitFetch<T>(id: UInt32, stallSeconds: Double, request: @escaping (ClipboardSync) -> Bool,
                              register: @escaping (ClipboardSync, Waiter<T>) -> Void) -> T? {
        let waiter = Waiter<T>(stallSeconds: stallSeconds)
        queue.async { [weak self] in
            guard let self, !self.stopped else { waiter.resolve(nil); return }
            if !self.requestedPromises.contains(id) {
                self.requestedPromises.insert(id)
                if request(self) { log("clipboard: requesting transfer \(id) on paste") }
            }
            register(self, waiter)
        }
        let result = waiter.wait()
        // 成功与失败都要释放请求闸：失败允许用户重试，成功后的重复粘贴则
        // 优先命中 completedDataPromises，不再发网络请求。
        queue.async { [weak self] in self?.requestedPromises.remove(id) }
        return result
    }

    /// provider 取 promised 内存条目：10 s 封顶。
    func waitPromiseData(id: UInt32) -> Data? {
        waitFetch(id: id, stallSeconds: Self.dataPasteTimeoutSeconds,
            request: { s in
                // 已成功物化过的条目直接走本地缓存，不向一次性发送端重复请求。
                guard s.completedDataPromises[id] == nil else { return false }
                do {
                    try s.conn.send(packet(type: .clipboardRequest,
                                           payload: PromiseFrame.encodeRequest(id: id)))
                    return true
                } catch { return false }
            },
            register: { sync, waiter in
                sync.dataWaiters[id, default: []].append(waiter)
                if let cached = sync.completedDataPromises[id] {
                    sync.deliver(id: id, &sync.dataWaiters, cached)
                    return
                }
                // 快链路：结果可能先于本次注册到达，不能滞留 waiter 到超时。
                if let promise = sync.pendingDataPromises[id], promise.isComplete {
                    sync.pendingDataPromises[id] = nil
                    sync.completedDataPromises[id] = promise.buffer
                    sync.deliver(id: id, &sync.dataWaiters, promise.buffer)
                }
            })
    }

    /// provider 物化懒文件/目录：首字节 5 s，之后每收到一个进度块续期。
    func waitStreamMaterialize(id: UInt32) -> [URL]? {
        waitFetch(id: id, stallSeconds: Self.fileFetchStallSeconds,
            request: { s in
                var request = Data()
                request.append(FilePhase.request.rawValue)
                request.appendUInt32BE(id)
                do {
                    try s.conn.send(packet(type: .fileTransfer, payload: request))
                    return true
                } catch { return false }
            },
            register: { sync, waiter in sync.streamWaiters[id, default: []].append(waiter) })
    }

    // MARK: - 粘贴板写入口（provider 回调 + 应用）

    private func noteItems<T>(_ table: inout [ObjectIdentifier: T], _ pairs: [(ObjectIdentifier, T)]) {
        providerLock.lock()
        for (key, value) in pairs { table[key] = value }
        providerLock.unlock()
    }

    /// NSPasteboardItemDataProvider：系统恰在本机用户粘贴时调用——这才向对端要字节，此前不
    /// 移动任何数据。
    func pasteboard(_ sender: NSPasteboard?, item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
        let uti = type.rawValue
        providerLock.lock()
        let slot = fileProviderItems[ObjectIdentifier(item)]
        let id = dataProviderItems[ObjectIdentifier(item)]
        providerLock.unlock()
        if uti == Self.fileURLType {
            guard let slot else { return }
            guard let urls = waitStreamMaterialize(id: slot.transferID) else {
                log("clipboard: lazy fetch of transfer \(slot.transferID) failed or timed out"); onFailure?("粘贴失败：拉取超时或失败")
                return
            }
            guard slot.rootIndex < urls.count else { return }
            item.setData((urls[slot.rootIndex] as NSURL).dataRepresentation, forType: type)
        } else {
            guard let id, let bundleData = waitPromiseData(id: id),
                  let bundle = ClipboardBundle.decode(bundleData) else {
                log("clipboard: lazy fetch of transfer \(id.map(String.init) ?? "?") failed or timed out"); onFailure?("粘贴失败：拉取超时或失败")
                return
            }
            if let entry = bundle.entries.first(where: { $0.uti == uti }) {
                item.setData(entry.data, forType: type)
            }
        }
    }

    /// 写 peer 内容前的公共防护：指纹去重 + currentHostOnly（内容不回散到 Universal
    /// Clipboard）。nil = 刚收到的原样回声，跳过。
    private func preparePeerWrite(_ fingerprint: Data) -> (pb: NSPasteboard, hash: String)? {
        let hash = Self.hash(fingerprint)
        let pb = NSPasteboard.general
        // 仅当内容与最近一次对端写入相同、且粘贴板仍停在那次写入（changeCount 未变）
        // 时才去重；本机复制过别的内容后，同一个指纹必须重新应用。
        if hash == lastAppliedHash && pb.changeCount == lastAppliedChangeCount {
            log("clipboard: ignored duplicate peer content (pasteboard unchanged)")
            return nil
        }
        pb.prepareForNewContents(with: .currentHostOnly)
        return (pb, hash)
    }

    /// 打 origin 防回环标记并刷新基线——赶在下一次 poll（0.5 s 后）之前。
    private func finishPeerWrite(_ pb: NSPasteboard, hash: String) {
        pb.setData(Data([1]), forType: NSPasteboard.PasteboardType(Self.originMarkerType))
        lastChangeCount = pb.changeCount
        lastAppliedHash = hash
        lastAppliedChangeCount = pb.changeCount
    }

    /// 接收完成的文件直接写文件 URL（内容完整性已在传输层校验）+ 防回环标记。
    func applyFileURLs(_ urls: [URL]) {
        let pb = NSPasteboard.general
        pb.prepareForNewContents(with: .currentHostOnly)
        _ = pb.writeObjects(urls as [NSURL])
        pb.setData(Data([1]), forType: NSPasteboard.PasteboardType(Self.originMarkerType))
        lastChangeCount = pb.changeCount
        lastAppliedHash = ""
        lastAppliedChangeCount = -1
    }

    func applyOffer(_ offer: PromiseFrame.Offer) {
        guard let (pb, hash) = preparePeerWrite(offer.contentFingerprint()) else { return }
        let item = NSPasteboardItem()
        for entry in offer.inline { item.setData(entry.data, forType: NSPasteboard.PasteboardType(entry.uti)) }
        var promised = false
        for uti in offer.utis where uti.promised {
            item.setDataProvider(self, forTypes: [NSPasteboard.PasteboardType(uti.uti)])
            promised = true
        }
        guard promised || !offer.inline.isEmpty else { return }
        pb.writeObjects([item])
        if promised { noteItems(&dataProviderItems, [(ObjectIdentifier(item), offer.transferID)]) }
        finishPeerWrite(pb, hash: hash)
        // 新复制替换旧粘贴板项，旧缓存不再对外可见，也避免长期累积大 Data。
        completedDataPromises.removeAll()
        pendingDataPromises[offer.transferID] = IncomingPromise(id: offer.transferID, totalBytes: offer.totalBytes)
        // 同时最多两份待拉取：更旧的粘贴板项已消失，永不会再被请求。
        while pendingDataPromises.count > 2 {
            let stale = pendingDataPromises.keys.sorted().first!
            pendingDataPromises[stale] = nil
            deliver(id: stale, &dataWaiters, nil as Data?)
        }
        log("clipboard: applied offer \(offer.transferID), \(offer.inline.count) inline + \(offer.utis.filter(\.promised).count) on demand (\(offer.totalBytes) B)")
    }

    /// 懒文件/目录传输的占位粘贴板：文件 URL 项，字节尚不存在，粘贴时由 provider 物化。
    func applyStreamPlaceholder(_ transfer: IncomingStreamTransfer) {
        guard let (pb, hash) = preparePeerWrite(transfer.manifestData) else { return }
        var items: [NSPasteboardItem] = []
        for _ in transfer.manifest.rootNames {
            let item = NSPasteboardItem()
            item.setDataProvider(self, forTypes: [NSPasteboard.PasteboardType(Self.fileURLType)])
            items.append(item)
        }
        guard !items.isEmpty else { return }
        pb.writeObjects(items)
        noteItems(&fileProviderItems, items.enumerated().map { (ObjectIdentifier($1), (transfer.id, $0)) })
        finishPeerWrite(pb, hash: hash)
        log("clipboard: file promise \(transfer.id) registered (\(transfer.manifest.rootNames.count) root(s), \(transfer.manifest.totalBytes) B)")
    }
}
