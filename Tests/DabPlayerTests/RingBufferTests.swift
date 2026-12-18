import XCTest
@testable import DabPlayer

final class RingBufferTests: XCTestCase {
    func testInvalidCapacityIsRejected() {
        XCTAssertNil(PCMRingBuffer(capacityFrames: 0))
        XCTAssertNil(PCMRingBuffer(capacityFrames: 3))
    }

    func testStereoPlanarWrapAroundAndCounters() throws {
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 8))
        let left = (0..<8).map { Float($0) }
        let right = left.map { $0 + 0.5 }

        let written = left.withUnsafeBufferPointer { lb in
            right.withUnsafeBufferPointer { rb in
                ring.write(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: 8)
            }
        }
        XCTAssertEqual(written, 8)
        XCTAssertEqual(ring.availableWrite, 0)
        XCTAssertEqual(ring.framesWritten, 8)
        XCTAssertEqual(ring.framesRead, 0)

        var outLeft = [Float](repeating: 0, count: 3)
        var outRight = [Float](repeating: 0, count: 3)
        let read = outLeft.withUnsafeMutableBufferPointer { lb in
            outRight.withUnsafeMutableBufferPointer { rb in
                ring.read(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: 3)
            }
        }
        XCTAssertEqual(read, 3)
        XCTAssertEqual(outLeft, [0, 1, 2])
        XCTAssertEqual(outRight, [0.5, 1.5, 2.5])
        XCTAssertEqual(ring.availableRead, 5)
        XCTAssertEqual(ring.availableWrite, 3)
        XCTAssertEqual(ring.framesRead, 3)

        // Write across the wrap boundary.
        let moreLeft: [Float] = [8, 9, 10]
        let moreRight: [Float] = [8.5, 9.5, 10.5]
        let secondWrite = moreLeft.withUnsafeBufferPointer { lb in
            moreRight.withUnsafeBufferPointer { rb in
                ring.write(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: 3)
            }
        }
        XCTAssertEqual(secondWrite, 3)
        XCTAssertEqual(ring.availableRead, 8)
        XCTAssertEqual(ring.availableWrite, 0)

        var tailLeft = [Float](repeating: 0, count: 8)
        var tailRight = [Float](repeating: 0, count: 8)
        let secondRead = tailLeft.withUnsafeMutableBufferPointer { lb in
            tailRight.withUnsafeMutableBufferPointer { rb in
                ring.read(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: 8)
            }
        }
        XCTAssertEqual(secondRead, 8)
        XCTAssertEqual(tailLeft, [3, 4, 5, 6, 7, 8, 9, 10])
        XCTAssertEqual(tailRight, [3.5, 4.5, 5.5, 6.5, 7.5, 8.5, 9.5, 10.5])
        XCTAssertEqual(ring.framesWritten, 11)
        XCTAssertEqual(ring.framesRead, 11)
        XCTAssertEqual(ring.availableRead, 0)
        XCTAssertEqual(ring.availableWrite, 8)
        XCTAssertFalse(ring.lastRenderUnderrun)
        ring.setLastRenderUnderrun(true)
        XCTAssertTrue(ring.lastRenderUnderrun)
        ring.setLastRenderUnderrun(false)
        XCTAssertFalse(ring.lastRenderUnderrun)
    }

    func testConcurrentSingleProducerSingleConsumerStereo() throws {
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 256))
        let totalFrames = 120_000
        let errors = ErrorBox()

        let producerDone = expectation(description: "producer")
        let consumerDone = expectation(description: "consumer")

        DispatchQueue.global(qos: .userInitiated).async {
            var written = 0
            var chunkSize = 1
            while written < totalFrames {
                let count = min(chunkSize, totalFrames - written)
                var left = [Float](repeating: 0, count: count)
                var right = [Float](repeating: 0, count: count)
                for index in 0..<count {
                    let frame = written + index
                    left[index] = Float(frame)
                    right[index] = Float(frame) + 0.5
                }
                let didWrite = left.withUnsafeBufferPointer { lb in
                    right.withUnsafeBufferPointer { rb in
                        ring.write(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: count)
                    }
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
            var left = [Float](repeating: 0, count: 512)
            var right = [Float](repeating: 0, count: 512)
            while received < totalFrames {
                let requested = min(chunkSize, totalFrames - received)
                let didRead = left.withUnsafeMutableBufferPointer { lb in
                    right.withUnsafeMutableBufferPointer { rb in
                        ring.read(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: requested)
                    }
                }
                if didRead == 0 {
                    usleep(20)
                } else {
                    for offset in 0..<didRead {
                        let frame = received + offset
                        if left[offset] != Float(frame) || right[offset] != Float(frame) + 0.5 {
                            errors.append("frame \(frame): got (\(left[offset]), \(right[offset]))")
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
        XCTAssertEqual(errors.first, nil)
    }
}

private final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ message: String) {
        lock.lock()
        storage.append(message)
        lock.unlock()
    }

    var first: String? {
        lock.lock()
        defer { lock.unlock() }
        return storage.first
    }
}
