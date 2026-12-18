import CDabPlayerRing
import Foundation

/// Swift owner for the C stereo planar SPSC PCM ring.
///
/// Pointer-based write/read perform no allocation and take no locks. One
/// producer (decoder) calls `write`, one consumer (render callback) calls
/// `read`. The ring object itself must be retained for the lifetime of the
/// render callback.
final class PCMRingBuffer: @unchecked Sendable {
    private let handle: OpaquePointer
    let capacityFrames: Int

    init?(capacityFrames: Int) {
        guard capacityFrames > 0,
              let handle = DRPCMRingBufferCreate(capacityFrames)
        else {
            return nil
        }
        self.handle = handle
        self.capacityFrames = Int(DRPCMRingBufferCapacityFrames(handle))
    }

    deinit {
        DRPCMRingBufferDestroy(handle)
    }

    var availableRead: Int {
        Int(DRPCMRingBufferAvailableRead(handle))
    }

    var availableWrite: Int {
        Int(DRPCMRingBufferAvailableWrite(handle))
    }

    var framesWritten: UInt64 {
        DRPCMRingBufferFramesWritten(handle)
    }

    var framesRead: UInt64 {
        DRPCMRingBufferFramesRead(handle)
    }

    var lastRenderUnderrun: Bool {
        DRPCMRingBufferLastRenderUnderrun(handle) != 0
    }

    func setLastRenderUnderrun(_ didUnderrun: Bool) {
        DRPCMRingBufferSetLastRenderUnderrun(handle, didUnderrun ? 1 : 0)
    }

    @discardableResult
    func write(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: Int) -> Int {
        Int(DRPCMRingBufferWriteStereo(handle, left, right, frameCount))
    }

    @discardableResult
    func read(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Int {
        Int(DRPCMRingBufferReadStereo(handle, left, right, frameCount))
    }
}
