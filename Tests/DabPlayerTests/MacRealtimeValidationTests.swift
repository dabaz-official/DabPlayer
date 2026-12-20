import CoreAudio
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

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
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

private final class StereoTapCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var callbacks = 0
    private var totalFrames = 0
    private var leftOnlyFrames = 0
    private var rightOnlyFrames = 0
    private var dualFrames = 0
    private var maxLeft: Float = 0
    private var maxRight: Float = 0

    func record(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: Int) {
        var localLeftOnly = 0
        var localRightOnly = 0
        var localDual = 0
        var localMaxLeft: Float = 0
        var localMaxRight: Float = 0
        for index in 0..<frameCount {
            let l = left[index]
            let r = right[index]
            let al = abs(l)
            let ar = abs(r)
            localMaxLeft = max(localMaxLeft, al)
            localMaxRight = max(localMaxRight, ar)
            if al > 0.05, ar < 0.01 {
                localLeftOnly += 1
            } else if ar > 0.05, al < 0.01 {
                localRightOnly += 1
            } else if al > 0.05, ar > 0.05 {
                localDual += 1
            }
        }
        lock.lock()
        callbacks += 1
        totalFrames += frameCount
        leftOnlyFrames += localLeftOnly
        rightOnlyFrames += localRightOnly
        dualFrames += localDual
        maxLeft = max(maxLeft, localMaxLeft)
        maxRight = max(maxRight, localMaxRight)
        lock.unlock()
    }

    var snapshot: (
        callbacks: Int,
        totalFrames: Int,
        leftOnlyFrames: Int,
        rightOnlyFrames: Int,
        dualFrames: Int,
        maxLeft: Float,
        maxRight: Float
    ) {
        lock.lock()
        defer { lock.unlock() }
        return (
            callbacks,
            totalFrames,
            leftOnlyFrames,
            rightOnlyFrames,
            dualFrames,
            maxLeft,
            maxRight
        )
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
        try await Task.sleep(nanoseconds: 400_000_000)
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

    func testRealtimeRouteSwitchDuringPlayback() async throws {
        try requireMacRealtimeValidation()
        let originalOutput = routeDefaultOutputDevice()
        let outputs = routeOutputDevices().filter { routeOutputChannels($0) > 0 }
        guard let builtIn = outputs.first(where: {
            routeTransport($0) == kAudioDeviceTransportTypeBuiltIn
        }), let bluetooth = outputs.first(where: {
            routeTransport($0) == kAudioDeviceTransportTypeBluetooth
                || routeTransport($0) == kAudioDeviceTransportTypeBluetoothLE
        }) else {
            throw XCTSkip("Route-switch validation requires built-in and Bluetooth output devices")
        }
        defer { _ = routeSetDefaultOutputDevice(originalOutput) }
        XCTAssertEqual(routeSetDefaultOutputDevice(builtIn), noErr)
        try await Task.sleep(nanoseconds: 500_000_000)

        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 0.5,
                outputSampleRate: nil,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            )
        )
        defer { player.stop(clearQueue: true) }
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let tapCounter = TapCounter()
        player.audioTap = { left, _, frameCount, _ in
            tapCounter.record(left: left, frameCount: frameCount)
        }
        player.equalizerBands = [EqualizerBand(frequency: 1_000, bandwidth: 1, gain: -3)]
        let configCounter = LockedCounter()
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine.engine,
            queue: nil
        ) { _ in
            configCounter.increment()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let entryID = "rt-route"
        player.play(AudioEntry(
            id: entryID,
            source: .file(url: TestFixtures.url("markers_15s_lame.mp3"))
        ))
        let playing = await waitForStateOn(player, timeout: 3.0, expectedID: entryID)
        XCTAssertTrue(playing.matched)
        try await Task.sleep(nanoseconds: 500_000_000)
        let tapBefore = tapCounter.snapshot.callbacks

        let toBluetooth = await switchOutputAndWaitForResume(
            target: bluetooth,
            player: player,
            engine: engine,
            configCounter: configCounter
        )
        XCTAssertNotNil(toBluetooth)
        XCTAssertEqual(player.state, .playing(entryID: entryID))
        XCTAssertFalse(engine.lastRenderUnderrun)
        XCTAssertTrue(recorder.failures.isEmpty)
        try await Task.sleep(nanoseconds: 100_000_000)
        let tapAfterBluetooth = tapCounter.snapshot.callbacks
        XCTAssertGreaterThan(tapAfterBluetooth, tapBefore)

        let toBuiltIn = await switchOutputAndWaitForResume(
            target: builtIn,
            player: player,
            engine: engine,
            configCounter: configCounter
        )
        XCTAssertNotNil(toBuiltIn)
        XCTAssertEqual(player.state, .playing(entryID: entryID))
        XCTAssertFalse(engine.lastRenderUnderrun)
        XCTAssertTrue(recorder.failures.isEmpty)
        try await Task.sleep(nanoseconds: 150_000_000)
        let tapAfterBuiltIn = tapCounter.snapshot.callbacks
        XCTAssertGreaterThan(tapAfterBuiltIn, tapAfterBluetooth)
        let finalCurrentTime = player.currentTime
        XCTAssertGreaterThan(finalCurrentTime, 0.8)
        player.stop(clearQueue: true)
        _ = routeSetDefaultOutputDevice(originalOutput)
        try await Task.sleep(nanoseconds: 500_000_000)
        print(
            "MAC_REALTIME routeSwitch builtIn=\"\(routeName(builtIn))\"@"
                + "\(routeNominalSampleRate(builtIn)) bluetooth=\"\(routeName(bluetooth))\"@"
                + "\(routeNominalSampleRate(bluetooth)) "
                + "btResumeMs=\(toBluetooth?.totalMs ?? -1) "
                + "btRestartMs=\(toBluetooth?.restartMs ?? -1) "
                + "builtInResumeMs=\(toBuiltIn?.totalMs ?? -1) "
                + "builtInRestartMs=\(toBuiltIn?.restartMs ?? -1) "
                + "tapCallbacks=\(tapAfterBuiltIn) currentTimeSec=\(finalCurrentTime) "
                + "configChanges=\(configCounter.count) failures=\(recorder.failures.count)"
        )
    }

    func testRealtimeStereoSpatialProbe() async throws {
        try requireMacRealtimeValidation()
        let output = routeDefaultOutputDevice()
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
        let counter = StereoTapCounter()
        player.audioTap = { left, right, frameCount, _ in
            counter.record(left: left, right: right, frameCount: frameCount)
        }
        let entryID = "rt-stereo"
        player.play(AudioEntry(
            id: entryID,
            source: .file(url: TestFixtures.url("stereo_pan.flac"))
        ))
        let playing = await waitForStateOn(player, timeout: 3.0, expectedID: entryID)
        XCTAssertTrue(playing.matched)
        let stopped = await waitForStopped(player, timeout: 6.0)
        XCTAssertTrue(stopped.matched)
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
        let snapshot = counter.snapshot
        XCTAssertGreaterThan(snapshot.leftOnlyFrames, 20_000)
        XCTAssertGreaterThan(snapshot.rightOnlyFrames, 20_000)
        XCTAssertGreaterThan(snapshot.dualFrames, 40_000)
        XCTAssertGreaterThan(snapshot.maxLeft, 0.2)
        XCTAssertGreaterThan(snapshot.maxRight, 0.2)
        let route = routeName(output)
        let transport = String(format: "0x%08X", routeTransport(output))
        let rate = player.sampleRate
        let callbacks = snapshot.callbacks
        let totalFrames = snapshot.totalFrames
        let leftOnly = snapshot.leftOnlyFrames
        let rightOnly = snapshot.rightOnlyFrames
        let dual = snapshot.dualFrames
        let maxLeft = snapshot.maxLeft
        let maxRight = snapshot.maxRight
        print(
            "MAC_REALTIME stereoProbe route=\"\(route)\" transport=\(transport) "
                + "sampleRate=\(rate) callbacks=\(callbacks) totalFrames=\(totalFrames) "
                + "leftOnlyFrames=\(leftOnly) rightOnlyFrames=\(rightOnly) "
                + "dualFrames=\(dual) maxLeft=\(maxLeft) maxRight=\(maxRight) "
                + "sequence=left440,right660,dual,swapped"
        )
    }

    func testRealtimeClockTracksRenderedAndAudibleTimeline() async throws {
        try requireMacRealtimeValidation()
        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 0.5,
                outputSampleRate: nil,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            )
        )
        defer { player.stop(clearQueue: true) }
        let recorder = EventRecorder()
        player.delegate = recorder
        let entryID = "rt-clock"
        player.play(AudioEntry(
            id: entryID,
            source: .file(url: TestFixtures.url("markers_3s.flac"))
        ))
        let playing = await waitForStateOn(player, timeout: 3.0, expectedID: entryID)
        XCTAssertTrue(playing.matched)
        try await Task.sleep(nanoseconds: 350_000_000)

        let now = realtimeNow()
        let clock = try XCTUnwrap(player.clock())
        XCTAssertTrue(clock.isAdvancing)
        XCTAssertEqual(clock.playbackRate, 1.0, accuracy: 0.01)
        XCTAssertEqual(clock.duration, 3.0, accuracy: 0.02)
        XCTAssertGreaterThan(clock.outputLatency, 0)
        XCTAssertEqual(clock.outputLatency, player.engine?.currentClockSnapshot().outputLatency ?? -1, accuracy: 1e-12)

        let renderedNow = clock.renderedTime(atHostTime: now)
        let audibleNow = clock.audibleTime(atHostTime: now)
        XCTAssertEqual(
            audibleNow,
            clock.renderedTime(atHostTime: now - clock.outputLatency),
            accuracy: 1e-12
        )
        XCTAssertLessThanOrEqual(audibleNow, renderedNow)
        if renderedNow > clock.outputLatency + 0.05, renderedNow < clock.duration - 0.05 {
            XCTAssertEqual(
                renderedNow - audibleNow,
                clock.outputLatency,
                accuracy: 0.002
            )
        }
        let ringTime = Double(player.engine?.framesRead ?? 0) / player.sampleRate
        XCTAssertEqual(clock.renderedTime, ringTime, accuracy: 0.06)
        player.pause()
        let paused = try XCTUnwrap(player.clock())
        XCTAssertFalse(paused.isAdvancing)
        XCTAssertEqual(paused.playbackRate, 0)
        try await Task.sleep(nanoseconds: 150_000_000)
        let stillPaused = try XCTUnwrap(player.clock())
        XCTAssertEqual(stillPaused.renderedTime, paused.renderedTime, accuracy: 1e-9)
        XCTAssertEqual(recorder.failures.count, 0)
        print(
            "MAC_REALTIME clock renderedNow=\(renderedNow) audibleNow=\(audibleNow) "
                + "outputLatencyMs=\(clock.outputLatency * 1000) ringTime=\(ringTime) "
                + "pausedAt=\(paused.renderedTime)"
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

    private func switchOutputAndWaitForResume(
        target: AudioDeviceID,
        player: DabPlayer,
        engine: PlaybackEngine,
        configCounter: LockedCounter
    ) async -> (totalMs: TimeInterval, restartMs: TimeInterval)? {
        let baselineChanges = configCounter.count
        let switchStart = realtimeNow()
        guard routeSetDefaultOutputDevice(target) == noErr else { return nil }
        while realtimeNow() - switchStart < 3.0 {
            if configCounter.count > baselineChanges { break }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        guard configCounter.count > baselineChanges else { return nil }
        let stoppedAt = realtimeNow()
        let stoppedFrames = engine.framesRead
        let minimumAdvance = UInt64(max(1_024, Int(player.sampleRate * 0.1)))
        while realtimeNow() - stoppedAt < 3.0 {
            if engine.engine.isRunning, engine.framesRead >= stoppedFrames + minimumAdvance {
                let resumedAt = realtimeNow()
                return (
                    totalMs: (resumedAt - switchStart) * 1_000,
                    restartMs: (resumedAt - stoppedAt) * 1_000
                )
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return nil
    }
}

private func routeAddress(
    _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: scope,
        mElement: kAudioObjectPropertyElementMain
    )
}

private func routeDefaultOutputDevice() -> AudioDeviceID {
    var device = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var addr = routeAddress(kAudioHardwarePropertyDefaultOutputDevice)
    AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &addr,
        0,
        nil,
        &size,
        &device
    )
    return device
}

private func routeOutputDevices() -> [AudioDeviceID] {
    var addr = routeAddress(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(
        AudioObjectID(kAudioObjectSystemObject),
        &addr,
        0,
        nil,
        &size
    )
    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    var ids = [AudioDeviceID](repeating: 0, count: count)
    AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &addr,
        0,
        nil,
        &size,
        &ids
    )
    return ids
}

private func routeName(_ id: AudioDeviceID) -> String {
    var addr = routeAddress(kAudioObjectPropertyName)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
    return value?.takeRetainedValue() as String? ?? "?"
}

private func routeOutputChannels(_ id: AudioDeviceID) -> Int {
    var addr = routeAddress(
        kAudioDevicePropertyStreamConfiguration,
        scope: kAudioObjectPropertyScopeOutput
    )
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size)
    let raw = UnsafeMutableRawPointer.allocate(
        byteCount: Int(size),
        alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { raw.deallocate() }
    AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw)
    let list = UnsafeMutableAudioBufferListPointer(
        raw.assumingMemoryBound(to: AudioBufferList.self)
    )
    return list.reduce(0) { $0 + Int($1.mNumberChannels) }
}

private func routeTransport(_ id: AudioDeviceID) -> UInt32 {
    var addr = routeAddress(kAudioDevicePropertyTransportType)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
    return value
}

private func routeNominalSampleRate(_ id: AudioDeviceID) -> Double {
    var addr = routeAddress(kAudioDevicePropertyNominalSampleRate)
    var value: Float64 = 0
    var size = UInt32(MemoryLayout<Float64>.size)
    AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
    return value
}

@discardableResult
private func routeSetDefaultOutputDevice(_ id: AudioDeviceID) -> OSStatus {
    var device = id
    let size = UInt32(MemoryLayout<AudioDeviceID>.size)
    for selector in [
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioHardwarePropertyDefaultSystemOutputDevice,
    ] {
        var addr = routeAddress(selector)
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            size,
            &device
        )
        if status != noErr { return status }
    }
    return noErr
}
