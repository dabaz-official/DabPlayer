import XCTest
@testable import DabPlayer

private final class RateMixRecorder: DabMixerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var endedStorage: [DeckID] = []

    func dabMixer(_ mixer: DabMixer, deckID: DeckID, didEmit event: DeckEvent) {
        if case .ended = event {
            lock.lock()
            endedStorage.append(deckID)
            lock.unlock()
        }
    }

    var endedDeckIDs: [DeckID] {
        lock.lock()
        defer { lock.unlock() }
        return endedStorage
    }
}

@MainActor
final class DeckRateRampTests: XCTestCase {
    private func configuration() -> DabPlayerConfiguration {
        DabPlayerConfiguration(
            startupBufferDuration: 0.02,
            targetBufferDuration: 1.1,
            outputSampleRate: 44_100,
            retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
        )
    }

    private func makeMixer() -> DabMixer {
        DabMixer(
            configuration: configuration(),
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

    private func prepare(
        _ deck: DabDeck,
        entry: AudioEntry,
        fromFrame: Int64 = 0,
        minimumBufferedFrames: Int? = nil
    ) async throws {
        if fromFrame > 0 {
            deck.prepare(entry, fromFrame: fromFrame)
        } else {
            deck.prepare(entry)
        }
        let ready = await waitUntil(timeout: 5.0) {
            if case .ready(let id) = deck.state { return id == entry.id }
            return false
        }
        XCTAssertTrue(ready)
        if let minimumBufferedFrames {
            let loaded = await waitUntil(timeout: 5.0) {
                (deck.bufferedTime ?? 0) * 44_100 >= Double(minimumBufferedFrames)
            }
            XCTAssertTrue(loaded)
        } else {
            let loaded = await waitUntil(timeout: 5.0) {
                deck.hasBufferedFullEntry
            }
            XCTAssertTrue(loaded)
        }
    }

    private func controlMediaPosition(_ deck: DabDeck) -> Double {
        deck.control.mediaPositionFrames
    }

    private func expectedRate(
        scalarRate: Float,
        ramp: DeckPlaybackRateRamp?,
        busFrame: Int64
    ) -> Double {
        if let ramp, busFrame >= ramp.startBusFrame {
            if busFrame >= ramp.endBusFrame {
                return Double(ramp.endRate)
            }
            let span = ramp.endBusFrame - ramp.startBusFrame
            let t = span > 0
                ? Double(busFrame - ramp.startBusFrame) / Double(span)
                : 1.0
            let clamped = min(max(t, 0), 1)
            let start = Double(ramp.startRate)
            let end = Double(ramp.endRate)
            return start + (end - start) * clamped
        }
        return Double(DeckPlaybackRateRange.clamp(scalarRate))
    }

    private func expectedIntegral(
        scalarRate: Float,
        ramp: DeckPlaybackRateRamp?,
        startBusFrame: Int64,
        frames: Int
    ) -> Double {
        var total = 0.0
        for offset in 0..<frames {
            total += expectedRate(
                scalarRate: scalarRate,
                ramp: ramp,
                busFrame: startBusFrame + Int64(offset)
            )
        }
        return total
    }

    private func assertSamples(
        _ actual: [Float],
        _ expected: [Float],
        accuracy: Float = 1e-5,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual.count, expected.count, file: file, line: line)
        var maxDiff: Float = 0
        for index in 0..<min(actual.count, expected.count) {
            maxDiff = max(maxDiff, abs(actual[index] - expected[index]))
        }
        XCTAssertLessThanOrEqual(
            maxDiff,
            accuracy,
            "max sample diff \(maxDiff)",
            file: file,
            line: line
        )
    }

    private func rms(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        return (sum / Double(samples.count)).squareRoot()
    }

    func testRampPointSanitizationAndIntrospection() {
        let negative = DeckPlaybackRateRamp(
            startBusFrame: -5,
            endBusFrame: -2,
            startRate: .nan,
            endRate: 99
        )
        XCTAssertEqual(negative.startBusFrame, 0)
        XCTAssertEqual(negative.endBusFrame, 0)
        XCTAssertEqual(negative.startRate, 1.0)
        XCTAssertEqual(negative.endRate, 4.0)

        let low = DeckPlaybackRateRamp(
            startBusFrame: 10,
            endBusFrame: 20,
            startRate: 0.01,
            endRate: .infinity
        )
        XCTAssertEqual(low.startRate, 0.25)
        XCTAssertEqual(low.endRate, 1.0)

        let high = DeckPlaybackRateRamp(
            startBusFrame: 10,
            endBusFrame: 20,
            startRate: 0.5,
            endRate: 100
        )
        XCTAssertEqual(high.endRate, 4.0)

        let mixer = makeMixer()
        let deck = mixer.makeDeck(id: "d")!
        XCTAssertNil(deck.playbackRateRamp)
        deck.setPlaybackRateRamp(low)
        XCTAssertEqual(deck.playbackRateRamp, low)

        // Mutated stored properties are re-sanitized by the setter.
        var mutated = high
        mutated.startBusFrame = -10
        mutated.endBusFrame = 5
        mutated.startRate = .nan
        mutated.endRate = 50
        deck.setPlaybackRateRamp(mutated)
        XCTAssertEqual(deck.playbackRateRamp, DeckPlaybackRateRamp(
            startBusFrame: 0,
            endBusFrame: 5,
            startRate: 1.0,
            endRate: 4.0
        ))
        deck.clearPlaybackRateRamp()
        XCTAssertNil(deck.playbackRateRamp)
    }

    func testLinearRampFrameByFrameIntegralClocksAndExactEndpoints() async throws {
        let entry = AudioEntry(
            id: "a",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        let sampleRate = 44_100.0
        let cases: [(startRate: Float, pre: Int, window: Int, tail: Int)] = [
            (1.05, 64, 256, 48),
            (0.95, 32, 192, 48)
        ]
        for testCase in cases {
            let mixer = makeMixer()
            let deck = mixer.makeDeck(id: "a")!
            try await prepare(deck, entry: entry)
            deck.playbackRate = testCase.startRate
            deck.setGainEnvelope(DeckGainEnvelope(points: [
                DeckGainPoint(frame: 0, gain: 1)
            ]))
            let startBus = Int64(testCase.pre)
            let endBus = startBus + Int64(testCase.window)
            let ramp = DeckPlaybackRateRamp(
                startBusFrame: startBus,
                endBusFrame: endBus,
                startRate: testCase.startRate,
                endRate: 1.0
            )
            deck.setPlaybackRateRamp(ramp)
            XCTAssertEqual(deck.playbackRateRamp, ramp)
            XCTAssertTrue(deck.playbackRateSteps.isEmpty)
            deck.start()

            let total = testCase.pre + testCase.window + testCase.tail
            var media = 0.0
            for bus in 0..<total {
                let block = try render(mixer, frames: 1)
                XCTAssertEqual(block.frameCount, 1)
                XCTAssertTrue(block.left[0].isFinite)
                XCTAssertTrue(block.right[0].isFinite)
                let expected = expectedRate(
                    scalarRate: testCase.startRate,
                    ramp: ramp,
                    busFrame: Int64(bus)
                )
                media += expected
                XCTAssertEqual(
                    controlMediaPosition(deck),
                    media,
                    accuracy: 1e-9,
                    "media mismatch at bus frame \(bus)"
                )
                XCTAssertEqual(
                    deck.renderedFrame,
                    Int64(media.rounded(.down)),
                    "renderedFrame mismatch at bus frame \(bus)"
                )
                XCTAssertEqual(
                    deck.currentTime,
                    media / sampleRate,
                    accuracy: 1e-9,
                    "currentTime mismatch at bus frame \(bus)"
                )
                let clock = try XCTUnwrap(deck.clock())
                XCTAssertTrue(clock.isAdvancing)
                XCTAssertEqual(
                    clock.playbackRate,
                    expected,
                    accuracy: 1e-9,
                    "clock rate mismatch at bus frame \(bus)"
                )
                XCTAssertEqual(
                    clock.renderedTime,
                    media / sampleRate,
                    accuracy: 1e-9,
                    "clock time mismatch at bus frame \(bus)"
                )
                if bus == testCase.pre {
                    XCTAssertEqual(
                        clock.playbackRate,
                        Double(testCase.startRate),
                        accuracy: 1e-9
                    )
                }
                if bus == testCase.pre + testCase.window {
                    XCTAssertEqual(clock.playbackRate, 1.0, accuracy: 1e-9)
                }
                if bus > testCase.pre + testCase.window {
                    XCTAssertEqual(clock.playbackRate, 1.0, accuracy: 1e-9)
                }
            }
            XCTAssertFalse(mixer.lastRenderUnderrun)

            // At/after the ramp end, committing scalar 1.0 clears the ramp
            // without any rate discontinuity.
            let beforeCommit = controlMediaPosition(deck)
            deck.playbackRate = 1.0
            XCTAssertEqual(deck.playbackRate, 1.0)
            XCTAssertNil(deck.playbackRateRamp)
            XCTAssertTrue(deck.playbackRateSteps.isEmpty)
            _ = try render(mixer, frames: 32)
            XCTAssertEqual(
                controlMediaPosition(deck),
                beforeCommit + 32.0,
                accuracy: 1e-9
            )
            XCTAssertEqual(
                try XCTUnwrap(deck.clock()).playbackRate,
                1.0,
                accuracy: 1e-9
            )
        }
    }

    func testUnityRampAndNoRampPreserveLegacyDirectPath() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let entry = AudioEntry(
            id: "a",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        let frames = 512

        let noRampMixer = makeMixer()
        let noRampDeck = noRampMixer.makeDeck(id: "a")!
        try await prepare(noRampDeck, entry: entry)
        noRampDeck.setGainEnvelope(DeckGainEnvelope(points: [
            DeckGainPoint(frame: 0, gain: 1)
        ]))
        noRampDeck.start()
        let noRamp = try render(noRampMixer, frames: frames)

        let unityRampMixer = makeMixer()
        let unityRampDeck = unityRampMixer.makeDeck(id: "a")!
        try await prepare(unityRampDeck, entry: entry)
        unityRampDeck.setGainEnvelope(DeckGainEnvelope(points: [
            DeckGainPoint(frame: 0, gain: 1)
        ]))
        unityRampDeck.setPlaybackRateRamp(DeckPlaybackRateRamp(
            startBusFrame: 100,
            endBusFrame: 400,
            startRate: 1.0,
            endRate: 1.0
        ))
        unityRampDeck.start()
        let unityRamp = try render(unityRampMixer, frames: frames)
        XCTAssertFalse(unityRampMixer.lastRenderUnderrun)

        for index in 0..<frames {
            XCTAssertEqual(noRamp.left[index], expected.left[index], accuracy: 1e-6)
            XCTAssertEqual(noRamp.right[index], expected.right[index], accuracy: 1e-6)
            XCTAssertEqual(unityRamp.left[index], noRamp.left[index], accuracy: 1e-9)
            XCTAssertEqual(unityRamp.right[index], noRamp.right[index], accuracy: 1e-9)
        }
        XCTAssertEqual(unityRampDeck.renderedFrame, Int64(frames))
        XCTAssertEqual(
            try XCTUnwrap(unityRampDeck.clock()).playbackRate,
            1.0,
            accuracy: 1e-9
        )
    }

    func testDegeneratePastReplacementAndClearRamp() async throws {
        let entry = AudioEntry(
            id: "a",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        let mixer = makeMixer()
        let deck = mixer.makeDeck(id: "a")!
        try await prepare(deck, entry: entry)
        let scalar: Float = 0.9
        let scalarValue = Double(Float(scalar))
        deck.playbackRate = scalar
        deck.setGainEnvelope(DeckGainEnvelope(points: [
            DeckGainPoint(frame: 0, gain: 1)
        ]))
        deck.start()
        _ = try render(mixer, frames: 50)
        var media = Double(Float(scalar)) * 50.0

        // Degenerate start == end: endRate applies as a step at startBusFrame.
        let degenerate = DeckPlaybackRateRamp(
            startBusFrame: 200,
            endBusFrame: 200,
            startRate: 0.9,
            endRate: 1.0
        )
        deck.setPlaybackRateRamp(degenerate)
        _ = try render(mixer, frames: 150)
        media += expectedIntegral(
            scalarRate: scalar,
            ramp: degenerate,
            startBusFrame: 50,
            frames: 150
        )
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            scalarValue,
            accuracy: 1e-9
        )

        _ = try render(mixer, frames: 1)
        media += 1.0
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            1.0,
            accuracy: 1e-9
        )
        _ = try render(mixer, frames: 20)
        media += 20.0
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)

        // Replacement with a new ramp mid-playback; before the new start the
        // scalar rate applies, then the new ramp owns the effective rate.
        let currentBus = mixer.renderedFrames
        XCTAssertEqual(currentBus, 221)
        let replacement = DeckPlaybackRateRamp(
            startBusFrame: currentBus + 10,
            endBusFrame: currentBus + 60,
            startRate: 0.5,
            endRate: 1.5
        )
        deck.setPlaybackRateRamp(replacement)
        XCTAssertEqual(deck.playbackRateRamp, replacement)
        _ = try render(mixer, frames: 10)
        media += expectedIntegral(
            scalarRate: scalar,
            ramp: replacement,
            startBusFrame: currentBus,
            frames: 10
        )
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            scalarValue,
            accuracy: 1e-9
        )
        _ = try render(mixer, frames: 51)
        media += expectedIntegral(
            scalarRate: scalar,
            ramp: replacement,
            startBusFrame: currentBus + 10,
            frames: 51
        )
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            Double(Float(replacement.endRate)),
            accuracy: 1e-9
        )

        // Past start frame: next rendered frame uses the ramp formula at the
        // current absolute bus frame.
        let pastBus = mixer.renderedFrames
        let pastRamp = DeckPlaybackRateRamp(
            startBusFrame: pastBus - 20,
            endBusFrame: pastBus + 30,
            startRate: 0.6,
            endRate: 1.2
        )
        deck.setPlaybackRateRamp(pastRamp)
        _ = try render(mixer, frames: 1)
        media += expectedRate(
            scalarRate: scalar,
            ramp: pastRamp,
            busFrame: pastBus
        )
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            expectedRate(
                scalarRate: scalar,
                ramp: pastRamp,
                busFrame: pastBus
            ),
            accuracy: 1e-9
        )

        // endBusFrame < startBusFrame also behaves as a step at startBusFrame.
        let stepBus = mixer.renderedFrames + 5
        let reversed = DeckPlaybackRateRamp(
            startBusFrame: stepBus,
            endBusFrame: stepBus - 20,
            startRate: 0.8,
            endRate: 0.7
        )
        deck.setPlaybackRateRamp(reversed)
        _ = try render(mixer, frames: 5)
        media += 5.0 * scalarValue
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            scalarValue,
            accuracy: 1e-9
        )
        _ = try render(mixer, frames: 1)
        media += Double(Float(reversed.endRate))
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            Double(Float(reversed.endRate)),
            accuracy: 1e-9
        )

        // Clear mid-ramp returns to scalar on the next rendered frame.
        let activeBus = mixer.renderedFrames
        let activeRamp = DeckPlaybackRateRamp(
            startBusFrame: activeBus,
            endBusFrame: activeBus + 200,
            startRate: 0.5,
            endRate: 2.0
        )
        deck.setPlaybackRateRamp(activeRamp)
        _ = try render(mixer, frames: 20)
        media += expectedIntegral(
            scalarRate: scalar,
            ramp: activeRamp,
            startBusFrame: activeBus,
            frames: 20
        )
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(deck.playbackRateRamp, activeRamp)
        deck.clearPlaybackRateRamp()
        XCTAssertNil(deck.playbackRateRamp)
        _ = try render(mixer, frames: 16)
        media += 16.0 * scalarValue
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            scalarValue,
            accuracy: 1e-9
        )
        XCTAssertFalse(mixer.lastRenderUnderrun)
    }

    func testRampScheduledBeforeStartAndDuringPlayback() async throws {
        let entry = AudioEntry(
            id: "a",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        let sampleRate = 44_100.0
        let mixer = makeMixer()
        let deck = mixer.makeDeck(id: "a")!
        try await prepare(deck, entry: entry)
        let scalar: Float = 1.05
        deck.playbackRate = scalar
        deck.setGainEnvelope(DeckGainEnvelope(points: [
            DeckGainPoint(frame: 0, gain: 1)
        ]))
        let startBus: Int64 = 100
        let rampStart: Int64 = 300
        let rampEnd: Int64 = 700
        let ramp = DeckPlaybackRateRamp(
            startBusFrame: rampStart,
            endBusFrame: rampEnd,
            startRate: scalar,
            endRate: 1.0
        )
        deck.setPlaybackRateRamp(ramp)
        deck.start(atBusFrame: startBus)

        let preRoll = try render(mixer, frames: Int(startBus))
        XCTAssertTrue(preRoll.left.allSatisfy { $0 == 0 })
        XCTAssertEqual(controlMediaPosition(deck), 0)

        // Bus frames 100...299: ramp not started yet, scalar rate applies.
        _ = try render(mixer, frames: 200)
        var media = expectedIntegral(
            scalarRate: scalar,
            ramp: ramp,
            startBusFrame: startBus,
            frames: 200
        )
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            Double(Float(scalar)),
            accuracy: 1e-9
        )

        // Bus frames 300...700: full ramp interval including the exact end frame.
        _ = try render(mixer, frames: 401)
        media += expectedIntegral(
            scalarRate: scalar,
            ramp: ramp,
            startBusFrame: rampStart,
            frames: 401
        )
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            1.0,
            accuracy: 1e-9
        )
        XCTAssertEqual(deck.renderedFrame, Int64(media.rounded(.down)))
        XCTAssertEqual(deck.currentTime, media / sampleRate, accuracy: 1e-9)

        // After end: endRate holds.
        _ = try render(mixer, frames: 50)
        media += 50.0
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(deck.playbackRateRamp, ramp)

        // A ramp scheduled while already playing at a future bus frame.
        let currentBus = mixer.renderedFrames
        let laterStart = currentBus + 20
        let laterEnd = laterStart + 100
        let laterRamp = DeckPlaybackRateRamp(
            startBusFrame: laterStart,
            endBusFrame: laterEnd,
            startRate: 1.0,
            endRate: 0.9
        )
        deck.setPlaybackRateRamp(laterRamp)
        _ = try render(mixer, frames: 20)
        media += expectedIntegral(
            scalarRate: scalar,
            ramp: laterRamp,
            startBusFrame: currentBus,
            frames: 20
        )
        // Before later start, scalar 1.05 applies (held end rate 1.0 is gone).
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            Double(Float(scalar)),
            accuracy: 1e-9
        )
        _ = try render(mixer, frames: 101)
        media += expectedIntegral(
            scalarRate: scalar,
            ramp: laterRamp,
            startBusFrame: laterStart,
            frames: 101
        )
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            Double(Float(laterRamp.endRate)),
            accuracy: 1e-9
        )
        XCTAssertFalse(mixer.lastRenderUnderrun)
    }

    func testRampNaturalEndTimingAndClockFreeze() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let totalMediaFrames = expected.frameCount
        let scalar: Float = 1.05
        let ramp = DeckPlaybackRateRamp(
            startBusFrame: 0,
            endBusFrame: 400,
            startRate: scalar,
            endRate: 1.0
        )
        var expectedOutputFrames = 0
        var cumulative = 0.0
        while cumulative < Double(totalMediaFrames) - 1e-9 {
            cumulative += expectedRate(
                scalarRate: scalar,
                ramp: ramp,
                busFrame: Int64(expectedOutputFrames)
            )
            expectedOutputFrames += 1
        }

        let mixer = makeMixer()
        let recorder = RateMixRecorder()
        mixer.delegate = recorder
        let deck = mixer.makeDeck(id: "a")!
        try await prepare(deck, entry: AudioEntry(
            id: "a",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        ))
        deck.playbackRate = scalar
        deck.setGainEnvelope(DeckGainEnvelope(points: [
            DeckGainPoint(frame: 0, gain: 1)
        ]))
        deck.setPlaybackRateRamp(ramp)
        deck.start()

        let output = try render(mixer, frames: expectedOutputFrames)
        XCTAssertEqual(output.frameCount, expectedOutputFrames)
        XCTAssertTrue(output.left.allSatisfy { $0.isFinite })
        XCTAssertTrue(output.right.allSatisfy { $0.isFinite })
        // Output must be non-silent through the middle of the ramp and after.
        XCTAssertGreaterThan(rms(Array(output.left[1_000..<4_000])), 0.02)
        XCTAssertGreaterThan(rms(Array(output.left[(expectedOutputFrames - 2_000)..<expectedOutputFrames])), 0.02)

        let ended = await waitUntil(timeout: 5.0) {
            if case .ended(let id) = deck.state { return id == "a" }
            return false
        }
        XCTAssertTrue(ended)
        XCTAssertEqual(recorder.endedDeckIDs, ["a"])
        XCTAssertEqual(deck.renderedFrame, Int64(totalMediaFrames))
        XCTAssertEqual(deck.currentTime, deck.duration, accuracy: 1e-6)
        let clock = try XCTUnwrap(deck.clock())
        XCTAssertFalse(clock.isAdvancing)
        XCTAssertEqual(clock.playbackRate, 0)
        XCTAssertEqual(clock.renderedTime, deck.duration, accuracy: 1e-6)
        XCTAssertFalse(mixer.lastRenderUnderrun)
    }

    func testRampWithFilterGainAndOtherDeckIsolation() async throws {
        let expectedA = try decodeReferenceFixture("pair_a_lame.mp3")
        let expectedB = try decodeReferenceFixture("pair_b_lame.mp3")
        let frames = 512
        let scalar: Float = 1.05
        let ramp = DeckPlaybackRateRamp(
            startBusFrame: 0,
            endBusFrame: 256,
            startRate: scalar,
            endRate: 1.0
        )
        let finiteFilter = [
            DeckFilterPoint(busFrame: 0, cutoffHz: 500),
            DeckFilterPoint(busFrame: 300, cutoffHz: 4_000)
        ]
        let bypassFilter = [
            DeckFilterPoint(busFrame: 0, isBypassed: true, cutoffHz: 500),
            DeckFilterPoint(busFrame: 300, isBypassed: true, cutoffHz: 4_000)
        ]

        struct RunResult {
            let mixer: DabMixer
            let output: StereoSamples
            let deckA: DabDeck
            let deckB: DabDeck?
        }

        func run(
            filterPoints: [DeckFilterPoint]?,
            gain: Float,
            includeDeckB: Bool
        ) async throws -> RunResult {
            let mixer = makeMixer()
            let deckA = mixer.makeDeck(id: "a")!
            try await prepare(deckA, entry: AudioEntry(
                id: "a",
                source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
            ))
            deckA.playbackRate = scalar
            deckA.setGainEnvelope(DeckGainEnvelope(points: [
                DeckGainPoint(frame: 0, gain: gain)
            ]))
            if let filterPoints {
                deckA.setFilterPoints(filterPoints)
            }
            deckA.setPlaybackRateRamp(ramp)
            var deckB: DabDeck?
            if includeDeckB {
                let b = mixer.makeDeck(id: "b")!
                try await prepare(b, entry: AudioEntry(
                    id: "b",
                    source: .file(url: TestFixtures.url("pair_b_lame.mp3"))
                ))
                b.setGainEnvelope(DeckGainEnvelope(points: [
                    DeckGainPoint(frame: 0, gain: 1)
                ]))
                b.start()
                deckB = b
            }
            deckA.start()
            let output = try render(mixer, frames: frames)
            XCTAssertFalse(mixer.lastRenderUnderrun)
            return RunResult(
                mixer: mixer,
                output: output,
                deckA: deckA,
                deckB: deckB
            )
        }

        let baseline = try await run(filterPoints: nil, gain: 1, includeDeckB: false)
        let baselineRepeat = try await run(filterPoints: nil, gain: 1, includeDeckB: false)
        let bypass = try await run(filterPoints: bypassFilter, gain: 1, includeDeckB: false)
        let filtered = try await run(filterPoints: finiteFilter, gain: 1, includeDeckB: false)
        let halfGain = try await run(filterPoints: nil, gain: 0.5, includeDeckB: false)
        let mixed = try await run(filterPoints: finiteFilter, gain: 1, includeDeckB: true)

        // Deterministic offline output and exact bypass path during ramp.
        assertSamples(baseline.output.left, baselineRepeat.output.left, accuracy: 0)
        assertSamples(baseline.output.right, baselineRepeat.output.right, accuracy: 0)
        assertSamples(bypass.output.left, baseline.output.left, accuracy: 1e-9)
        assertSamples(bypass.output.right, baseline.output.right, accuracy: 1e-9)
        XCTAssertEqual(bypass.deckA.playbackRateRamp, ramp)
        XCTAssertEqual(filtered.deckA.playbackRateRamp, ramp)

        // Filter is active, finite, and changes output relative to bypass.
        XCTAssertTrue(filtered.output.left.allSatisfy { $0.isFinite })
        XCTAssertTrue(filtered.output.right.allSatisfy { $0.isFinite })
        XCTAssertGreaterThan(
            (0..<frames).map {
                abs(filtered.output.left[$0] - baseline.output.left[$0])
            }.max() ?? 0,
            1e-3
        )

        // Gain envelope is applied after ramp/filter processing.
        assertSamples(
            halfGain.output.left,
            baseline.output.left.map { $0 * 0.5 },
            accuracy: 1e-5
        )
        assertSamples(
            halfGain.output.right,
            baseline.output.right.map { $0 * 0.5 },
            accuracy: 1e-5
        )

        // Deck B stays at rate 1.0 and mixes by exact addition.
        XCTAssertEqual(mixed.deckB?.renderedFrame, Int64(frames))
        XCTAssertEqual(
            mixed.deckB?.currentTime ?? -1,
            Double(frames) / 44_100.0,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            try XCTUnwrap(mixed.deckB?.clock()).playbackRate,
            1.0,
            accuracy: 1e-9
        )
        assertSamples(
            mixed.output.left,
            (0..<frames).map { filtered.output.left[$0] + expectedB.left[$0] },
            accuracy: 1e-5
        )
        assertSamples(
            mixed.output.right,
            (0..<frames).map { filtered.output.right[$0] + expectedB.right[$0] },
            accuracy: 1e-5
        )

        // Smooth/non-silent output with bounded sample-to-sample deltas.
        XCTAssertGreaterThan(rms(Array(filtered.output.left)), 0.02)
        var maxDelta: Float = 0
        for index in 1..<frames {
            maxDelta = max(
                maxDelta,
                abs(filtered.output.left[index] - filtered.output.left[index - 1])
            )
        }
        XCTAssertLessThan(maxDelta, 0.3)
        _ = expectedA
    }

    func testRampPauseResumeRetainsScheduleAndFreezesMedia() async throws {
        let entry = AudioEntry(
            id: "a",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        let sampleRate = 44_100.0
        let scalar: Float = 1.05
        let ramp = DeckPlaybackRateRamp(
            startBusFrame: 100,
            endBusFrame: 500,
            startRate: scalar,
            endRate: 1.0
        )
        let mixer = makeMixer()
        let deck = mixer.makeDeck(id: "a")!
        try await prepare(deck, entry: entry)
        deck.playbackRate = scalar
        deck.setGainEnvelope(DeckGainEnvelope(points: [
            DeckGainPoint(frame: 0, gain: 1)
        ]))
        deck.setPlaybackRateRamp(ramp)
        deck.start()

        _ = try render(mixer, frames: 200)
        var media = expectedIntegral(
            scalarRate: scalar,
            ramp: ramp,
            startBusFrame: 0,
            frames: 200
        )
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)

        // Immediate pause/resume without consumed bus frames continues the
        // exact same absolute-bus trajectory.
        deck.pause()
        XCTAssertEqual(deck.state, .paused(entryID: "a"))
        XCTAssertEqual(deck.playbackRateRamp, ramp)
        let pausedMedia = controlMediaPosition(deck)
        let pausedFrame = deck.renderedFrame
        deck.resume()
        XCTAssertEqual(deck.playbackRateRamp, ramp)
        _ = try render(mixer, frames: 1)
        media += expectedRate(scalarRate: scalar, ramp: ramp, busFrame: 200)
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            expectedRate(scalarRate: scalar, ramp: ramp, busFrame: 200),
            accuracy: 1e-9
        )
        XCTAssertGreaterThan(controlMediaPosition(deck), pausedMedia)
        XCTAssertGreaterThan(deck.renderedFrame, pausedFrame - 1)

        // Pause while bus frames continue to advance (silence). Deck media,
        // position, and clock freeze; ramp schedule is retained and evaluated
        // at the absolute bus frame when resumed.
        deck.pause()
        XCTAssertEqual(deck.playbackRateRamp, ramp)
        let frozenMedia = controlMediaPosition(deck)
        let frozenFrame = deck.renderedFrame
        let frozenTime = deck.currentTime
        let paused = try render(mixer, frames: 100)
        XCTAssertTrue(paused.left.allSatisfy { $0 == 0 })
        XCTAssertTrue(paused.right.allSatisfy { $0 == 0 })
        XCTAssertEqual(controlMediaPosition(deck), frozenMedia, accuracy: 1e-12)
        XCTAssertEqual(deck.renderedFrame, frozenFrame)
        XCTAssertEqual(deck.currentTime, frozenTime, accuracy: 1e-12)
        XCTAssertEqual(deck.playbackRateRamp, ramp)

        deck.resume()
        XCTAssertEqual(deck.playbackRateRamp, ramp)
        // Bus frame 201 + 100 silence frames = 301 on resume.
        let resumeBus = mixer.renderedFrames
        XCTAssertEqual(resumeBus, 301)
        _ = try render(mixer, frames: 199)
        media += expectedIntegral(
            scalarRate: scalar,
            ramp: ramp,
            startBusFrame: resumeBus,
            frames: 199
        )
        XCTAssertEqual(controlMediaPosition(deck), media, accuracy: 1e-9)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            expectedRate(
                scalarRate: scalar,
                ramp: ramp,
                busFrame: resumeBus + 198
            ),
            accuracy: 1e-9
        )
        XCTAssertEqual(deck.currentTime, media / sampleRate, accuracy: 1e-9)
        XCTAssertFalse(mixer.lastRenderUnderrun)
    }

    func testRateAutomationPrecedenceAndHostCommitSequence() async throws {
        let entry = AudioEntry(
            id: "a",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        let mixer = makeMixer()
        let deck = mixer.makeDeck(id: "a")!
        try await prepare(deck, entry: entry)
        deck.playbackRate = 1.05
        deck.setGainEnvelope(DeckGainEnvelope(points: [
            DeckGainPoint(frame: 0, gain: 1)
        ]))

        let ramp = DeckPlaybackRateRamp(
            startBusFrame: 0,
            endBusFrame: 400,
            startRate: 1.05,
            endRate: 1.0
        )
        deck.setPlaybackRateRamp(ramp)
        XCTAssertEqual(deck.playbackRateRamp, ramp)
        XCTAssertTrue(deck.playbackRateSteps.isEmpty)

        // Discrete step scheduling replaces/clears the ramp.
        deck.setPlaybackRate(0.9, atBusFrame: 500)
        XCTAssertNil(deck.playbackRateRamp)
        XCTAssertEqual(deck.playbackRateSteps, [
            DeckPlaybackRatePoint(busFrame: 500, rate: 0.9)
        ])

        // Ramp scheduling replaces/clears discrete steps.
        deck.setPlaybackRateRamp(ramp)
        XCTAssertEqual(deck.playbackRateRamp, ramp)
        XCTAssertTrue(deck.playbackRateSteps.isEmpty)

        // clearPlaybackRateSchedule clears both rate automation forms.
        deck.clearPlaybackRateSchedule()
        XCTAssertNil(deck.playbackRateRamp)
        XCTAssertTrue(deck.playbackRateSteps.isEmpty)
        XCTAssertEqual(deck.playbackRate, 1.05)

        // Scalar assignment clears both and commits the new scalar rate.
        deck.setPlaybackRate(0.8, atBusFrame: 100)
        deck.setPlaybackRateRamp(ramp)
        XCTAssertTrue(deck.playbackRateSteps.isEmpty)
        XCTAssertNotNil(deck.playbackRateRamp)
        deck.playbackRate = 1.0
        XCTAssertNil(deck.playbackRateRamp)
        XCTAssertTrue(deck.playbackRateSteps.isEmpty)
        XCTAssertEqual(deck.playbackRate, 1.0)

        // Host commit sequence at ramp end: playbackRate = 1.0 clears the ramp
        // with no rate step because the ramp already holds endRate == 1.0.
        deck.playbackRate = 1.05
        deck.setPlaybackRateRamp(ramp)
        deck.start()
        _ = try render(mixer, frames: 450) // bus 0...449, past end frame 400
        let beforeCommit = controlMediaPosition(deck)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            1.0,
            accuracy: 1e-9
        )
        deck.playbackRate = 1.0
        XCTAssertNil(deck.playbackRateRamp)
        XCTAssertEqual(deck.playbackRate, 1.0)
        _ = try render(mixer, frames: 1)
        XCTAssertEqual(
            controlMediaPosition(deck),
            beforeCommit + 1.0,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            1.0,
            accuracy: 1e-9
        )
    }

    func testRampLifecycleClearsOnSeekStopUnloadPrepareFailureEndRelease() async throws {
        let entry = AudioEntry(
            id: "life",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        let scalar: Float = 1.5
        let ramp = DeckPlaybackRateRamp(
            startBusFrame: 0,
            endBusFrame: 1_000,
            startRate: scalar,
            endRate: 0.5
        )
        let mixer = makeMixer()
        let deck = mixer.makeDeck(id: "life")!
        try await prepare(deck, entry: entry)
        deck.playbackRate = scalar
        deck.setGainEnvelope(DeckGainEnvelope(points: [
            DeckGainPoint(frame: 0, gain: 1)
        ]))
        deck.setPlaybackRateRamp(ramp)
        deck.start()
        _ = try render(mixer, frames: 64)
        XCTAssertEqual(deck.playbackRateRamp, ramp)

        // Seek clears schedule/state immediately; scalar rate applies after.
        deck.seek(to: 0.1)
        XCTAssertNil(deck.playbackRateRamp)
        let seekSettled = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = deck.state { return id == "life" }
            return false
        }
        XCTAssertTrue(seekSettled)
        let seekMediaBefore = controlMediaPosition(deck)
        _ = try render(mixer, frames: 32)
        XCTAssertEqual(
            controlMediaPosition(deck) - seekMediaBefore,
            32.0 * Double(Float(scalar)),
            accuracy: 1e-9
        )

        // Stop clears.
        deck.setPlaybackRateRamp(ramp)
        deck.stop()
        XCTAssertEqual(deck.state, .stopped)
        XCTAssertNil(deck.playbackRateRamp)

        // Prepare replaces and clears.
        try await prepare(deck, entry: entry)
        deck.setPlaybackRateRamp(ramp)
        try await prepare(deck, entry: AudioEntry(
            id: "other",
            source: .file(url: TestFixtures.url("pair_b_lame.mp3"))
        ))
        XCTAssertNil(deck.playbackRateRamp)

        // Unload clears.
        deck.setPlaybackRateRamp(ramp)
        deck.unload()
        XCTAssertEqual(deck.state, .idle)
        XCTAssertNil(deck.playbackRateRamp)

        // Natural end clears (long ramp still active at natural end).
        try await prepare(deck, entry: entry)
        deck.setPlaybackRateRamp(DeckPlaybackRateRamp(
            startBusFrame: 0,
            endBusFrame: 500_000,
            startRate: scalar,
            endRate: 1.0
        ))
        deck.start()
        _ = try render(mixer, frames: 20_000)
        let ended = await waitUntil(timeout: 5.0) {
            if case .ended(let id) = deck.state { return id == "life" }
            return false
        }
        XCTAssertTrue(ended)
        XCTAssertNil(deck.playbackRateRamp)
        deck.stop()

        // Terminal failure clears.
        deck.setPlaybackRateRamp(ramp)
        deck.prepare(AudioEntry(id: "bad"))
        let failed = await waitUntil(timeout: 5.0) {
            if case .failed = deck.state { return true }
            return false
        }
        XCTAssertTrue(failed)
        XCTAssertNil(deck.playbackRateRamp)

        // Release + slot reuse starts without any ramp.
        deck.release()
        let reused = try XCTUnwrap(mixer.makeDeck(id: "reused"))
        try await prepare(reused, entry: AudioEntry(
            id: "reused",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        ))
        XCTAssertNil(reused.playbackRateRamp)
        XCTAssertEqual(reused.playbackRate, 1.0)
        reused.setGainEnvelope(DeckGainEnvelope(points: [
            DeckGainPoint(frame: 0, gain: 1)
        ]))
        reused.start()
        let mediaBefore = controlMediaPosition(reused)
        _ = try render(mixer, frames: 32)
        XCTAssertEqual(
            controlMediaPosition(reused) - mediaBefore,
            32.0,
            accuracy: 1e-9
        )
        XCTAssertFalse(mixer.lastRenderUnderrun)
    }

    func testWideRangeRampFiniteAndPitchPreservingWithinWindow() async throws {
        let entry = AudioEntry(
            id: "a",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        let sampleRate = 44_100.0
        let mixer = makeMixer()
        let deck = mixer.makeDeck(id: "a")!
        try await prepare(deck, entry: entry)
        deck.playbackRate = 1.05
        deck.setGainEnvelope(DeckGainEnvelope(points: [
            DeckGainPoint(frame: 0, gain: 1)
        ]))
        let windows: [(Float, Float, Int64, Int64)] = [
            (1.08, 1.0, 0, 512),
            (0.92, 1.0, 128, 640),
            (2.0, 0.5, 64, 320),
            (0.5, 2.0, 256, 512)
        ]
        for (startRate, endRate, startBus, endBus) in windows {
            let ramp = DeckPlaybackRateRamp(
                startBusFrame: startBus,
                endBusFrame: endBus,
                startRate: startRate,
                endRate: endRate
            )
            deck.playbackRate = startRate
            deck.setPlaybackRateRamp(ramp)
            XCTAssertEqual(deck.playbackRateRamp, ramp)
        }
        // Final ramp is 0.5 -> 2.0 over 256 frames; verify its integral and
        // output are finite/non-silent and pitch remains near 440 Hz.
        let ramp = try XCTUnwrap(deck.playbackRateRamp)
        deck.start()
        let frames = 513
        let output = try render(mixer, frames: frames)
        XCTAssertTrue(output.left.allSatisfy { $0.isFinite })
        XCTAssertTrue(output.right.allSatisfy { $0.isFinite })
        XCTAssertGreaterThan(rms(Array(output.left[128..<384])), 0.01)
        let expected = expectedIntegral(
            scalarRate: 0.5,
            ramp: ramp,
            startBusFrame: 0,
            frames: frames
        )
        XCTAssertEqual(controlMediaPosition(deck), expected, accuracy: 1e-8)
        XCTAssertEqual(deck.currentTime, expected / sampleRate, accuracy: 1e-8)
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            2.0,
            accuracy: 1e-9
        )

        // Zero-crossing estimate stays near the 440 Hz fixture tone (WSOLA
        // preserves pitch across the rate ramp).
        let segment = Array(output.left[128..<384])
        var crossings = 0
        for index in 1..<segment.count {
            if (segment[index - 1] <= 0 && segment[index] > 0)
                || (segment[index - 1] >= 0 && segment[index] < 0) {
                crossings += 1
            }
        }
        let frequency = Double(crossings) / 2.0
            * sampleRate / Double(segment.count)
        XCTAssertEqual(frequency, 440.0, accuracy: 80.0)
        XCTAssertFalse(mixer.lastRenderUnderrun)
    }
    func testBeatMatchRecoveryRampsAreSmoothClickFreeAndPitchPreserving() async throws {
        let entry = AudioEntry(
            id: "a",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        let sampleRate = 44_100.0
        let cases: [(Float, Int64, Int64)] = [
            (1.08, 128, 1_152),
            (0.92, 64, 1_088)
        ]
        for (startRate, startBus, endBus) in cases {
            let mixer = makeMixer()
            let deck = mixer.makeDeck(id: "a")!
            try await prepare(deck, entry: entry)
            deck.playbackRate = startRate
            deck.setGainEnvelope(DeckGainEnvelope(points: [
                DeckGainPoint(frame: 0, gain: 1)
            ]))
            let ramp = DeckPlaybackRateRamp(
                startBusFrame: startBus,
                endBusFrame: endBus,
                startRate: startRate,
                endRate: 1.0
            )
            deck.setPlaybackRateRamp(ramp)
            deck.start()

            let frames = 1_536
            let output = try render(mixer, frames: frames)
            XCTAssertTrue(output.left.allSatisfy { $0.isFinite })
            XCTAssertTrue(output.right.allSatisfy { $0.isFinite })
            let expected = expectedIntegral(
                scalarRate: startRate,
                ramp: ramp,
                startBusFrame: 0,
                frames: frames
            )
            XCTAssertEqual(controlMediaPosition(deck), expected, accuracy: 1e-8)
            XCTAssertEqual(deck.currentTime, expected / sampleRate, accuracy: 1e-8)
            XCTAssertEqual(
                try XCTUnwrap(deck.clock()).playbackRate,
                1.0,
                accuracy: 1e-9
            )

            // No silence gaps: every 128-frame block during the transition
            // remains audible.
            for start in stride(from: 0, to: frames, by: 128) {
                let block = Array(output.left[start..<(start + 128)])
                XCTAssertGreaterThan(rms(block), 0.02)
            }
            // Click-free within the beat-match recovery window.
            var maxDelta: Float = 0
            for index in 1..<frames {
                maxDelta = max(
                    maxDelta,
                    abs(output.left[index] - output.left[index - 1])
                )
            }
            XCTAssertLessThan(maxDelta, 0.15)

            // Pitch remains near the 440 Hz fixture tone across the ramp.
            let segment = Array(output.left[256..<1_024])
            var crossings = 0
            for index in 1..<segment.count {
                if (segment[index - 1] <= 0 && segment[index] > 0)
                    || (segment[index - 1] >= 0 && segment[index] < 0) {
                    crossings += 1
                }
            }
            let frequency = Double(crossings) / 2.0
                * sampleRate / Double(segment.count)
            XCTAssertEqual(frequency, 440.0, accuracy: 40.0)
            XCTAssertFalse(mixer.lastRenderUnderrun)
        }
    }

}
