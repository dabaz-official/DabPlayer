import XCTest
@testable import DabPlayer

private final class ByteSourceFactoryCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

@MainActor
final class DabPlayerTests: XCTestCase {
    private func manualConfiguration(
        startup: TimeInterval = 0.02,
        target: TimeInterval = 1.0,
        retryPolicy: RetryPolicy = RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
    ) -> DabPlayerConfiguration {
        DabPlayerConfiguration(
            startupBufferDuration: startup,
            targetBufferDuration: target,
            outputSampleRate: 44_100,
            retryPolicy: retryPolicy
        )
    }

    private func render(
        _ player: DabPlayer,
        totalFrames: Int,
        chunkSize: Int = 4_096
    ) throws -> StereoSamples {
        let engine = try XCTUnwrap(player.engine)
        var left: [Float] = []
        var right: [Float] = []
        while left.count < totalFrames {
            let remaining = totalFrames - left.count
            let chunk = try engine.renderOffline(maxFrames: min(chunkSize, remaining))
            XCTAssertEqual(chunk.frameCount, min(chunkSize, remaining))
            left.append(contentsOf: chunk.left)
            right.append(contentsOf: chunk.right)
        }
        return StereoSamples(left: left, right: right)
    }

    private func maxAbsDiff(_ lhs: [Float], _ rhs: [Float]) -> Float {
        let count = min(lhs.count, rhs.count)
        var maxDiff: Float = lhs.count == rhs.count ? 0 : .infinity
        for index in 0..<count {
            maxDiff = max(maxDiff, abs(lhs[index] - rhs[index]))
        }
        return maxDiff
    }

    func testLocalMP3AndM4APlaybackThroughManualRendering() async throws {
        let cases = ["pair_a_lame.mp3", "pair_a.m4a", "pair_a.flac"]
        for fixtureName in cases {
            let expected = try decodeReferenceFixture(fixtureName)
            let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
            let recorder = EventRecorder()
            player.delegate = recorder
            let engine = try XCTUnwrap(player.engine)

            player.play(AudioEntry(id: fixtureName, source: .file(url: TestFixtures.url(fixtureName))))
            XCTAssertEqual(player.state, .loading(entryID: fixtureName))
            XCTAssertNil(player.currentEntry)
            XCTAssertTrue(recorder.stateChanges.contains(.loading(entryID: fixtureName)))

            let becamePlaying = await waitUntil {
                if case .playing(let id) = player.state { return id == fixtureName }
                return false
            }
            XCTAssertTrue(becamePlaying, fixtureName)
            XCTAssertEqual(player.currentEntry?.id, fixtureName)
            XCTAssertEqual(player.duration, 0.5, accuracy: 0.02, fixtureName)
            XCTAssertTrue(player.isSeekable, fixtureName)

            let fullyBuffered = await waitUntil {
                engine.framesWritten >= UInt64(expected.frameCount)
            }
            XCTAssertTrue(fullyBuffered, fixtureName)
            XCTAssertEqual(recorder.entryChangeIDs, [fixtureName], fixtureName)

            // Let the progress timer tick once before rendering to verify
            // bufferedTime/progress emission while playing.
            try await Task.sleep(nanoseconds: 160_000_000)
            let progressBeforeRender = try XCTUnwrap(recorder.progressEvents.last, fixtureName)
            XCTAssertEqual(progressBeforeRender.duration, 0.5, accuracy: 0.02, fixtureName)
            XCTAssertEqual(progressBeforeRender.bufferedTime ?? -1, 0.5, accuracy: 0.02, fixtureName)
            XCTAssertEqual(progressBeforeRender.currentTime, 0, accuracy: 0.01, fixtureName)

            let rendered = try render(player, totalFrames: expected.frameCount)
            XCTAssertEqual(maxAbsDiff(rendered.left, expected.left), 0, accuracy: 1e-6, fixtureName)
            XCTAssertEqual(maxAbsDiff(rendered.right, expected.right), 0, accuracy: 1e-6, fixtureName)

            let stopped = await waitUntil {
                player.state == .stopped
            }
            XCTAssertTrue(stopped, fixtureName)
            XCTAssertNil(player.currentEntry)
            XCTAssertEqual(recorder.queueEndedCount, 1, fixtureName)
            XCTAssertEqual(recorder.entryChangeIDs, [fixtureName, nil], fixtureName)
            let finalProgress = try XCTUnwrap(recorder.progressEvents.last, fixtureName)
            XCTAssertEqual(finalProgress.currentTime, 0.5, accuracy: 0.02, fixtureName)
            XCTAssertEqual(player.currentTime, 0, accuracy: 0.001, fixtureName)
            XCTAssertTrue(recorder.stateChanges.contains(.stopped), fixtureName)
            XCTAssertTrue(recorder.failures.isEmpty, fixtureName)
        }
    }

    func testRemoteStreamingWithResolverAndLocalHTTPServer() async throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let cases: [(name: String, target: TimeInterval)] = [
            ("pair_a_lame.mp3", 1.0),
            ("pair_a.m4a", 1.0),
            ("pair_a.flac", 1.0),
            ("markers_3s_end_moov.m4a", 4.0),
            ("markers_3s.flac", 4.0),
        ]
        for testCase in cases {
            let expected = try decodeReferenceFixture(testCase.name)
            let player = DabPlayer(
                configuration: manualConfiguration(target: testCase.target),
                mode: .manualRendering
            )
            let recorder = EventRecorder()
            player.delegate = recorder
            let engine = try XCTUnwrap(player.engine)
            let resolverRecorder = ResolverRecorder()
            let url = server.url(for: testCase.name)

            let entry = AudioEntry(id: testCase.name, resolver: { reason in
                resolverRecorder.record(reason)
                return .remote(url: url, headers: ["X-Test-Header": "value"])
            })
            player.play(entry)

            let becamePlaying = await waitUntil(timeout: 5.0) {
                if case .playing(let id) = player.state { return id == testCase.name }
                return false
            }
            XCTAssertTrue(becamePlaying, testCase.name)
            let fullyBuffered = await waitUntil(timeout: 5.0) {
                engine.framesWritten >= UInt64(expected.frameCount)
            }
            XCTAssertTrue(fullyBuffered, testCase.name)

            let rendered = try render(player, totalFrames: expected.frameCount)
            XCTAssertEqual(maxAbsDiff(rendered.left, expected.left), 0, accuracy: 1e-6, testCase.name)
            XCTAssertEqual(maxAbsDiff(rendered.right, expected.right), 0, accuracy: 1e-6, testCase.name)

            let stopped = await waitUntil(timeout: 5.0) {
                player.state == .stopped
            }
            XCTAssertTrue(stopped, testCase.name)
            XCTAssertEqual(resolverRecorder.reasons.count, 1, testCase.name)
            if case .initialLoad = resolverRecorder.reasons.first {
                // expected initial load
            } else {
                XCTFail("resolver should be called with initialLoad")
            }
            XCTAssertEqual(recorder.queueEndedCount, 1, testCase.name)
            XCTAssertTrue(recorder.failures.isEmpty, testCase.name)
        }
    }

    func testPauseResumeAndProgressFinalValues() async throws {
        let fixtureName = "pair_a_lame.mp3"
        let expected = try decodeReferenceFixture(fixtureName)
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let url = TestFixtures.url(fixtureName)

        player.play(AudioEntry(id: "a", source: .file(url: url)))
        let playing = await waitUntil {
            if case .playing(let id) = player.state { return id == "a" }
            return false
        }
        XCTAssertTrue(playing)
        let buffered = await waitUntil { engine.framesWritten >= UInt64(expected.frameCount) }
        XCTAssertTrue(buffered)

        let firstPart = try render(player, totalFrames: 4_096)
        XCTAssertEqual(maxAbsDiff(firstPart.left, Array(expected.left[0..<4_096])), 0, accuracy: 1e-6)

        player.pause()
        XCTAssertEqual(player.state, .paused(entryID: "a"))
        let pausedProgress = try XCTUnwrap(recorder.progressEvents.last)
        XCTAssertEqual(pausedProgress.currentTime, Double(4_096) / 44_100, accuracy: 0.002)
        XCTAssertTrue(recorder.stateChanges.contains(.paused(entryID: "a")))

        player.resume()
        XCTAssertEqual(player.state, .playing(entryID: "a"))
        let remaining = expected.frameCount - 4_096
        let rest = try render(player, totalFrames: remaining)
        XCTAssertEqual(maxAbsDiff(rest.left, Array(expected.left[4_096..<expected.frameCount])), 0, accuracy: 1e-6)

        let stopped = await waitUntil { player.state == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(recorder.queueEndedCount, 1)
        let finalProgress = try XCTUnwrap(recorder.progressEvents.last)
        XCTAssertEqual(finalProgress.currentTime, 0.5, accuracy: 0.02)
    }

    func testSeekWhilePlayingAndWhilePaused() async throws {
        let fixtureName = "pair_a_lame.mp3"
        let expected = try decodeReferenceFixture(fixtureName)
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let url = TestFixtures.url(fixtureName)

        player.play(AudioEntry(id: "a", source: .file(url: url)))
        var ready = await waitUntil {
            if case .playing = player.state { return true }
            return false
        }
        XCTAssertTrue(ready)
        ready = await waitUntil { engine.framesWritten >= UInt64(expected.frameCount) }
        XCTAssertTrue(ready)

        let firstPart = try render(player, totalFrames: 4_096)
        XCTAssertEqual(maxAbsDiff(firstPart.left, Array(expected.left[0..<4_096])), 0, accuracy: 1e-6)

        // Seek while playing to 0.25 s.
        player.seek(to: 0.25)
        XCTAssertEqual(player.state, .buffering(entryID: "a"))
        let targetFrame = Int((0.25 * 44_100).rounded())
        let playingAfterSeek = await waitUntil {
            if case .playing(let id) = player.state { return id == "a" }
            return false
        }
        XCTAssertTrue(playingAfterSeek)
        let remainingFrames = expected.frameCount - targetFrame
        let bufferedAfterSeek = await waitUntil {
            engine.framesWritten >= UInt64(remainingFrames)
        }
        XCTAssertTrue(bufferedAfterSeek)
        let seeked = try render(player, totalFrames: remainingFrames)
        XCTAssertEqual(
            maxAbsDiff(seeked.left, Array(expected.left[targetFrame..<expected.frameCount])),
            0,
            accuracy: 1e-6
        )
        XCTAssertEqual(
            maxAbsDiff(seeked.right, Array(expected.right[targetFrame..<expected.frameCount])),
            0,
            accuracy: 1e-6
        )

        let stopped = await waitUntil { player.state == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.progressEvents.contains { progress in
            abs(progress.currentTime - 0.25) < 0.03
        })

        // Now test seek while paused in a fresh player.
        let pausedPlayer = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let pausedRecorder = EventRecorder()
        pausedPlayer.delegate = pausedRecorder
        let pausedEngine = try XCTUnwrap(pausedPlayer.engine)
        pausedPlayer.play(AudioEntry(id: "paused", source: .file(url: url)))
        ready = await waitUntil {
            if case .playing = pausedPlayer.state { return true }
            return false
        }
        XCTAssertTrue(ready)
        ready = await waitUntil { pausedEngine.framesWritten >= UInt64(expected.frameCount) }
        XCTAssertTrue(ready)
        pausedPlayer.pause()
        XCTAssertEqual(pausedPlayer.state, .paused(entryID: "paused"))

        pausedPlayer.seek(to: 0.1)
        XCTAssertEqual(pausedPlayer.state, .buffering(entryID: "paused"))
        let pausedAfterSeek = await waitUntil {
            if case .paused(let id) = pausedPlayer.state { return id == "paused" }
            return false
        }
        XCTAssertTrue(pausedAfterSeek)
        XCTAssertEqual(pausedPlayer.currentTime, 0.1, accuracy: 0.01)
        let pausedTargetFrame = Int((0.1 * 44_100).rounded())
        let pausedRemaining = expected.frameCount - pausedTargetFrame
        let pausedBuffered = await waitUntil {
            pausedEngine.framesWritten >= UInt64(pausedRemaining)
        }
        XCTAssertTrue(pausedBuffered)

        pausedPlayer.resume()
        XCTAssertEqual(pausedPlayer.state, .playing(entryID: "paused"))
        let pausedSeeked = try render(pausedPlayer, totalFrames: pausedRemaining)
        XCTAssertEqual(
            maxAbsDiff(pausedSeeked.left, Array(expected.left[pausedTargetFrame..<expected.frameCount])),
            0,
            accuracy: 1e-6
        )
        let pausedStopped = await waitUntil { pausedPlayer.state == .stopped }
        XCTAssertTrue(pausedStopped)
    }

    func testStopClearsStateAndEmitsFinalProgress() async throws {
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")

        player.play(AudioEntry(id: "a", source: .file(url: TestFixtures.url("pair_a_lame.mp3"))))
        let playing = await waitUntil {
            if case .playing = player.state { return true }
            return false
        }
        XCTAssertTrue(playing)
        _ = await waitUntil { engine.framesWritten >= UInt64(expected.frameCount) }
        _ = try render(player, totalFrames: 2_048)
        player.stop(clearQueue: true)
        XCTAssertEqual(player.state, .stopped)
        XCTAssertNil(player.currentEntry)
        XCTAssertEqual(player.currentTime, 0)
        XCTAssertEqual(player.duration, 0)
        XCTAssertNil(player.bufferedTime)
        XCTAssertFalse(player.isSeekable)
        let finalProgress = try XCTUnwrap(recorder.progressEvents.last)
        XCTAssertEqual(finalProgress.currentTime, Double(2_048) / 44_100, accuracy: 0.002)
        let changes = recorder.entryChangeIDs
        XCTAssertEqual(changes.last ?? nil, nil)
        XCTAssertTrue(recorder.stateChanges.contains(.stopped))
        XCTAssertEqual(recorder.queueEndedCount, 0)
    }

    func testInvalidEntryAndResolverRetry() async throws {
        let invalidPlayer = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let invalidRecorder = EventRecorder()
        invalidPlayer.delegate = invalidRecorder
        invalidPlayer.play(AudioEntry(id: "bad"))
        guard case .failed(let entryID, let error) = invalidPlayer.state else {
            XCTFail("expected failed state for entry without source/resolver")
            return
        }
        XCTAssertEqual(entryID, "bad")
        XCTAssertEqual(error.code, .invalidSource)
        XCTAssertNil(invalidPlayer.currentEntry)
        XCTAssertEqual(invalidRecorder.failures.first?.code, .invalidSource)

        let expected = try decodeReferenceFixture("pair_a.m4a")
        let retryPolicy = RetryPolicy(maxRetries: 1, initialDelay: 0.02, maxDelay: 0.02)
        let player = DabPlayer(
            configuration: manualConfiguration(retryPolicy: retryPolicy),
            mode: .manualRendering
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let resolverRecorder = ResolverRecorder()
        let fileURL = TestFixtures.url("pair_a.m4a")
        let entry = AudioEntry(id: "retry", resolver: { reason in
            resolverRecorder.record(reason)
            if case .initialLoad = reason {
                struct FirstAttemptError: Error {}
                throw FirstAttemptError()
            }
            return .file(url: fileURL)
        })
        player.play(entry)
        let playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "retry" }
            return false
        }
        XCTAssertTrue(playing)
        let buffered = await waitUntil { engine.framesWritten >= UInt64(expected.frameCount) }
        XCTAssertTrue(buffered)

        let rendered = try render(player, totalFrames: expected.frameCount)
        XCTAssertEqual(maxAbsDiff(rendered.left, expected.left), 0, accuracy: 1e-6)
        let stopped = await waitUntil { player.state == .stopped }
        XCTAssertTrue(stopped)

        let reasons = resolverRecorder.reasons
        XCTAssertEqual(reasons.count, 2)
        if case .initialLoad = reasons[0] {
            // expected initial load
        } else {
            XCTFail("first resolution should be initialLoad")
        }
        if case .retry(let attempt) = reasons[1] {
            XCTAssertEqual(attempt, 1)
        } else {
            XCTFail("second resolution should be retry(1)")
        }
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testPlayFromStartTimeBeginsAtRequestedOffset() async throws {
        for fixtureName in ["pair_a_lame.mp3", "pair_a.m4a", "pair_a.flac"] {
            let expected = try decodeReferenceFixture(fixtureName)
            let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
            let recorder = EventRecorder()
            player.delegate = recorder
            let engine = try XCTUnwrap(player.engine)
            let resolverRecorder = ResolverRecorder()
            let startTime = 0.25
            let fixtureURL = TestFixtures.url(fixtureName)

            player.play(
                AudioEntry(id: "from", resolver: { reason in
                    resolverRecorder.record(reason)
                    return .file(url: fixtureURL)
                }),
                from: startTime
            )
            XCTAssertEqual(player.state, .loading(entryID: "from"))

            let playing = await waitUntil {
                if case .playing(let id) = player.state { return id == "from" }
                return false
            }
            XCTAssertTrue(playing, fixtureName)
            XCTAssertEqual(player.currentTime, startTime, accuracy: 0.02, fixtureName)
            XCTAssertEqual(resolverRecorder.reasons.count, 1, fixtureName)
            if case .initialLoad = resolverRecorder.reasons.first {
                // expected single initial resolve
            } else {
                XCTFail("expected one initialLoad resolve for \(fixtureName)")
            }

            let targetFrame = Int((startTime * 44_100).rounded())
            let remainingFrames = expected.frameCount - targetFrame
            let buffered = await waitUntil {
                engine.framesWritten >= UInt64(remainingFrames)
            }
            XCTAssertTrue(buffered, fixtureName)

            let rendered = try render(player, totalFrames: remainingFrames)
            XCTAssertEqual(
                maxAbsDiff(rendered.left, Array(expected.left[targetFrame..<expected.frameCount])),
                0,
                accuracy: 1e-6,
                fixtureName
            )
            XCTAssertEqual(
                maxAbsDiff(rendered.right, Array(expected.right[targetFrame..<expected.frameCount])),
                0,
                accuracy: 1e-6,
                fixtureName
            )
            let stopped = await waitUntil { player.state == .stopped }
            XCTAssertTrue(stopped, fixtureName)
            XCTAssertEqual(recorder.entryChangeIDs, ["from", nil], fixtureName)
            XCTAssertTrue(recorder.failures.isEmpty, fixtureName)
        }
    }

    func testSeekReusesResolvedSourceWithoutResolvingAgain() async throws {
        let fixtureName = "pair_a_lame.mp3"
        let expected = try decodeReferenceFixture(fixtureName)
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let resolverRecorder = ResolverRecorder()
        let fixtureURL = TestFixtures.url(fixtureName)
        let entry = AudioEntry(id: "seek-cache", resolver: { reason in
            resolverRecorder.record(reason)
            return .file(url: fixtureURL)
        })
        player.play(entry)
        var playing = await waitUntil {
            if case .playing(let id) = player.state { return id == "seek-cache" }
            return false
        }
        XCTAssertTrue(playing)
        var buffered = await waitUntil { engine.framesWritten >= 2_048 }
        XCTAssertTrue(buffered)

        player.seek(to: 0.1)
        XCTAssertEqual(player.state, .buffering(entryID: "seek-cache"))
        playing = await waitUntil {
            if case .playing(let id) = player.state { return id == "seek-cache" }
            return false
        }
        XCTAssertTrue(playing)
        XCTAssertEqual(resolverRecorder.reasons.count, 1)

        let targetFrame = Int((0.1 * 44_100).rounded())
        let remainingFrames = expected.frameCount - targetFrame
        buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(remainingFrames)
        }
        XCTAssertTrue(buffered)
        let rendered = try render(player, totalFrames: remainingFrames)
        XCTAssertEqual(
            maxAbsDiff(rendered.left, Array(expected.left[targetFrame..<expected.frameCount])),
            0,
            accuracy: 1e-6
        )
        let stopped = await waitUntil { player.state == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testSeekKeepsSourceNodeAndByteSource() async throws {
        let fixtureName = "pair_a_lame.mp3"
        let expected = try decodeReferenceFixture(fixtureName)
        let factoryCounter = ByteSourceFactoryCounter()
        let resolverRecorder = ResolverRecorder()
        let fixtureURL = TestFixtures.url(fixtureName)
        let player = DabPlayer(
            configuration: manualConfiguration(),
            mode: .manualRendering,
            byteSourceFactory: { source, _ in
                factoryCounter.increment()
                guard case .file(let url) = source else {
                    throw CancellationError()
                }
                return try FileByteSource(url: url)
            }
        )
        let engine = try XCTUnwrap(player.engine)
        player.play(AudioEntry(id: "seek-keep", resolver: { reason in
            resolverRecorder.record(reason)
            return .file(url: fixtureURL)
        }))
        var playing = await waitUntil {
            if case .playing(let id) = player.state { return id == "seek-keep" }
            return false
        }
        XCTAssertTrue(playing)
        let nodeBeforeSeek = try XCTUnwrap(engine.sourceNodeIdentifier)
        XCTAssertEqual(factoryCounter.value, 1)

        player.seek(to: 0.25)
        XCTAssertEqual(player.state, .buffering(entryID: "seek-keep"))
        playing = await waitUntil {
            if case .playing(let id) = player.state { return id == "seek-keep" }
            return false
        }
        XCTAssertTrue(playing)
        XCTAssertEqual(engine.sourceNodeIdentifier, nodeBeforeSeek)
        XCTAssertEqual(factoryCounter.value, 1)
        XCTAssertEqual(resolverRecorder.reasons.count, 1)

        let targetFrame = Int((0.25 * 44_100).rounded())
        let remaining = expected.frameCount - targetFrame
        let buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(remaining)
        }
        XCTAssertTrue(buffered)
        let rendered = try render(player, totalFrames: remaining)
        XCTAssertEqual(
            maxAbsDiff(rendered.left, Array(expected.left[targetFrame..<expected.frameCount])),
            0,
            accuracy: 1e-6
        )
        player.stop(clearQueue: true)
    }

    func testResolverLocalizedErrorIsPreserved() async throws {
        struct SampleResolverError: LocalizedError {
            var errorDescription: String? { "需要登录后才能播放" }
        }
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let recorder = EventRecorder()
        player.delegate = recorder
        player.play(AudioEntry(id: "login", resolver: { _ in
            throw SampleResolverError()
        }))
        let failed = await waitUntil {
            if case .failed = player.state { return true }
            return false
        }
        XCTAssertTrue(failed)
        guard case .failed(let entryID, let error) = player.state else {
            XCTFail("expected terminal resolver failure")
            return
        }
        XCTAssertEqual(entryID, "login")
        XCTAssertEqual(error.code, .resolverFailed)
        XCTAssertEqual(error.underlyingLocalizedDescription, "需要登录后才能播放")
        XCTAssertTrue(error.underlyingDescription?.contains("SampleResolverError") == true)
    }

    func testStaleResolverIsCancelledWhenPlaybackIsReplaced() async throws {
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let recorder = EventRecorder()
        player.delegate = recorder
        let slowRecorder = ResolverRecorder()
        let localURL = TestFixtures.url("pair_a_lame.mp3")
        let slowEntry = AudioEntry(id: "slow", resolver: { reason in
            slowRecorder.record(reason)
            try await Task.sleep(nanoseconds: 500_000_000)
            return .file(url: localURL)
        })
        player.play(slowEntry)
        XCTAssertEqual(player.state, .loading(entryID: "slow"))
        try await Task.sleep(nanoseconds: 30_000_000)
        player.play(AudioEntry(id: "fast", source: .file(url: localURL)))
        let playing = await waitUntil(timeout: 3.0) {
            if case .playing(let id) = player.state { return id == "fast" }
            return false
        }
        XCTAssertTrue(playing)
        let buffered = await waitUntil {
            guard let engine = player.engine else { return false }
            return engine.framesWritten >= 22_050
        }
        XCTAssertTrue(buffered)
        _ = try render(player, totalFrames: 22_050)
        let stopped = await waitUntil { player.state == .stopped }
        XCTAssertTrue(stopped)

        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(player.state, .stopped)
        XCTAssertTrue(recorder.failures.isEmpty)
        XCTAssertEqual(recorder.entryChangeIDs.filter { $0 == "slow" }.count, 0)
        XCTAssertEqual(slowRecorder.reasons.count, 1)
    }

    func testGaplessJoinAcrossQueueEntriesIsSampleAccurate() async throws {
        let expectedA = try decodeReferenceFixture("pair_a_lame.mp3")
        let expectedB = try decodeReferenceFixture("pair_b_lame.mp3")
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let entryA = AudioEntry(id: "a", source: .file(url: TestFixtures.url("pair_a_lame.mp3")))
        let entryB = AudioEntry(id: "b", source: .file(url: TestFixtures.url("pair_b_lame.mp3")))
        player.setQueue([entryA, entryB], startingAt: 0)

        let playingA = await waitUntil {
            if case .playing(let id) = player.state { return id == "a" }
            return false
        }
        XCTAssertTrue(playingA)
        let preloaded = await waitUntil(timeout: 5.0) { player.hasReadyPreloadedNext }
        XCTAssertTrue(preloaded)
        XCTAssertEqual(player.preloadedNextEntryID, "b")
        XCTAssertEqual(player.currentEntry?.id, "a")
        XCTAssertEqual(engine.framesRead, 0)

        // Render 20,480 frames from A, then a 4,096-frame chunk that crosses
        // the 22,050-frame boundary. The render callback must hand off to B
        // inside that callback with no silence, dropped, or duplicated frames.
        let firstPartChunk = 4_096
        var renderedLeft: [Float] = []
        var renderedRight: [Float] = []
        for _ in 0..<5 {
            let chunk = try engine.renderOffline(maxFrames: firstPartChunk)
            XCTAssertEqual(chunk.frameCount, firstPartChunk)
            renderedLeft.append(contentsOf: chunk.left)
            renderedRight.append(contentsOf: chunk.right)
        }
        XCTAssertEqual(renderedLeft, Array(expectedA.left[0..<20_480]))
        XCTAssertEqual(renderedRight, Array(expectedA.right[0..<20_480]))

        let crossing = try engine.renderOffline(maxFrames: 4_096)
        XCTAssertEqual(crossing.frameCount, 4_096)
        let expectedCrossingLeft = Array(expectedA.left[20_480..<22_050])
            + Array(expectedB.left[0..<2_526])
        let expectedCrossingRight = Array(expectedA.right[20_480..<22_050])
            + Array(expectedB.right[0..<2_526])
        XCTAssertEqual(crossing.left, expectedCrossingLeft)
        XCTAssertEqual(crossing.right, expectedCrossingRight)
        renderedLeft.append(contentsOf: crossing.left)
        renderedRight.append(contentsOf: crossing.right)

        let switchedToB = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "b" }
            return false
        }
        XCTAssertTrue(switchedToB)
        XCTAssertEqual(player.currentEntry?.id, "b")
        XCTAssertEqual(player.duration, 0.5, accuracy: 0.02)
        XCTAssertEqual(player.currentTime, Double(2_526) / 44_100, accuracy: 0.01)
        XCTAssertEqual(recorder.entryChangeIDs, ["a", "b"])
        XCTAssertTrue(recorder.progressEvents.contains { abs($0.currentTime - 0.5) < 0.02 })

        let remainingB = expectedB.frameCount - 2_526
        let rest = try render(player, totalFrames: remainingB)
        XCTAssertEqual(rest.left, Array(expectedB.left[2_526..<expectedB.frameCount]))
        XCTAssertEqual(rest.right, Array(expectedB.right[2_526..<expectedB.frameCount]))

        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(recorder.entryChangeIDs, ["a", "b", nil])
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testLoopModeOneAndAllRepeatGaplessly() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let entry = AudioEntry(id: "one", source: .file(url: TestFixtures.url("pair_a_lame.mp3")))
        player.loopMode = .one
        player.play(entry)

        let playing = await waitUntil {
            if case .playing(let id) = player.state { return id == "one" }
            return false
        }
        XCTAssertTrue(playing)
        var ready = await waitUntil(timeout: 5.0) { player.hasReadyPreloadedNext }
        XCTAssertTrue(ready)
        for index in 0..<5 {
            let start = index * 4_096
            let chunk = try engine.renderOffline(maxFrames: 4_096)
            XCTAssertEqual(chunk.left, Array(expected.left[start..<(start + 4_096)]))
            XCTAssertEqual(chunk.right, Array(expected.right[start..<(start + 4_096)]))
        }
        let crossing = try engine.renderOffline(maxFrames: 4_096)
        let expectedCrossingLeft = Array(expected.left[20_480..<22_050])
            + Array(expected.left[0..<2_526])
        XCTAssertEqual(crossing.left, expectedCrossingLeft)
        XCTAssertEqual(crossing.right, Array(expected.right[20_480..<22_050]) + Array(expected.right[0..<2_526]))

        let repeated = await waitUntil(timeout: 5.0) {
            recorder.entryChangeIDs.count >= 2
        }
        XCTAssertTrue(repeated)
        XCTAssertEqual(recorder.entryChangeIDs, ["one", "one"])
        XCTAssertEqual(recorder.queueEndedCount, 0)
        ready = await waitUntil(timeout: 5.0) { player.hasReadyPreloadedNext }
        XCTAssertTrue(ready)
        player.stop(clearQueue: true)
        XCTAssertEqual(player.state, .stopped)

        // loopMode == .all wraps a two-entry queue back to the first entry.
        let allPlayer = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let allRecorder = EventRecorder()
        allPlayer.delegate = allRecorder
        let allEngine = try XCTUnwrap(allPlayer.engine)
        let entryA = AudioEntry(id: "a", source: .file(url: TestFixtures.url("pair_a_lame.mp3")))
        let entryB = AudioEntry(id: "b", source: .file(url: TestFixtures.url("pair_b_lame.mp3")))
        allPlayer.loopMode = .all
        allPlayer.setQueue([entryA, entryB], startingAt: 0)
        ready = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = allPlayer.state { return id == "a" }
            return false
        }
        XCTAssertTrue(ready)
        ready = await waitUntil(timeout: 5.0) { allPlayer.hasReadyPreloadedNext }
        XCTAssertTrue(ready)
        let expectedA = expected
        let expectedB = try decodeReferenceFixture("pair_b_lame.mp3")
        // Consume A and cross into B.
        var consumed = 0
        while consumed < expectedA.frameCount {
            let count = min(4_096, expectedA.frameCount - consumed)
            let chunk = try allEngine.renderOffline(maxFrames: count)
            let expectedSliceLeft = Array(expectedA.left[consumed..<(consumed + chunk.frameCount)])
            XCTAssertEqual(chunk.left, expectedSliceLeft)
            consumed += chunk.frameCount
        }
        // Crossing Wrapping happens on the next rendered chunk from B; render B
        // fully and then cross into wrapped A.
        ready = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = allPlayer.state { return id == "b" }
            return false
        }
        XCTAssertTrue(ready)
        ready = await waitUntil(timeout: 5.0) { allPlayer.hasReadyPreloadedNext }
        XCTAssertTrue(ready)
        var consumedB = 0
        while consumedB < expectedB.frameCount {
            let count = min(4_096, expectedB.frameCount - consumedB)
            let chunk = try allEngine.renderOffline(maxFrames: count)
            let expectedSliceLeft = Array(expectedB.left[consumedB..<(consumedB + chunk.frameCount)])
            XCTAssertEqual(chunk.left, expectedSliceLeft)
            consumedB += chunk.frameCount
        }
        let wrapped = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = allPlayer.state { return id == "a" }
            return false
        }
        XCTAssertTrue(wrapped)
        XCTAssertEqual(allRecorder.entryChangeIDs, ["a", "b", "a"])
        allPlayer.stop(clearQueue: true)
        XCTAssertEqual(allPlayer.state, .stopped)
    }

    func testAppendAndReplaceUpcomingUpdatePreloadWithoutInterruptingCurrent() async throws {
        let expectedA = try decodeReferenceFixture("pair_a_lame.mp3")
        let expectedC = try decodeReferenceFixture("pair_a.m4a")
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let entryA = AudioEntry(id: "a", source: .file(url: TestFixtures.url("pair_a_lame.mp3")))
        let entryB = AudioEntry(id: "b", source: .file(url: TestFixtures.url("pair_b_lame.mp3")))
        let entryC = AudioEntry(id: "c", source: .file(url: TestFixtures.url("pair_a.m4a")))

        player.play(entryA)
        var playing = await waitUntil {
            if case .playing(let id) = player.state { return id == "a" }
            return false
        }
        XCTAssertTrue(playing)
        XCTAssertNil(player.preloadedNextEntryID)

        player.appendToQueue([entryB])
        var ready = await waitUntil(timeout: 5.0) {
            player.preloadedNextEntryID == "b" && player.hasReadyPreloadedNext
        }
        XCTAssertTrue(ready)
        XCTAssertEqual(player.currentEntry?.id, "a")
        XCTAssertEqual(player.state, .playing(entryID: "a"))
        _ = try render(player, totalFrames: 1_024)

        player.replaceUpcoming([entryC])
        XCTAssertEqual(player.currentEntry?.id, "a")
        XCTAssertEqual(player.state, .playing(entryID: "a"))
        ready = await waitUntil(timeout: 5.0) {
            player.preloadedNextEntryID == "c" && player.hasReadyPreloadedNext
        }
        XCTAssertTrue(ready)
        XCTAssertFalse(recorder.entryChangeIDs.contains("b"))

        let restA = try render(player, totalFrames: expectedA.frameCount - 1_024)
        XCTAssertEqual(restA.left, Array(expectedA.left[1_024..<expectedA.frameCount]))
        playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "c" }
            return false
        }
        XCTAssertTrue(playing)
        let bufferedC = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(expectedC.frameCount)
        }
        XCTAssertTrue(bufferedC)
        let renderedC = try render(player, totalFrames: expectedC.frameCount)
        XCTAssertEqual(renderedC.left, expectedC.left)
        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(recorder.entryChangeIDs, ["a", "c", nil])
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testUpcomingPreloadUsesPrefetchResolveReasonOnce() async throws {
        let expectedA = try decodeReferenceFixture("pair_a_lame.mp3")
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let recorder = EventRecorder()
        player.delegate = recorder
        let reasonsA = ResolverRecorder()
        let reasonsB = ResolverRecorder()
        let urlA = TestFixtures.url("pair_a_lame.mp3")
        let urlB = TestFixtures.url("pair_b_lame.mp3")
        let entryA = AudioEntry(id: "a", resolver: { reason in
            reasonsA.record(reason)
            return .file(url: urlA)
        })
        let entryB = AudioEntry(id: "b", resolver: { reason in
            reasonsB.record(reason)
            return .file(url: urlB)
        })
        player.setQueue([entryA, entryB], startingAt: 0)

        let playingA = await waitUntil {
            if case .playing(let id) = player.state { return id == "a" }
            return false
        }
        XCTAssertTrue(playingA)
        let preloaded = await waitUntil(timeout: 5.0) {
            player.preloadedNextEntryID == "b" && player.hasReadyPreloadedNext
        }
        XCTAssertTrue(preloaded)
        XCTAssertEqual(reasonsA.reasons.count, 1)
        if case .initialLoad = reasonsA.reasons[0] {
            // expected active-entry load reason
        } else {
            XCTFail("current entry should resolve with initialLoad")
        }
        XCTAssertEqual(reasonsB.reasons.count, 1)
        if case .prefetch = reasonsB.reasons[0] {
            // expected upcoming-entry preload reason
        } else {
            XCTFail("preloaded next entry should resolve with prefetch")
        }

        let renderedA = try render(player, totalFrames: expectedA.frameCount)
        XCTAssertEqual(maxAbsDiff(renderedA.left, expectedA.left), 0, accuracy: 1e-6)
        let playingB = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "b" }
            return false
        }
        XCTAssertTrue(playingB)
        XCTAssertEqual(reasonsB.reasons.count, 1)
        XCTAssertEqual(recorder.entryChangeIDs, ["a", "b"])
        XCTAssertTrue(recorder.failures.isEmpty)

        player.stop(clearQueue: true)
        XCTAssertEqual(player.state, .stopped)
    }

    func testPrefetchRetryUsesRetryReasonAndBecomesReady() async throws {
        let player = DabPlayer(
            configuration: manualConfiguration(retryPolicy: RetryPolicy(
                maxRetries: 1,
                initialDelay: 0.01,
                maxDelay: 0.01
            )),
            mode: .manualRendering
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let reasonsB = ResolverRecorder()
        let urlA = TestFixtures.url("pair_a_lame.mp3")
        let urlB = TestFixtures.url("pair_b_lame.mp3")
        let entryA = AudioEntry(id: "a", source: .file(url: urlA))
        let entryB = AudioEntry(id: "b", resolver: { reason in
            reasonsB.record(reason)
            switch reason {
            case .prefetch:
                struct PrefetchFailure: Error {}
                throw PrefetchFailure()
            case .initialLoad, .retry:
                return .file(url: urlB)
            }
        })
        player.setQueue([entryA, entryB], startingAt: 0)

        let playingA = await waitUntil {
            if case .playing(let id) = player.state { return id == "a" }
            return false
        }
        XCTAssertTrue(playingA)
        let preloaded = await waitUntil(timeout: 5.0) {
            player.preloadedNextEntryID == "b" && player.hasReadyPreloadedNext
        }
        XCTAssertTrue(preloaded)
        XCTAssertEqual(player.state, .playing(entryID: "a"))
        XCTAssertEqual(reasonsB.reasons.count, 2)
        if case .prefetch = reasonsB.reasons[0] {
            // expected first preload attempt
        } else {
            XCTFail("first preload attempt should resolve with prefetch")
        }
        if case .retry(let attempt) = reasonsB.reasons[1] {
            XCTAssertEqual(attempt, 1)
        } else {
            XCTFail("prefetch retry should resolve with retry(attempt:)")
        }
        XCTAssertTrue(recorder.failures.isEmpty)

        player.stop(clearQueue: true)
        XCTAssertEqual(player.state, .stopped)
    }

    func testFLACGaplessQueueJoinIsSampleAccurate() async throws {
        let expectedA = try decodeReferenceFixture("pair_a.flac")
        let expectedB = try decodeReferenceFixture("pair_b.flac")
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let entryA = AudioEntry(id: "flac-a", source: .file(url: TestFixtures.url("pair_a.flac")))
        let entryB = AudioEntry(id: "flac-b", source: .file(url: TestFixtures.url("pair_b.flac")))
        player.setQueue([entryA, entryB], startingAt: 0)

        let playingA = await waitUntil {
            if case .playing(let id) = player.state { return id == "flac-a" }
            return false
        }
        XCTAssertTrue(playingA)
        let preloaded = await waitUntil(timeout: 5.0) { player.hasReadyPreloadedNext }
        XCTAssertTrue(preloaded)

        let expectedLeft = expectedA.left + expectedB.left
        let expectedRight = expectedA.right + expectedB.right
        var renderedLeft: [Float] = []
        var renderedRight: [Float] = []
        while renderedLeft.count < expectedLeft.count {
            let remaining = expectedLeft.count - renderedLeft.count
            let chunk = try engine.renderOffline(maxFrames: min(4_096, remaining))
            renderedLeft.append(contentsOf: chunk.left)
            renderedRight.append(contentsOf: chunk.right)
        }
        XCTAssertEqual(renderedLeft, expectedLeft)
        XCTAssertEqual(renderedRight, expectedRight)

        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(recorder.entryChangeIDs, ["flac-a", "flac-b", nil])
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testFacadeFLACSeekMatchesReferencePCM() async throws {
        let expected = try decodeReferenceFixture("pair_a.flac")
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        player.play(AudioEntry(id: "flac-seek", source: .file(url: TestFixtures.url("pair_a.flac"))))

        let playing = await waitUntil {
            if case .playing(let id) = player.state { return id == "flac-seek" }
            return false
        }
        XCTAssertTrue(playing)
        let buffered = await waitUntil {
            engine.framesWritten >= UInt64(expected.frameCount)
        }
        XCTAssertTrue(buffered)

        let targetFrame = 11_025
        player.seek(to: Double(targetFrame) / 44_100)
        XCTAssertEqual(player.state, .buffering(entryID: "flac-seek"))
        let afterSeek = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "flac-seek" }
            return false
        }
        XCTAssertTrue(afterSeek)
        let remaining = expected.frameCount - targetFrame
        let seekBuffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(remaining)
        }
        XCTAssertTrue(seekBuffered)
        let rendered = try render(player, totalFrames: remaining)
        XCTAssertEqual(rendered.left, Array(expected.left[targetFrame..<expected.frameCount]))
        XCTAssertEqual(rendered.right, Array(expected.right[targetFrame..<expected.frameCount]))

        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testVolumeAndRateClamp() {
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        XCTAssertEqual(player.volume, 1.0)
        player.volume = 2.0
        XCTAssertEqual(player.volume, 1.0)
        player.volume = -1.0
        XCTAssertEqual(player.volume, 0.0)
        player.volume = 0.5
        XCTAssertEqual(player.volume, 0.5)

        XCTAssertEqual(player.rate, 1.0)
        player.rate = 100
        XCTAssertEqual(player.rate, 4.0)
        player.rate = 0
        XCTAssertEqual(player.rate, 0.25)
        player.rate = 1.0
        XCTAssertEqual(player.rate, 1.0)
    }

    func testSetQueueAutoAdvancesEntries() async throws {
        let expectedA = try decodeReferenceFixture("pair_a_lame.mp3")
        let expectedB = try decodeReferenceFixture("pair_b_lame.mp3")
        let player = DabPlayer(configuration: manualConfiguration(), mode: .manualRendering)
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let entryA = AudioEntry(id: "a", source: .file(url: TestFixtures.url("pair_a_lame.mp3")))
        let entryB = AudioEntry(id: "b", source: .file(url: TestFixtures.url("pair_b_lame.mp3")))
        player.setQueue([entryA, entryB], startingAt: 0)

        let playingA = await waitUntil {
            if case .playing(let id) = player.state { return id == "a" }
            return false
        }
        XCTAssertTrue(playingA)
        var buffered = await waitUntil { engine.framesWritten >= UInt64(expectedA.frameCount) }
        XCTAssertTrue(buffered)
        let renderedA = try render(player, totalFrames: expectedA.frameCount)
        XCTAssertEqual(maxAbsDiff(renderedA.left, expectedA.left), 0, accuracy: 1e-6)

        let playingB = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "b" }
            return false
        }
        XCTAssertTrue(playingB)
        buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(expectedB.frameCount)
        }
        XCTAssertTrue(buffered)
        let renderedB = try render(player, totalFrames: expectedB.frameCount)
        XCTAssertEqual(maxAbsDiff(renderedB.left, expectedB.left), 0, accuracy: 1e-6)

        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(recorder.entryChangeIDs, ["a", "b", nil])
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
    }
}
