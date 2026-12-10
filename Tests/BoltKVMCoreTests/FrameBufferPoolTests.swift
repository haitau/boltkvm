import XCTest
@testable import BoltKVMCore

/// The pool's safety model: every rental is wrapped in exactly one owning
/// Data, and that Data's deallocator is the only route back to the pool. The
/// decrypt-error path in `TCPConnection.recvFrame` relies on a zero-length
/// wrap doing exactly that when `openChunked` throws — these tests pin the
/// ownership semantics without a socket.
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
}
