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
/// custom deallocator returns the buffer to the pool — or handed back via
/// `Rental.release()` on error paths where no Data was ever created.
/// Ownership is therefore unique per frame — a consumer (VideoToolbox via
/// `FrameBytes`, the tile renderer, anything else) may hold the Data as long
/// as it likes; the buffer just comes back late and the pool allocates
/// meanwhile. No consumer audit is required for correctness, only for pool
/// sizing.
final class FrameBufferPool: @unchecked Sendable {
    static let shared = FrameBufferPool()

    /// One checked-out buffer. `makeData`/`release` transfer ownership
    /// exactly once; touching the rental afterwards is a programming error.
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

        /// Explicit error-path counterpart of `makeData`: hands the buffer
        /// straight back without ever wrapping it in a Data, for the case
        /// where decryption failed before any consumer saw the rental. Like
        /// `makeData` it consumes the rental exactly once — the caller must
        /// not touch the Rental (or the pointer) again afterwards.
        func release() {
            onReturn(pointer, capacity)
        }
    }

    private let lock = NSLock()
    private var idle: [(pointer: UnsafeMutableRawPointer, capacity: Int)] = []
    /// The decode pipeline holds at most a handful of frames in flight;
    /// 8 covers that depth with headroom. Exhaustion only costs a fresh
    /// allocation — correct, merely not pooled.
    private let maxIdle = 8

    /// Fresh allocations round up to this step so jittering frame sizes
    /// (5.1 → 5.2 MiB ProRes) land in the same slot instead of missing the
    /// pool and faulting in a fresh multi-MB allocation. 512 KiB bounds the
    /// rounding overhead (~10% on a 5 MiB frame) while absorbing encoder
    /// size wobble.
    private static let allocationStep = 512 * 1024

    deinit {
        lock.lock()
        let toFree = idle
        idle.removeAll()
        lock.unlock()
        for buf in toFree {
            buf.pointer.deallocate()
        }
    }

    /// Hands out a buffer of at least `minimumCapacity` bytes, reusing an
    /// idle one when possible and allocating otherwise.
    func rent(minimumCapacity: Int) -> Rental {
        lock.lock()
        // Best fit: the smallest idle slot that satisfies the request. A
        // first-fit scan would let small control-plane-sized frames steal
        // the 5 MiB slots video needs back a moment later.
        if let idx = idle.indices.filter({ idle[$0].capacity >= minimumCapacity })
            .min(by: { idle[$0].capacity < idle[$1].capacity }) {
            let buf = idle.remove(at: idx)
            lock.unlock()
            return rental(buf.pointer, buf.capacity)
        }
        lock.unlock()
        let stepped = Self.alignedCapacity(minimumCapacity)
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: stepped, alignment: 16)
        return rental(ptr, stepped)
    }

    private func rental(_ pointer: UnsafeMutableRawPointer, _ capacity: Int) -> Rental {
        Rental(pointer: pointer, capacity: capacity) { [weak self] ptr, cap in
            // The pool itself may already be gone (instance pools in tests,
            // a future teardown path) — the raw pointer must never strand.
            if let self = self { self.deposit(pointer: ptr, capacity: cap) }
            else { ptr.deallocate() }
        }
    }

    private static func alignedCapacity(_ minimum: Int) -> Int {
        let step = allocationStep
        return ((max(minimum, 1) + step - 1) / step) * step
    }

    private func deposit(pointer: UnsafeMutableRawPointer, capacity: Int) {
        lock.lock()
        if idle.count < maxIdle {
            idle.append((pointer, capacity))
            lock.unlock()
            return
        }
        // Pool full: keep the big buffers. A returning 5 MiB video frame is
        // worth more to the next frame than a stale small slot, so evict the
        // smallest slot instead of dropping the incoming buffer. (Freeing
        // outside the lock keeps the critical section tight.)
        if let smallest = idle.indices.min(by: { idle[$0].capacity < idle[$1].capacity }),
           capacity > idle[smallest].capacity {
            let evicted = idle[smallest]
            idle[smallest] = (pointer, capacity)
            lock.unlock()
            evicted.pointer.deallocate()
        } else {
            lock.unlock()
            pointer.deallocate()
        }
    }
}
