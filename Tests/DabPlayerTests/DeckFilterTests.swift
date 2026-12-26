import XCTest
@testable import DabPlayer

private struct ReferenceLowPassFilter {
    var b0: Double = 1
    var b1: Double = 0
    var b2: Double = 0
    var a1: Double = 0
    var a2: Double = 0
    var zL1: Double = 0
    var zL2: Double = 0
    var zR1: Double = 0
    var zR2: Double = 0
    var hasCoeffs = false
    var lastCutoff: Double = 0

    mutating func updateCoefficients(cutoffHz: Double, sampleRate: Double) {
        let maximum = min(20_000.0, sampleRate * 0.45)
        let cutoff = min(max(cutoffHz, 20), max(20, maximum))
        if hasCoeffs, abs(cutoff - lastCutoff) < 1e-6 { return }
        let w0 = 2.0 * Double.pi * cutoff / sampleRate
        let cosw = cos(w0)
        let sinw = sin(w0)
        let q = 0.70710678118654752440
        let alpha = sinw / (2.0 * q)
        let b0Raw = (1.0 - cosw) * 0.5
        let b1Raw = 1.0 - cosw
        let b2Raw = (1.0 - cosw) * 0.5
        let a0 = 1.0 + alpha
        let a1Raw = -2.0 * cosw
        let a2Raw = 1.0 - alpha
        b0 = b0Raw / a0
        b1 = b1Raw / a0
        b2 = b2Raw / a0
        a1 = a1Raw / a0
        a2 = a2Raw / a0
        lastCutoff = cutoff
        hasCoeffs = true
    }

    mutating func reset() {
        zL1 = 0
        zL2 = 0
        zR1 = 0
        zR2 = 0
        hasCoeffs = false
    }

    mutating func process(
        left: Float,
        right: Float,
        wetMix: Double
    ) -> (Float, Float) {
        let dryLeft = Double(left)
        let dryRight = Double(right)
        let wetLeft = b0 * dryLeft + zL1
        zL1 = b1 * dryLeft - a1 * wetLeft + zL2
        zL2 = b2 * dryLeft - a2 * wetLeft
        let wetRight = b0 * dryRight + zR1
        zR1 = b1 * dryRight - a1 * wetRight + zR2
        zR2 = b2 * dryRight - a2 * wetRight
        let outLeft = dryLeft + (wetLeft - dryLeft) * wetMix
        let outRight = dryRight + (wetRight - dryRight) * wetMix
        return (Float(outLeft), Float(outRight))
    }
}

private enum ReferenceFilterEvaluator {
    static func render(
        left: [Float],
        right: [Float],
        points: [DeckFilterPoint],
        sampleRate: Double,
        frameCount: Int,
        busFrameOffset: Int64 = 0
    ) -> (left: [Float], right: [Float]) {
        var filter = ReferenceLowPassFilter()
        var outLeft: [Float] = []
        var outRight: [Float] = []
        outLeft.reserveCapacity(frameCount)
        outRight.reserveCapacity(frameCount)
        let smoothing = 128.0
        for frame in 0..<frameCount {
            let busFrame = Int64(frame) + busFrameOffset
            var active = -1
            for index in 0..<points.count {
                if points[index].busFrame <= busFrame {
                    active = index
                } else {
                    break
                }
            }
            var wetMix = 0.0
            var cutoff = 20_000.0
            if active >= 0, !points[active].isBypassed {
                let point = points[active]
                cutoff = Double(point.cutoffHz)
                if active + 1 < points.count, !points[active + 1].isBypassed {
                    let next = points[active + 1]
                    let span = next.busFrame - point.busFrame
                    let t: Double = span > 0
                        ? min(max(Double(busFrame - point.busFrame) / Double(span), 0), 1)
                        : 1
                    let f0 = Double(point.cutoffHz)
                    let f1 = Double(next.cutoffHz)
                    cutoff = exp(log(f0) + (log(f1) - log(f0)) * t)
                }
                var firstFinite = active
                while firstFinite > 0, !points[firstFinite - 1].isBypassed {
                    firstFinite -= 1
                }
                let engageStart = points[firstFinite].busFrame
                wetMix = min(max(Double(busFrame - engageStart + 1) / smoothing, 0), 1)
                for index in (active + 1)..<points.count where points[index].isBypassed {
                    let remaining = Double(points[index].busFrame - busFrame)
                    let bypassMix = min(max(remaining / smoothing, 0), 1)
                    wetMix = min(wetMix, bypassMix)
                    break
                }
            }
            if wetMix <= 0 {
                filter.reset()
                outLeft.append(left[frame])
                outRight.append(right[frame])
            } else {
                filter.updateCoefficients(cutoffHz: cutoff, sampleRate: sampleRate)
                let rendered = filter.process(
                    left: left[frame],
                    right: right[frame],
                    wetMix: wetMix
                )
                outLeft.append(rendered.0)
                outRight.append(rendered.1)
            }
        }
        return (outLeft, outRight)
    }
}

@MainActor
final class DeckFilterTests: XCTestCase {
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

    func testFilterPointClampingAndBypassDefaults() {
        let bypassDefault = DeckFilterPoint(busFrame: 10, cutoffHz: 1_000)
        XCTAssertEqual(bypassDefault.busFrame, 10)
        XCTAssertFalse(bypassDefault.isBypassed)
        XCTAssertEqual(bypassDefault.cutoffHz, 1_000)

        let low = DeckFilterPoint(busFrame: -5, isBypassed: false, cutoffHz: 1)
        XCTAssertEqual(low.busFrame, 0)
        XCTAssertFalse(low.isBypassed)
        XCTAssertEqual(low.cutoffHz, 20)

        let high = DeckFilterPoint(busFrame: 5, isBypassed: false, cutoffHz: 99_999)
        XCTAssertFalse(high.isBypassed)
        XCTAssertEqual(high.cutoffHz, 20_000)

        let nan = DeckFilterPoint(busFrame: 5, isBypassed: false, cutoffHz: .nan)
        XCTAssertTrue(nan.isBypassed)
        XCTAssertEqual(nan.cutoffHz, 20_000)

        let infinite = DeckFilterPoint(busFrame: 5, isBypassed: false, cutoffHz: .infinity)
        XCTAssertTrue(infinite.isBypassed)
        XCTAssertEqual(infinite.cutoffHz, 20_000)

        let mixer = makeMixer()
        let deck = mixer.makeDeck(id: "d")!
        XCTAssertTrue(deck.filterPoints.isEmpty)

        // Mutated stored properties are re-sanitized by setFilterPoints.
        var mutated = DeckFilterPoint(busFrame: 10, cutoffHz: 500)
        mutated.busFrame = -20
        mutated.cutoffHz = .nan
        deck.setFilterPoints([mutated])
        XCTAssertEqual(deck.filterPoints, [
            DeckFilterPoint(busFrame: 0, isBypassed: true, cutoffHz: 20_000)
        ])
        deck.clearFilterPoints()
        XCTAssertTrue(deck.filterPoints.isEmpty)
    }

    func testNoScheduleAndBypassScheduleAreSampleExactAndClearReturnsToBypass() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let entry = AudioEntry(
            id: "a",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )

        // No schedule: legacy direct path exact at rate 1.0.
        let dryMixer = makeMixer()
        let dryDeck = dryMixer.makeDeck(id: "a")!
        try await prepare(dryDeck, entry: entry)
        dryDeck.start()
        let dry = try render(dryMixer, frames: 1_024)
        assertSamples(dry.left, Array(expected.left[0..<1_024]), accuracy: 1e-6)
        assertSamples(dry.right, Array(expected.right[0..<1_024]), accuracy: 1e-6)

        // Explicit bypass-only schedule: still exact dry.
        let bypassMixer = makeMixer()
        let bypassDeck = bypassMixer.makeDeck(id: "a")!
        try await prepare(bypassDeck, entry: entry)
        bypassDeck.setFilterPoints([
            DeckFilterPoint(busFrame: 0, isBypassed: true, cutoffHz: 1_000),
            DeckFilterPoint(busFrame: 200, isBypassed: true, cutoffHz: 200)
        ])
        bypassDeck.start()
        let bypassed = try render(bypassMixer, frames: 1_024)
        assertSamples(bypassed.left, dry.left, accuracy: 1e-6)
        assertSamples(bypassed.right, dry.right, accuracy: 1e-6)

        // Non-unit playback rate with bypass-only schedule matches no-filter
        // non-unit output exactly.
        let rateDryMixer = makeMixer()
        let rateDryDeck = rateDryMixer.makeDeck(id: "a")!
        try await prepare(rateDryDeck, entry: entry)
        rateDryDeck.playbackRate = 0.92
        rateDryDeck.start()
        let rateDry = try render(rateDryMixer, frames: 512)
        let rateBypassMixer = makeMixer()
        let rateBypassDeck = rateBypassMixer.makeDeck(id: "a")!
        try await prepare(rateBypassDeck, entry: entry)
        rateBypassDeck.playbackRate = 0.92
        rateBypassDeck.setFilterPoints([
            DeckFilterPoint(busFrame: 0, isBypassed: true, cutoffHz: 1_000)
        ])
        rateBypassDeck.start()
        let rateBypass = try render(rateBypassMixer, frames: 512)
        assertSamples(rateBypass.left, rateDry.left, accuracy: 1e-6)
        assertSamples(rateBypass.right, rateDry.right, accuracy: 1e-6)

        // Finite filter then clear: clear returns sample-exact dry immediately
        // from the next rendered frame on.
        let clearMixer = makeMixer()
        let clearDeck = clearMixer.makeDeck(id: "a")!
        try await prepare(clearDeck, entry: entry)
        clearDeck.setFilterPoints([
            DeckFilterPoint(busFrame: 0, cutoffHz: 200)
        ])
        clearDeck.start()
        let filtered = try render(clearMixer, frames: 256)
        XCTAssertGreaterThan(
            filtered.left.map { abs($0 - expected.left[0]) }.max() ?? 0,
            1e-4
        )
        clearDeck.clearFilterPoints()
        XCTAssertTrue(clearDeck.filterPoints.isEmpty)
        let afterClear = try render(clearMixer, frames: 256)
        assertSamples(
            afterClear.left,
            Array(expected.left[256..<512]),
            accuracy: 1e-6
        )
        assertSamples(
            afterClear.right,
            Array(expected.right[256..<512]),
            accuracy: 1e-6
        )
    }

    func testFixedCutoffReferenceResponseAndStereoIndependence() async throws {
        let expected = try decodeReferenceFixture("stereo_pan.flac")
        let startFrame = 95_000
        let expectedLeft = Array(expected.left[startFrame..<(startFrame + 4_096)])
        let expectedRight = Array(expected.right[startFrame..<(startFrame + 4_096)])
        XCTAssertNotEqual(expectedLeft[0..<256], expectedRight[0..<256])
        let mixer = makeMixer()
        let entry = AudioEntry(
            id: "stereo",
            source: .file(url: TestFixtures.url("stereo_pan.flac"))
        )
        let deck = mixer.makeDeck(id: "stereo")!
        try await prepare(
            deck,
            entry: entry,
            fromFrame: Int64(startFrame),
            minimumBufferedFrames: 8_192
        )
        deck.setFilterPoints([DeckFilterPoint(busFrame: 0, cutoffHz: 1_000)])
        deck.start()
        let rendered = try render(mixer, frames: 4_096)
        XCTAssertTrue(rendered.left.allSatisfy { $0.isFinite })
        XCTAssertTrue(rendered.right.allSatisfy { $0.isFinite })

        let reference = ReferenceFilterEvaluator.render(
            left: expectedLeft,
            right: expectedRight,
            points: deck.filterPoints,
            sampleRate: 44_100,
            frameCount: 4_096
        )
        assertSamples(
            Array(rendered.left[127..<4_096]),
            Array(reference.left[127..<4_096]),
            accuracy: 1e-4
        )
        assertSamples(
            Array(rendered.right[127..<4_096]),
            Array(reference.right[127..<4_096]),
            accuracy: 1e-4
        )
        // Stereo channels must not share filter state: right differs from left
        // and tracks its own reference.
        XCTAssertNotEqual(rendered.left[512..<2_048], rendered.right[512..<2_048])
        XCTAssertGreaterThan(
            rendered.left[1_024..<4_096].map { abs($0) }.max() ?? 0,
            0.01
        )
        XCTAssertGreaterThan(
            rendered.right[1_024..<4_096].map { abs($0) }.max() ?? 0,
            0.01
        )
    }

    func testLowPassAttenuatesHighFrequencyAndSweepIsMonotonicAndClickFree() async throws {
        let fixture = "pair_a_lame.mp3"
        let expected = try decodeReferenceFixture(fixture)
        let entry = AudioEntry(
            id: "tone",
            source: .file(url: TestFixtures.url(fixture))
        )

        func renderFixed(cutoff: Float, frames: Int) async throws -> StereoSamples {
            let mixer = makeMixer()
            let deck = mixer.makeDeck(id: "tone")!
            try await prepare(deck, entry: entry)
            deck.setFilterPoints([DeckFilterPoint(busFrame: 0, cutoffHz: cutoff)])
            deck.start()
            return try render(mixer, frames: frames)
        }

        let lowCutoff = try await renderFixed(cutoff: 200, frames: 4_096)
        let highCutoff = try await renderFixed(cutoff: 4_000, frames: 4_096)
        let dryRMS = rms(Array(expected.left[512..<4_096]))
        let lowRMS = rms(Array(lowCutoff.left[512..<4_096]))
        let highRMS = rms(Array(highCutoff.left[512..<4_096]))
        XCTAssertLessThan(lowRMS, dryRMS * 0.4)
        XCTAssertGreaterThan(highRMS, lowRMS * 4)
        XCTAssertLessThan(highRMS, dryRMS * 1.1)

        // Exponential sweep from 4000 Hz down to 200 Hz: attenuation increases.
        let mixer = makeMixer()
        let deck = mixer.makeDeck(id: "tone")!
        try await prepare(deck, entry: entry)
        let sweepPoints = [
            DeckFilterPoint(busFrame: 0, cutoffHz: 4_000),
            DeckFilterPoint(busFrame: 3_000, cutoffHz: 200)
        ]
        deck.setFilterPoints(sweepPoints)
        deck.start()
        let swept = try render(mixer, frames: 3_200)
        let reference = ReferenceFilterEvaluator.render(
            left: Array(expected.left[0..<3_200]),
            right: Array(expected.right[0..<3_200]),
            points: deck.filterPoints,
            sampleRate: 44_100,
            frameCount: 3_200
        )
        assertSamples(
            Array(swept.left[127..<3_200]),
            Array(reference.left[127..<3_200]),
            accuracy: 1e-4
        )
        XCTAssertGreaterThan(rms(Array(swept.left[256..<768])), rms(Array(swept.left[2_500..<3_000])))
        XCTAssertTrue(swept.left.allSatisfy { $0.isFinite && !$0.isNaN })
        // No silence gaps or clicks: bounded adjacent sample delta.
        var maxDelta: Float = 0
        let full = swept.left
        for index in 1..<full.count {
            maxDelta = max(maxDelta, abs(full[index] - full[index - 1]))
        }
        XCTAssertLessThan(maxDelta, 0.25)
        XCTAssertGreaterThan(rms(Array(full[0..<full.count])), dryRMS * 0.05)
    }

    func testScheduleInterpolationBypassBoundariesAndMidRenderCallback() async throws {
        let expected = try decodeReferenceFixture("stereo_pan.flac")
        let startFrame = 95_000
        let expectedLeft = Array(expected.left[startFrame..<(startFrame + 1_500)])
        let expectedRight = Array(expected.right[startFrame..<(startFrame + 1_500)])
        let entry = AudioEntry(
            id: "schedule",
            source: .file(url: TestFixtures.url("stereo_pan.flac"))
        )
        let mixer = makeMixer()
        let deck = mixer.makeDeck(id: "schedule")!
        try await prepare(
            deck,
            entry: entry,
            fromFrame: Int64(startFrame),
            minimumBufferedFrames: 8_192
        )
        let points = [
            DeckFilterPoint(busFrame: 100, cutoffHz: 3_000),
            DeckFilterPoint(busFrame: 300, cutoffHz: 200),
            DeckFilterPoint(busFrame: 700, isBypassed: true, cutoffHz: 200),
            DeckFilterPoint(busFrame: 900, cutoffHz: 1_200)
        ]
        deck.setFilterPoints(points)
        XCTAssertEqual(deck.filterPoints, points)
        deck.start()

        // Render across several boundaries in one offline call.
        let rendered = try render(mixer, frames: 1_500)
        let reference = ReferenceFilterEvaluator.render(
            left: expectedLeft,
            right: expectedRight,
            points: deck.filterPoints,
            sampleRate: 44_100,
            frameCount: 1_500
        )
        assertSamples(rendered.left, reference.left, accuracy: 1e-4)
        assertSamples(rendered.right, reference.right, accuracy: 1e-4)
        // Before first point exact bypass.
        assertSamples(
            Array(rendered.left[0..<100]),
            Array(expectedLeft[0..<100]),
            accuracy: 1e-6
        )
        // Explicit bypass segment exact dry.
        assertSamples(
            Array(rendered.left[700..<900]),
            Array(expectedLeft[700..<900]),
            accuracy: 1e-6
        )
        assertSamples(
            Array(rendered.right[700..<900]),
            Array(expectedRight[700..<900]),
            accuracy: 1e-6
        )
        // Sweep segment differs from dry and stays finite.
        XCTAssertNotEqual(
            Array(rendered.left[100..<300]),
            Array(expectedLeft[100..<300])
        )
        XCTAssertTrue(rendered.left.allSatisfy { $0.isFinite })
    }

    func testDuplicatePastFramesReplacementAndClamping() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let entry = AudioEntry(
            id: "d",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        let mixer = makeMixer()
        let deck = mixer.makeDeck(id: "d")!
        try await prepare(deck, entry: entry)

        // Unsorted input + duplicate frames: normalized ascending, last wins.
        deck.setFilterPoints([
            DeckFilterPoint(busFrame: 300, cutoffHz: 900),
            DeckFilterPoint(busFrame: 100, cutoffHz: 3_000),
            DeckFilterPoint(busFrame: 100, cutoffHz: 1_000),
            DeckFilterPoint(busFrame: 300, isBypassed: true, cutoffHz: 900)
        ])
        XCTAssertEqual(deck.filterPoints, [
            DeckFilterPoint(busFrame: 100, cutoffHz: 1_000),
            DeckFilterPoint(busFrame: 300, isBypassed: true, cutoffHz: 900)
        ])
        deck.start()
        let head = try render(mixer, frames: 500)
        // Frames >= 300 are explicit bypass exact dry.
        assertSamples(
            Array(head.left[300..<500]),
            Array(expected.left[300..<500]),
            accuracy: 1e-6
        )

        // Replacing the schedule with a point already in the past applies on
        // the next rendered output frame; finite filter differs from dry.
        let currentBus = mixer.renderedFrames
        deck.setFilterPoints([
            DeckFilterPoint(busFrame: currentBus - 1_000, cutoffHz: 200)
        ])
        XCTAssertEqual(deck.filterPoints.count, 1)
        let past = try render(mixer, frames: 128)
        XCTAssertNotEqual(
            Array(past.left),
            Array(expected.left[500..<628])
        )
        XCTAssertTrue(past.left.allSatisfy { $0.isFinite })

        deck.clearFilterPoints()
        let cleared = try render(mixer, frames: 64)
        assertSamples(
            cleared.left,
            Array(expected.left[628..<692]),
            accuracy: 1e-6
        )
    }

    func testFilterWithNonUnitRateKeepsTimelineAndBypassesExactly() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let entry = AudioEntry(
            id: "r",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        func run(filtered: Bool, frames: Int) async throws -> (DabMixer, DabDeck, StereoSamples) {
            let mixer = makeMixer()
            let deck = mixer.makeDeck(id: "r")!
            try await prepare(deck, entry: entry)
            deck.playbackRate = 1.05
            if filtered {
                deck.setFilterPoints([
                    DeckFilterPoint(busFrame: 50, cutoffHz: 500),
                    DeckFilterPoint(busFrame: 400, isBypassed: true, cutoffHz: 500)
                ])
            }
            deck.start()
            let output = try render(mixer, frames: frames)
            return (mixer, deck, output)
        }
        let frames = 2_048
        let (filteredMixer, filteredDeck, filtered) = try await run(filtered: true, frames: frames)
        let (dryMixer, dryDeck, dry) = try await run(filtered: false, frames: frames)
        XCTAssertNotEqual(Array(filtered.left[60..<380]), Array(dry.left[60..<380]))
        // Explicit bypass point at bus frame 400 returns exact dry output.
        assertSamples(
            Array(filtered.left[400..<frames]),
            Array(dry.left[400..<frames]),
            accuracy: 1e-6
        )
        assertSamples(
            Array(filtered.right[400..<frames]),
            Array(dry.right[400..<frames]),
            accuracy: 1e-6
        )
        XCTAssertEqual(filteredDeck.renderedFrame, dryDeck.renderedFrame)
        XCTAssertEqual(filteredDeck.currentTime, dryDeck.currentTime, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(filteredDeck.clock()).renderedTime, try XCTUnwrap(dryDeck.clock()).renderedTime, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(filteredDeck.clock()).playbackRate, try XCTUnwrap(dryDeck.clock()).playbackRate, accuracy: 1e-9)
        XCTAssertEqual(filteredDeck.state, dryDeck.state)
        XCTAssertFalse(filteredMixer.lastRenderUnderrun)
        XCTAssertFalse(dryMixer.lastRenderUnderrun)
        _ = expected
    }

    func testFilterLifecyclePauseResumeSeekStopUnloadFailureEndAndReuse() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let entry = AudioEntry(
            id: "life",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        let mixer = makeMixer()
        let deck = mixer.makeDeck(id: "life")!
        try await prepare(deck, entry: entry)
        deck.setFilterPoints([
            DeckFilterPoint(busFrame: 0, cutoffHz: 200),
            DeckFilterPoint(busFrame: 1_000, cutoffHz: 4_000)
        ])
        deck.start()
        _ = try render(mixer, frames: 256)

        // Pause/resume retains schedule and filtered state (no reset).
        deck.pause()
        XCTAssertEqual(deck.filterPoints.count, 2)
        let paused = try render(mixer, frames: 64)
        XCTAssertTrue(paused.left.allSatisfy { $0 == 0 })
        deck.resume()
        XCTAssertEqual(deck.filterPoints.count, 2)
        let resumed = try render(mixer, frames: 256)
        XCTAssertTrue(resumed.left.allSatisfy { $0.isFinite })
        XCTAssertNotEqual(
            Array(resumed.left),
            Array(expected.left[256..<512])
        )

        // Seek clears schedule and returns to bypass on the new timeline.
        deck.seek(to: 0.25)
        XCTAssertTrue(deck.filterPoints.isEmpty)
        let seekSettled = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = deck.state { return id == "life" }
            return false
        }
        XCTAssertTrue(seekSettled)
        let seeked = try render(mixer, frames: 256)
        assertSamples(
            seeked.left,
            Array(expected.left[11_025..<11_281]),
            accuracy: 1e-5
        )

        // Stop/unload/prepare clear schedules.
        deck.setFilterPoints([DeckFilterPoint(busFrame: 0, cutoffHz: 300)])
        deck.stop()
        XCTAssertEqual(deck.state, .stopped)
        XCTAssertTrue(deck.filterPoints.isEmpty)

        try await prepare(deck, entry: entry)
        deck.setFilterPoints([DeckFilterPoint(busFrame: 0, cutoffHz: 300)])
        deck.unload()
        XCTAssertEqual(deck.state, .idle)
        XCTAssertTrue(deck.filterPoints.isEmpty)

        try await prepare(deck, entry: entry)
        deck.setFilterPoints([DeckFilterPoint(busFrame: 0, cutoffHz: 300)])
        try await prepare(deck, entry: entry)
        XCTAssertTrue(deck.filterPoints.isEmpty)

        // Natural end clears schedule.
        deck.setFilterPoints([DeckFilterPoint(busFrame: 0, cutoffHz: 300)])
        deck.start()
        _ = try render(mixer, frames: expected.frameCount)
        let ended = await waitUntil(timeout: 5.0) {
            if case .ended(let id) = deck.state { return id == "life" }
            return false
        }
        XCTAssertTrue(ended)
        XCTAssertTrue(deck.filterPoints.isEmpty)
        deck.stop()

        // Failure clears schedule.
        deck.setFilterPoints([DeckFilterPoint(busFrame: 0, cutoffHz: 300)])
        let badEntry = AudioEntry(id: "bad")
        deck.prepare(badEntry)
        let failed = await waitUntil(timeout: 5.0) {
            if case .failed = deck.state { return true }
            return false
        }
        XCTAssertTrue(failed)
        XCTAssertTrue(deck.filterPoints.isEmpty)

        // Slot reuse starts bypassed and sample exact.
        deck.release()
        let reused = try XCTUnwrap(mixer.makeDeck(id: "reused"))
        let reusedEntry = AudioEntry(
            id: "reused",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        try await prepare(reused, entry: reusedEntry)
        XCTAssertTrue(reused.filterPoints.isEmpty)
        reused.start()
        let reusedOutput = try render(mixer, frames: 512)
        assertSamples(
            reusedOutput.left,
            Array(expected.left[0..<512]),
            accuracy: 1e-6
        )
    }

    func testFilterDoesNotAffectOtherDeckOrMasterVolume() async throws {
        let expectedA = try decodeReferenceFixture("pair_a_lame.mp3")
        let expectedB = try decodeReferenceFixture("pair_b_lame.mp3")
        let entryA = AudioEntry(id: "a", source: .file(url: TestFixtures.url("pair_a_lame.mp3")))
        let entryB = AudioEntry(id: "b", source: .file(url: TestFixtures.url("pair_b_lame.mp3")))

        func preparePair(_ mixer: DabMixer) async throws -> (DabDeck, DabDeck) {
            let deckA = try XCTUnwrap(mixer.makeDeck(id: "a"))
            let deckB = try XCTUnwrap(mixer.makeDeck(id: "b"))
            try await prepare(deckA, entry: entryA)
            try await prepare(deckB, entry: entryB)
            return (deckA, deckB)
        }

        let frames = 1_024
        let referencePoints = [DeckFilterPoint(busFrame: 0, cutoffHz: 200)]
        let reference = ReferenceFilterEvaluator.render(
            left: Array(expectedA.left[0..<frames]),
            right: Array(expectedA.right[0..<frames]),
            points: referencePoints,
            sampleRate: 44_100,
            frameCount: frames
        )

        let mixer = makeMixer()
        let (deckA, deckB) = try await preparePair(mixer)
        deckA.setFilterPoints(referencePoints)
        deckA.start()
        deckB.start()
        let mixed = try render(mixer, frames: frames)
        // Mixed output equals filtered A plus untouched B.
        assertSamples(
            mixed.left,
            (0..<frames).map { reference.left[$0] + expectedB.left[$0] },
            accuracy: 1e-4
        )
        assertSamples(
            mixed.right,
            (0..<frames).map { reference.right[$0] + expectedB.right[$0] },
            accuracy: 1e-4
        )
        XCTAssertEqual(deckB.renderedFrame, Int64(frames))
        XCTAssertEqual(deckB.currentTime, Double(frames) / 44_100.0, accuracy: 1e-9)
        XCTAssertFalse(mixer.lastRenderUnderrun)

        // Master volume remains a post-mix scalar: two identical mixers render
        // the same continuation, one scaled by 0.5.
        let volumeMixer = makeMixer()
        let (volumeA, volumeB) = try await preparePair(volumeMixer)
        volumeA.setFilterPoints(referencePoints)
        volumeA.start()
        volumeB.start()
        let baselineMixer = makeMixer()
        let (baselineA, baselineB) = try await preparePair(baselineMixer)
        baselineA.setFilterPoints(referencePoints)
        baselineA.start()
        baselineB.start()
        _ = try render(volumeMixer, frames: 256)
        _ = try render(baselineMixer, frames: 256)
        volumeMixer.volume = 0.5
        let baselineContinuation = try render(baselineMixer, frames: 512)
        let scaledContinuation = try render(volumeMixer, frames: 512)
        assertSamples(
            scaledContinuation.left,
            baselineContinuation.left.map { $0 * 0.5 },
            accuracy: 1e-4
        )
        assertSamples(
            scaledContinuation.right,
            baselineContinuation.right.map { $0 * 0.5 },
            accuracy: 1e-4
        )
    }
    func testScheduledStartAppliesFilterAtAbsoluteBusFrameBeforeGain() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let entry = AudioEntry(
            id: "a",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        let mixer = makeMixer()
        let deck = mixer.makeDeck(id: "a")!
        try await prepare(deck, entry: entry)

        let preRoll = try render(mixer, frames: 100)
        XCTAssertTrue(preRoll.left.allSatisfy { $0 == 0 })

        let points = [
            DeckFilterPoint(busFrame: 0, isBypassed: true, cutoffHz: 2_000),
            DeckFilterPoint(busFrame: 120, cutoffHz: 300)
        ]
        deck.setFilterPoints(points)
        deck.setGainEnvelope(DeckGainEnvelope(points: [
            DeckGainPoint(frame: 0, gain: 0.5)
        ]))
        deck.start(atBusFrame: 120)
        let rendered = try render(mixer, frames: 300)

        // Frames before the scheduled start bus frame are silent.
        XCTAssertTrue(Array(rendered.left[0..<20]).allSatisfy { $0 == 0 })
        XCTAssertTrue(Array(rendered.right[0..<20]).allSatisfy { $0 == 0 })

        // 280 consumed entry frames map to absolute bus frames 120...399;
        // filter runs before the constant 0.5 gain envelope.
        let entryFrames = 280
        var reference = ReferenceFilterEvaluator.render(
            left: Array(expected.left[0..<entryFrames]),
            right: Array(expected.right[0..<entryFrames]),
            points: points,
            sampleRate: 44_100,
            frameCount: entryFrames,
            busFrameOffset: 120
        )
        for index in 0..<entryFrames {
            reference.left[index] *= 0.5
            reference.right[index] *= 0.5
        }
        assertSamples(
            Array(rendered.left[20..<300]),
            reference.left,
            accuracy: 1e-4
        )
        assertSamples(
            Array(rendered.right[20..<300]),
            reference.right,
            accuracy: 1e-4
        )
        XCTAssertEqual(deck.renderedFrame, 280)
        XCTAssertFalse(mixer.lastRenderUnderrun)
    }

    func testFilterAndRateSchedulesCoexistAcrossRateUpdates() async throws {
        let entry = AudioEntry(
            id: "r",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        let mixer = makeMixer()
        let deck = mixer.makeDeck(id: "r")!
        try await prepare(deck, entry: entry)

        let points = [DeckFilterPoint(busFrame: 100, cutoffHz: 500)]
        deck.setFilterPoints(points)
        deck.setPlaybackRate(1.05, atBusFrame: 200)
        XCTAssertEqual(deck.filterPoints, points)
        XCTAssertEqual(deck.playbackRateSteps.count, 1)

        // Setting scalar rate clears rate steps but leaves filter automation.
        deck.playbackRate = 1.0
        XCTAssertTrue(deck.playbackRateSteps.isEmpty)
        XCTAssertEqual(deck.filterPoints, points)

        // Scheduling a rate step leaves filter automation untouched.
        deck.setPlaybackRate(0.9, atBusFrame: 300)
        XCTAssertEqual(deck.filterPoints, points)

        // Clearing filter automation leaves scalar rate and rate steps intact.
        deck.clearFilterPoints()
        XCTAssertTrue(deck.filterPoints.isEmpty)
        XCTAssertEqual(deck.playbackRate, 1.0, accuracy: 1e-6)
        XCTAssertEqual(deck.playbackRateSteps.count, 1)

        // Replacing a filter schedule while a rate step is pending keeps both.
        deck.setFilterPoints(points)
        XCTAssertEqual(deck.playbackRateSteps.count, 1)
        deck.start()
        let output = try render(mixer, frames: 512)
        XCTAssertEqual(output.frameCount, 512)
        XCTAssertTrue(output.left.allSatisfy { $0.isFinite })
        XCTAssertTrue(output.right.allSatisfy { $0.isFinite })
        XCTAssertFalse(mixer.lastRenderUnderrun)
    }

}
