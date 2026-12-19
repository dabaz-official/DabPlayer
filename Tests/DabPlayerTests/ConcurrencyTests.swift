import XCTest
@testable import DabPlayer

private final class ConcurrentErrorBox: @unchecked Sendable {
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

@MainActor
final class ConcurrencyTests: XCTestCase {
    func testRouterConcurrentProducerConsumerHandoff() throws {
        let totalA = 12_000
        let totalB = 12_000
        let totalFrames = totalA + totalB
        let ringA = try XCTUnwrap(PCMRingBuffer(capacityFrames: 256))
        let ringB = try XCTUnwrap(PCMRingBuffer(capacityFrames: 256))
        let router = try XCTUnwrap(PCMRingRouter())
        router.setCurrent(ringA)

        let errors = ConcurrentErrorBox()
        let producerADone = expectation(description: "producer A")
        let producerBDone = expectation(description: "producer B")
        let consumerDone = expectation(description: "consumer")
        let ownerDone = expectation(description: "owner")

        DispatchQueue.global(qos: .userInitiated).async {
            writeSequence(
                ring: ringA,
                startFrame: 0,
                frameCount: totalA
            )
            producerADone.fulfill()
        }

        DispatchQueue.global(qos: .userInitiated).async {
            writeSequence(
                ring: ringB,
                startFrame: totalA,
                frameCount: totalB
            )
            producerBDone.fulfill()
        }

        DispatchQueue.global(qos: .userInitiated).async {
            usleep(100)
            router.setNext(ringB)
            for _ in 0..<2_000 {
                _ = router.currentHandle
                _ = router.framesRead
                _ = router.framesWritten
                _ = router.switchCount
                router.setLastRenderUnderrun(false)
                _ = router.lastRenderUnderrun
            }
            ownerDone.fulfill()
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
                        router.read(
                            left: lb.baseAddress!,
                            right: rb.baseAddress!,
                            frameCount: requested
                        )
                    }
                }
                if didRead == 0 {
                    usleep(20)
                    continue
                }
                for offset in 0..<didRead {
                    let frame = received + offset
                    if left[offset] != Float(frame) || right[offset] != -Float(frame) {
                        errors.append(
                            "frame \(frame): got (\(left[offset]), \(right[offset]))"
                        )
                        consumerDone.fulfill()
                        return
                    }
                }
                received += didRead
                chunkSize = (chunkSize * 53 + 7) % 193 + 1
            }
            consumerDone.fulfill()
        }

        wait(
            for: [producerADone, producerBDone, ownerDone, consumerDone],
            timeout: 20
        )
        XCTAssertEqual(errors.first, nil)
    }

    func testFacadeGaplessProducerRenderConcurrency() async throws {
        let expectedA = try decodeReferenceFixture("pair_a_lame.mp3")
        let expectedB = try decodeReferenceFixture("pair_b_lame.mp3")
        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 1.0,
                outputSampleRate: 44_100,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            ),
            mode: .manualRendering
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let entryA = AudioEntry(id: "a", source: .file(url: TestFixtures.url("pair_a_lame.mp3")))
        let entryB = AudioEntry(id: "b", source: .file(url: TestFixtures.url("pair_b_lame.mp3")))
        player.setQueue([entryA, entryB], startingAt: 0)

        let playingA = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "a" }
            return false
        }
        XCTAssertTrue(playingA)
        let preloaded = await waitUntil(timeout: 5.0) {
            player.hasReadyPreloadedNext
        }
        XCTAssertTrue(preloaded)

        let expectedLeft = expectedA.left + expectedB.left
        let expectedRight = expectedA.right + expectedB.right
        var renderedLeft: [Float] = []
        var renderedRight: [Float] = []
        while renderedLeft.count < expectedLeft.count {
            let remaining = expectedLeft.count - renderedLeft.count
            let chunk = try engine.renderOffline(maxFrames: min(4_096, remaining))
            renderedLeft.append(contentsOf: chunk.left)
            renderedRight.append(contentsOf: chunk.right)
        }
        XCTAssertEqual(renderedLeft, expectedLeft)
        XCTAssertEqual(renderedRight, expectedRight)

        let stopped = await waitUntil(timeout: 5.0) {
            player.state == .stopped
        }
        XCTAssertTrue(stopped)
        XCTAssertEqual(recorder.entryChangeIDs, ["a", "b", nil])
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
    }
}

private func writeSequence(
    ring: PCMRingBuffer,
    startFrame: Int,
    frameCount: Int
) {
    var written = 0
    var chunkSize = 1
    while written < frameCount {
        let count = min(chunkSize, frameCount - written)
        var left = [Float](repeating: 0, count: count)
        var right = [Float](repeating: 0, count: count)
        for index in 0..<count {
            let frame = startFrame + written + index
            left[index] = Float(frame)
            right[index] = -Float(frame)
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
    ring.markSourceEnded()
}
