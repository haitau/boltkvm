import XCTest
import CryptoKit
@testable import BoltKVMCore

/// The pool's safety model: every rental is wrapped in exactly one owning
/// Data (or explicitly `release()`d on error paths), and that handover is the
/// only route back to the pool. The decrypt-error path in
/// `TCPConnection.recvFrame` relies on `Rental.release()` doing exactly that
/// when `openChunked` throws. Sizing policy (step alignment, best fit,
/// big-buffer-preserving eviction) is pinned by capacity bookkeeping rather
/// than raw pointers, so a regression cannot hide behind the allocator
/// handing back the same address it just freed.
final class FrameBufferPoolTests: XCTestCase {
    /// The error path: wrap with length 0, drop the Data, and the buffer must
    /// come back — the next rent of the same size reuses the same pages
    /// instead of leaking the raw allocation.
    func testZeroLengthWrapReturnsBufferToPool() {
        let pool = FrameBufferPool()
        let first = pool.rent(minimumCapacity: 1 << 20)
        let original = first.pointer
        autoreleasepool { _ = first.makeData(length: 0) }
        let second = pool.rent(minimumCapacity: 1 << 20)
        XCTAssertEqual(second.pointer, original)
    }

    /// A consumer holding the wrapped Data keeps the buffer checked out; the
    /// buffer returns only after the last holder lets go, never earlier.
    func testRetainedDataDelaysReturnUntilRelease() {
        let pool = FrameBufferPool()
        let first = pool.rent(minimumCapacity: 1 << 20)
        let original = first.pointer
        var held: Data? = first.makeData(length: 1024)
        // While the consumer holds it, the pool cannot hand the pages out…
        let interim = pool.rent(minimumCapacity: 64)
        XCTAssertNotEqual(interim.pointer, original)
        autoreleasepool { _ = interim.makeData(length: 0) }
        // …and releasing the Data is what deposits it back.
        held = nil
        autoreleasepool {}
        let again = pool.rent(minimumCapacity: 1 << 20)
        XCTAssertEqual(again.pointer, original)
    }

    /// The explicit error-path entry must return the buffer without any Data
    /// involved — the next rent reuses the same slot.
    func testReleaseReturnsBufferToPool() {
        let pool = FrameBufferPool()
        let first = pool.rent(minimumCapacity: 1 << 20)
        let original = first.pointer
        first.release()
        let second = pool.rent(minimumCapacity: 1 << 20)
        XCTAssertEqual(second.pointer, original)
    }

    /// Sizing policy: fresh allocations round up to the 512 KiB step, so
    /// jittering frame sizes share one slot. 5.1 and 5.2 MiB both land in the
    /// 5.5 MiB bucket (a request sitting exactly on a step boundary, like
    /// 5.0 MiB, aligns to itself and still reuses its own slot on the next
    /// identical request).
    func testJitteredSizesShareAlignedSlot() {
        let pool = FrameBufferPool()
        let first = pool.rent(minimumCapacity: 5_347_738)   // 5.1 MiB
        let original = first.pointer
        XCTAssertEqual(first.capacity, 11 * 512 * 1024)     // aligned to 5.5 MiB
        first.release()
        let second = pool.rent(minimumCapacity: 5_452_595)  // 5.2 MiB, same bucket
        XCTAssertEqual(second.pointer, original)
        XCTAssertEqual(second.capacity, first.capacity)
    }

    /// Sizing policy: when the pool is full, a returning large buffer evicts
    /// the smallest idle slot instead of being freed itself. Fill all 8 idle
    /// slots with small buffers, return a 5 MiB one, and the multi-megabyte
    /// capacity must still be servable from the pool afterwards.
    func testPoolFullEvictionKeepsLargerBuffers() {
        let pool = FrameBufferPool()
        let small = 300 * 1024
        let alignedSmall = 512 * 1024
        // Check out eight small buffers at once, then return them all: the
        // pool must actually reach maxIdle idle slots. (Rent-and-release in
        // a loop would reuse one slot and never fill the pool.)
        let smalls = (0..<8).map { _ in pool.rent(minimumCapacity: small) }
        smalls.forEach { XCTAssertEqual($0.capacity, alignedSmall) }
        smalls.forEach { $0.release() }
        // Rent and return a 5 MiB buffer: the pool is full, so this must
        // evict one small slot and keep the big one.
        let big = pool.rent(minimumCapacity: 5 * 1024 * 1024)
        let bigPointer = big.pointer
        XCTAssertEqual(big.capacity, 5 * 1024 * 1024)
        big.release()
        // The big buffer is servable again — same slot, not a fresh alloc.
        let again = pool.rent(minimumCapacity: 5 * 1024 * 1024)
        XCTAssertEqual(again.pointer, bigPointer)
        again.release()
        // Now drain the pool with small requests: best fit exhausts the
        // seven small slots first and only then serves the 5 MiB one (one
        // small slot was evicted by the first big return; the second big
        // return fit again and was a plain append).
        var capacities: [Int] = []
        for _ in 0..<8 { capacities.append(pool.rent(minimumCapacity: small).capacity) }
        XCTAssertEqual(capacities.filter { $0 == alignedSmall }.count, 7)
        XCTAssertEqual(capacities.filter { $0 == 5 * 1024 * 1024 }.count, 1)
        XCTAssertEqual(capacities.last, 5 * 1024 * 1024)
    }

    /// The recvFrame decrypt-error path over a real socketpair: a corrupted
    /// chunked frame must throw AND hand the multi-megabyte rental back to
    /// the injected pool — observable because the next tiny rent is served
    /// the big slot (best fit), not a fresh 512 KiB allocation.
    func testRecvFrameChunkedDecryptFailureReturnsRental() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let serverConn = TCPConnection(fd: fds[0])
        let clientConn = TCPConnection(fd: fds[1])
        defer { serverConn.close(); clientConn.close() }

        let key = SymmetricKey(size: .bits256)
        let enc = SessionCipher(key: key, algorithm: .aesGCM, chunkedAEAD: true)
        let dec = SessionCipher(key: key, algorithm: .aesGCM, chunkedAEAD: true)
        clientConn.setSessionCiphers(send: nil, recv: dec)

        let pool = FrameBufferPool()
        clientConn.bufferPool = pool

        let payload = Data(repeating: 0xAB, count: 4 * 1024 * 1024 + 12_345)
        let plainHeader = PacketHeader(type: .frame, flags: 0, ptsMicros: 0,
                                       payloadLength: UInt32(payload.count)).encode()
        let sealed = enc.sealChunked(header: plainHeader, body: payload)
        var wire = Data()
        for part in sealed.parts { wire.append(part) }
        // Corrupt ciphertext inside the first chunk: chunk-zero
        // authentication must fail and recvFrame must throw.
        wire[wire.startIndex + 100_000] ^= 0xFF
        var frame = sealed.header
        frame.append(wire)

        // The 4 MiB frame cannot fit the socket buffer: write concurrently
        // with the read or both sides would deadlock.
        let sent = expectation(description: "corrupt frame written")
        DispatchQueue.global().async {
            try? serverConn.send(frame)
            sent.fulfill()
        }
        XCTAssertThrowsError(try clientConn.recvFrame())
        wait(for: [sent], timeout: 5)

        let recycled = pool.rent(minimumCapacity: 4096)
        XCTAssertGreaterThanOrEqual(recycled.capacity, payload.count)
    }
}
