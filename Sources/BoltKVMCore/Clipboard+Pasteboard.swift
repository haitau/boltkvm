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

    /// 替换粘贴板内容时重建 provider 映射：旧项已不在粘贴板上，继续保留只会
    /// 泄漏并可能被复用的 ObjectIdentifier 误命中。
    func resetProviderItems(data: [(ObjectIdentifier, UInt32)] = [],
                            files: [(ObjectIdentifier, (transferID: UInt32, rootIndex: Int))] = []) {
        providerLock.lock()
        dataProviderItems.removeAll()
        fileProviderItems.removeAll()
        for (key, value) in data { dataProviderItems[key] = value }
        for (key, value) in files { fileProviderItems[key] = value }
        providerLock.unlock()
    }

    /// 对端重新复制相同内存条目会换新 transferID 并替换旧承诺：粘贴板内容不动，
    /// 但所有懒拉取 provider 必须指向新 ID，否则首次粘贴会请求已被丢弃的旧 ID。
    private func rebindDataProviders(to id: UInt32) -> Bool {
        providerLock.lock()
        defer { providerLock.unlock() }
        guard !dataProviderItems.isEmpty else { return false }
        for key in Array(dataProviderItems.keys) { dataProviderItems[key] = id }
        return true
    }

    /// 文件/目录占位符同理：保留原 item 与 rootIndex，只把 transferID 换成新的。
    private func rebindFileProviders(to id: UInt32) -> Bool {
        providerLock.lock()
        defer { providerLock.unlock() }
        guard !fileProviderItems.isEmpty else { return false }
        for (key, value) in fileProviderItems {
            fileProviderItems[key] = (id, value.rootIndex)
        }
        return true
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

    /// 写 peer 内容前的公共防护：currentHostOnly（内容不回散到 Universal
    /// Clipboard），并判断是否与当前粘贴板上的最近一次对端写入完全相同。
    /// duplicate = 内容未变且 pasteboard changeCount 仍停在上次对端写入；调用方
    /// 对带 promise 的条目仍须把 provider 映射重绑到新 transferID。
    private func preparePeerWrite(_ fingerprint: Data) -> (pb: NSPasteboard, hash: String, duplicate: Bool) {
        let hash = Self.hash(fingerprint)
        let pb = NSPasteboard.general
        // 仅当内容与最近一次对端写入相同、且粘贴板仍停在那次写入（changeCount 未变）
        // 时才去重；本机复制过别的内容后，同一个指纹必须重新应用。
        if hash == lastAppliedHash && pb.changeCount == lastAppliedChangeCount {
            return (pb, hash, true)
        }
        pb.prepareForNewContents(with: .currentHostOnly)
        return (pb, hash, false)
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
        currentPlaceholderTransferID = nil
        resetProviderItems()
    }

    func applyOffer(_ offer: PromiseFrame.Offer) {
        let target = preparePeerWrite(offer.contentFingerprint())
        if target.duplicate {
            guard offer.utis.contains(where: \.promised), rebindDataProviders(to: offer.transferID) else {
                log("clipboard: ignored duplicate peer content (pasteboard unchanged)")
                return
            }
            // 发送端已用新 ID 替换旧承诺：清掉旧缓存，登记新 ID 的重组状态，
            // 粘贴板内容保持不动。
            completedDataPromises.removeAll()
            pendingDataPromises[offer.transferID] = IncomingPromise(id: offer.transferID,
                                                                     totalBytes: offer.totalBytes)
            trimPendingDataPromises()
            log("clipboard: rebound duplicate offer \(offer.transferID) to existing pasteboard item")
            return
        }
        let pb = target.pb, hash = target.hash
        let item = NSPasteboardItem()
        for entry in offer.inline { item.setData(entry.data, forType: NSPasteboard.PasteboardType(entry.uti)) }
        var promised = false
        for uti in offer.utis where uti.promised {
            item.setDataProvider(self, forTypes: [NSPasteboard.PasteboardType(uti.uti)])
            promised = true
        }
        guard promised || !offer.inline.isEmpty else { return }
        pb.writeObjects([item])
        if promised {
            resetProviderItems(data: [(ObjectIdentifier(item), offer.transferID)])
        } else {
            resetProviderItems()
        }
        finishPeerWrite(pb, hash: hash)
        currentPlaceholderTransferID = nil
        // 新复制替换旧粘贴板项，旧缓存不再对外可见，也避免长期累积大 Data。
        completedDataPromises.removeAll()
        pendingDataPromises[offer.transferID] = IncomingPromise(id: offer.transferID, totalBytes: offer.totalBytes)
        trimPendingDataPromises()
        log("clipboard: applied offer \(offer.transferID), \(offer.inline.count) inline + \(offer.utis.filter(\.promised).count) on demand (\(offer.totalBytes) B)")
    }

    private func trimPendingDataPromises() {
        // 同时最多两份待拉取：更旧的粘贴板项已消失，永不会再被请求。
        while pendingDataPromises.count > 2 {
            let stale = pendingDataPromises.keys.sorted().first!
            pendingDataPromises[stale] = nil
            deliver(id: stale, &dataWaiters, nil as Data?)
        }
    }

    /// 懒文件/目录传输的占位粘贴板：文件 URL 项，字节尚不存在，粘贴时由 provider 物化。
    func applyStreamPlaceholder(_ transfer: IncomingStreamTransfer) {
        let target = preparePeerWrite(transfer.manifestData)
        if target.duplicate {
            guard rebindFileProviders(to: transfer.id) else {
                log("clipboard: ignored duplicate peer content (pasteboard unchanged)")
                return
            }
            if let old = currentPlaceholderTransferID, old != transfer.id {
                incomingStreams[old]?.abort()
                incomingStreams[old] = nil
                deliver(id: old, &streamWaiters, nil as [URL]?)
            }
            currentPlaceholderTransferID = transfer.id
            log("clipboard: rebound duplicate file promise \(transfer.id) to existing pasteboard item")
            return
        }
        let pb = target.pb, hash = target.hash
        var items: [NSPasteboardItem] = []
        for _ in transfer.manifest.rootNames {
            let item = NSPasteboardItem()
            item.setDataProvider(self, forTypes: [NSPasteboard.PasteboardType(Self.fileURLType)])
            items.append(item)
        }
        guard !items.isEmpty else { return }
        pb.writeObjects(items)
        resetProviderItems(files: items.enumerated().map { (ObjectIdentifier($1), (transfer.id, $0)) })
        finishPeerWrite(pb, hash: hash)
        currentPlaceholderTransferID = transfer.id
        log("clipboard: file promise \(transfer.id) registered (\(transfer.manifest.rootNames.count) root(s), \(transfer.manifest.totalBytes) B)")
    }
}
