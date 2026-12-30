import XCTest
import AppKit
@testable import BoltKVMCore

final class ClipboardTests: XCTestCase {
    func testBundleRoundTripsTextAndBinary() throws {
        let text = Data("hello 剪切板".utf8)
        let image = Data((0..<4096).map { UInt8($0 & 0xff) })
        let bundle = ClipboardBundle(entries: [
            .init(uti: ClipboardSync.textType, data: text),
            .init(uti: ClipboardSync.pngType, data: image),
        ])
        let decoded = try XCTUnwrap(ClipboardBundle.decode(bundle.encode()))
        XCTAssertEqual(decoded.entries.count, 2)
        XCTAssertEqual(decoded.entries[0].uti, ClipboardSync.textType)
        XCTAssertEqual(decoded.entries[0].data, text)
        XCTAssertEqual(decoded.entries[1].data, image)
    }

    func testBundleRejectsTruncatedData() {
        let bundle = ClipboardBundle(entries: [.init(uti: ClipboardSync.textType, data: Data("x".utf8))])
        var encoded = bundle.encode()
        encoded.removeLast()
        XCTAssertNil(ClipboardBundle.decode(encoded))
    }

    func testHashIsStable() {
        XCTAssertEqual(ClipboardSync.hash(Data("abc".utf8)),
                       ClipboardSync.hash(Data("abc".utf8)))
        XCTAssertNotEqual(ClipboardSync.hash(Data("abc".utf8)),
                          ClipboardSync.hash(Data("abd".utf8)))
    }

    func testSymlinkDetection() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plain = dir.appendingPathComponent("plain.txt")
        try Data("x".utf8).write(to: plain)
        XCTAssertFalse(ClipboardSync.containsSymlink(dir))
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/etc"))
        XCTAssertTrue(ClipboardSync.containsSymlink(dir))
    }

    // MARK: - Stream manifest safety (directory-tree streaming)

    func testStreamManifestSafety() throws {
        let zero = String(repeating: "0", count: 64)
        let good = String(repeating: "a", count: 64)

        func manifest(rootNames: [String], entries: [StreamManifest.Entry],
                      total: Int64? = nil) -> StreamManifest {
            StreamManifest(version: 1, rootNames: rootNames, entries: entries,
                           totalBytes: total ?? entries.reduce(0) { $0 + $1.size })
        }

        let safe = manifest(rootNames: ["MyFolder"], entries: [
            .init(path: "MyFolder", isDirectory: true, size: 0, sha256: zero),
            .init(path: "MyFolder/a.txt", isDirectory: false, size: 3, sha256: good),
            .init(path: "MyFolder/sub/b.txt", isDirectory: false, size: 0, sha256: zero),
        ])
        XCTAssertTrue(StreamManifest.isSafe(safe))

        // Absolute path
        XCTAssertFalse(StreamManifest.isSafe(manifest(rootNames: ["f"], entries: [
            .init(path: "/etc/passwd", isDirectory: false, size: 0, sha256: zero),
        ])))
        // Parent traversal
        XCTAssertFalse(StreamManifest.isSafe(manifest(rootNames: ["f"], entries: [
            .init(path: "f/../../etc/passwd", isDirectory: false, size: 0, sha256: zero),
        ])))
        // Entry outside the declared roots
        XCTAssertFalse(StreamManifest.isSafe(manifest(rootNames: ["f"], entries: [
            .init(path: "other/x.txt", isDirectory: false, size: 0, sha256: zero),
        ])))
        // Duplicate paths
        XCTAssertFalse(StreamManifest.isSafe(manifest(rootNames: ["f"], entries: [
            .init(path: "f/a", isDirectory: false, size: 0, sha256: zero),
            .init(path: "f/a", isDirectory: false, size: 0, sha256: zero),
        ])))
        // Declared total must match the entries
        XCTAssertFalse(StreamManifest.isSafe(manifest(rootNames: ["f"], entries: [
            .init(path: "f/a", isDirectory: false, size: 1, sha256: good),
        ], total: 2)))
        // Directory entries carry no size
        XCTAssertFalse(StreamManifest.isSafe(manifest(rootNames: ["f"], entries: [
            .init(path: "f", isDirectory: true, size: 5, sha256: zero),
        ])))
        // Bad hashes, bad versions, oversize entry counts
        XCTAssertFalse(StreamManifest.isSafe(manifest(rootNames: ["f"], entries: [
            .init(path: "f/a", isDirectory: false, size: 0, sha256: "nope"),
        ])))
        var wrongVersion = safe
        wrongVersion.version = 2
        XCTAssertFalse(StreamManifest.isSafe(wrongVersion))
        let tooMany = (0..<(StreamManifest.maxEntries + 1)).map {
            StreamManifest.Entry(path: "f/e\($0)", isDirectory: false, size: 0, sha256: zero)
        }
        XCTAssertFalse(StreamManifest.isSafe(manifest(rootNames: ["f"], entries: tooMany)))
        // Empty component (double slash)
        XCTAssertFalse(StreamManifest.isSafe(manifest(rootNames: ["f"], entries: [
            .init(path: "f//a", isDirectory: false, size: 0, sha256: zero),
        ])))
        // Duplicate root names would stage/commit the same directory twice
        XCTAssertFalse(StreamManifest.isSafe(manifest(rootNames: ["f", "f"], entries: [
            .init(path: "f/a", isDirectory: false, size: 0, sha256: zero),
        ])))
        // Declared root with no entries (unreadable source on an old sender)
        XCTAssertFalse(StreamManifest.isSafe(manifest(rootNames: ["ghost"], entries: [])))
    }

    /// Unreadable file sources must be dropped before the offer is built: no
    /// root with zero entries may reach the peer (2026-12-30 WeChat-temp jpg
    /// clipboard failures produced 1-root/0-entry manifests).
    func testUnreadableFileIsNotOfferedAsEmptyManifest() throws {
        if getuid() == 0 { throw XCTSkip("root can read chmod 000 files") }
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("boltkvm-unreadable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let good = base.appendingPathComponent("good.txt")
        let bad = base.appendingPathComponent("bad.txt")
        try Data("ok".utf8).write(to: good)
        try Data("secret".utf8).write(to: bad)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: bad.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: bad.path)
            try? FileManager.default.removeItem(at: base)
        }

        XCTAssertNil(ClipboardSync.buildStreamManifest(urls: [bad]),
                     "an unreadable file must not become a 1-root/0-entry manifest")
        let built = try XCTUnwrap(ClipboardSync.buildStreamManifest(urls: [bad, good]))
        XCTAssertEqual(built.manifest.rootNames, ["good.txt"])
        XCTAssertEqual(built.manifest.entries.map(\.path), ["good.txt"])
        XCTAssertGreaterThan(built.manifest.totalBytes, 0)
        XCTAssertTrue(StreamManifest.isSafe(built.manifest))
    }

    // MARK: - Streaming tree receiver (staging + streaming SHA-256 + cleanup)

    /// Builds a sample tree and returns (baseURL, folderURL).
    private func makeSampleTree(name: String = "MyFolder") throws -> (URL, URL, [String: Data]) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("boltkvm-stream-\(UUID().uuidString)", isDirectory: true)
        let folder = base.appendingPathComponent(name, isDirectory: true)
        let sub = folder.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        var files: [String: Data] = [:]
        let small = Data("hello tree 你好".utf8)
        try small.write(to: folder.appendingPathComponent("a.txt"))
        files["a.txt"] = small
        // > fileChunk content: multi-chunk streaming with the rolling hash.
        let big = Data((0..<(2 << 20 + 137)).map { UInt8(truncatingIfNeeded: $0 &* 131 &+ 17) })
        try big.write(to: folder.appendingPathComponent("big.bin"))
        files["big.bin"] = big
        let nested = Data("nested data".utf8)
        try nested.write(to: sub.appendingPathComponent("b.md"))
        files["sub/b.md"] = nested
        return (base, folder, files)
    }

    private func withClipboardInbox(_ body: (URL) throws -> Void) throws {
        let saved = ProcessInfo.processInfo.environment["BOLTKVM_CLIPBOARD_DIR"]
        let inbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("boltkvm-inbox-\(UUID().uuidString)", isDirectory: true)
        setenv("BOLTKVM_CLIPBOARD_DIR", inbox.path, 1)
        defer {
            if let saved { setenv("BOLTKVM_CLIPBOARD_DIR", saved, 1) }
            else { unsetenv("BOLTKVM_CLIPBOARD_DIR") }
            try? FileManager.default.removeItem(at: inbox)
        }
        try body(inbox)
    }

    private func incomingStagingDirs(in inbox: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: inbox.path))?
            .filter { $0.hasPrefix(".incoming-") } ?? []
    }

    /// 把 built.roots 指向的真实字节按清单顺序灌进 transfer（空目录回归测试公共体；
    /// 与线上一致的 256 KB 分片）。文件条目之外的目录条目不带字节。
    private func streamAllFiles(_ transfer: IncomingStreamTransfer,
                                _ built: (manifest: StreamManifest, roots: [URL])) throws {
        for (index, entry) in built.manifest.entries.enumerated() where !entry.isDirectory {
            let url = try XCTUnwrap(ClipboardSync.localURL(for: entry.path, roots: built.roots))
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            while let chunk = try handle.read(upToCount: 256 << 10), !chunk.isEmpty {
                transfer.append(index: index, data: chunk)
                XCTAssertFalse(transfer.didFail)
            }
        }
    }

    // MARK: - Empty directories (P2 regression: activate() must stage directory entries)

    /// 纯空根文件夹：目录条目必须先建树，finish() 不再因 missing root 整批失败，
    /// 目标目录正常落地。
    func testEmptyRootFolderTransfersAndLandsInInbox() throws {
        try withClipboardInbox { inbox in
            let base = FileManager.default.temporaryDirectory
                .appendingPathComponent("boltkvm-empty-\(UUID().uuidString)", isDirectory: true)
            let root = base.appendingPathComponent("EmptyRoot", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: base) }

            let built = try XCTUnwrap(ClipboardSync.buildStreamManifest(urls: [root]))
            XCTAssertEqual(built.manifest.rootNames, ["EmptyRoot"])
            XCTAssertEqual(built.manifest.entries.map(\.path), ["EmptyRoot"],
                           "empty folder must manifest as a directory entry")
            XCTAssertEqual(built.manifest.entries.map(\.isDirectory), [true])
            XCTAssertTrue(StreamManifest.isSafe(built.manifest))

            let transfer = IncomingStreamTransfer(id: 21, manifest: built.manifest)
            defer { transfer.abort() }
            transfer.activate()
            XCTAssertFalse(transfer.didFail)
            let urls = try XCTUnwrap(transfer.finish(),
                                     "empty folder must land, not fail the whole batch")
            XCTAssertEqual(urls.count, 1)
            var isDir: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: urls[0].path, isDirectory: &isDir),
                          "transferred empty folder must exist in the inbox")
            XCTAssertTrue(isDir.boolValue)
            XCTAssertEqual(incomingStagingDirs(in: inbox), [])
        }
    }

    /// 非空树内的嵌套空目录：activate() 建目录条目后不得静默丢失；文件字节完整。
    func testNestedEmptySubdirectorySurvivesStreamTransfer() throws {
        try withClipboardInbox { inbox in
            let base = FileManager.default.temporaryDirectory
                .appendingPathComponent("boltkvm-nested-\(UUID().uuidString)", isDirectory: true)
            let root = base.appendingPathComponent("Root", isDirectory: true)
            let emptySub = root.appendingPathComponent("emptySub", isDirectory: true)
            try FileManager.default.createDirectory(at: emptySub, withIntermediateDirectories: true)
            let text = Data("nested empty dir 你好".utf8)
            try text.write(to: root.appendingPathComponent("a.txt"))
            defer { try? FileManager.default.removeItem(at: base) }

            let built = try XCTUnwrap(ClipboardSync.buildStreamManifest(urls: [root]))
            XCTAssertTrue(built.manifest.entries.contains {
                $0.isDirectory && $0.path == "Root/emptySub"
            }, "sender manifest must carry the empty subdirectory")

            let transfer = IncomingStreamTransfer(id: 22, manifest: built.manifest)
            defer { transfer.abort() }
            transfer.activate()
            XCTAssertFalse(transfer.didFail)
            try streamAllFiles(transfer, built)
            let urls = try XCTUnwrap(transfer.finish())
            XCTAssertEqual(urls.count, 1)
            let placed = try XCTUnwrap(urls.first)
            XCTAssertTrue(FileManager.default.fileExists(atPath: placed.appendingPathComponent("emptySub").path),
                          "nested empty subdirectory must survive the transfer")
            XCTAssertEqual(try Data(contentsOf: placed.appendingPathComponent("a.txt")), text)
            XCTAssertEqual(incomingStagingDirs(in: inbox), [])
        }
    }

    /// 多根整批提交：后一个根缺失时，前一个根也不能落进收件箱（不能留半批）。
    func testMultiRootMissingRootLeavesInboxUntouched() throws {
        try withClipboardInbox { inbox in
            let base = FileManager.default.temporaryDirectory
                .appendingPathComponent("boltkvm-atomic-\(UUID().uuidString)", isDirectory: true)
            let rootA = base.appendingPathComponent("RootA", isDirectory: true)
            let rootB = base.appendingPathComponent("RootB", isDirectory: true)
            try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)
            try Data("alpha".utf8).write(to: rootA.appendingPathComponent("a.txt"))
            try Data("beta".utf8).write(to: rootB.appendingPathComponent("b.txt"))
            defer { try? FileManager.default.removeItem(at: base) }

            let built = try XCTUnwrap(ClipboardSync.buildStreamManifest(urls: [rootA, rootB]))
            let transfer = IncomingStreamTransfer(id: 24, manifest: built.manifest)
            defer { transfer.abort() }
            transfer.activate()
            XCTAssertFalse(transfer.didFail)
            for (index, entry) in built.manifest.entries.enumerated()
            where !entry.isDirectory && entry.path.hasPrefix("RootA/") {
                let url = try XCTUnwrap(ClipboardSync.localURL(for: entry.path, roots: built.roots))
                transfer.append(index: index, data: try Data(contentsOf: url))
            }
            XCTAssertFalse(transfer.didFail)
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            let stagingName = try XCTUnwrap(incomingStagingDirs(in: inbox).first)
            try FileManager.default.removeItem(
                at: inbox.appendingPathComponent(stagingName).appendingPathComponent("RootB"))

            XCTAssertNil(transfer.finish(), "missing later root must fail the whole batch")
            let leftovers = try FileManager.default.contentsOfDirectory(atPath: inbox.path)
            XCTAssertEqual(leftovers, [], "no root or temporary directory may stay in the inbox")
        }
    }

    /// 多根复制（若干非空 + 1 个空文件夹）：全部根必须落地，1 个空文件夹
    /// 不得毁掉整批。
    func testMultiRootCopyWithEmptyFolderLandsEveryRoot() throws {
        try withClipboardInbox { inbox in
            let base = FileManager.default.temporaryDirectory
                .appendingPathComponent("boltkvm-roots-\(UUID().uuidString)", isDirectory: true)
            let good1 = base.appendingPathComponent("Good1", isDirectory: true)
            try FileManager.default.createDirectory(at: good1, withIntermediateDirectories: true)
            let text1 = Data("good one".utf8)
            try text1.write(to: good1.appendingPathComponent("a.txt"))

            let good2 = base.appendingPathComponent("Good2", isDirectory: true)
            let sub2 = good2.appendingPathComponent("sub", isDirectory: true)
            try FileManager.default.createDirectory(at: sub2, withIntermediateDirectories: true)
            let text2 = Data("good two".utf8)
            try text2.write(to: sub2.appendingPathComponent("b.txt"))

            let empty3 = base.appendingPathComponent("Empty3", isDirectory: true)
            try FileManager.default.createDirectory(at: empty3, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: base) }

            let built = try XCTUnwrap(ClipboardSync.buildStreamManifest(urls: [good1, good2, empty3]))
            XCTAssertEqual(built.manifest.rootNames, ["Good1", "Good2", "Empty3"])

            let transfer = IncomingStreamTransfer(id: 23, manifest: built.manifest)
            defer { transfer.abort() }
            transfer.activate()
            XCTAssertFalse(transfer.didFail)
            try streamAllFiles(transfer, built)
            let urls = try XCTUnwrap(transfer.finish(),
                                     "one empty folder must not destroy the other roots")
            XCTAssertEqual(urls.count, 3, "every root must land in the inbox")
            XCTAssertEqual(try Data(contentsOf: urls[0].appendingPathComponent("a.txt")), text1)
            XCTAssertEqual(try Data(contentsOf: urls[1].appendingPathComponent("sub").appendingPathComponent("b.txt")), text2)
            var isDir: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: urls[2].path, isDirectory: &isDir))
            XCTAssertTrue(isDir.boolValue, "the empty root must land as a directory")
            XCTAssertEqual(incomingStagingDirs(in: inbox), [])
        }
    }

    func testStreamTransferStagesVerifiesAndMovesIntoInbox() throws {
        try withClipboardInbox { inbox in
            let (_, folder, files) = try makeSampleTree()
            defer { try? FileManager.default.removeItem(atPath: folder.path) }

            let built = try XCTUnwrap(ClipboardSync.buildStreamManifest(urls: [folder]))
            XCTAssertTrue(StreamManifest.isSafe(built.manifest))
            XCTAssertEqual(built.manifest.rootNames, [folder.lastPathComponent])
            XCTAssertEqual(built.manifest.totalBytes, Int64(files.values.reduce(0) { $0 + $1.count }))

            let json = try JSONEncoder().encode(built.manifest)
            let transfer = IncomingStreamTransfer(id: 5, manifest: built.manifest, manifestData: json)
            defer { transfer.abort() }
            transfer.activate()
            XCTAssertFalse(transfer.didFail)

            // Stream every file entry in manifest order, one 256 KB chunk at
            // a time — the same chunking the wire uses.
            for (index, entry) in built.manifest.entries.enumerated() where !entry.isDirectory {
                let url = try XCTUnwrap(ClipboardSync.localURL(for: entry.path, roots: built.roots))
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                while let chunk = try handle.read(upToCount: 256 << 10), !chunk.isEmpty {
                    transfer.append(index: index, data: chunk)
                    XCTAssertFalse(transfer.didFail)
                }
            }

            let urls = try XCTUnwrap(transfer.finish())
            XCTAssertEqual(urls.count, 1)
            let placed = try XCTUnwrap(urls.first)
            XCTAssertEqual(placed.lastPathComponent, folder.lastPathComponent)
            for (relative, expected) in files {
                let restored = try Data(contentsOf: placed.appendingPathComponent(relative))
                XCTAssertEqual(restored, expected, "restored \(relative) must match byte-for-byte")
            }
            // Staging is gone; only the placed folder remains.
            XCTAssertEqual(incomingStagingDirs(in: inbox), [])
        }
    }

    func testStreamTransferAbortsAndCleansStaging() throws {
        try withClipboardInbox { inbox in
            let (_, folder, _) = try makeSampleTree()
            defer { try? FileManager.default.removeItem(atPath: folder.path) }

            let built = try XCTUnwrap(ClipboardSync.buildStreamManifest(urls: [folder]))
            let transfer = IncomingStreamTransfer(id: 7, manifest: built.manifest)
            transfer.activate()
            XCTAssertFalse(incomingStagingDirs(in: inbox).isEmpty, "staging dir must exist mid-transfer")

            // A chunk exceeding the declared size must fail the transfer
            // immediately and destroy the staging tree (disk quota). Use the
            // multi-chunk entry: small entries would overflow on the first
            // in-range append by construction.
            let fileIndex = try XCTUnwrap(built.manifest.entries.firstIndex {
                !$0.isDirectory && $0.size > 128
            })
            transfer.append(index: fileIndex, data: Data(repeating: 1, count: 64))
            XCTAssertFalse(transfer.didFail, "chunks within the declared size must be accepted")
            transfer.append(index: fileIndex,
                            data: Data(repeating: 2, count: Int(built.manifest.entries[fileIndex].size)))
            XCTAssertTrue(transfer.didFail, "overflowing chunk must fail the transfer")
            XCTAssertEqual(incomingStagingDirs(in: inbox), [], "staging must be cleaned on failure")

            // A fresh transfer torn down mid-stream (peer abort / disconnect).
            let second = IncomingStreamTransfer(id: 8, manifest: built.manifest)
            second.activate()
            let anotherIndex = try XCTUnwrap(built.manifest.entries.firstIndex {
                !$0.isDirectory && $0.size > 128
            })
            second.append(index: anotherIndex, data: Data(repeating: 3, count: 100))
            XCTAssertFalse(incomingStagingDirs(in: inbox).isEmpty)
            second.abort()
            XCTAssertEqual(incomingStagingDirs(in: inbox), [], "abort must remove staging")
        }
    }

    func testStreamTransferRejectsCorruptPayload() throws {
        try withClipboardInbox { inbox in
            let (_, folder, _) = try makeSampleTree()
            defer { try? FileManager.default.removeItem(atPath: folder.path) }

            let built = try XCTUnwrap(ClipboardSync.buildStreamManifest(urls: [folder]))
            let bad = IncomingStreamTransfer(id: 10, manifest: built.manifest)
            bad.activate()

            // Stream the real tree but flip one byte of the first file: the
            // streaming SHA-256 must catch it at finish.
            let victim = try XCTUnwrap(built.manifest.entries.firstIndex { !$0.isDirectory })
            for (index, entry) in built.manifest.entries.enumerated() where !entry.isDirectory {
                let url = try XCTUnwrap(ClipboardSync.localURL(for: entry.path, roots: built.roots))
                var payload = try Data(contentsOf: url)
                if index == victim { payload[payload.startIndex] ^= 0xFF }
                bad.append(index: index, data: payload)
            }
            XCTAssertNil(bad.finish(), "corrupted bytes must fail verification")
            bad.abort()
            XCTAssertEqual(incomingStagingDirs(in: inbox), [], "staging must be cleaned after failure")
        }
    }

    // MARK: - Promise frames

    func testIncomingPromiseReassemblyBounds() {
        let promise = IncomingPromise(id: 3, totalBytes: 8)
        XCTAssertTrue(promise.append(Data([1, 2, 3])))
        XCTAssertFalse(promise.isComplete)
        XCTAssertTrue(promise.append(Data(repeating: 4, count: 5)))
        XCTAssertTrue(promise.isComplete)
        XCTAssertFalse(promise.append(Data([9])), "overflow beyond declared size must be refused")
        XCTAssertEqual(promise.buffer.count, 8)
    }

    func testPromiseFrameRoundTrips() throws {
        let inline = Data("small".utf8)
        let offer = PromiseFrame.Offer(
            transferID: 42,
            name: "public.png",
            totalBytes: 1 << 20,
            utis: [.init(uti: ClipboardSync.pngType, promised: true),
                   .init(uti: ClipboardSync.textType, promised: false)],
            inline: [.init(uti: ClipboardSync.textType, data: inline)])
        let decoded = try XCTUnwrap(PromiseFrame.Offer.decode(offer.encode()))
        XCTAssertEqual(decoded.transferID, 42)
        XCTAssertEqual(decoded.totalBytes, 1 << 20)
        XCTAssertEqual(decoded.utis.map(\.uti), [ClipboardSync.pngType, ClipboardSync.textType])
        XCTAssertEqual(decoded.utis.map(\.promised), [true, false])
        XCTAssertEqual(decoded.inline.first?.data, inline)

        // request/cancel 帧字节形状（T2 起仅保留 encode，解码由接收端内联完成）。
        let request = PromiseFrame.encodeRequest(id: 7)
        XCTAssertEqual(request, Data([ClipboardSync.promiseMarker, 2]) + Data([0, 0, 0, 7]))
        let cancel = PromiseFrame.encodeCancel(id: 9)
        XCTAssertEqual(cancel, Data([ClipboardSync.promiseMarker, 4]) + Data([0, 0, 0, 9]))

        let chunk = Data(repeating: 0xAB, count: 1000)
        let data = try XCTUnwrap(PromiseFrame.decodeData(
            PromiseFrame.encodeData(id: 11, total: 4096, offset: 512, chunk: chunk)))
        XCTAssertEqual(data.id, 11)
        XCTAssertEqual(data.total, 4096)
        XCTAssertEqual(data.offset, 512)
        XCTAssertEqual(data.chunk, chunk)

        // Malformed frames must be rejected, not misread.
        XCTAssertNil(PromiseFrame.Offer.decode(Data([0x00, 0x01])))           // legacy first byte
        var truncated = PromiseFrame.encodeData(id: 1, total: 4, offset: 0,
                                                chunk: Data(repeating: 0, count: 4))
        truncated.removeLast()   // length field promises 4 bytes, one is missing
        XCTAssertNil(PromiseFrame.decodeData(truncated))
    }

    // MARK: - Wire fixtures

    private func makeSocketPair() throws -> (TCPConnection, TCPConnection) {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0, "socketpair fixture failed")
        return (TCPConnection(fd: fds[0]), TCPConnection(fd: fds[1]))
    }

    /// Blocking read with a bounded timeout; nil = nothing arrived in time.
    private func readFrame(_ conn: TCPConnection, timeoutSeconds: Int32 = 5) -> (PacketHeader, Data)? {
        conn.setRecvTimeout(Int(timeoutSeconds))
        guard let (header, payload) = try? conn.recvFrame() else { return nil }
        return (header, payload)
    }

    /// 对端静默时文件拉取的首字节超时必须 ≤ 5 s 返回 nil（原先 300 s 阻塞主线程）。
    func testSilentPeerTimesOutStreamFetchWithinFiveSeconds() throws {
        let (a, b) = try makeSocketPair()
        defer { a.close(); b.close() }
        let receiver = ClipboardSync(transport: a, enabled: false)
        let start = Date()
        let result = receiver.waitStreamMaterialize(id: 3)   // 对端不发任何字节
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertNil(result)
        XCTAssertGreaterThanOrEqual(elapsed, 4.5, "deadline must honour the 5 s stall window")
        XCTAssertLessThanOrEqual(elapsed, 6.5, "first-byte stall must be ~5 s, not 300 s")
        XCTAssertEqual(ClipboardSync.fileFetchStallSeconds, 5)
        XCTAssertEqual(ClipboardSync.dataPasteTimeoutSeconds, 10)
    }

    /// 发送端发现 transferID 不存在：立即回 cancel 帧（秒级，而非等接收端超时）。
    func testUnknownDataRequestIsAnsweredByImmediateCancel() throws {
        let (a, b) = try makeSocketPair()
        defer { a.close(); b.close() }
        let sender = ClipboardSync(transport: a, enabled: false)   // 无任何 promised 条目
        sender.handleClipboard(PromiseFrame.encodeRequest(id: 99))
        let frame = try XCTUnwrap(readFrame(b, timeoutSeconds: 2), "cancel frame missing")
        XCTAssertEqual(frame.0.type, .clipboard)
        XCTAssertEqual(frame.1[frame.1.startIndex], ClipboardSync.promiseMarker)
        XCTAssertEqual(frame.1[frame.1.startIndex + 1], 4)   // Kind.cancel
        XCTAssertEqual(frame.1.readUInt32BE(frame.1.startIndex + 2), 99)
    }

    /// 发送端发现 stream transferID 不存在：立即回 fileTransfer abort 帧。
    func testUnknownStreamRequestIsAnsweredByImmediateAbort() throws {
        let (a, b) = try makeSocketPair()
        defer { a.close(); b.close() }
        let sender = ClipboardSync(transport: a, enabled: false)
        var request = Data()
        request.append(FilePhase.request.rawValue)
        request.appendUInt32BE(77)
        sender.handleFile(request)
        let frame = try XCTUnwrap(readFrame(b, timeoutSeconds: 2), "abort frame missing")
        XCTAssertEqual(frame.0.type, .fileTransfer)
        XCTAssertEqual(frame.1[frame.1.startIndex], FilePhase.abort.rawValue)
        XCTAssertEqual(frame.1.readUInt32BE(frame.1.startIndex + 1), 77)
    }

    /// 源文件在承诺后被删除：发送端必须在流式开始前立即回 abort（秒级唤醒对端 Waiter）。
    func testUnreadableSourceAbortsBeforeStreaming() throws {
        try withClipboardInbox { _ in
            let (a, b) = try makeSocketPair()
            defer { a.close(); b.close() }
            let sender = ClipboardSync(transport: a, enabled: false)
            sender.handleCapability(Data([ClipboardSync.capabilityVersion,
                                          ClipboardSync.capabilityFlagPromise]))
            let (_, folder, _) = try makeSampleTree(name: "Vanishing")
            sender.sendStreamOffer([folder])
            let begin = try XCTUnwrap(readFrame(b), "stream offer missing")
            let id = begin.1.readUInt32BE(begin.1.startIndex + 1)
            // 承诺之后、粘贴之前把整棵源树删掉。
            try FileManager.default.removeItem(atPath: folder.path)
            var request = Data()
            request.append(FilePhase.request.rawValue)
            request.appendUInt32BE(id)
            sender.handleFile(request)
            let abort = try XCTUnwrap(readFrame(b, timeoutSeconds: 2), "abort must follow promptly")
            XCTAssertEqual(abort.0.type, .fileTransfer)
            XCTAssertEqual(abort.1[abort.1.startIndex], FilePhase.abort.rawValue)
            XCTAssertEqual(abort.1.readUInt32BE(abort.1.startIndex + 1), id)
        }
    }

    private final class ResultBox: @unchecked Sendable {
        var data: Data?
        var urls: [URL]?
    }

    /// 对端对未知 transferID 的数据请求回 cancel：接收端主线程 Waiter 必须秒级
    /// 被唤醒（而非等满 10 s 粘贴超时）。
    func testPeerCancelWakesDataWaiterWithinSeconds() throws {
        let (a, b) = try makeSocketPair()
        defer { a.close(); b.close() }
        let receiver = ClipboardSync(transport: a, enabled: false)
        let sender = ClipboardSync(transport: b, enabled: false)
        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)
        let start = Date()
        DispatchQueue.global().async {
            box.data = receiver.waitPromiseData(id: 5)
            done.signal()
        }
        // receiver 发出的 .clipboardRequest 跨过线路；喂给"发送端"——它没有
        // transfer 5，立即回 cancel。cancel 落在 a 侧，须喂回 receiver 唤醒 waiter。
        let request = try XCTUnwrap(readFrame(b, timeoutSeconds: 2), "clipboardRequest missing")
        XCTAssertEqual(request.0.type, .clipboardRequest)
        sender.handleClipboard(request.1)
        let cancel = try XCTUnwrap(readFrame(a, timeoutSeconds: 2), "cancel frame missing")
        XCTAssertEqual(cancel.1[cancel.1.startIndex + 1], 4)   // Kind.cancel
        receiver.handleClipboard(cancel.1)
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success, "waiter must wake in seconds")
        XCTAssertLessThan(Date().timeIntervalSince(start), 8, "远小于 10 s 粘贴超时")
        XCTAssertNil(box.data)
    }

    /// 对端对未知 transferID 的流请求回 abort：接收端主线程 Waiter 秒级唤醒
    /// （远小于 5 s 无进度超时）。
    func testPeerAbortWakesStreamWaiterWithinSeconds() throws {
        let (a, b) = try makeSocketPair()
        defer { a.close(); b.close() }
        let receiver = ClipboardSync(transport: a, enabled: false)
        let sender = ClipboardSync(transport: b, enabled: false)
        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)
        let start = Date()
        DispatchQueue.global().async {
            box.urls = receiver.waitStreamMaterialize(id: 9)
            done.signal()
        }
        let request = try XCTUnwrap(readFrame(b, timeoutSeconds: 2), "file request missing")
        XCTAssertEqual(request.0.type, .fileTransfer)
        XCTAssertEqual(request.1[request.1.startIndex], FilePhase.request.rawValue)
        sender.handleFile(request.1)
        // abort 落在 a 侧，喂回 receiver 唤醒 waiter。
        let abort = try XCTUnwrap(readFrame(a, timeoutSeconds: 2), "abort frame missing")
        XCTAssertEqual(abort.1[abort.1.startIndex], FilePhase.abort.rawValue)
        receiver.handleFile(abort.1)
        XCTAssertEqual(done.wait(timeout: .now() + 4), .success, "waiter must wake in seconds")
        XCTAssertLessThan(Date().timeIntervalSince(start), 3.5, "远小于 5 s 无进度超时")
        XCTAssertNil(box.urls)
    }

    /// `stop()` 必须立刻 resolve(nil) 全部挂起 waiter——断线/关窗瞬间解除主线程等待。
    func testStopImmediatelyUnblocksPendingWaiters() throws {
        let (a, b) = try makeSocketPair()
        defer { a.close(); b.close() }
        let receiver = ClipboardSync(transport: a, enabled: false)
        let box = ResultBox()
        let dataDone = DispatchSemaphore(value: 0)
        let streamDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            box.data = receiver.waitPromiseData(id: 11)
            dataDone.signal()
        }
        DispatchQueue.global().async {
            box.urls = receiver.waitStreamMaterialize(id: 12)
            streamDone.signal()
        }
        Thread.sleep(forTimeInterval: 0.3)   // 让注册在剪贴板队列落地
        receiver.stop()
        XCTAssertEqual(dataDone.wait(timeout: .now() + 3), .success, "data waiter must unblock at once")
        XCTAssertEqual(streamDone.wait(timeout: .now() + 3), .success, "stream waiter must unblock at once")
        XCTAssertNil(box.data)
        XCTAssertNil(box.urls)
    }

    /// 文件拉取期间每个进度块都续期 5 s 无进度 deadline：进度持续流动时不超时，
    /// 对端 abort 仍秒级唤醒。
    func testStreamFetchRenewsDeadlineWhileProgressFlows() throws {
        try withClipboardInbox { _ in
            let (a, b) = try makeSocketPair()
            defer { a.close(); b.close() }
            let sender = ClipboardSync(transport: a, enabled: false)
            let receiver = ClipboardSync(transport: b, enabled: false)
            let (_, folder, _) = try makeSampleTree(name: "Renewing")
            defer { try? FileManager.default.removeItem(atPath: folder.path) }

            sender.sendStreamOffer([folder])
            let begin = try XCTUnwrap(readFrame(b), "stream offer missing")
            let id = begin.1.readUInt32BE(begin.1.startIndex + 1)
            receiver.handleFile(begin.1)   // 注册流（写占位粘贴板项）
            let bigIndex = try XCTUnwrap(
                (try XCTUnwrap(StreamManifest.decode(begin.1.subdata(
                    in: (begin.1.startIndex + 9)..<(begin.1.endIndex)))))
                    .entries.firstIndex { !$0.isDirectory && $0.size > 1 << 20 })

            let box = ResultBox()
            let done = DispatchSemaphore(value: 0)
            let start = Date()
            DispatchQueue.global().async {
                box.urls = receiver.waitStreamMaterialize(id: id)
                done.signal()
            }
            // 确认 request 已跨线，然后以 0.8 s 间隔注入进度块（共 6.4 s > 5 s 无
            // 进度 deadline；续期生效则 waiter 存活到 abort）。
            _ = try XCTUnwrap(readFrame(a, timeoutSeconds: 2), "file request missing")
            let injectQueue = DispatchQueue.global()
            for step in 0..<8 {
                injectQueue.asyncAfter(deadline: .now() + 0.8 * Double(step)) {
                    var chunk = Data()
                    chunk.append(FilePhase.chunk.rawValue)
                    chunk.appendUInt32BE(id)
                    chunk.appendUInt16BE(UInt16(bigIndex))
                    chunk.append(Data(repeating: UInt8(step), count: 512))
                    receiver.handleFile(chunk)
                }
            }
            injectQueue.asyncAfter(deadline: .now() + 7.2) {
                var abort = Data()
                abort.append(FilePhase.abort.rawValue)
                abort.appendUInt32BE(id)
                receiver.handleFile(abort)
            }
            XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertGreaterThanOrEqual(elapsed, 5.5, "deadline must be renewed by progress chunks")
            XCTAssertNil(box.urls, "abort 仍需秒级唤醒并返回 nil")
        }
    }

    // MARK: - 旧 Offer（无尾随 digest）解码回退（新旧端互操作唯一支点）

    /// 新式 Offer 在尾部追加 32B contentSHA256；旧发送端没有这个尾巴。
    /// decode 的回退（r.bytes(32) 越界 → nil）必须让旧式 Offer 照常解码成功，
    /// 指纹退回「appendInt64BE(totalBytes) 前缀 + UTI/inline 元数据」的有损式。
    func testLegacyOfferWithoutDigestDecodesWithMetadataFallbackFingerprint() throws {
        let legacy = PromiseFrame.Offer(
            transferID: 7, name: "public.png", totalBytes: 1 << 20,
            utis: [.init(uti: ClipboardSync.pngType, promised: true)], inline: [],
            contentSHA256: nil)
        let wire = legacy.encode()
        let decoded = try XCTUnwrap(PromiseFrame.Offer.decode(wire), "旧式 Offer（无 digest 尾巴）必须仍能解码")
        XCTAssertNil(decoded.contentSHA256, "旧 Offer 无 digest")
        XCTAssertEqual(decoded.transferID, 7)
        XCTAssertEqual(decoded.totalBytes, 1 << 20)
        XCTAssertEqual(decoded.utis.map(\.uti), [ClipboardSync.pngType])
        XCTAssertEqual(decoded.utis.map(\.promised), [true])

        // 回退指纹手工构造：totalBytes(BE) + UTI 表 + inline 表 + 名字。
        var expected = Data()
        expected.appendInt64BE(1 << 20)
        expected.appendUInt32BE(1)                                    // utis.count
        expected.append(Data(ClipboardSync.pngType.utf8))
        expected.append(1)                                            // promised
        expected.appendUInt32BE(0)                                    // inline.count
        expected.append(Data("public.png".utf8))
        XCTAssertEqual(decoded.contentFingerprint(), expected)

        // 已知碰撞边界（记录用）：同尺寸、同 UTI、不同内容、不同 transferID 的
        // 两个旧式 Offer 指纹相等——回退哈希不含内容。新发送端一律携带
        // SHA-256（sendItemPromise），不再依赖这条有损路径。
        let other = PromiseFrame.Offer(
            transferID: 99, name: "public.png", totalBytes: 1 << 20,
            utis: [.init(uti: ClipboardSync.pngType, promised: true)], inline: [],
            contentSHA256: nil)
        XCTAssertNotEqual(other.transferID, decoded.transferID)
        XCTAssertEqual(other.contentFingerprint(), decoded.contentFingerprint(),
                       "旧式指纹不含内容：同尺寸同 UTI 必然碰撞（已知边界）")

        // 带 digest 的新式 Offer：指纹 = "BKVM-SHA256" + digest，与旧式可区分。
        let digest = ClipboardSync.contentDigest(Data("payload-α".utf8))
        XCTAssertEqual(digest.count, 32)
        let modern = PromiseFrame.Offer(
            transferID: 7, name: "public.png", totalBytes: 1 << 20,
            utis: [.init(uti: ClipboardSync.pngType, promised: true)], inline: [],
            contentSHA256: digest)
        let modernDecoded = try XCTUnwrap(PromiseFrame.Offer.decode(modern.encode()))
        XCTAssertEqual(modernDecoded.contentSHA256, digest, "尾随 32B digest 必须原样解出")
        XCTAssertEqual(modernDecoded.contentFingerprint(), Data("BKVM-SHA256".utf8) + digest)
        XCTAssertNotEqual(modernDecoded.contentFingerprint(), decoded.contentFingerprint(),
                          "digest 指纹必须与元数据回退指纹可区分")
        // transferID 不参与指纹（防回环：同内容换 ID 不能被当成新条目）。
        let rerolled = PromiseFrame.Offer(
            transferID: 1234, name: "public.png", totalBytes: 1 << 20,
            utis: [.init(uti: ClipboardSync.pngType, promised: true)], inline: [],
            contentSHA256: digest)
        XCTAssertEqual(rerolled.contentFingerprint(), modern.contentFingerprint())
    }

    // MARK: - Promise item offers

    /// 对 promise 对端，超大条目以元数据 Offer 上线（零载荷字节）；字节只在收到
    /// 请求后按 promise data 帧移动一次。
    func testOversizedItemGoesAsPromiseOfferWithoutBytes() throws {
        let (a, b) = try makeSocketPair()
        defer { a.close(); b.close() }
        let sender = ClipboardSync(transport: a, enabled: false)
        sender.handleCapability(Data([ClipboardSync.capabilityVersion,
                                      ClipboardSync.capabilityFlagPromise]))

        let payload = Data((0..<(400 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        let promisedEntry = ClipboardBundle.Entry(uti: ClipboardSync.pngType, data: payload)
        let promisedBundleBytes = ClipboardBundle(entries: [promisedEntry]).encode()
        sender.sendItemPromise(entries: [promisedEntry], label: "image")

        // The offer: metadata only, no image bytes.
        let offerFrame = try XCTUnwrap(readFrame(b), "offer frame missing")
        XCTAssertEqual(offerFrame.0.type, .clipboard)
        XCTAssertGreaterThan(offerFrame.1.count, 2)
        XCTAssertEqual(offerFrame.1[offerFrame.1.startIndex], ClipboardSync.promiseMarker)
        XCTAssertLessThan(offerFrame.1.count, 512,
                          "offer must carry metadata only, not the \(payload.count) B payload")
        let offer = try XCTUnwrap(PromiseFrame.Offer.decode(offerFrame.1))
        // P0 回归（v0.20.x 实测线上 bug）：声明大小必须是懒拉取真正传送的
        // bundle 编码字节数。接收端 IncomingPromise 以 offer.totalBytes 为重组
        // 上限（applyOffer），声明裸数据之和会少算 bundle 包头（单 PNG 条目
        // 恰差 18 字节），粘贴时必然 "overflowed its declared size" 取消。
        XCTAssertEqual(offer.totalBytes, Int64(promisedBundleBytes.count),
                       "declared size must match the bundle bytes the sender will stream")
        XCTAssertGreaterThan(offer.totalBytes, Int64(payload.count))
        XCTAssertEqual(offer.utis.first?.promised, true)
        XCTAssertTrue(offer.inline.isEmpty)

        // Before the request nothing else may move across the link.
        XCTAssertNil(readFrame(b, timeoutSeconds: 1), "bytes must not precede the request")

        // Paste: the receiver asks; the sender streams the promised bundle.
        sender.handleClipboard(PromiseFrame.encodeRequest(id: offer.transferID))

        // 按真实接收路径重组：applyOffer 用 offer.totalBytes 建 IncomingPromise，
        // 任何一片溢出即整单取消。修复前这里必然在最后一片溢出。
        let incoming = IncomingPromise(id: offer.transferID, totalBytes: offer.totalBytes)
        var assembled = Data()
        var total: Int64 = -1
        var dataFrames = 0
        while true {
            let frame = try XCTUnwrap(readFrame(b), "promise data stream ended early")
            XCTAssertEqual(frame.0.type, .clipboard)
            let decoded = try XCTUnwrap(PromiseFrame.decodeData(frame.1))
            total = decoded.total
            XCTAssertEqual(decoded.offset, Int64(assembled.count), "data chunks must arrive in order")
            XCTAssertTrue(incoming.append(decoded.chunk),
                          "every chunk must fit the declared size (receiver would cancel)")
            assembled.append(decoded.chunk)
            dataFrames += 1
            if incoming.isComplete { break }
        }
        XCTAssertEqual(total, Int64(promisedBundleBytes.count))
        XCTAssertEqual(assembled, promisedBundleBytes)
        XCTAssertEqual(incoming.buffer, promisedBundleBytes)
        XCTAssertGreaterThan(dataFrames, 1, "payload must be chunked")
        let bundle = try XCTUnwrap(ClipboardBundle.decode(assembled))
        XCTAssertEqual(bundle.entries.first?.data, payload, "fetched bytes must match the promised item")

        XCTAssertNil(readFrame(b, timeoutSeconds: 1))
    }

    /// 文件/目录复制面向 promise 对端：begin 元数据 Offer，零字节载荷；对端粘贴
    /// （FilePhase.request）后才流式 begin + chunks + end，且逐条目字节与 SHA-256
    /// 一致。
    func testStreamOfferIsMetadataOnlyThenStreamsOnRequest() throws {
        try withClipboardInbox { _ in
            let (a, b) = try makeSocketPair()
            defer { a.close(); b.close() }
            let sender = ClipboardSync(transport: a, enabled: false)
            sender.handleCapability(Data([ClipboardSync.capabilityVersion,
                                          ClipboardSync.capabilityFlagPromise]))

            let (_, folder, files) = try makeSampleTree()
            defer { try? FileManager.default.removeItem(atPath: folder.path) }

            sender.sendStreamOffer([folder])

            let begin = try XCTUnwrap(readFrame(b), "stream offer missing")
            XCTAssertEqual(begin.0.type, .fileTransfer)
            XCTAssertEqual(begin.1[begin.1.startIndex], FilePhase.begin.rawValue)
            let id = begin.1.readUInt32BE(begin.1.startIndex + 1)
            let jsonLength = Int(begin.1.readUInt32BE(begin.1.startIndex + 5))
            XCTAssertEqual(begin.1.count, 9 + jsonLength)
            let manifest = try XCTUnwrap(StreamManifest.decode(
                begin.1.subdata(in: (begin.1.startIndex + 9)..<(begin.1.startIndex + 9 + jsonLength))))
            XCTAssertEqual(manifest.rootNames, [folder.lastPathComponent])
            XCTAssertGreaterThan(manifest.totalBytes, 1 << 20)

            // Zero payload bytes: no chunk frame follows the offer.
            XCTAssertNil(readFrame(b, timeoutSeconds: 1), "bytes must not precede the paste")

            // The receiver's user pastes.
            var request = Data()
            request.append(FilePhase.request.rawValue)
            request.appendUInt32BE(id)
            sender.handleFile(request)

            // Activation begin, then chunks (entry index per file), then end.
            let activation = try XCTUnwrap(readFrame(b))
            XCTAssertEqual(activation.1[activation.1.startIndex], FilePhase.begin.rawValue)
            XCTAssertEqual(activation.1.readUInt32BE(activation.1.startIndex + 1), id)

            var streams: [Int: Data] = [:]
            var ended = false
            var guardCounter = 0
            while !ended {
                guardCounter += 1
                XCTAssertLessThan(guardCounter, 100_000, "runaway chunk stream")
                let frame = try XCTUnwrap(readFrame(b), "stream transfer ended early")
                XCTAssertEqual(frame.0.type, .fileTransfer)
                XCTAssertEqual(frame.1.readUInt32BE(frame.1.startIndex + 1), id)
                switch frame.1[frame.1.startIndex] {
                case FilePhase.chunk.rawValue:
                    let index = Int(frame.1.readUInt16BE(frame.1.startIndex + 5))
                    streams[index, default: Data()].append(
                        frame.1.subdata(in: (frame.1.startIndex + 7)..<(frame.1.endIndex)))
                case FilePhase.end.rawValue:
                    ended = true
                default:
                    XCTFail("unexpected file phase \(frame.1[frame.1.startIndex])")
                    ended = true
                }
            }

            // Every file entry arrived under its manifest index and matches.
            for (index, entry) in manifest.entries.enumerated() where !entry.isDirectory {
                let data = try XCTUnwrap(streams[index], "entry \(entry.path) missing from stream")
                XCTAssertEqual(Int64(data.count), entry.size)
                XCTAssertEqual(ClipboardSync.hash(data), entry.sha256)
            }
            for (relative, expected) in files {
                let entry = try XCTUnwrap(manifest.entries.first { $0.path == "\(folder.lastPathComponent)/\(relative)" })
                let index = try XCTUnwrap(manifest.entries.firstIndex { $0.path == entry.path })
                XCTAssertEqual(streams[index], expected, "streamed \(relative) must match byte-for-byte")
            }
            // Directory entries never carry chunks.
            for (index, entry) in manifest.entries.enumerated() where entry.isDirectory {
                XCTAssertNil(streams[index], "directory entry \(entry.path) must not stream bytes")
            }
        }
    }

    /// 不同的大条目没有 inline 字节可辅助去重，必须凭完整内容哈希依次上线，
    /// 不能因 UTI 相同而被误删成「重复剪贴板」。
    func testDistinctOversizedItemsBothReplacePasteboard() throws {
        let (a, b) = try makeSocketPair()
        defer { a.close(); b.close() }
        let sender = ClipboardSync(transport: a, enabled: false)
        let receiver = ClipboardSync(transport: b, enabled: false)
        let firstPayload = Data(repeating: 0x41, count: 400 * 1024)
        let secondPayload = Data(repeating: 0x42, count: 400 * 1024)

        sender.sendItemPromise(entries: [.init(uti: ClipboardSync.pngType, data: firstPayload)], label: "first")
        let firstFrame = try XCTUnwrap(readFrame(b), "first offer missing")
        let firstOffer = try XCTUnwrap(PromiseFrame.Offer.decode(firstFrame.1))
        receiver.handleClipboard(firstFrame.1)
        receiver.queue.sync {}
        let firstChangeCount = NSPasteboard.general.changeCount

        sender.sendItemPromise(entries: [.init(uti: ClipboardSync.pngType, data: secondPayload)], label: "second")
        let secondFrame = try XCTUnwrap(readFrame(b), "second offer missing")
        let secondOffer = try XCTUnwrap(PromiseFrame.Offer.decode(secondFrame.1))
        XCTAssertNotEqual(firstOffer.contentSHA256, secondOffer.contentSHA256,
                          "same-size, same-UTI content must still have distinct digests")
        XCTAssertNotEqual(firstOffer.contentFingerprint(), secondOffer.contentFingerprint())
        receiver.handleClipboard(secondFrame.1)
        receiver.queue.sync {}
        XCTAssertGreaterThan(NSPasteboard.general.changeCount, firstChangeCount,
                             "the second, different large item must replace the first one")
    }

    /// 已完成 Promise 必须保留本地缓存：同一条目反复粘贴、或逐项物化不同 UTI，
    /// 都不能卡在一次性 requestedPromises / fulfilled 状态上。
    func testCompletedPromiseCanBePastedRepeatedlyWithoutAnotherRequest() throws {
        let (a, b) = try makeSocketPair()
        defer { a.close(); b.close() }
        let receiver = ClipboardSync(transport: a, enabled: false)
        let payload = Data(repeating: 0x5A, count: 400 * 1024)
        let bundleBytes = ClipboardBundle(entries: [
            .init(uti: ClipboardSync.pngType, data: payload),
        ]).encode()
        let offer = PromiseFrame.Offer(
            transferID: 91, name: ClipboardSync.pngType,
            totalBytes: Int64(bundleBytes.count),
            utis: [.init(uti: ClipboardSync.pngType, promised: true)], inline: [],
            contentSHA256: ClipboardSync.contentDigest(bundleBytes))
        receiver.handleClipboard(offer.encode())
        receiver.queue.sync {}

        let box = ResultBox()
        let firstDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            box.data = receiver.waitPromiseData(id: offer.transferID)
            firstDone.signal()
        }
        _ = try XCTUnwrap(readFrame(b, timeoutSeconds: 2), "initial lazy request missing")
        receiver.handleClipboard(PromiseFrame.encodeData(
            id: offer.transferID, total: Int64(bundleBytes.count), offset: 0, chunk: bundleBytes))
        receiver.queue.sync {}
        XCTAssertEqual(firstDone.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(box.data, bundleBytes, "first paste must receive the complete bundle")

        let second = receiver.waitPromiseData(id: offer.transferID)
        XCTAssertEqual(second, bundleBytes, "second paste must hit the completed local cache")
        XCTAssertNil(readFrame(b, timeoutSeconds: 1), "cached repeat paste must not hit the network again")
    }

    // MARK: - Capability negotiation

    /// `start()` announces the capability as the session's first frame.
    func testCapabilityAnnounceIsFirstFrame() throws {
        try withClipboardInbox { _ in
            let (a, b) = try makeSocketPair()
            defer { a.close(); b.close() }
            let sync = ClipboardSync(transport: a, enabled: true)
            sync.start()
            defer { sync.stop() }
            let frame = try XCTUnwrap(readFrame(b), "capability announce missing")
            XCTAssertEqual(frame.0.type, .capability)
            XCTAssertEqual(frame.1, Data([ClipboardSync.capabilityVersion,
                                          ClipboardSync.capabilityFlagPromise]))
        }
    }

    /// 兼容性契约钉：v0.18.0 解码器把 type 18 解为 .unknown 并按长度跳过载荷，
    /// 后续帧不乱序。
    func testCapabilityFrameIsSkippedByOldDecoderWithoutDesync() throws {
        var chunkPayload = Data()
        chunkPayload.appendUInt32BE(1)   // transferID
        chunkPayload.appendUInt32BE(3)   // total
        chunkPayload.appendUInt32BE(0)   // offset
        chunkPayload.append(Data("abc".utf8))
        var endPayload = Data()
        endPayload.append(FilePhase.end.rawValue)
        endPayload.appendUInt32BE(2)
        let wire = packet(type: .capability, payload: Data([1, 1]))
            + packet(type: .clipboard, payload: chunkPayload)
            + packet(type: .fileTransfer, payload: endPayload)

        let oldKnownTypes: Set<UInt8> = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17]
        var offset = 0
        var parsed: [(PacketType, Data)] = []
        while offset + HEADER_SIZE <= wire.count {
            let head = try XCTUnwrap(PacketHeader.decode(wire.subdata(in: offset..<(offset + HEADER_SIZE))))
            let bodyStart = offset + HEADER_SIZE
            let bodyEnd = bodyStart + Int(head.payloadLength)
            XCTAssertLessThanOrEqual(bodyEnd, wire.count, "old decoder must see a length it can skip")
            let body = wire.subdata(in: bodyStart..<bodyEnd)
            offset = bodyEnd
            if head.type == .unknown || !oldKnownTypes.contains(head.type.rawValue) {
                continue   // skip the payload, stay in sync
            }
            parsed.append((head.type, body))
        }
        XCTAssertEqual(offset, wire.count, "decoder must consume the stream exactly")
        XCTAssertEqual(parsed.map(\.0), [.clipboard, .fileTransfer],
                       "the frames after the unknown packet must decode untouched")
        XCTAssertEqual(parsed[0].1, chunkPayload)
        XCTAssertEqual(parsed[1].1, endPayload)
    }

    // MARK: - Capability wiring (ClientConnector × SessionPump × ClipboardSync)

    /// P0 回归：客户端握手必须把服务端的 `.capability` 通告接进 ClipboardSync
    /// （ClientConnector.finishHandshake → pump.onCapability）。接线缺失时
    /// peerPromiseCapable 恒 false，首个入站 Offer 之前复制的内存条目被 poll 的
    /// guard 静默丢弃（"peer predates promise capability"）。仓库此前没有
    /// ClientConnector+SessionPump+ClipboardSync 三件套测试，这里用 socketpair
    /// 搭真握手闭环（challenge → authOk → X25519 → config），假服务端在
    /// authenticateServer 返回后立刻通告 capability——与 serveAcceptedSession
    /// 的时序一致。纯 socketpair：不碰虚拟屏、不注册 Bonjour。
    func testClientConnectorWiresServerCapabilityIntoClipboardSync() throws {
        try withClipboardInbox { _ in
            let (a, b) = try makeSocketPair()
            defer { a.close(); b.close() }
            let secret = "boltkvm-t1-capability-wire-secret"

            let serverSem = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var serverError: Error?
            DispatchQueue.global().async {
                do {
                    _ = try authenticateServer(conn: b, secret: secret, timeoutSeconds: 5)
                    try b.send(packet(type: .capability,
                                      payload: Data([ClipboardSync.capabilityVersion,
                                                     ClipboardSync.capabilityFlagPromise])))
                } catch {
                    serverError = error
                }
                serverSem.signal()
            }

            let connector = ClientConnector(
                transport: a,
                options: ClientConnectOptions(secret: secret, requestedConfig: nil,
                                              shareClipboard: true))
            let pump = SessionPump(transport: a, decoder: VideoDecoder())
            connector.install(on: pump)
            nonisolated(unsafe) var createdSync: ClipboardSync?
            let created = DispatchSemaphore(value: 0)
            connector.onClipboardCreated = { sync in
                createdSync = sync
                created.signal()
            }
            let runner = Thread {
                _ = try? pump.run(deadline: DispatchTime.now() + 15)
            }
            runner.start()

            XCTAssertEqual(created.wait(timeout: .now() + 10), .success,
                           "handshake must create and start ClipboardSync")
            XCTAssertEqual(serverSem.wait(timeout: .now() + 10), .success)
            XCTAssertNil(serverError, "fake server handshake failed: \(String(describing: serverError))")
            let sync = try XCTUnwrap(createdSync)
            defer { sync.stop() }

            // 服务端通告已接线：peer promise 能力必须点亮（capability 是认证后包，
            // TCP 单循环里 authOk 同步跑完 finishHandshake 才读下一帧）。
            let capableDeadline = Date().addingTimeInterval(5)
            var capable = false
            while Date() < capableDeadline {
                if sync.peerPromiseCapableSnapshot { capable = true; break }
                Thread.sleep(forTimeInterval: 0.05)
            }
            XCTAssertTrue(capable, "server capability must light peerPromiseCapable via pump.onCapability")

            // 用户复制内存条目：poll 必须发 Offer，而不是命中
            // "peer predates promise capability; item not sent" 丢弃。
            let text = "boltkvm t1 capability wire test"
            let pb = NSPasteboard.general
            pb.clearContents()
            XCTAssertTrue(pb.setString(text, forType: .string), "pasteboard fixture failed")
            var offer: (PacketHeader, Data)?
            let offerDeadline = Date().addingTimeInterval(8)
            while Date() < offerDeadline {
                guard let frame = readFrame(b, timeoutSeconds: 2) else { continue }
                if frame.0.type == .clipboard,
                   frame.1[frame.1.startIndex] == ClipboardSync.promiseMarker,
                   frame.1[frame.1.startIndex + 1] == PromiseFrame.Kind.offer.rawValue {
                    offer = frame
                    break
                }
            }
            let offerFrame = try XCTUnwrap(offer, "clipboard copy must leave as a promise offer")
            let decoded = try XCTUnwrap(PromiseFrame.Offer.decode(offerFrame.1))
            XCTAssertEqual(decoded.inline.first?.data, Data(text.utf8),
                           "the copied memory item must be offered inline")
            // 收尾：关传输结束 pump 读循环（deadline 兜底 15 s）。
            a.close()
        }
    }

    // MARK: - QUIC session clipboard (lanes)

    /// QUIC 会话剪贴板点亮烟测：能力通告走 control 流、剪贴板数据走 bulk 流。
    /// macOS 26+ 才有 QUIC。
    func testQUICSessionClipboardLanes() throws {
        guard quicTransportAvailable else {
            throw XCTSkip("QUIC transport requires macOS 26+")
        }
        let secret = "boltkvm-t11-quic-clipboard-test"
        let port = UInt16.random(in: 30_000...45_000)
        let handle = try QUICTransport.prepareListener(port: port, bindSpec: "127.0.0.1",
                                                       txtRecord: ["boltkvm": "t11"])
        defer { handle.close() }
        guard let boundPort = handle.boundPort else {
            throw XCTSkip("QUIC listener did not report a port")
        }

        let serverSem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        nonisolated(unsafe) var serverTransport: QUICTransport?
        nonisolated(unsafe) var serverError: Error?
        DispatchQueue.global().async {
            do {
                guard let t = try handle.waitConnection(timeoutSeconds: 10) else {
                    serverError = POSIXError(.ETIMEDOUT)
                    serverSem.signal()
                    return
                }
                serverTransport = t
                _ = try authenticateServer(conn: t, secret: secret, timeoutSeconds: 5)
            } catch {
                serverError = error
            }
            serverSem.signal()
        }

        let client = try QUICTransport.connect(host: "127.0.0.1", port: boundPort)
        defer { client.close() }
        let (_, challengePayload) = try client.recvFrame()
        let derived = try respondToAuthChallenge(conn: client, payload: challengePayload, secret: secret)
        let (okHeader, okPayload) = try client.recvFrame()
        XCTAssertEqual(okHeader.type, .authOk)
        try enableClientEncryption(conn: client, nonce: derived.transportSalt, key: derived.key,
                                   forwardSecrecy: authOkFlags(okPayload) & FLAG_SUPPORTS_KEY_EXCHANGE != 0)
        XCTAssertEqual(serverSem.wait(timeout: .now() + 10), .success)
        XCTAssertNil(serverError, "server handshake failed: \(String(describing: serverError))")
        let server = try XCTUnwrap(serverTransport)
        defer { server.close() }

        try withClipboardInbox { _ in
            let sync = ClipboardSync(transport: client, enabled: true)
            sync.start()
            defer { sync.stop() }
            let (controlHeader, controlPayload) = try server.recvFrame(from: .control)
            XCTAssertEqual(controlHeader.type, .capability)
            XCTAssertEqual(controlPayload, Data([ClipboardSync.capabilityVersion,
                                                 ClipboardSync.capabilityFlagPromise]))

            // 一帧剪贴板数据必须走 bulk 流（StreamClass 路由）。
            var chunkPayload = Data()
            chunkPayload.appendUInt32BE(1)
            chunkPayload.appendUInt32BE(3)
            chunkPayload.appendUInt32BE(0)
            chunkPayload.append(Data("abc".utf8))
            try client.send(packet(type: .clipboard, payload: chunkPayload))
            let (bulkHeader, bulkPayload) = try server.recvFrame(from: .bulk)
            XCTAssertEqual(bulkHeader.type, .clipboard)
            XCTAssertEqual(bulkPayload, chunkPayload)
        }
    }

    // MARK: - Safety pins

    func testConcealedTypesAreListed() {
        XCTAssertTrue(ClipboardSync.concealedTypes.contains("org.nspasteboard.ConcealedType"))
        XCTAssertTrue(ClipboardSync.concealedTypes.contains("org.nspasteboard.TransientType"))
        XCTAssertTrue(ClipboardSync.concealedTypes.contains("org.nspasteboard.AutoGeneratedType"))
    }

    func testUniversalClipboardItemsAreRecognized() {
        XCTAssertEqual(ClipboardSync.remoteType, "com.apple.is-remote-clipboard")
        XCTAssertTrue(ClipboardSync.isFromUniversalClipboard([ClipboardSync.remoteType]))
        XCTAssertTrue(ClipboardSync.isFromUniversalClipboard(
            [ClipboardSync.textType, ClipboardSync.remoteType]))
        XCTAssertFalse(ClipboardSync.isFromUniversalClipboard([ClipboardSync.textType]))
        XCTAssertFalse(ClipboardSync.isFromUniversalClipboard([]))
        // The remote marker is an address of where the bytes live, not a
        // privacy marker; it must not be folded into the concealed list.
        XCTAssertFalse(ClipboardSync.concealedTypes.contains(ClipboardSync.remoteType))
    }

    /// 防回环标记与目录 quota 边界的契约钉。
    func testOriginMarkerAndDiskReservePinned() {
        XCTAssertEqual(ClipboardSync.originMarkerType, "io.github.boltkvm.peer-origin")
        XCTAssertGreaterThan(ClipboardSync.diskReserve, 0)
        XCTAssertEqual(ClipboardSync.promiseMarker, 0xC1)
    }

    // MARK: - 同内容再次复制（长跑剪贴板双向失效回归）

    private func textOffer(_ text: String, id: UInt32 = 1) -> Data {
        let data = Data(text.utf8)
        let bundle = ClipboardBundle(entries: [.init(uti: ClipboardSync.textType, data: data)]).encode()
        return PromiseFrame.Offer(
            transferID: id, name: ClipboardSync.textType, totalBytes: 0,
            utis: [.init(uti: ClipboardSync.textType, promised: false)],
            inline: [.init(uti: ClipboardSync.textType, data: data)],
            contentSHA256: ClipboardSync.contentDigest(bundle)
        ).encode()
    }

    /// 线上实测回归：对端复制 X → 本机复制 Y → 对端再复制 X 时，旧实现被
    /// lastAppliedHash 误判回声而静默丢弃；随后本机再复制 Y 又被 lastSentHash
    /// 静默跳过，两端各自停在旧值，只能靠复制第三种内容恢复。修复后两次都必须生效。
    func testSamePeerContentReappliesAfterLocalCopyAndLocalCopyIsReoffered() throws {
        let (a, b) = try makeSocketPair()
        defer { a.close(); b.close() }
        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)
        defer {
            pb.clearContents()
            if let saved { pb.setString(saved, forType: .string) }
        }
        let receiver = ClipboardSync(transport: a, enabled: false)
        let x = "boltkvm-clipboard-regression-X-\(UUID().uuidString)"
        let y = "boltkvm-clipboard-regression-Y-\(UUID().uuidString)"
        let offerX = textOffer(x)

        receiver.handleClipboard(offerX)
        receiver.queue.sync {}
        XCTAssertEqual(pb.string(forType: .string), x)

        // 本机复制 Y：poll 必须把这个新的本机内容上报。
        pb.clearContents()
        XCTAssertTrue(pb.setString(y, forType: .string))
        receiver.queue.sync { receiver.poll() }
        let offerY = try XCTUnwrap(readFrame(b, timeoutSeconds: 2),
                                   "local copy Y must be offered after peer X was applied")
        XCTAssertEqual(try XCTUnwrap(PromiseFrame.Offer.decode(offerY.1)).inline.first?.data,
                       Data(y.utf8))

        // 对端再次复制同一个 X：粘贴板已由本机 Y 替换，必须重新应用 X。
        receiver.handleClipboard(offerX)
        receiver.queue.sync {}
        XCTAssertEqual(pb.string(forType: .string), x,
                       "peer copying X again after local Y must replace the pasteboard")

        // 本机再次复制同一个 Y：必须再次上报，不能因旧的 lastSentHash 被跳过。
        pb.clearContents()
        XCTAssertTrue(pb.setString(y, forType: .string))
        receiver.queue.sync { receiver.poll() }
        let secondY = try XCTUnwrap(readFrame(b, timeoutSeconds: 2),
                                    "local Y must be offered again after peer X was reapplied")
        XCTAssertEqual(try XCTUnwrap(PromiseFrame.Offer.decode(secondY.1)).inline.first?.data,
                       Data(y.utf8))
    }

    /// 空/分步写入的粘贴板状态不能推进游标：否则最终内容在同一计数下可见时会
    /// 被永久漏报（2026-12-27 长跑 1 次 300 KiB 本地复制未发出 Offer 的候选根因）。
    func testPollRetainsCursorWhenPasteboardHasNoSupportedPayload() throws {
        let (a, b) = try makeSocketPair()
        defer { a.close(); b.close() }
        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)
        defer {
            pb.clearContents()
            if let saved { pb.setString(saved, forType: .string) }
        }
        let receiver = ClipboardSync(transport: a, enabled: false)
        pb.clearContents()
        let count = pb.changeCount
        receiver.lastChangeCount = count - 1
        receiver.queue.sync { receiver.poll() }
        XCTAssertEqual(receiver.lastChangeCount, count - 1,
                       "poll must not consume an empty/intermediate pasteboard change")
    }

    /// 同一大条目连续复制两次：接收端粘贴板内容不变（去重不重写），但发送端已用
    /// 新 transferID 替换旧承诺；首次粘贴必须向新 ID 懒拉取成功，而不是请求已失效
    /// 的旧 ID 后超时。
    func testDuplicatePromisedOfferRebindsLazyFetchToNewTransferID() throws {
        let (a, b) = try makeSocketPair()
        defer { a.close(); b.close() }
        let receiver = ClipboardSync(transport: a, enabled: false)
        let payload = Data(repeating: 0x7A, count: 400 * 1024)
        let bundleBytes = ClipboardBundle(entries: [
            .init(uti: ClipboardSync.pngType, data: payload),
        ]).encode()
        func offer(_ id: UInt32) -> Data {
            PromiseFrame.Offer(
                transferID: id, name: ClipboardSync.pngType,
                totalBytes: Int64(bundleBytes.count),
                utis: [.init(uti: ClipboardSync.pngType, promised: true)], inline: [],
                contentSHA256: ClipboardSync.contentDigest(bundleBytes)
            ).encode()
        }
        receiver.handleClipboard(offer(101))
        receiver.queue.sync {}
        let afterFirst = NSPasteboard.general.changeCount
        receiver.handleClipboard(offer(102))
        receiver.queue.sync {}
        XCTAssertEqual(NSPasteboard.general.changeCount, afterFirst,
                       "duplicate content must not rewrite the pasteboard")

        let item = try XCTUnwrap(NSPasteboard.general.pasteboardItems?.first)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            receiver.pasteboard(nil, item: item,
                                provideDataForType: NSPasteboard.PasteboardType(ClipboardSync.pngType))
            done.signal()
        }
        let request = try XCTUnwrap(readFrame(b, timeoutSeconds: 2), "lazy request missing")
        XCTAssertEqual(request.0.type, .clipboardRequest)
        XCTAssertEqual(request.1.readUInt32BE(request.1.startIndex + 2), 102,
                       "rebound duplicate offer must request the new transferID")
        receiver.handleClipboard(PromiseFrame.encodeData(
            id: 102, total: Int64(bundleBytes.count), offset: 0, chunk: bundleBytes))
        receiver.queue.sync {}
        XCTAssertEqual(done.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(item.data(forType: NSPasteboard.PasteboardType(ClipboardSync.pngType)), payload)
    }

    /// 同一文件夹/文件清单连续复制两次：占位粘贴板项保持不变，但文件 provider
    /// 必须重绑到新 transferID，首次粘贴请求的是新 ID。
    func testDuplicateStreamOfferRebindsFileProviderToNewTransferID() throws {
        try withClipboardInbox { _ in
            let (a, b) = try makeSocketPair()
            defer { a.close(); b.close() }
            let sender = ClipboardSync(transport: a, enabled: false)
            let receiver = ClipboardSync(transport: b, enabled: false)
            let (_, folder, _) = try makeSampleTree(name: "RebindFolder")
            defer { try? FileManager.default.removeItem(atPath: folder.path) }

            sender.sendStreamOffer([folder])
            let first = try XCTUnwrap(readFrame(b, timeoutSeconds: 2))
            let firstID = first.1.readUInt32BE(first.1.startIndex + 1)
            receiver.handleFile(first.1)
            receiver.queue.sync {}
            sender.sendStreamOffer([folder])
            let second = try XCTUnwrap(readFrame(b, timeoutSeconds: 2))
            let secondID = second.1.readUInt32BE(second.1.startIndex + 1)
            XCTAssertNotEqual(firstID, secondID)
            receiver.handleFile(second.1)
            receiver.queue.sync {}

            let item = try XCTUnwrap(NSPasteboard.general.pasteboardItems?.first)
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                receiver.pasteboard(nil, item: item,
                                    provideDataForType: NSPasteboard.PasteboardType(ClipboardSync.fileURLType))
                done.signal()
            }
            let request = try XCTUnwrap(readFrame(a, timeoutSeconds: 2), "file lazy request missing")
            XCTAssertEqual(request.0.type, .fileTransfer)
            XCTAssertEqual(request.1[request.1.startIndex], FilePhase.request.rawValue)
            XCTAssertEqual(request.1.readUInt32BE(request.1.startIndex + 1), secondID,
                           "duplicate stream offer must rebind the file provider to the new transferID")
            var abort = Data([FilePhase.abort.rawValue])
            abort.appendUInt32BE(secondID)
            receiver.handleFile(abort)
            receiver.queue.sync {}
            XCTAssertEqual(done.wait(timeout: .now() + 3), .success)
        }
    }

    /// 剪贴板失败必须通过 onFailure 回调给 UI（不再只写日志）。
    func testClipboardFailureCallbackFiresOnMalformedOffer() throws {
        let (a, b) = try makeSocketPair()
        defer { a.close(); b.close() }
        let sync = ClipboardSync(transport: a, enabled: false)
        let got = expectation(description: "onFailure called")
        nonisolated(unsafe) var message: String?
        sync.onFailure = { text in
            message = text
            got.fulfill()
        }
        // promiseMarker + Kind.offer，但载荷不足 → rejected malformed offer
        sync.handleClipboard(Data([ClipboardSync.promiseMarker, PromiseFrame.Kind.offer.rawValue, 0]))
        wait(for: [got], timeout: 2)
        XCTAssertEqual(message, "收到无法解析的剪贴板数据")
    }
}
