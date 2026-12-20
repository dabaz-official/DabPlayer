import XCTest
@testable import DabPlayer

@MainActor
final class PlayerClockTests: XCTestCase {
    private func manualConfiguration() -> DabPlayerConfiguration {
        DabPlayerConfiguration(
            startupBufferDuration: 0.02,
            targetBufferDuration: 1.1,
            outputSampleRate: 44_100,
            retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
        )
    }

    private func renderFrames(_ player: DabPlayer, count: Int) throws {
        let engine = try XCTUnwrap(player.engine)
        var rendered = 0
        while rendered < count {
            let remaining = count - rendered
            let chunk = try engine.renderOffline(maxFrames: min(4_096, remaining))
            XCTAssertEqual(chunk.frameCount, min(4_096, remaining))
            rendered += chunk.frameCount
        }
    }

    func testManualRenderingClockIsLinearWithZeroLatency() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let engine = try XCTUnwrap(player.engine)
        player.play(AudioEntry(id: "clock", source: .file(url: TestFixtures.url("pair_a_lame.mp3"))))

        let playing = await waitUntil {
            if case .playing(let id) = player.state { return id == "clock" }
            return false
        }
        XCTAssertTrue(playing)
        let buffered = await waitUntil {
            engine.framesWritten >= UInt64(expected.frameCount)
        }
        XCTAssertTrue(buffered)

        let initial = try XCTUnwrap(player.clock())
        XCTAssertEqual(initial.outputLatency, 0)
        XCTAssertEqual(initial.duration, 0.5, accuracy: 0.02)
        XCTAssertEqual(initial.playbackRate, 1.0, accuracy: 1e-9)
        XCTAssertTrue(initial.isAdvancing)
        XCTAssertEqual(initial.renderedTime, 0, accuracy: 1e-9)

        let renderedFrames = 4_410
        try renderFrames(player, count: renderedFrames)
        let clock = try XCTUnwrap(player.clock())
        let expectedTime = Double(renderedFrames) / 44_100
        XCTAssertEqual(clock.renderedTime, expectedTime, accuracy: 1e-9)
        XCTAssertEqual(clock.outputLatency, 0)
        XCTAssertEqual(clock.playbackRate, 1.0, accuracy: 1e-9)
        XCTAssertTrue(clock.isAdvancing)
        XCTAssertEqual(clock.duration, 0.5, accuracy: 0.02)

        let forward = clock.referenceHostTime + 0.1
        let renderedAtForward = try XCTUnwrap(player.renderedTime(atHostTime: forward))
        XCTAssertEqual(renderedAtForward, expectedTime + 0.1, accuracy: 1e-9)
        let renderedAtLater = try XCTUnwrap(player.renderedTime(atHostTime: forward + 0.05))
        XCTAssertEqual(renderedAtLater - renderedAtForward, 0.05, accuracy: 1e-9)
        let audibleAtForward = try XCTUnwrap(player.audibleTime(atHostTime: forward))
        XCTAssertEqual(audibleAtForward, renderedAtForward, accuracy: 1e-9)

        // Known duration clamps at the end; time before zero clamps at zero.
        XCTAssertEqual(
            try XCTUnwrap(player.renderedTime(atHostTime: clock.referenceHostTime + 10)),
            clock.duration,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            try XCTUnwrap(player.renderedTime(atHostTime: clock.referenceHostTime - 10)),
            0,
            accuracy: 1e-9
        )

        // Existing 125 ms progress/currentTime behavior remains unchanged.
        try await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(player.currentTime, expectedTime, accuracy: 0.01)
        player.stop(clearQueue: true)
        XCTAssertEqual(player.state, .stopped)
    }

    func testAudibleTimeCompensatesOutputLatencyOnce() {
        let clock = PlayerClock(
            renderedTime: 2.0,
            referenceHostTime: 100.0,
            duration: 10.0,
            playbackRate: 1.0,
            outputLatency: 0.25,
            isAdvancing: true
        )
        XCTAssertEqual(clock.renderedTime(atHostTime: 101.0), 3.0, accuracy: 1e-12)
        XCTAssertEqual(clock.audibleTime(atHostTime: 101.0), 2.75, accuracy: 1e-12)
        XCTAssertEqual(clock.audibleTime(atHostTime: 100.0), 1.75, accuracy: 1e-12)

        // At non-unit rate, output latency is wall time: audio heard now was
        // rendered latency seconds earlier on the same timeline rate.
        let fast = PlayerClock(
            renderedTime: 2.0,
            referenceHostTime: 100.0,
            duration: 10.0,
            playbackRate: 2.0,
            outputLatency: 0.25,
            isAdvancing: true
        )
        XCTAssertEqual(fast.renderedTime(atHostTime: 101.0), 4.0, accuracy: 1e-12)
        XCTAssertEqual(fast.audibleTime(atHostTime: 101.0), 3.5, accuracy: 1e-12)

        // Frozen clocks do not extrapolate; latency does not move them.
        let frozen = PlayerClock(
            renderedTime: 2.0,
            referenceHostTime: 100.0,
            duration: 10.0,
            playbackRate: 0,
            outputLatency: 0.25,
            isAdvancing: false
        )
        XCTAssertEqual(frozen.renderedTime(atHostTime: 105.0), 2.0, accuracy: 1e-12)
        XCTAssertEqual(frozen.audibleTime(atHostTime: 105.0), 2.0, accuracy: 1e-12)

        // Unknown duration means no upper clamp.
        let live = PlayerClock(
            renderedTime: 5.0,
            referenceHostTime: 10.0,
            duration: 0,
            playbackRate: 1.0,
            outputLatency: 0,
            isAdvancing: true
        )
        XCTAssertEqual(live.renderedTime(atHostTime: 15.0), 10.0, accuracy: 1e-12)
    }

    func testPauseFreezesSeekAndEntrySwitchResetClock() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let engine = try XCTUnwrap(player.engine)
        player.play(AudioEntry(id: "a", source: .file(url: TestFixtures.url("pair_a_lame.mp3"))))
        var ready = await waitUntil {
            if case .playing(let id) = player.state { return id == "a" }
            return false
        }
        XCTAssertTrue(ready)
        ready = await waitUntil { engine.framesWritten >= UInt64(expected.frameCount) }
        XCTAssertTrue(ready)

        try renderFrames(player, count: 4_096)
        player.pause()
        XCTAssertEqual(player.state, .paused(entryID: "a"))
        let paused = try XCTUnwrap(player.clock())
        let pausedPosition = Double(4_096) / 44_100
        XCTAssertFalse(paused.isAdvancing)
        XCTAssertEqual(paused.playbackRate, 0)
        XCTAssertEqual(paused.renderedTime, pausedPosition, accuracy: 1e-9)
        XCTAssertEqual(
            paused.renderedTime(atHostTime: paused.referenceHostTime + 10),
            pausedPosition,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            try XCTUnwrap(player.renderedTime(atHostTime: paused.referenceHostTime + 10)),
            pausedPosition,
            accuracy: 1e-9
        )

        try await Task.sleep(nanoseconds: 50_000_000)
        let stillPaused = try XCTUnwrap(player.clock())
        XCTAssertEqual(stillPaused.renderedTime, pausedPosition, accuracy: 1e-9)
        XCTAssertFalse(stillPaused.isAdvancing)
        XCTAssertEqual(stillPaused.playbackRate, 0)

        // Seeking while paused resets the anchor immediately to the new base.
        player.seek(to: 0.25)
        XCTAssertEqual(player.state, .buffering(entryID: "a"))
        let seekSettled = await waitUntil {
            if case .paused(let id) = player.state { return id == "a" }
            return false
        }
        XCTAssertTrue(seekSettled)
        let seekedPaused = try XCTUnwrap(player.clock())
        XCTAssertEqual(seekedPaused.renderedTime, 0.25, accuracy: 0.001)
        XCTAssertFalse(seekedPaused.isAdvancing)
        XCTAssertEqual(seekedPaused.playbackRate, 0)
        XCTAssertEqual(
            seekedPaused.renderedTime(atHostTime: seekedPaused.referenceHostTime + 2),
            0.25,
            accuracy: 0.001
        )

        // Resume advances from the seek base.
        player.resume()
        XCTAssertEqual(player.state, .playing(entryID: "a"))
        try renderFrames(player, count: 441)
        let resumed = try XCTUnwrap(player.clock())
        XCTAssertTrue(resumed.isAdvancing)
        XCTAssertEqual(resumed.playbackRate, 1.0, accuracy: 1e-9)
        XCTAssertEqual(resumed.renderedTime, 0.25 + 441.0 / 44_100.0, accuracy: 1e-6)

        // Seek while playing resets immediately to the requested position.
        player.seek(to: 0.1)
        let playingAfterSeek = await waitUntil {
            if case .playing(let id) = player.state { return id == "a" }
            return false
        }
        XCTAssertTrue(playingAfterSeek)
        let seekedPlaying = try XCTUnwrap(player.clock())
        XCTAssertEqual(seekedPlaying.renderedTime, 0.1, accuracy: 0.001)
        XCTAssertTrue(seekedPlaying.isAdvancing)
        XCTAssertEqual(seekedPlaying.playbackRate, 1.0, accuracy: 1e-9)
        player.stop(clearQueue: true)
        XCTAssertEqual(player.state, .stopped)
        let stoppedClock = try XCTUnwrap(player.clock())
        XCTAssertFalse(stoppedClock.isAdvancing)
        XCTAssertEqual(stoppedClock.playbackRate, 0)
        XCTAssertEqual(stoppedClock.renderedTime, 0, accuracy: 1e-9)

        // Queue entry switch resets to the new entry's timeline.
        let queuePlayer = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let queueEngine = try XCTUnwrap(queuePlayer.engine)
        let entryA = AudioEntry(id: "qa", source: .file(url: TestFixtures.url("pair_a_lame.mp3")))
        let entryB = AudioEntry(id: "qb", source: .file(url: TestFixtures.url("pair_b_lame.mp3")))
        queuePlayer.setQueue([entryA, entryB], startingAt: 0)
        ready = await waitUntil {
            if case .playing(let id) = queuePlayer.state { return id == "qa" }
            return false
        }
        XCTAssertTrue(ready)
        ready = await waitUntil { queueEngine.framesWritten >= UInt64(expected.frameCount) }
        XCTAssertTrue(ready)
        try renderFrames(queuePlayer, count: 2_048)
        let beforeSwitch = try XCTUnwrap(queuePlayer.clock())
        XCTAssertEqual(beforeSwitch.renderedTime, Double(2_048) / 44_100, accuracy: 1e-9)

        queuePlayer.skipToNext()
        let switched = await waitUntil {
            if case .playing(let id) = queuePlayer.state { return id == "qb" }
            return false
        }
        XCTAssertTrue(switched)
        let afterSwitch = try XCTUnwrap(queuePlayer.clock())
        XCTAssertEqual(afterSwitch.duration, 0.5, accuracy: 0.02)
        XCTAssertEqual(afterSwitch.renderedTime, 0, accuracy: 0.001)
        XCTAssertTrue(afterSwitch.isAdvancing)
        queuePlayer.stop(clearQueue: true)
    }

    func testGaplessBoundaryResetsClockAtRenderCallback() async throws {
        let expectedA = try decodeReferenceFixture("pair_a_lame.mp3")
        let expectedB = try decodeReferenceFixture("pair_b_lame.mp3")
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let engine = try XCTUnwrap(player.engine)
        let entryA = AudioEntry(id: "a", source: .file(url: TestFixtures.url("pair_a_lame.mp3")))
        let entryB = AudioEntry(id: "b", source: .file(url: TestFixtures.url("pair_b_lame.mp3")))
        player.setQueue([entryA, entryB], startingAt: 0)
        var ready = await waitUntil {
            if case .playing(let id) = player.state { return id == "a" }
            return false
        }
        XCTAssertTrue(ready)
        ready = await waitUntil(timeout: 5.0) { player.hasReadyPreloadedNext }
        XCTAssertTrue(ready)

        var rendered = 0
        while rendered < expectedA.frameCount {
            let count = min(4_096, expectedA.frameCount - rendered)
            let chunk = try engine.renderOffline(maxFrames: count)
            rendered += chunk.frameCount
        }
        XCTAssertEqual(rendered, expectedA.frameCount)
        let afterA = try XCTUnwrap(player.clock())
        XCTAssertEqual(afterA.duration, 0.5, accuracy: 0.02)
        XCTAssertEqual(afterA.renderedTime, 0.5, accuracy: 0.02)

        // The next render crosses into B inside the callback. The clock anchor
        // must already belong to B without waiting for a progress tick.
        let intoB = 2_048
        let chunkB = try engine.renderOffline(maxFrames: intoB)
        XCTAssertEqual(chunkB.frameCount, intoB)
        let afterBoundary = try XCTUnwrap(player.clock())
        XCTAssertEqual(afterBoundary.duration, 0.5, accuracy: 0.02)
        XCTAssertEqual(
            afterBoundary.renderedTime,
            Double(intoB) / 44_100,
            accuracy: 1e-9
        )
        XCTAssertTrue(afterBoundary.isAdvancing)
        XCTAssertEqual(afterBoundary.playbackRate, 1.0, accuracy: 1e-9)

        let restB = expectedB.frameCount - intoB
        _ = try renderFrames(player, count: restB)
        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
    }

    func testUnderrunFreezesClockWithoutExtrapolation() throws {
        let sampleRate = 44_100.0
        let engine = try PlaybackEngine(sampleRate: sampleRate, mode: .manualRendering)
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 1_024))
        ring.timelineBaseTime = 0
        ring.timelineDuration = 2.0
        try engine.activate(ring: ring)
        try engine.start()
        engine.publishClockTransition(
            renderedTime: 0,
            duration: 2.0,
            isAdvancing: true,
            playbackRate: 1.0
        )

        // Empty ring: the render callback produces silence and an underrun.
        let underrun = try engine.renderOffline(maxFrames: 256)
        XCTAssertEqual(underrun.frameCount, 256)
        let frozen = engine.currentClockSnapshot()
        XCTAssertFalse(frozen.isAdvancing)
        XCTAssertEqual(frozen.playbackRate, 0)
        XCTAssertEqual(frozen.renderedTime, 0, accuracy: 1e-12)
        XCTAssertEqual(frozen.outputLatency, 0)
        let frozenClock = PlayerClock(
            renderedTime: frozen.renderedTime,
            referenceHostTime: frozen.referenceHostTime,
            duration: frozen.duration,
            playbackRate: frozen.playbackRate,
            outputLatency: frozen.outputLatency,
            isAdvancing: frozen.isAdvancing
        )
        XCTAssertEqual(
            frozenClock.renderedTime(atHostTime: frozen.referenceHostTime + 1.0),
            0,
            accuracy: 1e-12
        )

        // Data resumes: the anchor advances again.
        let frames = 512
        let left = (0..<frames).map { Float($0) * 0.001 }
        let right = left.map { $0 + 0.5 }
        _ = left.withUnsafeBufferPointer { lb in
            right.withUnsafeBufferPointer { rb in
                ring.write(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: frames)
            }
        }
        let resumed = try engine.renderOffline(maxFrames: 512)
        XCTAssertEqual(resumed.frameCount, 512)
        let advancing = engine.currentClockSnapshot()
        XCTAssertTrue(advancing.isAdvancing)
        XCTAssertEqual(advancing.playbackRate, 1.0, accuracy: 1e-9)
        XCTAssertEqual(advancing.renderedTime, Double(frames) / sampleRate, accuracy: 1e-9)

        // A later underrun keeps the last rendered position, not the requested
        // 256-frame extrapolation.
        _ = try engine.renderOffline(maxFrames: 256)
        let underrunAgain = engine.currentClockSnapshot()
        XCTAssertFalse(underrunAgain.isAdvancing)
        XCTAssertEqual(underrunAgain.playbackRate, 0)
        XCTAssertEqual(underrunAgain.renderedTime, Double(frames) / sampleRate, accuracy: 1e-9)
        let underrunClock = PlayerClock(
            renderedTime: underrunAgain.renderedTime,
            referenceHostTime: underrunAgain.referenceHostTime,
            duration: underrunAgain.duration,
            playbackRate: underrunAgain.playbackRate,
            outputLatency: underrunAgain.outputLatency,
            isAdvancing: underrunAgain.isAdvancing
        )
        XCTAssertEqual(
            underrunClock.renderedTime(atHostTime: underrunAgain.referenceHostTime + 1.0),
            Double(frames) / sampleRate,
            accuracy: 1e-9
        )
    }

    func testNonUnitRateAdvancesTimelineAtConfiguredRate() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let engine = try XCTUnwrap(player.engine)
        player.rate = 2.0
        player.play(AudioEntry(id: "rate", source: .file(url: TestFixtures.url("pair_a_lame.mp3"))))
        let playing = await waitUntil {
            if case .playing(let id) = player.state { return id == "rate" }
            return false
        }
        XCTAssertTrue(playing)
        let buffered = await waitUntil {
            engine.framesWritten >= UInt64(expected.frameCount)
        }
        XCTAssertTrue(buffered)

        let initial = try XCTUnwrap(player.clock())
        XCTAssertEqual(initial.playbackRate, 2.0, accuracy: 1e-9)
        XCTAssertTrue(initial.isAdvancing)
        let delta = 0.05
        XCTAssertEqual(
            initial.renderedTime(atHostTime: initial.referenceHostTime + delta),
            min(initial.duration, initial.renderedTime + delta * 2.0),
            accuracy: 1e-9
        )

        // One buffer settles the time-pitch unit's initial pre-roll.
        try renderFrames(player, count: 2_048)
        let settled = try XCTUnwrap(player.clock())
        XCTAssertEqual(settled.playbackRate, 2.0, accuracy: 1e-9)
        let before = settled.renderedTime
        try renderFrames(player, count: 2_048)
        let after = try XCTUnwrap(player.clock())
        let outputSeconds = Double(2_048) / 44_100
        XCTAssertEqual(after.playbackRate, 2.0, accuracy: 1e-9)
        XCTAssertEqual(
            after.renderedTime - before,
            outputSeconds * 2.0,
            accuracy: 0.001
        )

        // Live rate change updates the clock rate immediately.
        player.rate = 1.0
        let slower = try XCTUnwrap(player.clock())
        XCTAssertEqual(slower.playbackRate, 1.0, accuracy: 1e-9)
        try renderFrames(player, count: 1_024)
        let settledOne = try XCTUnwrap(player.clock())
        XCTAssertEqual(settledOne.playbackRate, 1.0, accuracy: 1e-9)
        let beforeOne = settledOne.renderedTime
        try renderFrames(player, count: 1_024)
        let afterOne = try XCTUnwrap(player.clock())
        XCTAssertEqual(afterOne.playbackRate, 1.0, accuracy: 1e-9)
        XCTAssertEqual(
            afterOne.renderedTime - beforeOne,
            Double(1_024) / 44_100,
            accuracy: 0.001
        )
        player.stop(clearQueue: true)
    }
}
