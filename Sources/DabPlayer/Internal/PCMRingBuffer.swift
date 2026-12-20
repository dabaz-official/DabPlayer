import CDabPlayerRing
import Foundation

/// Swift owner for the C stereo planar SPSC PCM ring.
///
/// Pointer-based write/read perform no allocation and take no locks. One
/// producer (decoder) calls `write`, one consumer (render callback) calls
/// `read`. The ring object itself must be retained for the lifetime of the
/// render callback.
final class PCMRingBuffer: @unchecked Sendable {
    let handle: OpaquePointer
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

    func markSourceEnded() {
        DRPCMRingBufferMarkSourceEnded(handle)
    }

    var sourceEnded: Bool {
        DRPCMRingBufferSourceEnded(handle) != 0
    }

    var timelineBaseTime: Double {
        get { DRPCMRingBufferTimelineBaseTime(handle) }
        set { DRPCMRingBufferSetTimelineBaseTime(handle, newValue) }
    }

    var timelineDuration: Double {
        get { DRPCMRingBufferTimelineDuration(handle) }
        set { DRPCMRingBufferSetTimelineDuration(handle, newValue) }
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

/// Swift owner for the C current/next ring router used by the render callback.
final class PCMRingRouter: @unchecked Sendable {
    private let handle: OpaquePointer

    init?() {
        guard let handle = DRRingRouterCreate() else { return nil }
        self.handle = handle
    }

    deinit {
        DRRingRouterDestroy(handle)
    }

    func setCurrent(_ ring: PCMRingBuffer?) {
        DRRingRouterSetCurrent(handle, ring?.handle)
    }

    func setNext(_ ring: PCMRingBuffer?) {
        DRRingRouterSetNext(handle, ring?.handle)
    }

    var currentHandle: OpaquePointer? {
        DRRingRouterGetCurrent(handle)
    }

    var switchCount: UInt64 {
        DRRingRouterSwitchCount(handle)
    }

    var framesRead: UInt64 {
        DRRingRouterCurrentFramesRead(handle)
    }

    var framesWritten: UInt64 {
        DRRingRouterCurrentFramesWritten(handle)
    }

    var currentTimelineBaseTime: Double {
        guard let current = DRRingRouterGetCurrent(handle) else { return 0 }
        return DRPCMRingBufferTimelineBaseTime(current)
    }

    var currentTimelineDuration: Double {
        guard let current = DRRingRouterGetCurrent(handle) else { return 0 }
        return DRPCMRingBufferTimelineDuration(current)
    }

    var lastRenderUnderrun: Bool {
        DRRingRouterLastRenderUnderrun(handle) != 0
    }

    func setLastRenderUnderrun(_ didUnderrun: Bool) {
        DRRingRouterSetLastRenderUnderrun(handle, didUnderrun ? 1 : 0)
    }

    func promoteNextIfReady() -> Bool {
        DRRingRouterPromoteNextIfReady(handle) != 0
    }

    @discardableResult
    func read(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Int {
        Int(DRRingRouterReadStereo(handle, left, right, frameCount))
    }
}
