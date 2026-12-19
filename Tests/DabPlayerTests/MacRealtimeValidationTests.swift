import XCTest
@testable import DabPlayer

private func realtimeNow() -> TimeInterval {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
}

private func requireMacRealtimeValidation() throws {
    guard ProcessInfo.processInfo.environment["DABPLAYER_MAC_REALTIME_VALIDATION"] == "1" else {
        throw XCTSkip(
            "Set DABPLAYER_MAC_REALTIME_VALIDATION=1 to run macOS audio-hardware validation"
        )
    }
}

@MainActor
private final class TimedEventRecorder: DabPlayerDelegate {
    private(set) var events: [PlayerEvent] = []
    private(set) var times: [TimeInterval] = []

    func dabPlayer(_ player: DabPlayer, didEmit event: PlayerEvent) {
        events.append(event)
        times.append(realtimeNow())
    }

    func firstTime(ofEntryChange entryID: String) -> TimeInterval? {
        for (index, event) in events.enumerated() {
            if case .currentEntryChanged(let id) = event, id == entryID {
                return times[index]
            }
        }
        return nil
    }

    var failures: [PlayerError] {
        events.compactMap { event in
            if case .stateChanged(.failed(_, let error)) = event { return error }
            return nil
        }
    }

    var queueEndedCount: Int {
        events.filter { event in
            if case .queueEnded = event { return true }
            return false
        }.count
    }
}

private final class TapCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var callbacks = 0
    private var frames = 0
    private var peak: Float = 0

    func record(left: UnsafePointer<Float>, frameCount: Int) {
        var localPeak: Float = 0
        for index in 0..<frameCount {
            localPeak = max(localPeak, abs(left[index]))
        }
        lock.lock()
        callbacks += 1
        frames += frameCount
        peak = max(peak, localPeak)
        lock.unlock()
    }

    var snapshot: (callbacks: Int, frames: Int, peak: Float) {
        lock.lock()
        defer { lock.unlock() }
        return (callbacks, frames, peak)
    }
}

@MainActor
final class MacRealtimeValidationTests: XCTestCase {
    func testRealtimeLocalPlaybackPacingAndCompletion() async throws {
        try requireMacRealtimeValidation()
        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.05,
                targetBufferDuration: 0.5,
                outputSampleRate: nil,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            )
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let entryID = "rt-local"

        let started = realtimeNow()
        player.play(AudioEntry(
            id: entryID,
            source: .file(url: TestFixtures.url("markers_3s.flac"))
        ))
        let playingResult = await waitForStateOn(player, timeout: 3.0, expectedID: entryID)
        XCTAssertTrue(playingResult.matched)
        let startupLatency = playingResult.latency
        let playingAt = realtimeNow()
        let sampleRate = player.sampleRate
        let framesAtStart = engine.framesRead
        var underrunSamples = 0
        let sampleStart = realtimeNow()
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 10_000_000)
            if engine.lastRenderUnderrun {
                underrunSamples += 1
            }
        }
        let sampleElapsed = realtimeNow() - sampleStart
        let audioElapsed = Double(engine.framesRead - framesAtStart) / sampleRate
        let pacingDrift = audioElapsed - sampleElapsed
        let progressAt = player.currentTime
        let progressLag = progressAt - audioElapsed

        let stoppedResult = await waitForStopped(player, timeout: 6.0)
        XCTAssertTrue(stoppedResult.matched)
        let totalFromPlaying = realtimeNow() - playingAt

        XCTAssertLessThan(startupLatency, 1.0)
        XCTAssertLessThan(abs(pacingDrift), 0.08)
        XCTAssertEqual(underrunSamples, 0)
        // Progress ticks are emitted about every 125 ms on device; allow one
        // timer tick plus scheduling slack between the sampled ring position
        // and the last emitted progress timestamp.
        XCTAssertEqual(progressAt, audioElapsed, accuracy: 0.17)
        XCTAssertEqual(totalFromPlaying, 3.0, accuracy: 0.55)
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
        let finalProgress = try XCTUnwrap(recorder.progressEvents.last)
        XCTAssertEqual(finalProgress.currentTime, 3.0, accuracy: 0.1)
        print(
            "MAC_REALTIME local sampleRate=\(sampleRate) startupMs=\(startupLatency * 1000) "
                + "pacingDriftMs=\(pacingDrift * 1000) underrunSamples=\(underrunSamples) "
                + "progressLagMs=\(progressLag * 1000) progressAtSec=\(progressAt) "
                + "totalPlaybackSec=\(totalFromPlaying) "
                + "totalSincePlaySec=\(realtimeNow() - started)"
        )
    }

    func testRealtimePauseResumeAndProgress() async throws {
        try requireMacRealtimeValidation()
        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 0.5,
                outputSampleRate: nil,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            )
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let entryID = "rt-pause"
        player.play(AudioEntry(id: entryID, source: .file(url: TestFixtures.url("markers_3s.flac"))))
        let playing = await waitForStateOn(player, timeout: 3.0, expectedID: entryID)
        XCTAssertTrue(playing.matched)
        try await Task.sleep(nanoseconds: 300_000_000)
        let beforePause = player.currentTime

        let pauseStarted = realtimeNow()
        player.pause()
        let pauseCall = realtimeNow() - pauseStarted
        XCTAssertEqual(player.state, .paused(entryID: entryID))
        let timeAtPause = player.currentTime
        try await Task.sleep(nanoseconds: 350_000_000)
        let afterPaused = player.currentTime
        XCTAssertEqual(afterPaused, timeAtPause, accuracy: 0.03)

        let resumeStarted = realtimeNow()
        player.resume()
        let resumeCall = realtimeNow() - resumeStarted
        XCTAssertEqual(player.state, .playing(entryID: entryID))
        try await Task.sleep(nanoseconds: 300_000_000)
        let afterResume = player.currentTime
        XCTAssertGreaterThan(afterResume, timeAtPause + 0.2)
        XCTAssertGreaterThan(beforePause, 0.1)

        let stopped = await waitForStopped(player, timeout: 5.0)
        XCTAssertTrue(stopped.matched)
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
        print(
            "MAC_REALTIME pauseResume pauseCallMs=\(pauseCall * 1000) "
                + "resumeCallMs=\(resumeCall * 1000) pausedProgressDriftMs="
                + "\((afterPaused - timeAtPause) * 1000) "
                + "resumedProgressDeltaMs=\((afterResume - timeAtPause) * 1000)"
        )
    }

    func testRealtimeSeekLatencyAndCompletion() async throws {
        try requireMacRealtimeValidation()
        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 0.5,
                outputSampleRate: nil,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            )
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let entryID = "rt-seek"
        player.play(AudioEntry(id: entryID, source: .file(url: TestFixtures.url("markers_3s.flac"))))
        let playing = await waitForStateOn(player, timeout: 3.0, expectedID: entryID)
        XCTAssertTrue(playing.matched)
        try await Task.sleep(nanoseconds: 400_000_000)

        let target = 1.5
        let seekStarted = realtimeNow()
        player.seek(to: target)
        XCTAssertEqual(player.state, .buffering(entryID: entryID))
        let reseeked = await waitForStateOn(player, timeout: 3.0, expectedID: entryID)
        let seekLatency = realtimeNow() - seekStarted
        XCTAssertTrue(reseeked.matched)
        XCTAssertEqual(player.currentTime, target, accuracy: 0.15)
        let timeAfterSeek = player.currentTime
        let stopped = await waitForStopped(player, timeout: 4.0)
        XCTAssertTrue(stopped.matched)
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
        print(
            "MAC_REALTIME seek targetSec=\(target) seekToPlayingMs=\(seekLatency * 1000) "
                + "currentTimeAfterSeek=\(timeAfterSeek) waitAfterSeekSec=\(stopped.latency)"
        )
    }

    func testRealtimeGaplessEntryEventTiming() async throws {
        try requireMacRealtimeValidation()
        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 0.5,
                outputSampleRate: nil,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            )
        )
        let recorder = TimedEventRecorder()
        player.delegate = recorder
        let entryA = AudioEntry(id: "a", source: .file(url: TestFixtures.url("pair_a.flac")))
        let entryB = AudioEntry(id: "b", source: .file(url: TestFixtures.url("pair_b.flac")))
        let started = realtimeNow()
        player.setQueue([entryA, entryB], startingAt: 0)
        let stopped = await waitForStopped(player, timeout: 4.0)
        XCTAssertTrue(stopped.matched)
        let aTime = try XCTUnwrap(recorder.firstTime(ofEntryChange: "a"))
        let bTime = try XCTUnwrap(recorder.firstTime(ofEntryChange: "b"))
        let boundaryDelta = bTime - aTime
        let totalFromFirstEntry = realtimeNow() - aTime
        XCTAssertGreaterThan(boundaryDelta, 0.45)
        XCTAssertLessThan(boundaryDelta, 0.8)
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
        print(
            "MAC_REALTIME gapless entryBoundaryDeltaSec=\(boundaryDelta) "
                + "totalFromFirstEntrySec=\(totalFromFirstEntry) "
                + "launchToStoppedSec=\(realtimeNow() - started)"
        )
    }

    func testRealtimeEffectsTapAndRateSmoke() async throws {
        try requireMacRealtimeValidation()
        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 0.5,
                outputSampleRate: nil,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            )
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let tapCounter = TapCounter()
        player.audioTap = { left, _, frameCount, _ in
            tapCounter.record(left: left, frameCount: frameCount)
        }
        player.equalizerBands = [EqualizerBand(frequency: 1_000, bandwidth: 1, gain: -3)]
        let entryID = "rt-effects"
        player.play(AudioEntry(id: entryID, source: .file(url: TestFixtures.url("markers_3s.flac"))))
        let playing = await waitForStateOn(player, timeout: 3.0, expectedID: entryID)
        XCTAssertTrue(playing.matched)
        try await Task.sleep(nanoseconds: 250_000_000)

        player.equalizerBands = [EqualizerBand(frequency: 1_000, bandwidth: 1, gain: -9)]
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(player.state, .playing(entryID: entryID))
        let beforeRate = tapCounter.snapshot

        player.rate = 1.25
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(player.state, .playing(entryID: entryID))
        let atRate = tapCounter.snapshot
        XCTAssertGreaterThan(atRate.frames, beforeRate.frames)

        player.rate = 1.0
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(player.state, .playing(entryID: entryID))
        let afterRate = tapCounter.snapshot
        XCTAssertGreaterThan(afterRate.frames, atRate.frames)
        player.stop(clearQueue: true)
        XCTAssertEqual(player.state, .stopped)
        XCTAssertTrue(recorder.failures.isEmpty)
        print(
            "MAC_REALTIME effectsTap callbacks=\(afterRate.callbacks) "
                + "frames=\(afterRate.frames) peak=\(afterRate.peak) "
                + "stateAfterRateRewire=playing"
        )
    }

    func testRealtimeRemoteHTTPPlayback() async throws {
        try requireMacRealtimeValidation()
        let server = try LocalTestServer(rateBytesPerSecond: 32_000)
        defer { server.stop() }
        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.05,
                targetBufferDuration: 0.5,
                outputSampleRate: nil,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            )
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let entryID = "rt-remote"
        let url = server.url(for: "pair_a.flac")
        player.play(AudioEntry(
            id: entryID,
            source: .remote(url: url, headers: ["X-Mac-Realtime-Test": "1"])
        ))
        let started = realtimeNow()
        let playing = await waitForStateOn(player, timeout: 3.0, expectedID: entryID)
        XCTAssertTrue(playing.matched)
        let durationAtPlay = player.duration
        let stopped = await waitForStopped(player, timeout: 3.0)
        XCTAssertTrue(stopped.matched)
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
        print(
            "MAC_REALTIME remoteHTTP startupMs=\(playing.latency * 1000) "
                + "totalWallSec=\(realtimeNow() - started) durationSec=\(durationAtPlay)"
        )
    }

    private func waitForStateOn(
        _ player: DabPlayer,
        timeout: TimeInterval,
        expectedID: String
    ) async -> (latency: TimeInterval, matched: Bool) {
        let start = realtimeNow()
        while realtimeNow() - start < timeout {
            if case .playing(let id) = player.state, id == expectedID {
                return (realtimeNow() - start, true)
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return (realtimeNow() - start, false)
    }

    private func waitForStopped(
        _ player: DabPlayer,
        timeout: TimeInterval
    ) async -> (latency: TimeInterval, matched: Bool) {
        let start = realtimeNow()
        while realtimeNow() - start < timeout {
            if player.state == .stopped {
                return (realtimeNow() - start, true)
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return (realtimeNow() - start, false)
    }
}
