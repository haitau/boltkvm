import Foundation

/// A small pool of large receive buffers for chunked-AEAD video frames (T12).
///
/// Why this exists: a 6016×3384 ProRes 422 frame decrypts to ~3–6 MB of
/// plaintext at 60 fps. Handing each frame a freshly allocated Data means
/// faulting in ~5 MB of new pages per frame; under memory pressure that
/// first-touch cost dwarfs the actual AEAD work (the "sent freeze" stall
/// sampled on 2026-12-10: 98.7% of the pump thread inside
/// `Data.append → memmove` while RSS sat at 2.4–3.8 GB with 14 GB of swap).
/// Renting from a bounded pool keeps the same pages warm across frames.
///
/// Safety model: every rental is wrapped in a `Data(bytesNoCopy:)` whose
/// custom deallocator returns the buffer to the pool. Ownership is therefore
/// unique per frame — a consumer (VideoToolbox via `FrameBytes`, the tile
/// renderer, anything else) may hold the Data as long as it likes; the buffer
/// just comes back late and the pool allocates meanwhile. No consumer audit
/// is required for correctness, only for pool sizing.
final class FrameBufferPool: @unchecked Sendable {
    static let shared = FrameBufferPool()

    /// One checked-out buffer. `makeData` transfers ownership exactly once;
    /// touching the rental afterwards is a programming error.
    struct Rental {
        let pointer: UnsafeMutableRawPointer
        let capacity: Int
        let onReturn: (UnsafeMutableRawPointer, Int) -> Void

        var writable: UnsafeMutableRawBufferPointer {
            UnsafeMutableRawBufferPointer(start: pointer, count: capacity)
        }

        /// Wraps the rental as an owning `Data` of `length` bytes. The custom
        /// deallocator fires exactly once — when the last Data owner lets go —
        /// and returns the buffer to the pool (or frees it when the pool is
        /// full), so retention by downstream consumers is safe.
        func makeData(length: Int) -> Data {
            precondition(length <= capacity)
            let onReturn = self.onReturn
            let capacity = self.capacity
            return Data(bytesNoCopy: pointer, count: length,
                        deallocator: .custom { ptr, _ in onReturn(ptr, capacity) })
        }
    }

    private let lock = NSLock()
    private var idle: [(pointer: UnsafeMutableRawPointer, capacity: Int)] = []
    /// The decode pipeline holds at most a handful of frames in flight;
    /// 8 covers that depth with headroom. Exhaustion only costs a fresh
    /// allocation — correct, merely not pooled.
    private let maxIdle = 8

    /// Hands out a buffer of at least `minimumCapacity` bytes, reusing an
    /// idle one when possible and allocating otherwise.
    func rent(minimumCapacity: Int) -> Rental {
        lock.lock()
        if let idx = idle.firstIndex(where: { $0.capacity >= minimumCapacity }) {
            let buf = idle.remove(at: idx)
            lock.unlock()
            return Rental(pointer: buf.pointer, capacity: buf.capacity) { [weak self] ptr, cap in
                self?.deposit(pointer: ptr, capacity: cap)
            }
        }
        lock.unlock()
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: minimumCapacity, alignment: 16)
        return Rental(pointer: ptr, capacity: minimumCapacity) { [weak self] p, cap in
            self?.deposit(pointer: p, capacity: cap)
        }
    }

    private func deposit(pointer: UnsafeMutableRawPointer, capacity: Int) {
        lock.lock()
        if idle.count < maxIdle {
            idle.append((pointer, capacity))
            lock.unlock()
        } else {
            lock.unlock()
            pointer.deallocate()
        }
    }
}
