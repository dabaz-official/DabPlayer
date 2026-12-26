import AVFoundation
import XCTest
@testable import DabPlayer

@MainActor
final class MixerEffectsTests: XCTestCase {
    private func manualConfiguration() -> DabPlayerConfiguration {
        DabPlayerConfiguration(
            startupBufferDuration: 0.02,
            targetBufferDuration: 1.1,
            outputSampleRate: 44_100,
            retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
        )
    }

    private func makeMixer() -> DabMixer {
        DabMixer(
            configuration: manualConfiguration(),
            renderingMode: .manualRendering,
            maximumDeckCount: 2,
            declickFrameCount: 0
        )
    }

    private func render(_ mixer: DabMixer, frames: Int) throws -> StereoSamples {
        var left: [Float] = []
        var right: [Float] = []
        while left.count < frames {
            let chunk = min(4_096, frames - left.count)
            let rendered = try mixer.renderOffline(frames: chunk)
            XCTAssertEqual(rendered.frameCount, chunk)
            left.append(contentsOf: rendered.left)
            right.append(contentsOf: rendered.right)
        }
        return StereoSamples(left: left, right: right)
    }

    private func prepareDeck(_ deck: DabDeck, entryID: String, fixture: String) async throws {
        deck.prepare(AudioEntry(id: entryID, source: .file(url: TestFixtures.url(fixture))))
        let ready = await waitUntil(timeout: 5.0) {
            if case .ready(let id) = deck.state { return id == entryID }
            return false
        }
        XCTAssertTrue(ready)
        let buffered = await waitUntil(timeout: 5.0) {
            deck.hasBufferedFullEntry
        }
        XCTAssertTrue(buffered)
    }

    private func rms(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        return (sum / Double(samples.count)).squareRoot()
    }

    func testMixerEqualizerAttenuatesAndDisablesLive() async throws {
        let reference = try decodeReferenceFixture("pair_a_lame.mp3")
        let mixer = makeMixer()
        let deck = try XCTUnwrap(mixer.makeDeck(id: "eq"))
        try await prepareDeck(deck, entryID: "eq", fixture: "pair_a_lame.mp3")

        mixer.equalizerBands = [
            EqualizerBand(frequency: 440, bandwidth: 0.5, gain: -24, isEnabled: true)
        ]
        deck.start(atBusFrame: mixer.renderedFrames)
        let first = try render(mixer, frames: 8_192)
        let referenceRMS = rms(Array(reference.left[4_096..<8_192]))
        let renderedRMS = rms(Array(first.left[4_096..<8_192]))
        XCTAssertLessThan(renderedRMS, referenceRMS * 0.3)
        XCTAssertGreaterThan(renderedRMS, 0.000_01)

        // Live non-empty -> non-empty changes update the existing node without
        // rebuilding the graph.
        mixer.equalizerBands = [
            EqualizerBand(frequency: 440, bandwidth: 0.5, gain: 0, isEnabled: true)
        ]
        let flat = try render(mixer, frames: 4_096)
        XCTAssertGreaterThan(rms(flat.left), referenceRMS * 0.5)

        // Disabling EQ while playing restores the direct path; subsequent
        // output matches the reference samples.
        mixer.equalizerBands = []
        let restCount = reference.frameCount - 8_192 - 4_096
        let rest = try render(mixer, frames: restCount)
        XCTAssertEqual(rest.left, Array(reference.left[(8_192 + 4_096)..<reference.frameCount]))
        XCTAssertEqual(rest.right, Array(reference.right[(8_192 + 4_096)..<reference.frameCount]))
        XCTAssertEqual(mixer.equalizerBands, [])
    }

    func testMixerEqualizerPreampAppliesAndClamps() async throws {
        let reference = try decodeReferenceFixture("pair_a_lame.mp3")
        let mixer = makeMixer()
        let deck = try XCTUnwrap(mixer.makeDeck(id: "preamp"))
        try await prepareDeck(deck, entryID: "preamp", fixture: "pair_a_lame.mp3")

        mixer.equalizerPreampGain = 100
        XCTAssertEqual(mixer.equalizerPreampGain, 24)
        mixer.equalizerPreampGain = -100
        XCTAssertEqual(mixer.equalizerPreampGain, -24)
        mixer.equalizerPreampGain = .nan
        XCTAssertEqual(mixer.equalizerPreampGain, 0)

        mixer.equalizerBands = [
            EqualizerBand(frequency: 1_000, bandwidth: 1.0, gain: 0, isEnabled: true)
        ]
        mixer.equalizerPreampGain = -12
        XCTAssertEqual(mixer.equalizerPreampGain, -12)
        deck.start(atBusFrame: mixer.renderedFrames)
        let first = try render(mixer, frames: 8_192)
        let referenceRMS = rms(Array(reference.left[4_096..<8_192]))
        let renderedRMS = rms(Array(first.left[4_096..<8_192]))
        let expected = referenceRMS * pow(10.0, -12.0 / 20.0)
        XCTAssertEqual(renderedRMS, expected, accuracy: referenceRMS * 0.02)

        mixer.equalizerPreampGain = 0
        XCTAssertEqual(mixer.equalizerPreampGain, 0)
    }
}
