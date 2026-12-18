import XCTest
@testable import DabPlayerSpike

final class PCMRingBufferTests: XCTestCase {
    func testInvalidCapacityIsRejected() {
        XCTAssertNil(PCMRingBuffer(capacityFrames: 0, channels: 2))
        XCTAssertNil(PCMRingBuffer(capacityFrames: 3, channels: 2))
        XCTAssertNil(PCMRingBuffer(capacityFrames: 4, channels: 0))
    }

    func testWrapAroundPreservesInterleavedSamples() throws {
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 8, channels: 2))

        // Fill the ring (frames 0..<8).
        XCTAssertEqual(ring.write(makeSamples(startingAt: 0, frames: 8)), 8)
        XCTAssertEqual(ring.availableWrite, 0)
        XCTAssertEqual(ring.write(makeSamples(startingAt: 8, frames: 4)), 0)

        // Read 3 frames, freeing 3 slots, then write frames 8..<11 across the wrap.
        XCTAssertEqual(ring.read(maxFrames: 3), makeSamples(startingAt: 0, frames: 3))
        XCTAssertEqual(ring.availableWrite, 3)
        XCTAssertEqual(ring.write(makeSamples(startingAt: 8, frames: 3)), 3)
        XCTAssertEqual(ring.availableRead, 8)
        XCTAssertEqual(ring.availableWrite, 0)

        // Read frames 3..<8, then wrap again with frames 11..<16.
        XCTAssertEqual(ring.read(maxFrames: 5), makeSamples(startingAt: 3, frames: 5))
        XCTAssertEqual(ring.availableRead, 3)
        XCTAssertEqual(ring.read(maxFrames: 0), [])
        XCTAssertEqual(ring.write(makeSamples(startingAt: 11, frames: 5)), 5)
        XCTAssertEqual(ring.availableRead, 8)
        XCTAssertEqual(ring.read(maxFrames: 100), makeSamples(startingAt: 8, frames: 8))
        XCTAssertEqual(ring.availableRead, 0)
        XCTAssertEqual(ring.availableWrite, 8)
    }

    func testConcurrentSingleProducerSingleConsumer() throws {
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 256, channels: 2))
        let totalFrames = 300_000
        let resultBox = ResultBox()

        let producerDone = expectation(description: "producer")
        let consumerDone = expectation(description: "consumer")

        DispatchQueue.global(qos: .userInitiated).async {
            var written = 0
            var chunkSize = 1
            var storage: [Float] = []
            while written < totalFrames {
                let count = min(chunkSize, totalFrames - written)
                storage.removeAll(keepingCapacity: true)
                storage.reserveCapacity(count * 2)
                for frame in written..<(written + count) {
                    storage.append(Float(frame))
                    storage.append(Float(frame) + 0.5)
                }
                let didWrite = storage.withUnsafeBufferPointer { buffer in
                    ring.write(buffer.baseAddress!, frameCount: count)
                }
                written += didWrite
                chunkSize = (chunkSize * 37 + 11) % 251 + 1
                if didWrite == 0 {
                    usleep(20)
                }
            }
            producerDone.fulfill()
        }

        DispatchQueue.global(qos: .userInitiated).async {
            var received = 0
            var chunkSize = 1
            var storage = [Float](repeating: 0, count: 512 * 2)
            while received < totalFrames {
                let requested = min(chunkSize, totalFrames - received)
                let didRead = storage.withUnsafeMutableBufferPointer { buffer in
                    ring.read(into: buffer.baseAddress!, frameCount: requested)
                }
                if didRead == 0 {
                    usleep(20)
                } else {
                    for offset in 0..<didRead {
                        let frame = received + offset
                        let left = storage[offset * 2]
                        let right = storage[offset * 2 + 1]
                        if left != Float(frame) || right != Float(frame) + 0.5 {
                            resultBox.appendError(
                                "frame \(frame): got (\(left), \(right))"
                            )
                            return
                        }
                    }
                    received += didRead
                }
                chunkSize = (chunkSize * 53 + 7) % 193 + 1
            }
            consumerDone.fulfill()
        }

        wait(for: [producerDone, consumerDone], timeout: 20)
        XCTAssertEqual(resultBox.errors.first, nil)
    }

    private func makeSamples(startingAt start: Int, frames: Int) -> [Float] {
        var samples: [Float] = []
        samples.reserveCapacity(frames * 2)
        for frame in start..<(start + frames) {
            samples.append(Float(frame) + 0.25)
            samples.append(Float(frame) + 0.75)
        }
        return samples
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func appendError(_ message: String) {
        lock.lock()
        storage.append(message)
        lock.unlock()
    }

    var errors: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
