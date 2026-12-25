import AVFoundation
import XCTest
@testable import DabPlayer

private final class MixEventRecorder: DabMixerDelegate, @unchecked Sendable {
    struct Entry {
        let deckID: DeckID
        let event: DeckEvent
    }

    private let lock = NSLock()
    private var storage: [Entry] = []

    func dabMixer(_ mixer: DabMixer, deckID: DeckID, didEmit event: DeckEvent) {
        lock.lock()
        storage.append(Entry(deckID: deckID, event: event))
        lock.unlock()
    }

    var entries: [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var failures: [(DeckID, String?, PlayerError)] {
        entries.compactMap { entry in
            if case .failed(let entryID, let error) = entry.event {
                return (entry.deckID, entryID, error)
            }
            return nil
        }
    }

    var endedDeckIDs: [DeckID] {
        entries.compactMap { entry in
            if case .ended = entry.event { return entry.deckID }
            return nil
        }
    }

    var deckStates: [(DeckID, DeckState)] {
        entries.compactMap { entry in
            if case .stateChanged(let state) = entry.event {
                return (entry.deckID, state)
            }
            return nil
        }
    }
}

private final class MixTapCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var leftSamples: [Float] = []
    private var rightSamples: [Float] = []
    private var rate: Double = 0

    func append(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int, rate: Double) {
        let leftCopy = Array(UnsafeBufferPointer(start: left, count: count))
        let rightCopy = Array(UnsafeBufferPointer(start: right, count: count))
        lock.lock()
        leftSamples.append(contentsOf: leftCopy)
        rightSamples.append(contentsOf: rightCopy)
        self.rate = rate
        lock.unlock()
    }

    var snapshot: (left: [Float], right: [Float], rate: Double) {
        lock.lock()
        defer { lock.unlock() }
        return (leftSamples, rightSamples, rate)
    }
}

@MainActor
final class DeckMixerTests: XCTestCase {
    private func manualConfiguration() -> DabPlayerConfiguration {
        DabPlayerConfiguration(
            startupBufferDuration: 0.02,
            targetBufferDuration: 1.1,
            outputSampleRate: 44_100,
            retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
        )
    }

    private func makeMixer(
        maximumDecks: Int = 4,
        declickFrames: Int = 0
    ) -> DabMixer {
        DabMixer(
            configuration: manualConfiguration(),
            renderingMode: .manualRendering,
            maximumDeckCount: maximumDecks,
            declickFrameCount: declickFrames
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

    private func prepareDeck(
        _ deck: DabDeck,
        entryID: String,
        fixture: String,
        timeout: TimeInterval = 5.0
    ) async throws {
        deck.prepare(AudioEntry(id: entryID, source: .file(url: TestFixtures.url(fixture))))
        let ready = await waitUntil(timeout: timeout) {
            if case .ready(let id) = deck.state { return id == entryID }
            return false
        }
        XCTAssertTrue(ready, "deck \(deck.id) did not become ready")
        let buffered = await waitUntil(timeout: timeout) {
            deck.hasBufferedFullEntry
        }
        XCTAssertTrue(buffered, "deck \(deck.id) did not buffer fully")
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
        XCTAssertLessThanOrEqual(maxDiff, accuracy, "max sample diff \(maxDiff)", file: file, line: line)
    }

    func testSilentPrewarmProducesNoOutputAndStartsAtFirstFrame() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let mixer = makeMixer(declickFrames: 0)
        let deck = try XCTUnwrap(mixer.makeDeck(id: "a"))
        try await prepareDeck(deck, entryID: "a", fixture: "pair_a_lame.mp3")

        XCTAssertEqual(deck.state, .ready(entryID: "a"))
        XCTAssertEqual(deck.renderedFrame, 0)
        XCTAssertEqual(deck.currentTime, 0, accuracy: 1e-9)
        XCTAssertEqual(deck.duration, 0.5, accuracy: 0.02)
        XCTAssertTrue(deck.isSeekable)
        XCTAssertEqual(deck.currentEntry?.id, "a")
        let readyClock = try XCTUnwrap(deck.clock())
        XCTAssertFalse(readyClock.isAdvancing)
        XCTAssertEqual(readyClock.renderedTime, 0, accuracy: 1e-9)
        XCTAssertEqual(readyClock.outputLatency, 0)

        let silence = try render(mixer, frames: 512)
        XCTAssertTrue(silence.left.allSatisfy { $0 == 0 })
        XCTAssertTrue(silence.right.allSatisfy { $0 == 0 })
        XCTAssertEqual(deck.renderedFrame, 0)
        XCTAssertEqual(mixer.renderedFrames, 512)
        XCTAssertFalse(mixer.lastRenderUnderrun)

        let startBusFrame = mixer.renderedFrames
        deck.start(atBusFrame: startBusFrame)
        XCTAssertEqual(deck.state, .playing(entryID: "a"))

        let output = try render(mixer, frames: 1_024)
        assertSamples(output.left, Array(expected.left[0..<1_024]), accuracy: 1e-6)
        assertSamples(output.right, Array(expected.right[0..<1_024]), accuracy: 1e-6)
        XCTAssertEqual(deck.renderedFrame, 1_024)
        XCTAssertEqual(deck.currentTime, 1_024.0 / 44_100.0, accuracy: 1e-9)
        XCTAssertFalse(deck.lastRenderUnderrun)
        XCTAssertFalse(mixer.lastRenderUnderrun)

        let clock = try XCTUnwrap(deck.clock())
        XCTAssertTrue(clock.isAdvancing)
        XCTAssertEqual(clock.playbackRate, 1.0, accuracy: 1e-9)
        XCTAssertEqual(clock.renderedTime, 1_024.0 / 44_100.0, accuracy: 1e-9)
        XCTAssertEqual(clock.outputLatency, 0)
        deck.stop()
        XCTAssertEqual(deck.state, .stopped)
    }

    func testTwoDecksStartOnSameBusFrameAndMixSampleExactly() async throws {
        let expectedA = try decodeReferenceFixture("pair_a_lame.mp3")
        let expectedB = try decodeReferenceFixture("pair_b_lame.mp3")
        let mixer = makeMixer(declickFrames: 0)
        let deckA = try XCTUnwrap(mixer.makeDeck(id: "a"))
        let deckB = try XCTUnwrap(mixer.makeDeck(id: "b"))
        try await prepareDeck(deckA, entryID: "a", fixture: "pair_a_lame.mp3")
        try await prepareDeck(deckB, entryID: "b", fixture: "pair_b_lame.mp3")

        let preRoll = try render(mixer, frames: 100)
        XCTAssertTrue(preRoll.left.allSatisfy { $0 == 0 })
        let targetBusFrame = Int64(150)
        deckA.start(atBusFrame: targetBusFrame)
        deckB.start(atBusFrame: targetBusFrame)

        let mixed = try render(mixer, frames: 256)
        let startOffset = Int(targetBusFrame) - 100
        for index in 0..<startOffset {
            XCTAssertEqual(mixed.left[index], 0)
            XCTAssertEqual(mixed.right[index], 0)
        }
        for index in 0..<(256 - startOffset) {
            XCTAssertEqual(mixed.left[startOffset + index], expectedA.left[index] + expectedB.left[index])
            XCTAssertEqual(mixed.right[startOffset + index], expectedA.right[index] + expectedB.right[index])
        }
        XCTAssertEqual(deckA.renderedFrame, Int64(256 - startOffset))
        XCTAssertEqual(deckB.renderedFrame, Int64(256 - startOffset))
        XCTAssertFalse(deckA.lastRenderUnderrun)
        XCTAssertFalse(deckB.lastRenderUnderrun)
        XCTAssertFalse(mixer.lastRenderUnderrun)
        deckA.stop()
        deckB.stop()
    }

    func testPerFrameGainEnvelopeMatchesSamplesAndInterpolates() async throws {
        let expectedA = try decodeReferenceFixture("pair_a_lame.mp3")
        let expectedB = try decodeReferenceFixture("pair_b_lame.mp3")
        let mixer = makeMixer(declickFrames: 32)
        let deckA = try XCTUnwrap(mixer.makeDeck(id: "a"))
        let deckB = try XCTUnwrap(mixer.makeDeck(id: "b"))
        try await prepareDeck(deckA, entryID: "a", fixture: "pair_a_lame.mp3")
        try await prepareDeck(deckB, entryID: "b", fixture: "pair_b_lame.mp3")

        let frames = 512
        var gainA: [Float] = []
        var pointsA: [DeckGainPoint] = []
        gainA.reserveCapacity(frames)
        for frame in 0..<frames {
            let phase = (Double(frame) / Double(frames - 1)) * (Double.pi / 2)
            let gain = Float(cos(phase))
            gainA.append(gain)
            pointsA.append(DeckGainPoint(frame: Int64(frame), gain: gain))
        }
        deckA.setGainEnvelope(DeckGainEnvelope(points: pointsA))

        let pointsB = [
            DeckGainPoint(frame: 0, gain: 1),
            DeckGainPoint(frame: 16, gain: 0)
        ]
        deckB.setGainEnvelope(DeckGainEnvelope(points: pointsB))

        deckA.start()
        deckB.start()
        let mixed = try render(mixer, frames: frames)
        var maxDiff: Float = 0
        for index in 0..<frames {
            let gainB = index >= 16 ? Float(0) : Float(1) - Float(index) / 16.0
            let expectedLeft = expectedA.left[index] * gainA[index]
                + expectedB.left[index] * gainB
            let expectedRight = expectedA.right[index] * gainA[index]
                + expectedB.right[index] * gainB
            maxDiff = max(maxDiff, abs(mixed.left[index] - expectedLeft))
            maxDiff = max(maxDiff, abs(mixed.right[index] - expectedRight))
        }
        XCTAssertLessThan(maxDiff, 1e-4, "max gain-envelope diff \(maxDiff)")
        XCTAssertEqual(deckA.renderedFrame, Int64(frames))
        XCTAssertEqual(deckB.renderedFrame, Int64(frames))
    }

    func testFadeStopAndGainUpdateKeepOtherDeckExactAndDontPop() async throws {
        let expectedA = try decodeReferenceFixture("pair_a_lame.mp3")
        let expectedB = try decodeReferenceFixture("pair_b_lame.mp3")
        let declick = 16
        let mixer = makeMixer(declickFrames: declick)
        let deckA = try XCTUnwrap(mixer.makeDeck(id: "a"))
        let deckB = try XCTUnwrap(mixer.makeDeck(id: "b"))
        try await prepareDeck(deckA, entryID: "a", fixture: "pair_a_lame.mp3")
        try await prepareDeck(deckB, entryID: "b", fixture: "pair_b_lame.mp3")

        // Explicit envelopes bypass automatic start declick and run exact.
        let unity = DeckGainEnvelope(points: [DeckGainPoint(frame: 0, gain: 1)])
        deckA.setGainEnvelope(unity)
        deckB.setGainEnvelope(unity)
        deckA.start()
        deckB.start()
        let first = try render(mixer, frames: 128)
        for index in 0..<128 {
            XCTAssertEqual(first.left[index], expectedA.left[index] + expectedB.left[index])
            XCTAssertEqual(first.right[index], expectedA.right[index] + expectedB.right[index])
        }

        deckA.stop()
        let second = try render(mixer, frames: 128)
        for index in 0..<128 {
            var expectedLeft = expectedB.left[128 + index]
            var expectedRight = expectedB.right[128 + index]
            if index < declick {
                let gain = 1.0 - Float(index + 1) / Float(declick)
                expectedLeft += expectedA.left[128 + index] * gain
                expectedRight += expectedA.right[128 + index] * gain
            }
            XCTAssertEqual(second.left[index], expectedLeft, accuracy: 1e-6)
            XCTAssertEqual(second.right[index], expectedRight, accuracy: 1e-6)
        }
        XCTAssertEqual(deckA.state, .stopped)
        XCTAssertEqual(deckB.state, .playing(entryID: "b"))
        XCTAssertEqual(deckB.renderedFrame, 256)

        // Scalar gain update ramps over the declick window from 1 to 0.5.
        deckB.gain = 0.5
        let gainChanged = try render(mixer, frames: declick)
        for index in 0..<declick {
            let progress = Float(index + 1) / Float(declick)
            let gain = 1.0 + (0.5 - 1.0) * progress
            XCTAssertEqual(
                gainChanged.left[index],
                expectedB.left[256 + index] * gain,
                accuracy: 1e-5
            )
        }
        let settled = try render(mixer, frames: 1)
        XCTAssertEqual(settled.left[0], expectedB.left[256 + declick] * 0.5, accuracy: 1e-6)
        XCTAssertFalse(mixer.lastRenderUnderrun)
    }

    func testScalarStartUsesDeclickRampFromFirstFrame() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let declick = 16
        let mixer = makeMixer(declickFrames: declick)
        let deck = try XCTUnwrap(mixer.makeDeck(id: "a"))
        try await prepareDeck(deck, entryID: "a", fixture: "pair_a_lame.mp3")
        deck.start()
        let output = try render(mixer, frames: declick)
        for index in 0..<declick {
            let gain = Float(index + 1) / Float(declick)
            XCTAssertEqual(output.left[index], expected.left[index] * gain, accuracy: 1e-6)
            XCTAssertEqual(output.right[index], expected.right[index] * gain, accuracy: 1e-6)
        }
        let after = try render(mixer, frames: 1)
        XCTAssertEqual(after.left[0], expected.left[declick], accuracy: 1e-6)
        XCTAssertEqual(deck.state, .playing(entryID: "a"))
    }

    func testSeekPauseAndStopIsolateDecks() async throws {
        let expectedA = try decodeReferenceFixture("pair_a_lame.mp3")
        let expectedB = try decodeReferenceFixture("pair_b_lame.mp3")
        let mixer = makeMixer(declickFrames: 0)
        let deckA = try XCTUnwrap(mixer.makeDeck(id: "a"))
        let deckB = try XCTUnwrap(mixer.makeDeck(id: "b"))
        try await prepareDeck(deckA, entryID: "a", fixture: "pair_a_lame.mp3")
        try await prepareDeck(deckB, entryID: "b", fixture: "pair_b_lame.mp3")
        deckA.start()
        deckB.start()
        let first = try render(mixer, frames: 1_024)
        for index in 0..<1_024 {
            XCTAssertEqual(first.left[index], expectedA.left[index] + expectedB.left[index])
        }

        // Pause A: B continues exactly, A freezes and resumes from its frame.
        deckA.pause()
        XCTAssertEqual(deckA.state, .paused(entryID: "a"))
        let paused = try render(mixer, frames: 128)
        for index in 0..<128 {
            XCTAssertEqual(paused.left[index], expectedB.left[1_024 + index])
        }
        XCTAssertEqual(deckA.renderedFrame, 1_024)
        XCTAssertEqual(deckB.renderedFrame, 1_152)
        deckA.resume()
        let resumed = try render(mixer, frames: 128)
        for index in 0..<128 {
            XCTAssertEqual(
                resumed.left[index],
                expectedA.left[1_024 + index] + expectedB.left[1_152 + index]
            )
        }
        XCTAssertEqual(deckA.renderedFrame, 1_152)
        XCTAssertEqual(deckB.renderedFrame, 1_280)

        // Seek A to 0.25 s: B continues exactly while A rebuilds at 11025.
        deckA.seek(to: 0.25)
        XCTAssertEqual(deckA.state, .buffering(entryID: "a"))
        XCTAssertEqual(deckB.state, .playing(entryID: "b"))
        let seekSettled = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = deckA.state { return id == "a" }
            return false
        }
        XCTAssertTrue(seekSettled)
        XCTAssertEqual(deckA.renderedFrame, 11_025)
        let seeked = try render(mixer, frames: 256)
        for index in 0..<256 {
            XCTAssertEqual(
                seeked.left[index],
                expectedA.left[11_025 + index] + expectedB.left[1_280 + index],
                accuracy: 1e-5
            )
            XCTAssertEqual(
                seeked.right[index],
                expectedA.right[11_025 + index] + expectedB.right[1_280 + index],
                accuracy: 1e-5
            )
        }
        XCTAssertEqual(deckA.renderedFrame, 11_281)
        XCTAssertEqual(deckB.renderedFrame, 1_536)

        // Stop A: B keeps playing untouched.
        deckA.stop()
        XCTAssertEqual(deckA.state, .stopped)
        XCTAssertEqual(deckA.renderedFrame, 0)
        XCTAssertEqual(deckB.state, .playing(entryID: "b"))
        let afterStop = try render(mixer, frames: 128)
        for index in 0..<128 {
            XCTAssertEqual(afterStop.left[index], expectedB.left[1_536 + index])
            XCTAssertEqual(afterStop.right[index], expectedB.right[1_536 + index])
        }
        XCTAssertEqual(deckB.renderedFrame, 1_664)
        XCTAssertFalse(mixer.lastRenderUnderrun)
        deckB.stop()
    }

    func testFailureIsolationAndDeckEvents() async throws {
        let expectedB = try decodeReferenceFixture("pair_b_lame.mp3")
        let mixer = makeMixer(declickFrames: 0)
        let recorder = MixEventRecorder()
        mixer.delegate = recorder
        let deckB = try XCTUnwrap(mixer.makeDeck(id: "b"))
        let badDeck = try XCTUnwrap(mixer.makeDeck(id: "bad"))
        try await prepareDeck(deckB, entryID: "b", fixture: "pair_b_lame.mp3")
        deckB.start()
        let beforeFailure = try render(mixer, frames: 128)
        for index in 0..<128 {
            XCTAssertEqual(beforeFailure.left[index], expectedB.left[index])
        }

        badDeck.prepare(AudioEntry(id: "broken"))
        let failed = await waitUntil {
            if case .failed = badDeck.state { return true }
            return false
        }
        XCTAssertTrue(failed)
        guard case .failed(let failedID, let error) = badDeck.state else {
            XCTFail("expected failed state")
            return
        }
        XCTAssertEqual(failedID, "broken")
        XCTAssertEqual(error.code, .invalidSource)
        let failureEvent = recorder.failures.first { $0.0 == "bad" }
        XCTAssertEqual(failureEvent?.0, "bad")
        XCTAssertEqual(failureEvent?.1, "broken")
        XCTAssertEqual(failureEvent?.2.code, .invalidSource)
        let sawFailedState = recorder.deckStates.contains { deckID, state in
            guard deckID == "bad" else { return false }
            if case .failed = state { return true }
            return false
        }
        XCTAssertTrue(sawFailedState)

        XCTAssertEqual(deckB.state, .playing(entryID: "b"))
        let afterFailure = try render(mixer, frames: 128)
        for index in 0..<128 {
            XCTAssertEqual(afterFailure.left[index], expectedB.left[128 + index])
            XCTAssertEqual(afterFailure.right[index], expectedB.right[128 + index])
        }
        XCTAssertEqual(deckB.state, .playing(entryID: "b"))
        XCTAssertEqual(deckB.renderedFrame, 256)
        XCTAssertFalse(deckB.lastRenderUnderrun)
        XCTAssertFalse(mixer.lastRenderUnderrun)
    }


    func testPrepareFromTimePrewarmsAtOffsetAndStartsFromThatFrame() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let mixer = makeMixer(declickFrames: 0)
        let deck = try XCTUnwrap(mixer.makeDeck(id: "a"))
        deck.prepare(
            AudioEntry(id: "a", source: .file(url: TestFixtures.url("pair_a_lame.mp3"))),
            from: 0.25
        )
        let ready = await waitUntil(timeout: 5.0) {
            if case .ready(let id) = deck.state { return id == "a" }
            return false
        }
        XCTAssertTrue(ready)
        let buffered = await waitUntil(timeout: 5.0) { deck.hasBufferedFullEntry }
        XCTAssertTrue(buffered)
        XCTAssertEqual(deck.renderedFrame, 11_025)
        XCTAssertEqual(deck.currentTime, 0.25, accuracy: 1e-6)
        let silence = try render(mixer, frames: 128)
        XCTAssertTrue(silence.left.allSatisfy { $0 == 0 })
        XCTAssertEqual(deck.renderedFrame, 11_025)

        deck.start()
        let output = try render(mixer, frames: 256)
        assertSamples(
            output.left,
            Array(expected.left[11_025..<(11_025 + 256)]),
            accuracy: 1e-5
        )
        assertSamples(
            output.right,
            Array(expected.right[11_025..<(11_025 + 256)]),
            accuracy: 1e-5
        )
        XCTAssertEqual(deck.renderedFrame, 11_281)
    }

    func testReleaseFreesSlotAndDoesNotAffectOtherDeck() async throws {
        let expectedB = try decodeReferenceFixture("pair_b_lame.mp3")
        let mixer = makeMixer(maximumDecks: 2, declickFrames: 0)
        let deckA = try XCTUnwrap(mixer.makeDeck(id: "a"))
        let deckB = try XCTUnwrap(mixer.makeDeck(id: "b"))
        XCTAssertNil(mixer.makeDeck(id: "extra"))
        try await prepareDeck(deckA, entryID: "a", fixture: "pair_a_lame.mp3")
        try await prepareDeck(deckB, entryID: "b", fixture: "pair_b_lame.mp3")
        deckA.start()
        deckB.start()
        _ = try render(mixer, frames: 64)

        deckA.release()
        XCTAssertEqual(deckA.state, .idle)
        XCTAssertTrue(mixer.deck("a") == nil)
        XCTAssertEqual(mixer.decks.map(\.id), ["b"])
        XCTAssertEqual(deckB.state, .playing(entryID: "b"))
        let afterRelease = try render(mixer, frames: 128)
        assertSamples(
            afterRelease.left,
            Array(expectedB.left[64..<192]),
            accuracy: 1e-6
        )

        let deckC = try XCTUnwrap(mixer.makeDeck(id: "c"))
        try await prepareDeck(deckC, entryID: "c", fixture: "pair_a_lame.mp3")
        XCTAssertEqual(deckC.renderedFrame, 0)
        XCTAssertEqual(mixer.decks.map(\.id), ["b", "c"])
    }

    func testMasterVolumeScalesMixedOutput() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let mixer = makeMixer(declickFrames: 0)
        let deck = try XCTUnwrap(mixer.makeDeck(id: "a"))
        try await prepareDeck(deck, entryID: "a", fixture: "pair_a_lame.mp3")
        deck.start()
        let full = try render(mixer, frames: 64)
        assertSamples(full.left, Array(expected.left[0..<64]), accuracy: 1e-6)
        mixer.volume = 0.5
        let half = try render(mixer, frames: 64)
        assertSamples(
            half.left,
            expected.left[64..<128].map { $0 * 0.5 },
            accuracy: 1e-5
        )
        mixer.volume = 0
        let silent = try render(mixer, frames: 64)
        XCTAssertTrue(silent.left.allSatisfy { abs($0) < 1e-6 })
    }

    func testOfflineRenderRequiresManualRenderingMode() throws {
        let realtime = DabMixer(
            configuration: manualConfiguration(),
            renderingMode: .realtime,
            maximumDeckCount: 2,
            declickFrameCount: 0
        )
        XCTAssertThrowsError(try realtime.renderOffline(frames: 16)) { error in
            guard let renderingError = error as? DabMixerRenderingError else {
                XCTFail("expected DabMixerRenderingError, got \(error)")
                return
            }
            XCTAssertFalse(renderingError.message.isEmpty)
        }

        let manual = makeMixer(maximumDecks: 2, declickFrames: 0)
        let empty = try manual.renderOffline(frames: 0)
        XCTAssertEqual(empty.frameCount, 0)
        XCTAssertTrue(empty.left.isEmpty)
        XCTAssertTrue(empty.right.isEmpty)
        let silence = try manual.renderOffline(frames: 32)
        XCTAssertEqual(silence.frameCount, 32)
        XCTAssertTrue(silence.left.allSatisfy { $0 == 0 })
        XCTAssertTrue(silence.right.allSatisfy { $0 == 0 })
    }

    private func zeroCrossingFrequency(_ samples: [Float], sampleRate: Double) -> Double {
        guard samples.count > 2 else { return 0 }
        var crossings = 0
        var previous = samples[0]
        for index in 1..<samples.count {
            let value = samples[index]
            if previous <= 0 && value > 0 {
                crossings += 1
            }
            previous = value
        }
        return Double(crossings) * sampleRate / Double(samples.count)
    }

    func testPlaybackRateClampingAndScheduleManagement() {
        let mixer = makeMixer(declickFrames: 0)
        let deck = mixer.makeDeck(id: "rate")!
        XCTAssertEqual(deck.playbackRate, 1.0)
        XCTAssertTrue(deck.playbackRateSteps.isEmpty)

        deck.playbackRate = 0.1
        XCTAssertEqual(deck.playbackRate, 0.25)
        deck.playbackRate = 9.0
        XCTAssertEqual(deck.playbackRate, 4.0)
        deck.playbackRate = .nan
        XCTAssertEqual(deck.playbackRate, 1.0)
        deck.playbackRate = .infinity
        XCTAssertEqual(deck.playbackRate, 1.0)
        deck.playbackRate = 0.92
        XCTAssertEqual(deck.playbackRate, 0.92)

        deck.setPlaybackRate(0.95, atBusFrame: 300)
        deck.setPlaybackRate(1.0, atBusFrame: 200)
        XCTAssertEqual(deck.playbackRateSteps, [
            DeckPlaybackRatePoint(busFrame: 200, rate: 1.0),
            DeckPlaybackRatePoint(busFrame: 300, rate: 0.95)
        ])
        deck.setPlaybackRate(0.9, atBusFrame: 200)
        XCTAssertEqual(deck.playbackRateSteps.first, DeckPlaybackRatePoint(busFrame: 200, rate: 0.9))
        deck.setPlaybackRate(99.0, atBusFrame: -5)
        XCTAssertEqual(deck.playbackRateSteps.first, DeckPlaybackRatePoint(busFrame: 0, rate: 4.0))
        XCTAssertEqual(DeckPlaybackRatePoint(busFrame: 1, rate: .nan).rate, 1.0)

        deck.playbackRate = 1.05
        XCTAssertTrue(deck.playbackRateSteps.isEmpty)
        deck.setPlaybackRate(0.88, atBusFrame: 10)
        XCTAssertFalse(deck.playbackRateSteps.isEmpty)
        deck.clearPlaybackRateSchedule()
        XCTAssertTrue(deck.playbackRateSteps.isEmpty)
        XCTAssertEqual(deck.playbackRate, 1.05)
    }

    func testConstantNonUnitRatePreservesPitchAndNaturalEndTiming() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        XCTAssertEqual(expected.frameCount, 22_050)
        let sampleRate = 44_100.0
        let rates: [Float] = [0.92, 1.08, 0.5, 2.0]
        for rate in rates {
            let mixer = makeMixer(declickFrames: 0)
            let recorder = MixEventRecorder()
            mixer.delegate = recorder
            let deck = try XCTUnwrap(mixer.makeDeck(id: "a"))
            try await prepareDeck(deck, entryID: "a", fixture: "pair_a_lame.mp3")
            deck.playbackRate = rate
            deck.setGainEnvelope(DeckGainEnvelope(points: [DeckGainPoint(frame: 0, gain: 1)]))
            deck.start()
            XCTAssertEqual(deck.state, .playing(entryID: "a"))

            let expectedEndFrame = Int(
                (Double(expected.frameCount) / Double(rate)).rounded(.up)
            )
            let mid = expectedEndFrame / 2
            var renderedLeft: [Float] = []
            var renderedRight: [Float] = []
            var renderedCount = 0
            while renderedCount < expectedEndFrame {
                let chunk = min(4_096, expectedEndFrame - renderedCount)
                let block = try render(mixer, frames: chunk)
                renderedLeft.append(contentsOf: block.left)
                renderedRight.append(contentsOf: block.right)
                renderedCount += chunk
                if renderedCount <= mid { continue }
                let media = Double(renderedCount) * Double(rate)
                let expectedFrame = Int64(min(media.rounded(.down), Double(expected.frameCount)))
                XCTAssertEqual(
                    deck.renderedFrame,
                    expectedFrame,
                    "rate \(rate) at output \(renderedCount)"
                )
            }
            XCTAssertEqual(renderedLeft.count, expectedEndFrame)
            XCTAssertEqual(deck.renderedFrame, Int64(expected.frameCount), "rate \(rate)")
            XCTAssertEqual(deck.currentTime, deck.duration, accuracy: 0.02, "rate \(rate)")

            let ended = await waitUntil(timeout: 5.0) {
                if case .ended(let id) = deck.state { return id == "a" }
                return false
            }
            XCTAssertTrue(ended, "rate \(rate) did not end")
            XCTAssertEqual(recorder.endedDeckIDs.filter { $0 == "a" }.count, 1)
            let clock = try XCTUnwrap(deck.clock())
            XCTAssertEqual(clock.renderedTime, deck.duration, accuracy: 0.02, "rate \(rate)")
            XCTAssertFalse(clock.isAdvancing)
            XCTAssertEqual(clock.playbackRate, 0, "rate \(rate)")
            XCTAssertFalse(mixer.lastRenderUnderrun, "rate \(rate) underrun")

            let analysisStart = expectedEndFrame / 4
            let analysisEnd = max(analysisStart + 1, expectedEndFrame * 3 / 4)
            let segment = Array(renderedLeft[analysisStart..<analysisEnd])
            let frequency = zeroCrossingFrequency(segment, sampleRate: sampleRate)
            XCTAssertEqual(frequency, 440.0, accuracy: 25.0, "rate \(rate) pitch")
            XCTAssertTrue(
                segment.contains { abs($0) > 0.05 },
                "rate \(rate) produced silent stretched output"
            )
            XCTAssertTrue(renderedRight.count == renderedLeft.count)
        }
    }

    func testScheduledRateRestoreAtExactBusFrameAndPastSchedule() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let sampleRate = 44_100.0
        let slowRate: Float = 0.92
        let slowRateValue = Double(slowRate)
        let mixer = makeMixer(declickFrames: 0)
        let deck = try XCTUnwrap(mixer.makeDeck(id: "a"))
        try await prepareDeck(deck, entryID: "a", fixture: "pair_a_lame.mp3")
        deck.playbackRate = slowRate
        deck.setGainEnvelope(DeckGainEnvelope(points: [DeckGainPoint(frame: 0, gain: 1)]))
        let startBus: Int64 = 100
        let restoreBus: Int64 = startBus + 4_096
        deck.setPlaybackRate(1.0, atBusFrame: restoreBus)
        deck.start(atBusFrame: startBus)

        let preRoll = try render(mixer, frames: Int(startBus))
        XCTAssertTrue(preRoll.left.allSatisfy { $0 == 0 })
        let before = try render(mixer, frames: 4_096)
        XCTAssertFalse(before.left.allSatisfy { $0 == 0 })
        // The deck starts from its first entry frame at the scheduled bus
        // frame; the WSOLA startup block plays the initial source frames 1:1.
        assertSamples(
            Array(before.left[0..<128]),
            Array(expected.left[0..<128]),
            accuracy: 1e-6
        )
        let beforeMedia = 4_096.0 * slowRateValue
        XCTAssertEqual(Double(deck.renderedFrame), beforeMedia.rounded(.down))
        XCTAssertEqual(
            deck.currentTime,
            beforeMedia / sampleRate,
            accuracy: 1e-6
        )
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            slowRateValue,
            accuracy: 1e-9
        )

        let boundary = try render(mixer, frames: 1)
        XCTAssertNotEqual(boundary.left[0], 0)
        XCTAssertEqual(
            deck.renderedFrame,
            Int64((beforeMedia + 1.0).rounded(.down))
        )
        XCTAssertEqual(
            deck.currentTime,
            (beforeMedia + 1.0) / sampleRate,
            accuracy: 1e-6
        )
        let boundaryClock = try XCTUnwrap(deck.clock())
        XCTAssertEqual(boundaryClock.playbackRate, 1.0, accuracy: 1e-9)
        XCTAssertEqual(
            boundaryClock.renderedTime,
            (beforeMedia + 1.0) / sampleRate,
            accuracy: 1e-6
        )
        let after = try render(mixer, frames: 999)
        XCTAssertFalse(after.left.allSatisfy { $0 == 0 })
        let boundarySamples = Array(before.left.suffix(64))
            + [boundary.left[0]]
            + Array(after.left.prefix(63))
        let boundaryRMS = sqrt(
            boundarySamples.reduce(Double(0)) { $0 + Double($1) * Double($1) }
                / Double(boundarySamples.count)
        )
        XCTAssertGreaterThan(boundaryRMS, 0.05)
        XCTAssertEqual(
            deck.renderedFrame,
            Int64((beforeMedia + 1_000.0).rounded(.down))
        )
        XCTAssertEqual(
            try XCTUnwrap(deck.clock()).playbackRate,
            1.0,
            accuracy: 1e-9
        )

        // A schedule whose bus frame has already passed applies on the next
        // rendered output frame (latest due step wins).
        let currentBus = mixer.renderedFrames
        let pastMedia = controlMediaPosition(deck)
        deck.setPlaybackRate(0.5, atBusFrame: currentBus - 50)
        _ = try render(mixer, frames: 64)
        let afterPast = controlMediaPosition(deck)
        XCTAssertEqual(afterPast - pastMedia, 32.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(deck.clock()).playbackRate, 0.5, accuracy: 1e-9)
    }

    private func controlMediaPosition(_ deck: DabDeck) -> Double {
        let media = deck.control.mediaPositionFrames
        return media
    }

    func testScheduledRateStepsBeforeStartAndDuplicateOverride() async throws {
        let mixer = makeMixer(declickFrames: 0)
        let deck = try XCTUnwrap(mixer.makeDeck(id: "a"))
        try await prepareDeck(deck, entryID: "a", fixture: "pair_a_lame.mp3")
        deck.setGainEnvelope(DeckGainEnvelope(points: [DeckGainPoint(frame: 0, gain: 1)]))
        deck.setPlaybackRate(0.5, atBusFrame: 200)
        deck.setPlaybackRate(2.0, atBusFrame: 100)
        XCTAssertEqual(deck.playbackRateSteps, [
            DeckPlaybackRatePoint(busFrame: 100, rate: 2.0),
            DeckPlaybackRatePoint(busFrame: 200, rate: 0.5)
        ])
        deck.start()

        _ = try render(mixer, frames: 100)
        XCTAssertEqual(deck.renderedFrame, 100)
        _ = try render(mixer, frames: 100)
        XCTAssertEqual(deck.renderedFrame, 300)
        _ = try render(mixer, frames: 100)
        XCTAssertEqual(deck.renderedFrame, 350)
        XCTAssertEqual(try XCTUnwrap(deck.clock()).playbackRate, 0.5, accuracy: 1e-9)

        deck.setPlaybackRate(1.0, atBusFrame: 200)
        XCTAssertEqual(deck.playbackRateSteps.last, DeckPlaybackRatePoint(busFrame: 200, rate: 1.0))
        _ = try render(mixer, frames: 64)
        // The replacement step at frame 200 is already past and wins from the
        // next rendered frame.
        XCTAssertEqual(deck.renderedFrame, 414)
        XCTAssertEqual(try XCTUnwrap(deck.clock()).playbackRate, 1.0, accuracy: 1e-9)
    }

    func testTwoDecksAtDifferentRatesMixDeterministically() async throws {
        let frames = 512
        func run(
            rateA: Float,
            rateB: Float,
            includeA: Bool,
            includeB: Bool
        ) async throws -> ([Float], [Float], DabMixer, DabDeck, DabDeck) {
            let mixer = makeMixer(declickFrames: 0)
            let deckA = try XCTUnwrap(mixer.makeDeck(id: "a"))
            let deckB = try XCTUnwrap(mixer.makeDeck(id: "b"))
            try await prepareDeck(deckA, entryID: "a", fixture: "pair_a_lame.mp3")
            try await prepareDeck(deckB, entryID: "b", fixture: "pair_b_lame.mp3")
            deckA.playbackRate = rateA
            deckB.playbackRate = rateB
            let unity = DeckGainEnvelope(points: [DeckGainPoint(frame: 0, gain: 1)])
            deckA.setGainEnvelope(unity)
            deckB.setGainEnvelope(unity)
            if includeA { deckA.start() }
            if includeB { deckB.start() }
            let output = try render(mixer, frames: frames)
            return (output.left, output.right, mixer, deckA, deckB)
        }

        let (leftA, rightA, _, _, _) = try await run(
            rateA: 1.08,
            rateB: 1.0,
            includeA: true,
            includeB: false
        )
        let (leftB, rightB, _, _, _) = try await run(
            rateA: 1.08,
            rateB: 1.0,
            includeA: false,
            includeB: true
        )
        let (leftAB, rightAB, mixer, deckA, deckB) = try await run(
            rateA: 1.08,
            rateB: 1.0,
            includeA: true,
            includeB: true
        )
        for index in 0..<frames {
            XCTAssertEqual(leftAB[index], leftA[index] + leftB[index], accuracy: 1e-6)
            XCTAssertEqual(rightAB[index], rightA[index] + rightB[index], accuracy: 1e-6)
        }
        let rateAValue = Double(Float(1.08))
        XCTAssertEqual(
            deckA.renderedFrame,
            Int64(floor(Double(frames) * rateAValue))
        )
        XCTAssertEqual(deckB.renderedFrame, Int64(frames))
        XCTAssertEqual(deckB.currentTime, Double(frames) / 44_100.0, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(deckB.clock()).playbackRate, 1.0, accuracy: 1e-9)
        _ = mixer
    }

    func testNonUnitRatePauseSeekStopUnloadReleaseLifecycle() async throws {
        let mixer = makeMixer(declickFrames: 0)
        let deck = try XCTUnwrap(mixer.makeDeck(id: "a"))
        try await prepareDeck(deck, entryID: "a", fixture: "pair_a_lame.mp3")
        deck.playbackRate = 2.0
        deck.setGainEnvelope(DeckGainEnvelope(points: [DeckGainPoint(frame: 0, gain: 1)]))
        deck.setPlaybackRate(0.5, atBusFrame: 50_000)
        deck.start()
        _ = try render(mixer, frames: 500)
        XCTAssertEqual(deck.renderedFrame, 1_000)

        deck.pause()
        XCTAssertEqual(deck.state, .paused(entryID: "a"))
        let pausedOutput = try render(mixer, frames: 64)
        XCTAssertTrue(pausedOutput.left.allSatisfy { $0 == 0 })
        XCTAssertEqual(deck.renderedFrame, 1_000)
        XCTAssertEqual(deck.playbackRateSteps.count, 1)

        deck.resume()
        _ = try render(mixer, frames: 500)
        XCTAssertEqual(deck.renderedFrame, 2_000)

        deck.seek(to: 0.1)
        XCTAssertTrue(deck.playbackRateSteps.isEmpty)
        XCTAssertEqual(deck.playbackRate, 2.0)
        let resumed = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = deck.state { return id == "a" }
            return false
        }
        XCTAssertTrue(resumed)
        XCTAssertEqual(deck.renderedFrame, 4_410)
        XCTAssertEqual(deck.currentTime, 0.1, accuracy: 1e-6)
        _ = try render(mixer, frames: 500)
        XCTAssertEqual(deck.renderedFrame, 5_410)
        XCTAssertEqual(deck.currentTime, 0.1 + 1_000.0 / 44_100.0, accuracy: 1e-6)

        deck.setPlaybackRate(1.0, atBusFrame: 60_000)
        deck.stop()
        XCTAssertEqual(deck.state, .stopped)
        XCTAssertEqual(deck.renderedFrame, 0)
        XCTAssertTrue(deck.playbackRateSteps.isEmpty)
        XCTAssertEqual(deck.playbackRate, 2.0)

        deck.playbackRate = 0.5
        deck.prepare(AudioEntry(id: "again", source: .file(url: TestFixtures.url("pair_b_lame.mp3"))))
        let ready = await waitUntil(timeout: 5.0) {
            if case .ready(let id) = deck.state { return id == "again" }
            return false
        }
        XCTAssertTrue(ready)
        XCTAssertEqual(deck.playbackRate, 0.5)
        deck.setPlaybackRate(1.0, atBusFrame: 100_000)
        deck.unload()
        XCTAssertEqual(deck.state, .idle)
        XCTAssertTrue(deck.playbackRateSteps.isEmpty)
        XCTAssertEqual(deck.playbackRate, 0.5)
        deck.release()
        XCTAssertEqual(deck.state, .idle)
        XCTAssertNil(mixer.deck("a"))
    }

    func testNaturalEndEventsBusClockAndTap() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let mixer = makeMixer(declickFrames: 0)
        let recorder = MixEventRecorder()
        mixer.delegate = recorder
        let capture = MixTapCapture()
        mixer.audioTap = { left, right, count, rate in
            capture.append(left: left, right: right, count: count, rate: rate)
        }
        let deck = try XCTUnwrap(mixer.makeDeck(id: "a"))
        try await prepareDeck(deck, entryID: "a", fixture: "pair_a_lame.mp3")
        deck.start()
        let rendered = try render(mixer, frames: expected.frameCount)
        // The prepended exact render includes the full fixture; compare all.
        assertSamples(rendered.left, expected.left, accuracy: 1e-6)
        assertSamples(rendered.right, expected.right, accuracy: 1e-6)

        let ended = await waitUntil(timeout: 5.0) {
            if case .ended(let id) = deck.state { return id == "a" }
            return false
        }
        XCTAssertTrue(ended)
        XCTAssertEqual(recorder.endedDeckIDs, ["a"])
        let clock = try XCTUnwrap(deck.clock())
        XCTAssertEqual(clock.renderedTime, deck.duration, accuracy: 0.02)
        XCTAssertFalse(clock.isAdvancing)
        XCTAssertEqual(clock.playbackRate, 0)
        XCTAssertEqual(deck.currentTime, deck.duration, accuracy: 0.02)

        let busClock = try XCTUnwrap(mixer.clock())
        XCTAssertEqual(
            busClock.renderedTime,
            Double(mixer.renderedFrames) / 44_100.0,
            accuracy: 1e-9
        )
        XCTAssertEqual(busClock.outputLatency, 0)
        XCTAssertTrue(busClock.isAdvancing)

        let tap = capture.snapshot
        XCTAssertEqual(tap.rate, 44_100)
        XCTAssertFalse(tap.left.isEmpty)
        XCTAssertEqual(tap.left.count, tap.right.count)
        XCTAssertGreaterThan(tap.left.map { abs($0) }.max() ?? 0, 0.01)
        mixer.audioTap = nil
    }
}
