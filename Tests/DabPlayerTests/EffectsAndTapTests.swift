import AVFoundation
import XCTest
@testable import DabPlayer

private final class TapCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var leftSamples: [Float] = []
    private var rightSamples: [Float] = []
    private(set) var callbackSampleRate: Double = 0

    func append(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int, sampleRate: Double) {
        let leftCopy = Array(UnsafeBufferPointer(start: left, count: count))
        let rightCopy = Array(UnsafeBufferPointer(start: right, count: count))
        lock.lock()
        leftSamples.append(contentsOf: leftCopy)
        rightSamples.append(contentsOf: rightCopy)
        callbackSampleRate = sampleRate
        lock.unlock()
    }

    var snapshot: (left: [Float], right: [Float], sampleRate: Double) {
        lock.lock()
        defer { lock.unlock() }
        return (leftSamples, rightSamples, callbackSampleRate)
    }
}

@MainActor
final class EffectsAndTapTests: XCTestCase {
    private func manualConfiguration() -> DabPlayerConfiguration {
        DabPlayerConfiguration(
            startupBufferDuration: 0.02,
            targetBufferDuration: 1.1,
            outputSampleRate: 44_100,
            retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
        )
    }

    func testEqualizerBandClampsValues() {
        var band = EqualizerBand(frequency: 0, bandwidth: 0, gain: 100)
        XCTAssertEqual(band.frequency, 20)
        XCTAssertEqual(band.bandwidth, 0.05)
        XCTAssertEqual(band.gain, 24)
        band.frequency = 99_999
        band.bandwidth = 99
        band.gain = -99
        XCTAssertEqual(band.frequency, 20_000)
        XCTAssertEqual(band.bandwidth, 5.0)
        XCTAssertEqual(band.gain, -24)
        band.frequency = .nan
        band.bandwidth = .nan
        band.gain = .nan
        XCTAssertEqual(band.frequency, 1_000)
        XCTAssertEqual(band.bandwidth, 1.0)
        XCTAssertEqual(band.gain, 0)
    }

    func testEqualizerAttenuatesTargetBandInManualRendering() throws {
        let sampleRate = 44_100
        let frameCount = 16_384
        let inputLeft = (0..<frameCount).map { index in
            Float(sin(Double(index) * 2.0 * Double.pi * 440.0 / Double(sampleRate)) * 0.4)
        }
        let inputRight = inputLeft
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 32_768))
        _ = inputLeft.withUnsafeBufferPointer { lb in
            inputRight.withUnsafeBufferPointer { rb in
                ring.write(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: frameCount)
            }
        }
        let engine = try PlaybackEngine(sampleRate: Double(sampleRate), mode: .manualRendering)
        engine.setEqualizerBands([
            EqualizerBand(frequency: 440, bandwidth: 0.5, gain: -24, isEnabled: true)
        ])
        try engine.activate(ring: ring)
        try engine.start()
        var outputLeft: [Float] = []
        while outputLeft.count < frameCount {
            let remaining = frameCount - outputLeft.count
            let chunk = try engine.renderOffline(maxFrames: min(4_096, remaining))
            outputLeft.append(contentsOf: chunk.left)
        }
        let inputRMS = rms(Array(inputLeft[frameCount / 2..<frameCount]))
        let outputRMS = rms(Array(outputLeft[frameCount / 2..<frameCount]))
        XCTAssertLessThan(outputRMS, inputRMS * 0.3)
        XCTAssertGreaterThan(outputRMS, 0.000_01)
    }

    func testFacadeEqualizerAndAudioTapManualRendering() async throws {
        let reference = try decodeReferenceFixture("pair_a_lame.mp3")
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let engine = try XCTUnwrap(player.engine)
        let capture = TapCapture()
        let recorder = EventRecorder()
        player.delegate = recorder
        player.audioTap = { left, right, count, sampleRate in
            capture.append(left: left, right: right, count: count, sampleRate: sampleRate)
        }
        player.equalizerBands = [
            EqualizerBand(frequency: 440, bandwidth: 0.5, gain: -24, isEnabled: true)
        ]
        XCTAssertEqual(player.equalizerBands.count, 1)

        player.play(AudioEntry(id: "eq", source: .file(url: TestFixtures.url("pair_a_lame.mp3"))))
        let playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "eq" }
            return false
        }
        XCTAssertTrue(playing)
        let buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(reference.frameCount)
        }
        XCTAssertTrue(buffered)

        let firstChunk = try renderFrames(player, count: 8_192)
        let referenceFirst = Array(reference.left[0..<8_192])
        let referenceRMS = rms(Array(referenceFirst[4_096..<8_192]))
        let renderedRMS = rms(Array(firstChunk.left[4_096..<8_192]))
        XCTAssertLessThan(renderedRMS, referenceRMS * 0.3)

        let tapReady = await waitUntil(timeout: 2.0) {
            capture.snapshot.left.count > 0
        }
        XCTAssertTrue(tapReady)
        let tap = capture.snapshot
        print("EQ_TAP tapCount=\(tap.left.count) tapPeak=\(tap.left.map { abs($0) }.max() ?? 0) renderedRMS=\(renderedRMS) refRMS=\(referenceRMS)")
        XCTAssertEqual(tap.sampleRate, 44_100)
        XCTAssertEqual(tap.left.count, tap.right.count)
        XCTAssertLessThan(rms(Array(tap.left.suffix(2_048))), referenceRMS * 0.3)
        XCTAssertGreaterThan(tap.left.count, 0)

        // Disabling EQ while playing reconnects the direct graph and leaves
        // subsequent output bit-exact.
        player.equalizerBands = []
        XCTAssertTrue(player.equalizerBands.isEmpty)
        XCTAssertEqual(player.state, .playing(entryID: "eq"))
        let restCount = reference.frameCount - 8_192
        let rest = try renderFrames(player, count: restCount)
        XCTAssertEqual(rest.left, Array(reference.left[8_192..<reference.frameCount]))
        XCTAssertEqual(rest.right, Array(reference.right[8_192..<reference.frameCount]))

        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)

        player.audioTap = nil
        XCTAssertNil(player.audioTap)
    }

    func testEqualizerPreampGainClamps() {
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        player.equalizerPreampGain = 100
        XCTAssertEqual(player.equalizerPreampGain, 24)
        player.equalizerPreampGain = -100
        XCTAssertEqual(player.equalizerPreampGain, -24)
        player.equalizerPreampGain = .nan
        XCTAssertEqual(player.equalizerPreampGain, 0)
        player.equalizerPreampGain = 12
        XCTAssertEqual(player.equalizerPreampGain, 12)
    }

    func testEqualizerBandCountClampsToMaximum() {
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let bands = (0..<20).map { EqualizerBand(frequency: Float(100 + $0 * 500), gain: 0) }
        player.equalizerBands = bands
        XCTAssertEqual(player.equalizerBands.count, PlayerEffectLimits.maxEqualizerBands)
    }

    func testLiveEQAndRateUpdatesStayRunningWithoutGraphRebuild() throws {
        let frameCount = 16_384
        let input = (0..<frameCount).map { index in
            Float(sin(Double(index) * 2.0 * Double.pi * 440.0 / 44_100.0) * 0.4)
        }
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 32_768))
        _ = input.withUnsafeBufferPointer { lb in
            input.withUnsafeBufferPointer { rb in
                ring.write(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: frameCount)
            }
        }
        let engine = try PlaybackEngine(sampleRate: 44_100, mode: .manualRendering)
        engine.setEqualizerBands([
            EqualizerBand(frequency: 440, bandwidth: 0.5, gain: -24, isEnabled: true)
        ])
        try engine.activate(ring: ring)
        try engine.start()

        let cutChunk = try engine.renderOffline(maxFrames: 4_096)
        XCTAssertTrue(engine.engine.isRunning)
        let cutRMS = rms(Array(cutChunk.left[2_048..<4_096]))
        XCTAssertLessThan(cutRMS, 0.12)

        // Non-empty -> non-empty band change updates in place without rewire.
        engine.setEqualizerBands([
            EqualizerBand(frequency: 440, bandwidth: 0.5, gain: 0, isEnabled: true)
        ])
        XCTAssertTrue(engine.engine.isRunning)
        let flatChunk = try engine.renderOffline(maxFrames: 4_096)
        XCTAssertTrue(engine.engine.isRunning)
        let flatRMS = rms(Array(flatChunk.left[2_048..<4_096]))
        XCTAssertGreaterThan(flatRMS, cutRMS * 5)
        XCTAssertEqual(engine.framesRead, 8_192)

        // Structural EQ disable rewires while preserving the running state.
        engine.setEqualizerBands([])
        XCTAssertTrue(engine.engine.isRunning)

        // Rate 1 -> 2 connects time pitch; 2 -> 1.5 updates it in place.
        engine.setRate(2.0)
        XCTAssertTrue(engine.engine.isRunning)
        engine.setRate(1.5)
        XCTAssertTrue(engine.engine.isRunning)
        let output = try engine.renderOffline(maxFrames: 1_024)
        XCTAssertGreaterThan(output.frameCount, 0)
        engine.setRate(1.0)
        XCTAssertTrue(engine.engine.isRunning)
        engine.stop()
    }

    func testCustomAudioUnitsInsertionAndLiveClear() async throws {
        let reference = try decodeReferenceFixture("pair_a_lame.mp3")
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let engine = try XCTUnwrap(player.engine)
        let recorder = EventRecorder()
        player.delegate = recorder

        let customEQ = AVAudioUnitEQ(numberOfBands: 1)
        let band = customEQ.bands[0]
        band.filterType = .parametric
        band.frequency = 440
        band.bandwidth = 0.5
        band.gain = -24
        band.bypass = false
        player.setCustomAudioUnits([customEQ, customEQ])
        XCTAssertEqual(player.customAudioUnits.count, 1)
        XCTAssertTrue(player.customAudioUnits.first === customEQ)

        player.play(AudioEntry(id: "custom", source: .file(url: TestFixtures.url("pair_a_lame.mp3"))))
        let playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "custom" }
            return false
        }
        XCTAssertTrue(playing)
        let buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(reference.frameCount)
        }
        XCTAssertTrue(buffered)

        let firstChunk = try renderFrames(player, count: 8_192)
        let referenceRMS = rms(Array(reference.left[4_096..<8_192]))
        let renderedRMS = rms(Array(firstChunk.left[4_096..<8_192]))
        XCTAssertLessThan(renderedRMS, referenceRMS * 0.3)

        player.setCustomAudioUnits([])
        XCTAssertTrue(player.customAudioUnits.isEmpty)
        XCTAssertEqual(player.state, .playing(entryID: "custom"))
        let restCount = reference.frameCount - 8_192
        let rest = try renderFrames(player, count: restCount)
        XCTAssertEqual(rest.left, Array(reference.left[8_192..<reference.frameCount]))
        XCTAssertEqual(rest.right, Array(reference.right[8_192..<reference.frameCount]))

        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    private func renderFrames(_ player: DabPlayer, count: Int) throws -> StereoSamples {
        let engine = try XCTUnwrap(player.engine)
        var left: [Float] = []
        var right: [Float] = []
        while left.count < count {
            let remaining = count - left.count
            let chunk = try engine.renderOffline(maxFrames: min(4_096, remaining))
            XCTAssertEqual(chunk.frameCount, min(4_096, remaining))
            left.append(contentsOf: chunk.left)
            right.append(contentsOf: chunk.right)
        }
        return StereoSamples(left: left, right: right)
    }

    private func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(Double(0)) { $0 + Double($1) * Double($1) }
        return Float((sum / Double(samples.count)).squareRoot())
    }
}
