import CSpscRing
import Foundation

/// Swift view over the C SPSC ring buffer. Pointer-based write/read perform no
/// allocation and take no locks, so they are safe for the render callback when
/// used with one producer and one consumer. Array helpers allocate and are for
/// tests and non-real-time callers only.
public final class PCMRingBuffer: @unchecked Sendable {
    private let handle: OpaquePointer
    public let capacityFrames: Int
    public let channels: Int

    public init?(capacityFrames: Int, channels: Int) {
        guard capacityFrames > 0, channels > 0,
              let handle = DRPCMRingBufferCreate(capacityFrames, channels)
        else {
            return nil
        }
        self.handle = handle
        self.capacityFrames = capacityFrames
        self.channels = channels
    }

    deinit {
        DRPCMRingBufferDestroy(handle)
    }

    public var availableRead: Int {
        Int(DRPCMRingBufferAvailableRead(handle))
    }

    public var availableWrite: Int {
        Int(DRPCMRingBufferAvailableWrite(handle))
    }

    @discardableResult
    public func write(_ frames: UnsafePointer<Float>, frameCount: Int) -> Int {
        Int(DRPCMRingBufferWrite(handle, frames, frameCount))
    }

    @discardableResult
    public func read(into frames: UnsafeMutablePointer<Float>, frameCount: Int) -> Int {
        Int(DRPCMRingBufferRead(handle, frames, frameCount))
    }

    @discardableResult
    public func write(_ samples: [Float]) -> Int {
        let frameCount = samples.count / channels
        guard frameCount > 0 else { return 0 }
        return samples.withUnsafeBufferPointer { buffer in
            write(buffer.baseAddress!, frameCount: frameCount)
        }
    }

    public func read(maxFrames: Int) -> [Float] {
        guard maxFrames > 0 else { return [] }
        var output = [Float](repeating: 0, count: maxFrames * channels)
        let framesRead = output.withUnsafeMutableBufferPointer { buffer in
            read(into: buffer.baseAddress!, frameCount: maxFrames)
        }
        output.removeLast(output.count - framesRead * channels)
        return output
    }
}
