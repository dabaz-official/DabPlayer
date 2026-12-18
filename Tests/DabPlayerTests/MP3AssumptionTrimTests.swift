import XCTest
@testable import DabPlayer

@MainActor
final class MP3AssumptionTrimTests: XCTestCase {
    private let untrimmedFixture = "pair_a_no_lame_header.mp3"
    private let untrimmedFixtureB = "pair_b_no_lame_header.mp3"
    private let assumedLeadingDelay = 576
    private let sourceFrames = 22_050

    private func configuration(assumeEncoderDelay: Bool) -> DabPlayerConfiguration {
        DabPlayerConfiguration(
            startupBufferDuration: 0.02,
            targetBufferDuration: 1.1,
            assumeEncoderDelay: assumeEncoderDelay,
            outputSampleRate: 44_100,
            retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
        )
    }

    private func trimmedReference(_ fixture: String) throws -> StereoSamples {
        let raw = try decodeReferenceFixture(fixture)
        XCTAssertEqual(raw.frameCount, 24_192)
        let start = assumedLeadingDelay
        let end = start + sourceFrames
        return StereoSamples(
            left: Array(raw.left[start..<end]),
            right: Array(raw.right[start..<end])
        )
    }

    func testAssumeEncoderDelayWithoutExpectedDurationTrimsLeadingOnly() async throws {
        let raw = try decodeReferenceFixture(untrimmedFixture)
        XCTAssertEqual(raw.frameCount, 24_192)
        let expectedLeft = Array(raw.left[assumedLeadingDelay..<raw.frameCount])
        let expectedRight = Array(raw.right[assumedLeadingDelay..<raw.frameCount])
        let player = DabPlayer(configuration: configuration(assumeEncoderDelay: true), mode: .manualRendering)
        let engine = try XCTUnwrap(player.engine)
        let recorder = EventRecorder()
        player.delegate = recorder
        player.play(AudioEntry(id: "u", source: .file(url: TestFixtures.url(untrimmedFixture))))

        let playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "u" }
            return false
        }
        XCTAssertTrue(playing)
        let buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(expectedLeft.count)
        }
        XCTAssertTrue(buffered)
        XCTAssertEqual(player.duration, Double(expectedLeft.count) / 44_100, accuracy: 0.02)
        let rendered = try renderFrames(player, count: expectedLeft.count)
        XCTAssertEqual(rendered.left, expectedLeft)
        XCTAssertEqual(rendered.right, expectedRight)
        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testAssumeEncoderDelayWithExpectedDurationTrimsTrailingPaddingExactly() async throws {
        let expected = try trimmedReference(untrimmedFixture)
        let player = DabPlayer(configuration: configuration(assumeEncoderDelay: true), mode: .manualRendering)
        let engine = try XCTUnwrap(player.engine)
        let recorder = EventRecorder()
        player.delegate = recorder
        let entry = AudioEntry(
            id: "u",
            source: .file(url: TestFixtures.url(untrimmedFixture)),
            expectedDuration: 0.5
        )
        player.play(entry)
        let playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "u" }
            return false
        }
        XCTAssertTrue(playing)
        let buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(expected.frameCount)
        }
        XCTAssertTrue(buffered)
        XCTAssertEqual(player.duration, 0.5, accuracy: 0.001)
        let rendered = try renderFrames(player, count: expected.frameCount)
        XCTAssertEqual(rendered.left, expected.left)
        XCTAssertEqual(rendered.right, expected.right)
        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
        let finalProgress = try XCTUnwrap(recorder.progressEvents.last)
        XCTAssertEqual(finalProgress.currentTime, 0.5, accuracy: 0.001)
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testAssumeEncoderDelayDisabledLeavesRawUntrimmedTimeline() async throws {
        let raw = try decodeReferenceFixture(untrimmedFixture)
        XCTAssertEqual(raw.frameCount, 24_192)
        let player = DabPlayer(configuration: configuration(assumeEncoderDelay: false), mode: .manualRendering)
        let engine = try XCTUnwrap(player.engine)
        player.play(AudioEntry(
            id: "u",
            source: .file(url: TestFixtures.url(untrimmedFixture)),
            expectedDuration: 0.5
        ))
        let playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "u" }
            return false
        }
        XCTAssertTrue(playing)
        let buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(raw.frameCount)
        }
        XCTAssertTrue(buffered)
        XCTAssertEqual(player.duration, Double(raw.frameCount) / 44_100, accuracy: 0.02)
        let rendered = try renderFrames(player, count: raw.frameCount)
        XCTAssertEqual(rendered.left, raw.left)
        XCTAssertEqual(rendered.right, raw.right)
        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
    }

    func testAssumeEncoderDelayDoesNotDoubleTrimTaggedMP3() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        XCTAssertEqual(expected.frameCount, 22_050)
        let player = DabPlayer(configuration: configuration(assumeEncoderDelay: true), mode: .manualRendering)
        let engine = try XCTUnwrap(player.engine)
        let entry = AudioEntry(
            id: "tagged",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3")),
            expectedDuration: 0.5
        )
        player.play(entry)
        let playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "tagged" }
            return false
        }
        XCTAssertTrue(playing)
        let buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(expected.frameCount)
        }
        XCTAssertTrue(buffered)
        XCTAssertEqual(player.duration, 0.5, accuracy: 0.02)
        let rendered = try renderFrames(player, count: expected.frameCount)
        XCTAssertEqual(rendered.left, expected.left)
        XCTAssertEqual(rendered.right, expected.right)
        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
    }

    func testAssumeEncoderDelaySeekUsesTrimmedTimeline() async throws {
        let expected = try trimmedReference(untrimmedFixture)
        let player = DabPlayer(configuration: configuration(assumeEncoderDelay: true), mode: .manualRendering)
        let engine = try XCTUnwrap(player.engine)
        let recorder = EventRecorder()
        player.delegate = recorder
        let entry = AudioEntry(
            id: "u",
            source: .file(url: TestFixtures.url(untrimmedFixture)),
            expectedDuration: 0.5
        )
        player.play(entry)
        var ready = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "u" }
            return false
        }
        XCTAssertTrue(ready)
        ready = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(expected.frameCount)
        }
        XCTAssertTrue(ready)
        let first = try renderFrames(player, count: 4_096)
        XCTAssertEqual(first.left, Array(expected.left[0..<4_096]))

        player.seek(to: 0.25)
        XCTAssertEqual(player.state, .buffering(entryID: "u"))
        let playingAfterSeek = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "u" }
            return false
        }
        XCTAssertTrue(playingAfterSeek)
        let targetFrame = Int((0.25 * 44_100).rounded())
        let remaining = expected.frameCount - targetFrame
        ready = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(remaining)
        }
        XCTAssertTrue(ready)
        let rest = try renderFrames(player, count: remaining)
        XCTAssertEqual(rest.left, Array(expected.left[targetFrame..<expected.frameCount]))
        XCTAssertEqual(rest.right, Array(expected.right[targetFrame..<expected.frameCount]))
        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testAssumeEncoderDelayMakesUntaggedQueueJoinSampleExact() async throws {
        let expectedA = try trimmedReference(untrimmedFixture)
        let expectedB = try trimmedReference(untrimmedFixtureB)
        let player = DabPlayer(configuration: configuration(assumeEncoderDelay: true), mode: .manualRendering)
        let engine = try XCTUnwrap(player.engine)
        let recorder = EventRecorder()
        player.delegate = recorder
        let entryA = AudioEntry(
            id: "a",
            source: .file(url: TestFixtures.url(untrimmedFixture)),
            expectedDuration: 0.5
        )
        let entryB = AudioEntry(
            id: "b",
            source: .file(url: TestFixtures.url(untrimmedFixtureB)),
            expectedDuration: 0.5
        )
        player.setQueue([entryA, entryB], startingAt: 0)
        var ready = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "a" }
            return false
        }
        XCTAssertTrue(ready)
        ready = await waitUntil(timeout: 5.0) { player.hasReadyPreloadedNext }
        XCTAssertTrue(ready)
        XCTAssertEqual(player.preloadedNextEntryID, "b")

        for index in 0..<5 {
            let start = index * 4_096
            let chunk = try engine.renderOffline(maxFrames: 4_096)
            XCTAssertEqual(chunk.left, Array(expectedA.left[start..<(start + 4_096)]))
        }
        let crossing = try engine.renderOffline(maxFrames: 4_096)
        XCTAssertEqual(
            crossing.left,
            Array(expectedA.left[20_480..<22_050]) + Array(expectedB.left[0..<2_526])
        )
        let switched = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "b" }
            return false
        }
        XCTAssertTrue(switched)
        let rest = try renderFrames(player, count: expectedB.frameCount - 2_526)
        XCTAssertEqual(rest.left, Array(expectedB.left[2_526..<expectedB.frameCount]))
        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(recorder.entryChangeIDs, ["a", "b", nil])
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
}
