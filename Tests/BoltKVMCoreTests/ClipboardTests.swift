import XCTest
@testable import BoltKVMCore

final class ClipboardTests: XCTestCase {
    func testBundleRoundTripsTextAndBinary() throws {
        let text = Data("hello 剪切板".utf8)
        let image = Data((0..<4096).map { UInt8($0 & 0xff) })
        let bundle = ClipboardBundle(entries: [
            .init(uti: ClipboardSync.textType, data: text),
            .init(uti: ClipboardSync.pngType, data: image),
        ])
        let encoded = bundle.encode()
        XCTAssertEqual(encoded.count, bundle.encodedSize)
        let decoded = try XCTUnwrap(ClipboardBundle.decode(encoded))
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

    func testManifestRejectsTraversalAndBadHash() {
        let good = String(repeating: "a", count: 64)
        let safe = FileManifest(items: [.init(name: "a.txt", isDirectory: false, size: 1, sha256: good)])
        XCTAssertTrue(FileManifest.isSafe(safe))

        let traversal = FileManifest(items: [.init(name: "../a.txt", isDirectory: false, size: 1, sha256: good)])
        XCTAssertFalse(FileManifest.isSafe(traversal))

        let absolute = FileManifest(items: [.init(name: "/tmp/a.txt", isDirectory: false, size: 1, sha256: good)])
        XCTAssertFalse(FileManifest.isSafe(absolute))

        let badHash = FileManifest(items: [.init(name: "a.txt", isDirectory: false, size: 1, sha256: "nope")])
        XCTAssertFalse(FileManifest.isSafe(badHash))

        let negative = FileManifest(items: [.init(name: "a.txt", isDirectory: false, size: -1, sha256: good)])
        XCTAssertFalse(FileManifest.isSafe(negative))
    }

    func testManifestHonoursConfiguredTransferCeiling() {
        let good = String(repeating: "c", count: 64)
        let manifest = FileManifest(items: [
            .init(name: "a.bin", isDirectory: false, size: 100, sha256: good),
        ])
        XCTAssertTrue(FileManifest.isSafe(manifest, maxTransferBytes: 100))
        XCTAssertFalse(FileManifest.isSafe(manifest, maxTransferBytes: 99))
    }

    func testManifestRejectsMoreThan64Items() {
        let good = String(repeating: "b", count: 64)
        let items = (0..<65).map {
            FileManifest.Item(name: "f\($0)", isDirectory: false, size: 1, sha256: good)
        }
        XCTAssertFalse(FileManifest.isSafe(FileManifest(items: items)))
    }

    func testHashIsStable() {
        XCTAssertEqual(ClipboardSync.hash(Data("abc".utf8)),
                       ClipboardSync.hash(Data("abc".utf8)))
        XCTAssertNotEqual(ClipboardSync.hash(Data("abc".utf8)),
                          ClipboardSync.hash(Data("abd".utf8)))
    }

    func testManifestRejectsOverflowingTotal() {
        let good = String(repeating: "d", count: 64)
        let items = [
            FileManifest.Item(name: "a", isDirectory: false, size: .max, sha256: good),
            FileManifest.Item(name: "b", isDirectory: false, size: .max, sha256: good),
        ]
        XCTAssertFalse(FileManifest.isSafe(FileManifest(items: items)))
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

    // MARK: - Zip writer + central directory (ditto/unzip replacements)

    /// The in-process zip writer must produce an archive the old receiver can
    /// extract with its own tooling: `/usr/bin/ditto -x -k` (tests may call
    /// ditto for comparison; production code never spawns it) must restore
    /// every file byte-for-byte. A ditto-created archive with a symlink is the
    /// realistic fixture for the symlink pre-check, which now parses the
    /// central directory in-process instead of `unzip -Zv`.
    func testZipWriterOutputExtractedByDitto() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("boltkvm-ziptest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let cleanDir = base.appendingPathComponent("clean", isDirectory: true)
        let nested = cleanDir.appendingPathComponent("sub/inner", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let small = Data("plain text 你好".utf8)
        try small.write(to: cleanDir.appendingPathComponent("a.txt"))
        // > deflate-output-chunk content: exercises streamed compression.
        let big = Data((0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        try big.write(to: cleanDir.appendingPathComponent("big.bin"))
        let nestedData = Data("nested".utf8)
        try nestedData.write(to: nested.appendingPathComponent("c.md"))

        let cleanZip = base.appendingPathComponent("clean.zip")
        XCTAssertTrue(ClipboardSync.zipDirectory(cleanDir, to: cleanZip))

        // ditto must unpack our archive exactly like it unpacked its own.
        let extracted = base.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
        try runDitto(["-x", "-k", cleanZip.path, extracted.path])
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("a.txt")), small)
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("big.bin")), big)
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("sub/inner/c.md")), nestedData)

        XCTAssertFalse(ZipCentralDirectory.containsSymlinkEntry(cleanZip))
        XCTAssertTrue(ZipCentralDirectory.entriesAreSafe(cleanZip))

        // A ditto-created archive containing a symlink must be refused before
        // extraction (the pre-T11 unzip -Zv contract, now in-process).
        let linkDir = base.appendingPathComponent("links", isDirectory: true)
        try FileManager.default.createDirectory(at: linkDir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: linkDir.appendingPathComponent("a.txt"))
        try FileManager.default.createSymbolicLink(at: linkDir.appendingPathComponent("l"),
                                                   withDestinationURL: URL(fileURLWithPath: "/etc"))
        let linkZip = base.appendingPathComponent("links.zip")
        try runDitto(["-c", "-k", "--sequesterRsrc", linkDir.path, linkZip.path])
        XCTAssertTrue(ZipCentralDirectory.containsSymlinkEntry(linkZip))

        // Undecodable input must fail closed: refuse, do not extract.
        let garbage = base.appendingPathComponent("garbage.zip")
        try Data("definitely not a zip".utf8).write(to: garbage)
        XCTAssertTrue(ZipCentralDirectory.containsSymlinkEntry(garbage))
        XCTAssertFalse(ZipCentralDirectory.entriesAreSafe(garbage))
    }

    /// A hand-built archive with a traversal entry name must fail
    /// `entriesAreSafe` — the check that used to be `unzip -Z1` output
    /// parsing, now a direct central-directory read — and the extractor must
    /// refuse it even when asked directly.
    func testZipEntriesAreSafeRejectsTraversalNames() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("boltkvm-eviltest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let zip = base.appendingPathComponent("evil.zip")

        let name = Data("../evil.txt".utf8)
        FileManager.default.createFile(atPath: zip.path, contents: nil)
        let handle = try FileHandle(forWritingTo: zip)
        var local = Data()
        local.append(le32bytes(0x0403_4b50))
        local.append(le16bytes(20))
        local.append(le16bytes(0))
        local.append(le16bytes(0))
        local.append(le16bytes(0))
        local.append(le16bytes(0))
        local.append(le32bytes(0))
        local.append(le32bytes(3))
        local.append(le32bytes(3))
        local.append(le16bytes(UInt16(name.count)))
        local.append(le16bytes(0))
        local.append(name)
        local.append(Data("pwd".utf8))
        try handle.write(contentsOf: local)
        var central = Data()
        central.append(le32bytes(0x0201_4b50))
        central.append(le16bytes((3 << 8) | 20))
        central.append(le16bytes(20))
        central.append(le16bytes(0))
        central.append(le16bytes(0))
        central.append(le16bytes(0))
        central.append(le16bytes(0))
        central.append(le32bytes(0))
        central.append(le32bytes(3))
        central.append(le32bytes(3))
        central.append(le16bytes(UInt16(name.count)))
        central.append(le16bytes(0))
        central.append(le16bytes(0))
        central.append(le16bytes(0))
        central.append(le16bytes(0))
        central.append(le32bytes(UInt32(0o100644) << 16))
        central.append(le32bytes(0))
        central.append(name)
        var eocd = Data()
        eocd.append(le32bytes(0x0605_4b50))
        eocd.append(le16bytes(0))
        eocd.append(le16bytes(0))
        eocd.append(le16bytes(1))
        eocd.append(le16bytes(1))
        eocd.append(le32bytes(UInt32(central.count)))
        eocd.append(le32bytes(UInt32(local.count)))
        eocd.append(le16bytes(0))
        try handle.write(contentsOf: central)
        try handle.write(contentsOf: eocd)
        try handle.close()

        XCTAssertFalse(ZipCentralDirectory.entriesAreSafe(zip))
        let outDir = base.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        XCTAssertFalse(ZipExtractor.extract(zip, to: outDir),
                       "the extractor must refuse a traversal entry outright")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: outDir.appendingPathComponent("../evil.txt").path))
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

        XCTAssertEqual(PromiseFrame.decodeRequest(PromiseFrame.encodeRequest(id: 7)), 7)
        XCTAssertEqual(PromiseFrame.decodeCancel(PromiseFrame.encodeCancel(id: 9)), 9)

        let chunk = Data(repeating: 0xAB, count: 1000)
        let data = try XCTUnwrap(PromiseFrame.decodeData(
            PromiseFrame.encodeData(id: 11, total: 4096, offset: 512, chunk: chunk)))
        XCTAssertEqual(data.id, 11)
        XCTAssertEqual(data.total, 4096)
        XCTAssertEqual(data.offset, 512)
        XCTAssertEqual(data.chunk, chunk)

        // Malformed frames must be rejected, not misread.
        XCTAssertNil(PromiseFrame.Offer.decode(Data([0x00, 0x01])))            // legacy first byte
        XCTAssertNil(PromiseFrame.decodeRequest(Data([0xC1, 0x02])))           // truncated
        var truncated = PromiseFrame.encodeData(id: 1, total: 4, offset: 0,
                                                chunk: Data(repeating: 0, count: 4))
        truncated.removeLast()   // length field promises 4 bytes, one is missing
        XCTAssertNil(PromiseFrame.decodeData(truncated))
    }

    // MARK: - Wire equivalence towards legacy peers (v0.18.0)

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

    /// Towards a peer that never announced the capability, a large clipboard
    /// item must leave on the eager v0.18.0 chunk format, byte for byte —
    /// including the 20-byte frame headers, the chunk boundaries at 256 KiB
    /// and the sequential transferID starting at 1.
    func testLegacyClipboardChunkBytesAreUnchanged() throws {
        let (a, b) = try makeSocketPair()
        defer { a.close(); b.close() }
        let sender = ClipboardSync(transport: a, enabled: false)

        // 300 KB item: two 256 KiB/44 KiB chunks on the legacy path.
        let payload = Data((0..<(300 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let bundle = ClipboardBundle(entries: [.init(uti: ClipboardSync.pngType, data: payload)])
        let encoded = bundle.encode()
        sender.sendBundle(bundle, label: "image")

        var wire = Data()
        var offset = 0
        while offset < encoded.count {
            let end = min(offset + ClipboardSync.clipboardChunk, encoded.count)
            var expectedPayload = Data(capacity: 12 + (end - offset))
            expectedPayload.appendUInt32BE(1)                 // transferID starts at 1
            expectedPayload.appendUInt32BE(UInt32(encoded.count))
            expectedPayload.appendUInt32BE(UInt32(offset))
            expectedPayload.append(encoded.subdata(in: offset..<end))
            let expected = packet(type: .clipboard, payload: expectedPayload)

            let frame = try XCTUnwrap(readFrame(b), "legacy chunk frame missing")
            XCTAssertEqual(frame.0.encode(), expected.prefix(HEADER_SIZE),
                           "legacy chunk frame header must be byte-identical")
            XCTAssertEqual(frame.1, expected.subdata(in: expected.index(expected.startIndex, offsetBy: HEADER_SIZE)..<expected.endIndex),
                           "legacy chunk frame payload must be byte-identical")
            wire.append(expected)
            offset = end
        }
        // No further frames: the eager path sent exactly these.
        XCTAssertNil(readFrame(b, timeoutSeconds: 1), "legacy path must not send extra frames")
        _ = wire
    }

    /// Towards a promise-capable peer, an oversized item is announced as
    /// metadata only (zero payload bytes on the wire); the bytes move exactly
    /// once, after the receiver's request, on the promise data framing.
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
        XCTAssertEqual(offer.totalBytes, Int64(payload.count))
        XCTAssertEqual(offer.utis.first?.promised, true)
        XCTAssertTrue(offer.inline.isEmpty)

        // Before the request nothing else may move across the link.
        XCTAssertNil(readFrame(b, timeoutSeconds: 1), "bytes must not precede the request")

        // Paste: the receiver asks; the sender streams the promised bundle
        // (the ClipboardBundle encoding of the promised representations).
        sender.handleClipboard(PromiseFrame.encodeRequest(id: offer.transferID))

        var assembled = Data()
        var total: Int64 = -1
        var dataFrames = 0
        while true {
            let frame = try XCTUnwrap(readFrame(b), "promise data stream ended early")
            XCTAssertEqual(frame.0.type, .clipboard)
            let decoded = try XCTUnwrap(PromiseFrame.decodeData(frame.1))
            total = decoded.total
            XCTAssertEqual(decoded.offset, Int64(assembled.count), "data chunks must arrive in order")
            assembled.append(decoded.chunk)
            dataFrames += 1
            if Int64(assembled.count) >= total { break }
        }
        XCTAssertEqual(total, Int64(promisedBundleBytes.count))
        XCTAssertEqual(assembled, promisedBundleBytes)
        XCTAssertGreaterThan(dataFrames, 1, "payload must be chunked")
        let bundle = try XCTUnwrap(ClipboardBundle.decode(assembled))
        XCTAssertEqual(bundle.entries.first?.data, payload, "fetched bytes must match the promised item")

        // The request was answered with promise frames only — no legacy chunk
        // framing ever appears on the wire.
        XCTAssertNil(readFrame(b, timeoutSeconds: 1))
    }

    /// File/folder copies towards a promise-capable peer: the manifest begin
    /// is metadata only; the tree streams (begin + chunks + end) only after
    /// the receiver's request phase, and the streamed bytes restore the tree.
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

            // The offer: one begin frame with the stream manifest, nothing else.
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

    /// Towards a peer WITHOUT the capability, the folder wire format stays the
    /// historical one: a flat manifest whose folder items are single zip
    /// payloads, then 1 MiB chunk frames, then end — framing bytes included.
    /// The zip itself is produced by the in-process writer; the test proves
    /// with `/usr/bin/ditto -x` that an old receiver extracts the same bytes
    /// it always extracted.
    func testLegacyFolderTransferWireFormatUnchanged() throws {
        try withClipboardInbox { _ in
            let (a, b) = try makeSocketPair()
            defer { a.close(); b.close() }
            let sender = ClipboardSync(transport: a, enabled: false)   // no capability announce

            let (_, folder, files) = try makeSampleTree()
            defer { try? FileManager.default.removeItem(atPath: folder.path) }

            sender.sendFiles([folder])

            // begin: phase byte, transferID, JSON length prefix — the exact
            // historical frame shape.
            let begin = try XCTUnwrap(readFrame(b), "legacy begin frame missing")
            XCTAssertEqual(begin.0.type, .fileTransfer)
            XCTAssertEqual(begin.1[begin.1.startIndex], FilePhase.begin.rawValue)
            XCTAssertEqual(begin.1.readUInt32BE(begin.1.startIndex + 1), 1)
            let jsonLength = Int(begin.1.readUInt32BE(begin.1.startIndex + 5))
            XCTAssertEqual(begin.1.count, 9 + jsonLength)
            let manifest = try XCTUnwrap(FileManifest.decode(
                begin.1.subdata(in: (begin.1.startIndex + 9)..<(begin.1.startIndex + 9 + jsonLength))))
            XCTAssertEqual(manifest.items.count, 1)
            XCTAssertEqual(manifest.items[0].name, folder.lastPathComponent)
            XCTAssertEqual(manifest.items[0].isDirectory, true)

            // chunks: 1 MiB of the zip per frame, index 0, historical framing.
            var zipBytes = Data()
            var ended = false
            var guardCounter = 0
            while !ended {
                guardCounter += 1
                XCTAssertLessThan(guardCounter, 100_000, "runaway chunk stream")
                let frame = try XCTUnwrap(readFrame(b), "legacy chunk stream ended early")
                XCTAssertEqual(frame.0.type, .fileTransfer)
                XCTAssertEqual(frame.1.readUInt32BE(frame.1.startIndex + 1), 1)
                switch frame.1[frame.1.startIndex] {
                case FilePhase.chunk.rawValue:
                    XCTAssertEqual(frame.1.readUInt16BE(frame.1.startIndex + 5), 0, "single item = index 0")
                    zipBytes.append(frame.1.subdata(in: (frame.1.startIndex + 7)..<(frame.1.endIndex)))
                case FilePhase.end.rawValue:
                    ended = true
                default:
                    XCTFail("unexpected file phase \(frame.1[frame.1.startIndex])")
                    ended = true
                }
            }
            // Manifest numbers must describe exactly the bytes that crossed.
            XCTAssertEqual(Int64(zipBytes.count), manifest.items[0].size)
            XCTAssertEqual(ClipboardSync.hash(zipBytes), manifest.items[0].sha256)
            XCTAssertNil(readFrame(b, timeoutSeconds: 1), "legacy path must not send extra frames")

            // The archive the old peer receives must extract with ditto and
            // restore the tree byte-for-byte.
            let base = FileManager.default.temporaryDirectory
                .appendingPathComponent("boltkvm-legacy-zip-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: base) }
            let zipFile = base.appendingPathComponent("received.zip")
            try zipBytes.write(to: zipFile)
            let extracted = base.appendingPathComponent("extracted", isDirectory: true)
            try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
            try runDitto(["-x", "-k", zipFile.path, extracted.path])
            for (relative, expected) in files {
                let restored = try Data(contentsOf: extracted.appendingPathComponent(relative))
                XCTAssertEqual(restored, expected, "ditto -x restored \(relative) must match")
            }
        }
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

    /// The lead-mandated pin for the compatibility contract: a v0.18.0 decoder
    /// treats type 18 as unknown, skips the length-prefixed payload, and the
    /// next real frame decodes in sync. T7/T9 relied on the same property for
    /// cursor/tileFrame; this is where it is finally pinned explicitly.
    func testCapabilityFrameIsSkippedByOldDecoderWithoutDesync() throws {
        // The stream an old peer would receive: capability announce, then a
        // perfectly ordinary legacy clipboard chunk, then a fileTransfer end.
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

        // v0.18.0 decoder: knows types up to 17; 18 decodes to .unknown and is
        // skipped whole (that is PacketHeader.decode's documented contract).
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

    /// SessionPump must not drop the announce when it beats the handler
    /// wiring (server announces at session start; the GUI client creates its
    /// clipboard sync halfway through onAuthOk) — buffered, delivered on set.
    func testSessionPumpBuffersCapabilityBeforeHandler() throws {
        let (a, b) = try makeSocketPair()
        defer { a.close(); b.close() }
        try a.send(packet(type: .capability, payload: Data([1, 1])))

        let pump = SessionPump(transport: b, decoder: VideoDecoder())
        let runner = Thread {
            _ = try? pump.run(deadline: DispatchTime.now() + 3)
        }
        runner.start()
        // The frame is already queued (or being read); the handler arrives late.
        Thread.sleep(forTimeInterval: 0.3)
        let delivered = expectation(description: "buffered capability delivered")
        let box = PayloadBox()
        pump.onCapability = { payload in
            box.value = payload
            delivered.fulfill()
        }
        wait(for: [delivered], timeout: 5)
        XCTAssertEqual(box.value, Data([1, 1]))
    }

    private final class PayloadBox: @unchecked Sendable {
        var value: Data?
    }

    // MARK: - QUIC session clipboard (T11 lighting)

    /// QUIC 会话剪贴板点亮烟测：完整 QUIC + 认证握手后，ClipboardSync 面向
    /// QUICTransport 构造，能力通告走 control 流、剪贴板数据走 bulk 流
    /// （StreamClass 路由在 QUIC 上的一次端到端验证）。macOS 26+ 才有 QUIC。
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

        // 客户端剪贴板面向 QUIC transport 构造并启动：第一条帧是能力通告，
        // 必须落在 control 流上。
        try withClipboardInbox { _ in
            let sync = ClipboardSync(transport: client, enabled: true)
            sync.start()
            defer { sync.stop() }
            let (controlHeader, controlPayload) = try server.recvFrame(from: .control)
            XCTAssertEqual(controlHeader.type, .capability)
            XCTAssertEqual(controlPayload, Data([ClipboardSync.capabilityVersion,
                                                 ClipboardSync.capabilityFlagPromise]))

            // 一帧 legacy 剪贴板数据必须走 bulk 流（StreamClass 路由）。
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

    // MARK: - helpers

    private func runDitto(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = args
        let stderr = Pipe()
        p.standardError = stderr
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0,
                       "ditto \(args.joined(separator: " ")) failed: \(String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))")
    }

    private func le16bytes(_ v: UInt16) -> Data {
        var b = v.littleEndian
        return withUnsafeBytes(of: &b) { Data($0) }
    }

    private func le32bytes(_ v: UInt32) -> Data {
        var b = v.littleEndian
        return withUnsafeBytes(of: &b) { Data($0) }
    }
}

final class ClipboardLegacyReceiverTests: XCTestCase {
    func testIncomingFileQuotaStopsAtDeclaredSize() throws {
        let savedDir = ProcessInfo.processInfo.environment["BOLTKVM_CLIPBOARD_DIR"]
        let inbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("boltkvm-inbox-\(UUID().uuidString)", isDirectory: true)
        setenv("BOLTKVM_CLIPBOARD_DIR", inbox.path, 1)
        defer {
            if let savedDir { setenv("BOLTKVM_CLIPBOARD_DIR", savedDir, 1) }
            else { unsetenv("BOLTKVM_CLIPBOARD_DIR") }
            try? FileManager.default.removeItem(at: inbox)
        }

        let manifest = FileManifest(items: [
            .init(name: "small.bin", isDirectory: false, size: 8, sha256: String(repeating: "a", count: 64)),
        ])
        let incoming = IncomingFiles(id: 7, manifest: manifest)
        defer { incoming.abort() }
        incoming.begin()
        XCTAssertFalse(incoming.didFail)

        incoming.append(index: 0, data: Data(repeating: 1, count: 6))
        XCTAssertFalse(incoming.didFail, "chunks within the declared size must be accepted")

        incoming.append(index: 0, data: Data(repeating: 2, count: 4)) // 10 > 8
        XCTAssertTrue(incoming.didFail, "an overflowing chunk must fail the transfer")
        XCTAssertNil(incoming.finish())
    }

    func testIncomingFileQuotaAcceptsExactSize() throws {
        let savedDir = ProcessInfo.processInfo.environment["BOLTKVM_CLIPBOARD_DIR"]
        let inbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("boltkvm-inbox-\(UUID().uuidString)", isDirectory: true)
        setenv("BOLTKVM_CLIPBOARD_DIR", inbox.path, 1)
        defer {
            if let savedDir { setenv("BOLTKVM_CLIPBOARD_DIR", savedDir, 1) }
            else { unsetenv("BOLTKVM_CLIPBOARD_DIR") }
            try? FileManager.default.removeItem(at: inbox)
        }

        let payload = Data("exactly8".utf8)
        let manifest = FileManifest(items: [
            .init(name: "exact.bin", isDirectory: false, size: Int64(payload.count),
                  sha256: ClipboardSync.hash(payload)),
        ])
        let incoming = IncomingFiles(id: 9, manifest: manifest)
        defer { incoming.abort() }
        incoming.begin()
        incoming.append(index: 0, data: payload.prefix(3))
        incoming.append(index: 0, data: payload.suffix(5))
        XCTAssertFalse(incoming.didFail)
        let urls = incoming.finish()
        XCTAssertEqual(urls?.count, 1)
        if let path = urls?.first?.path { try? FileManager.default.removeItem(atPath: path) }
    }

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
}
