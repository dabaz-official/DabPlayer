import XCTest
@testable import DabPlayer

final class AudioEngineTests: XCTestCase {
    func testSourceNodeRendersStereoPCMExactly() throws {
        let sampleRate = 44_100
        let frameCount = 44_100
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 65_536))
        let left = (0..<frameCount).map { index in
            Float(sin(Double(index) * 2.0 * Double.pi * 440.0 / Double(sampleRate)) * 0.4)
        }
        let right = (0..<frameCount).map { index in
            Float(sin(Double(index) * 2.0 * Double.pi * 660.0 / Double(sampleRate)) * 0.4)
        }
        let written = left.withUnsafeBufferPointer { lb in
            right.withUnsafeBufferPointer { rb in
                ring.write(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: frameCount)
            }
        }
        XCTAssertEqual(written, frameCount)

        let engine = try PlaybackEngine(sampleRate: Double(sampleRate), mode: .manualRendering)
        try engine.activate(ring: ring)
        try engine.start()

        var renderedLeft: [Float] = []
        var renderedRight: [Float] = []
        while renderedLeft.count < frameCount {
            let remaining = frameCount - renderedLeft.count
            let chunk = try engine.renderOffline(maxFrames: min(4_096, remaining))
            XCTAssertEqual(chunk.frameCount, min(4_096, remaining))
            renderedLeft.append(contentsOf: chunk.left)
            renderedRight.append(contentsOf: chunk.right)
        }

        var maxLeftDiff: Float = 0
        var maxRightDiff: Float = 0
        for index in 0..<frameCount {
            maxLeftDiff = max(maxLeftDiff, abs(renderedLeft[index] - left[index]))
            maxRightDiff = max(maxRightDiff, abs(renderedRight[index] - right[index]))
        }
        XCTAssertEqual(maxLeftDiff, 0, accuracy: 1e-6)
        XCTAssertEqual(maxRightDiff, 0, accuracy: 1e-6)
        XCTAssertEqual(engine.framesRead, UInt64(frameCount))
        XCTAssertEqual(engine.framesWritten, UInt64(frameCount))
        XCTAssertFalse(engine.lastRenderUnderrun)
    }

    func testUnderrunSilenceAndExactResume() throws {
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 1_024))
        let engine = try PlaybackEngine(sampleRate: 44_100, mode: .manualRendering)
        try engine.activate(ring: ring)
        try engine.start()

        let underrun = try engine.renderOffline(maxFrames: 256)
        XCTAssertEqual(underrun.frameCount, 256)
        XCTAssertTrue(underrun.left.allSatisfy { $0 == 0 })
        XCTAssertTrue(underrun.right.allSatisfy { $0 == 0 })
        XCTAssertTrue(engine.lastRenderUnderrun)
        XCTAssertEqual(engine.framesRead, 0)

        let left = (0..<512).map { Float($0) * 0.001 }
        let right = left.map { $0 + 0.5 }
        _ = left.withUnsafeBufferPointer { lb in
            right.withUnsafeBufferPointer { rb in
                ring.write(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: 512)
            }
        }
        let resumed = try engine.renderOffline(maxFrames: 512)
        XCTAssertEqual(resumed.frameCount, 512)
        XCTAssertEqual(resumed.left, left)
        XCTAssertEqual(resumed.right, right)
        XCTAssertFalse(engine.lastRenderUnderrun)
        XCTAssertEqual(engine.framesRead, 512)
    }

    func testVolumeZeroSilencesOutputAndRateChangeRewiresGraph() throws {
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 1_024))
        let frames = 512
        let left = (0..<frames).map { _ in Float(0.5) }
        let right = (0..<frames).map { _ in Float(-0.5) }
        _ = left.withUnsafeBufferPointer { lb in
            right.withUnsafeBufferPointer { rb in
                ring.write(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: frames)
            }
        }
        let engine = try PlaybackEngine(sampleRate: 44_100, mode: .manualRendering)
        engine.setVolume(0)
        try engine.activate(ring: ring)
        try engine.start()
        let silent = try engine.renderOffline(maxFrames: 512)
        XCTAssertEqual(silent.frameCount, 512)
        XCTAssertTrue(silent.left.allSatisfy { abs($0) < 1e-6 })
        XCTAssertTrue(silent.right.allSatisfy { abs($0) < 1e-6 })
        engine.stop()

        let rateRing = try XCTUnwrap(PCMRingBuffer(capacityFrames: 16_384))
        let rateFrames = 8_192
        let rateLeft = (0..<rateFrames).map { index in
            Float(sin(Double(index) * 2.0 * Double.pi * 440.0 / 44_100.0) * 0.4)
        }
        let rateRight = rateLeft
        _ = rateLeft.withUnsafeBufferPointer { lb in
            rateRight.withUnsafeBufferPointer { rb in
                rateRing.write(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: rateFrames)
            }
        }
        let rateEngine = try PlaybackEngine(sampleRate: 44_100, mode: .manualRendering)
        rateEngine.setRate(2.0)
        try rateEngine.activate(ring: rateRing)
        try rateEngine.start()
        var renderedFrames = 0
        for _ in 0..<4 {
            let chunk = try rateEngine.renderOffline(maxFrames: 1_024)
            renderedFrames += chunk.frameCount
        }
        XCTAssertGreaterThan(renderedFrames, 0)
        XCTAssertGreaterThan(rateEngine.framesRead, 0)
        rateEngine.setRate(1.0)
        XCTAssertNoThrow(try rateEngine.renderOffline(maxFrames: 256))
        rateEngine.stop()
    }

    func testActivateReplacesRingAndPauseResume() throws {
        let engine = try PlaybackEngine(sampleRate: 44_100, mode: .manualRendering)
        let firstRing = try XCTUnwrap(PCMRingBuffer(capacityFrames: 1_024))
        try engine.activate(ring: firstRing)
        try engine.start()
        let firstLeft: [Float] = [1, 2, 3, 4]
        let firstRight: [Float] = [0.1, 0.2, 0.3, 0.4]
        firstLeft.withUnsafeBufferPointer { lb in
            firstRight.withUnsafeBufferPointer { rb in
                _ = firstRing.write(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: 4)
            }
        }
        let first = try engine.renderOffline(maxFrames: 4)
        XCTAssertEqual(first.left, firstLeft)
        XCTAssertEqual(first.right, firstRight)
        engine.pause()
        engine.stop()

        let secondRing = try XCTUnwrap(PCMRingBuffer(capacityFrames: 1_024))
        try engine.activate(ring: secondRing)
        try engine.start()
        let secondLeft: [Float] = [9, 8]
        let secondRight: [Float] = [0.9, 0.8]
        _ = secondLeft.withUnsafeBufferPointer { lb in
            secondRight.withUnsafeBufferPointer { rb in
                secondRing.write(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: 2)
            }
        }
        let second = try engine.renderOffline(maxFrames: 2)
        XCTAssertEqual(second.left, secondLeft)
        XCTAssertEqual(second.right, secondRight)
        XCTAssertEqual(engine.framesRead, 2)
    }
}
