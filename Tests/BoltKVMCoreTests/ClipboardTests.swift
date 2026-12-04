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

    /// The receiver must refuse a peer-supplied archive that contains symlink
    /// entries *before* running `ditto -x`: the post-extraction scan runs after
    /// the writes have already happened. ditto archives symlinks (that is how
    /// they reach the zip), so the production zip path doubles as the fixture.
    func testZipSymlinkEntriesAreDetectedBeforeExtraction() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("boltkvm-ziptest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let cleanDir = base.appendingPathComponent("clean", isDirectory: true)
        try FileManager.default.createDirectory(at: cleanDir, withIntermediateDirectories: true)
        try Data("plain".utf8).write(to: cleanDir.appendingPathComponent("a.txt"))
        let cleanZip = base.appendingPathComponent("clean.zip")
        XCTAssertTrue(ClipboardSync.zipDirectory(cleanDir, to: cleanZip))
        XCTAssertFalse(ClipboardSync.zipContainsSymlinkEntry(cleanZip))

        let linkDir = base.appendingPathComponent("links", isDirectory: true)
        try FileManager.default.createDirectory(at: linkDir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: linkDir.appendingPathComponent("a.txt"))
        try FileManager.default.createSymbolicLink(at: linkDir.appendingPathComponent("l"),
                                                   withDestinationURL: URL(fileURLWithPath: "/etc"))
        let linkZip = base.appendingPathComponent("links.zip")
        XCTAssertTrue(ClipboardSync.zipDirectory(linkDir, to: linkZip))
        XCTAssertTrue(ClipboardSync.zipContainsSymlinkEntry(linkZip))

        // Undecodable input must fail closed: refuse, do not extract.
        let garbage = base.appendingPathComponent("garbage.zip")
        try Data("definitely not a zip".utf8).write(to: garbage)
        XCTAssertTrue(ClipboardSync.zipContainsSymlinkEntry(garbage))
    }

    /// A chunk that would push an item past its manifest-declared size must be
    /// rejected immediately (the transfer aborts) instead of being written to
    /// disk and only caught by the end-of-transfer size comparison.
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
        // finish() moves the staged file into the inbox and returns its URL.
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
