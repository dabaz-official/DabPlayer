import XCTest
@testable import DabPlayer

private final class PCMByteSourceFactoryCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class PCMResolverRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    func record(_ reason: ResolveReason) {
        let label: String
        switch reason {
        case .initialLoad: label = "initial"
        case .prefetch: label = "prefetch"
        case .retry(let attempt): label = "retry(\(attempt))"
        }
        lock.lock()
        stored.append(label)
        lock.unlock()
    }

    var reasons: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

@MainActor
final class PCMReaderTests: XCTestCase {
    private func configuration(
        targetBufferDuration: TimeInterval = 1.1,
        outputSampleRate: Double? = 44_100,
        retryPolicy: RetryPolicy = RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
    ) -> DabPlayerConfiguration {
        DabPlayerConfiguration(
            startupBufferDuration: 0.02,
            targetBufferDuration: targetBufferDuration,
            outputSampleRate: outputSampleRate,
            retryPolicy: retryPolicy
        )
    }

    private func collect(_ reader: DabPCMReader) async throws -> [DabPCMChunk] {
        var chunks: [DabPCMChunk] = []
        for try await chunk in reader {
            chunks.append(chunk)
        }
        return chunks
    }

    private func flatten(
        _ chunks: [DabPCMChunk]
    ) -> (left: [Float], right: [Float]?) {
        var left: [Float] = []
        var right: [Float]? = chunks.first?.right == nil ? nil : []
        for chunk in chunks {
            left.append(contentsOf: chunk.left)
            if var existing = right, let chunkRight = chunk.right {
                existing.append(contentsOf: chunkRight)
                right = existing
            }
        }
        return (left, right)
    }

    private func assertChunks(
        _ chunks: [DabPCMChunk],
        expected: StereoSamples,
        startFrame: Int64 = 0,
        accuracy: Float = 1e-6,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertFalse(chunks.isEmpty, file: file, line: line)
        var nextFrame = startFrame
        for chunk in chunks {
            XCTAssertEqual(chunk.startFrame, nextFrame, file: file, line: line)
            XCTAssertEqual(chunk.sampleRate, 44_100, accuracy: 1e-9, file: file, line: line)
            XCTAssertEqual(chunk.frameCount, chunk.left.count, file: file, line: line)
            XCTAssertEqual(chunk.startTime, Double(chunk.startFrame) / 44_100, accuracy: 1e-9, file: file, line: line)
            nextFrame += Int64(chunk.frameCount)
        }
        let samples = flatten(chunks)
        let expectedLeft = Array(expected.left[Int(startFrame)..<expected.frameCount])
        let expectedRight = Array(expected.right[Int(startFrame)..<expected.frameCount])
        XCTAssertEqual(samples.left.count, expectedLeft.count, file: file, line: line)
        XCTAssertEqual(samples.right?.count, expectedRight.count, file: file, line: line)
        var maxDiff: Float = 0
        for index in 0..<min(samples.left.count, expectedLeft.count) {
            maxDiff = max(maxDiff, abs(samples.left[index] - expectedLeft[index]))
        }
        if let right = samples.right {
            for index in 0..<min(right.count, expectedRight.count) {
                maxDiff = max(maxDiff, abs(right[index] - expectedRight[index]))
            }
        }
        XCTAssertLessThanOrEqual(maxDiff, accuracy, "max diff \(maxDiff)", file: file, line: line)
    }

    private func renderFrames(_ mixer: DabMixer, count: Int) throws -> StereoSamples {
        let rendered = try mixer.renderOffline(frames: count)
        XCTAssertEqual(rendered.frameCount, count)
        return StereoSamples(left: rendered.left, right: rendered.right)
    }

    private func renderFrames(_ player: DabPlayer, count: Int) throws -> StereoSamples {
        let engine = try XCTUnwrap(player.engine)
        var left: [Float] = []
        var right: [Float] = []
        while left.count < count {
            let chunk = min(4_096, count - left.count)
            let rendered = try engine.renderOffline(maxFrames: chunk)
            XCTAssertEqual(rendered.frameCount, chunk)
            left.append(contentsOf: rendered.left)
            right.append(contentsOf: rendered.right)
        }
        return StereoSamples(left: left, right: right)
    }

    func testStandaloneLocalReadersMatchReferenceAndOptions() async throws {
        let config = configuration()
        for fixture in ["pair_a_lame.mp3", "pair_a.flac", "pair_a.m4a"] {
            let expected = try decodeReferenceFixture(fixture)
            let entry = AudioEntry(id: fixture, source: .file(url: TestFixtures.url(fixture)))
            let reader = DabPCMReader.open(
                entry: entry,
                configuration: config,
                options: DabPCMReaderOptions(
                    channelLayout: .stereo,
                    maximumChunkFrames: 700,
                    maximumBufferedFrames: 2_800
                )
            )
            XCTAssertEqual(reader.sampleRate, 44_100)
            XCTAssertEqual(reader.channelCount, 2)
            let chunks = try await collect(reader)
            XCTAssertTrue(chunks.allSatisfy { $0.frameCount <= 700 })
            XCTAssertTrue(chunks.allSatisfy { $0.channelCount == 2 && $0.right != nil })
            XCTAssertTrue(chunks.allSatisfy {
                if let duration = $0.entryDuration {
                    return abs(duration - 0.5) < 0.02
                }
                return false
            })
            assertChunks(chunks, expected: expected)
            XCTAssertEqual(try XCTUnwrap(reader.duration), 0.5, accuracy: 0.02)
        }

        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let monoReader = DabPCMReader.open(
            entry: AudioEntry(
                id: "mono",
                source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
            ),
            configuration: config,
            options: DabPCMReaderOptions(
                channelLayout: .mono,
                maximumChunkFrames: 1_024,
                maximumBufferedFrames: 4_096
            )
        )
        XCTAssertEqual(monoReader.channelCount, 1)
        let monoChunks = try await collect(monoReader)
        XCTAssertTrue(monoChunks.allSatisfy {
            $0.channelCount == 1 && $0.right == nil && $0.frameCount <= 1_024
        })
        let mono = flatten(monoChunks)
        XCTAssertNil(mono.right)
        XCTAssertEqual(mono.left.count, expected.frameCount)
        for index in 0..<expected.frameCount {
            let downmix = 0.5 * (expected.left[index] + expected.right[index])
            XCTAssertEqual(mono.left[index], downmix, accuracy: 1e-6)
        }
    }

    func testStandaloneFixedRemoteRangeReaderMatchesReference() async throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let fixture = "pair_a_lame.mp3"
        let expected = try decodeReferenceFixture(fixture)
        let url = server.url(for: fixture)
        let reader = DabPCMReader.open(
            entry: AudioEntry(
                id: "remote",
                source: .remote(url: url, headers: ["X-Test-Header": "value"])
            ),
            configuration: configuration(
                retryPolicy: RetryPolicy(maxRetries: 1, initialDelay: 0.01, maxDelay: 0.02)
            ),
            options: DabPCMReaderOptions(maximumChunkFrames: 2_048, maximumBufferedFrames: 8_192)
        )
        let chunks = try await collect(reader)
        XCTAssertTrue(chunks.allSatisfy { chunk in
            guard let duration = chunk.entryDuration else { return false }
            return abs(duration - 0.5) < 0.02
        })
        assertChunks(chunks, expected: expected)
        XCTAssertEqual(try XCTUnwrap(reader.duration), 0.5, accuracy: 0.02)
    }

    func testStandaloneUnknownDurationICYStreamAndLateActiveReader() async throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let fixture = "pair_a_lame.mp3"
        let expected = try decodeReferenceFixture(fixture)
        let url = server.url(for: fixture, queryItems: [
            URLQueryItem(name: "icy", value: "1"),
            URLQueryItem(name: "metaint", value: "2048")
        ])
        let entry = AudioEntry(
            id: "icy",
            source: .remote(url: url, headers: ["X-Test-Header": "value"])
        )
        let standalone = DabPCMReader.open(
            entry: entry,
            configuration: configuration(),
            options: DabPCMReaderOptions(maximumChunkFrames: 1_000, maximumBufferedFrames: 4_000)
        )
        let chunks = try await collect(standalone)
        XCTAssertTrue(chunks.allSatisfy { $0.entryDuration == nil })
        XCTAssertNil(standalone.duration)
        assertChunks(chunks, expected: expected)
        let afterEnd = try await standalone.nextChunk()
        XCTAssertNil(afterEnd)

        // Attach an active reader after sequential playback has started and
        // even after the short fixture decoded into the hub history.
        let player = DabPlayer(configuration: configuration(), mode: .manualRendering)
        let engine = try XCTUnwrap(player.engine)
        player.play(entry)
        let playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "icy" }
            return false
        }
        XCTAssertTrue(playing)
        let buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(expected.frameCount)
        }
        XCTAssertTrue(buffered)
        let activeReader = player.makePCMReader(for: entry)
        let activeChunks = try await collect(activeReader)
        XCTAssertTrue(activeChunks.allSatisfy { $0.entryDuration == nil })
        XCTAssertNil(activeReader.duration)
        assertChunks(activeChunks, expected: expected)
        XCTAssertEqual(player.duration, 0)
        XCTAssertFalse(player.isSeekable)
        XCTAssertEqual(player.state, .playing(entryID: "icy"))
        let rendered = try renderFrames(player, count: 512)
        for index in 0..<512 {
            XCTAssertEqual(rendered.left[index], expected.left[index], accuracy: 1e-6)
            XCTAssertEqual(rendered.right[index], expected.right[index], accuracy: 1e-6)
        }
        player.stop(clearQueue: true)
    }

    func testStandaloneResolverRetryAndStructuredFailure() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let retryConfig = configuration(
            retryPolicy: RetryPolicy(maxRetries: 1, initialDelay: 0.01, maxDelay: 0.02)
        )
        let recorder = PCMResolverRecorder()
        let entry = AudioEntry(
            id: "retry",
            resolver: { reason in
                recorder.record(reason)
                if recorder.reasons.count == 1 {
                    throw NSError(domain: "PCMReaderTest", code: 7)
                }
                return .file(url: TestFixtures.url("pair_a_lame.mp3"))
            }
        )
        let reader = DabPCMReader.open(entry: entry, configuration: retryConfig)
        let chunks = try await collect(reader)
        assertChunks(chunks, expected: expected)
        XCTAssertEqual(recorder.reasons, ["prefetch", "retry(1)"])

        let invalid = DabPCMReader.open(
            entry: AudioEntry(id: "invalid"),
            configuration: configuration()
        )
        do {
            _ = try await invalid.nextChunk()
            XCTFail("expected invalid source failure")
        } catch let error as DabPCMReaderError {
            XCTAssertEqual(error.code, .invalidSource)
            XCTAssertFalse(error.message.isEmpty)
        }
    }

    func testCancellationAndCloseArePrompt() async throws {
        let reader = DabPCMReader.open(
            entry: AudioEntry(
                id: "cancel",
                source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
            ),
            configuration: configuration()
        )
        let first = try await reader.nextChunk()
        XCTAssertNotNil(first)
        reader.close()
        let afterClose = try await reader.nextChunk()
        XCTAssertNil(afterClose)
        reader.cancel()
        let afterCancel = try await reader.nextChunk()
        XCTAssertNil(afterCancel)
    }

    func testStandaloneBackpressureWaitsWithoutOverflow() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let reader = DabPCMReader.open(
            entry: AudioEntry(
                id: "slow",
                source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
            ),
            configuration: configuration(),
            options: DabPCMReaderOptions(
                channelLayout: .stereo,
                maximumChunkFrames: 1_024,
                maximumBufferedFrames: 2_048
            )
        )
        // Let producer/drain fill the bounded queue and ring and block; the
        // standalone reader then pauses decoding instead of overflowing.
        try await Task.sleep(nanoseconds: 30_000_000)
        let chunks = try await collect(reader)
        XCTAssertTrue(chunks.allSatisfy { $0.frameCount <= 1_024 })
        assertChunks(chunks, expected: expected)
    }

    func testPlayerActiveAndPrefetchedReadersReuseSourceWithoutDuplicateNetwork() async throws {
        let expectedA = try decodeReferenceFixture("pair_a_lame.mp3")
        let expectedB = try decodeReferenceFixture("pair_b_lame.mp3")
        let entryA = AudioEntry(
            id: "a",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )

        let activeCounter = PCMByteSourceFactoryCounter()
        let activePlayer = DabPlayer(
            configuration: configuration(),
            mode: .manualRendering,
            byteSourceFactory: { source, _ in
                activeCounter.increment()
                guard case .file(let url) = source else { throw CancellationError() }
                return try FileByteSource(url: url)
            }
        )
        let activeEngine = try XCTUnwrap(activePlayer.engine)
        activePlayer.play(entryA)
        var ready = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = activePlayer.state { return id == "a" }
            return false
        }
        XCTAssertTrue(ready)
        ready = await waitUntil(timeout: 5.0) {
            activeEngine.framesWritten >= UInt64(expectedA.frameCount)
        }
        XCTAssertTrue(ready)
        XCTAssertEqual(activeCounter.value, 1)

        let activeReader1 = activePlayer.makePCMReader(for: entryA)
        let activeReader2 = activePlayer.makePCMReader(for: entryA)
        XCTAssertEqual(activeCounter.value, 1)
        assertChunks(try await collect(activeReader1), expected: expectedA)
        assertChunks(try await collect(activeReader2), expected: expectedA)
        XCTAssertEqual(activeCounter.value, 1)
        XCTAssertEqual(activePlayer.state, .playing(entryID: "a"))
        let activeOutput = try renderFrames(activePlayer, count: 512)
        for index in 0..<512 {
            XCTAssertEqual(activeOutput.left[index], expectedA.left[index], accuracy: 1e-6)
            XCTAssertEqual(activeOutput.right[index], expectedA.right[index], accuracy: 1e-6)
        }

        let cancelledReader = activePlayer.makePCMReader(for: entryA)
        cancelledReader.cancel()
        let cancelledChunk = try await cancelledReader.nextChunk()
        XCTAssertNil(cancelledChunk)
        XCTAssertEqual(activePlayer.state, .playing(entryID: "a"))
        activePlayer.stop(clearQueue: true)

        let prefetchCounter = PCMByteSourceFactoryCounter()
        let prefetchPlayer = DabPlayer(
            configuration: configuration(),
            mode: .manualRendering,
            byteSourceFactory: { source, _ in
                prefetchCounter.increment()
                guard case .file(let url) = source else { throw CancellationError() }
                return try FileByteSource(url: url)
            }
        )
        let prefetchEngine = try XCTUnwrap(prefetchPlayer.engine)
        let entryB = AudioEntry(
            id: "b",
            source: .file(url: TestFixtures.url("pair_b_lame.mp3"))
        )
        prefetchPlayer.setQueue([entryA, entryB], startingAt: 0)
        let playingA = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = prefetchPlayer.state { return id == "a" }
            return false
        }
        XCTAssertTrue(playingA)
        let preloaded = await waitUntil(timeout: 5.0) {
            prefetchPlayer.preloadedNextEntryID == "b"
        }
        XCTAssertTrue(preloaded)
        let prefetchSourceOpened = await waitUntil(timeout: 5.0) {
            prefetchCounter.value == 2
        }
        XCTAssertTrue(prefetchSourceOpened)
        XCTAssertEqual(prefetchCounter.value, 2)
        let prefetchReader = prefetchPlayer.makePCMReader(for: entryB)
        XCTAssertEqual(prefetchCounter.value, 2)
        let prefetchChunks = try await collect(prefetchReader)
        assertChunks(prefetchChunks, expected: expectedB)
        XCTAssertEqual(prefetchCounter.value, 2)
        XCTAssertEqual(prefetchPlayer.preloadedNextEntryID, "b")

        // Prefetch ring was not consumed or dropped: playback promotes
        // gaplessly with the exact concatenated PCM.
        let expectedConcat = expectedA.left + expectedB.left
        var renderedLeft: [Float] = []
        while renderedLeft.count < expectedConcat.count {
            let remaining = expectedConcat.count - renderedLeft.count
            let chunk = try prefetchEngine.renderOffline(maxFrames: min(4_096, remaining))
            XCTAssertEqual(chunk.frameCount, min(4_096, remaining))
            renderedLeft.append(contentsOf: chunk.left)
        }
        XCTAssertEqual(renderedLeft, expectedConcat)
        let ended = await waitUntil(timeout: 5.0) {
            prefetchPlayer.state == .stopped
        }
        XCTAssertTrue(ended)
    }

    func testMixerDeckReaderTracksSeekTimelineAndRateWithoutAlteringPlayback() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let mixer = DabMixer(
            configuration: configuration(),
            mode: .manualRendering,
            maximumDeckCount: 2,
            declickFrameCount: 0
        )
        let entry = AudioEntry(
            id: "a",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        let deck = try XCTUnwrap(mixer.makeDeck(id: "a"))
        deck.prepare(entry, from: 0.25)
        let ready = await waitUntil(timeout: 5.0) {
            if case .ready(let id) = deck.state { return id == "a" }
            return false
        }
        XCTAssertTrue(ready)
        let buffered = await waitUntil(timeout: 5.0) { deck.hasBufferedFullEntry }
        XCTAssertTrue(buffered)
        deck.playbackRate = 0.5
        deck.start()
        _ = try renderFrames(mixer, count: 512)
        let frameBeforeReading = deck.renderedFrame
        let timeBeforeReading = deck.currentTime
        XCTAssertEqual(frameBeforeReading, 11_025 + 256)

        let reader = mixer.makePCMReader(
            for: entry,
            options: DabPCMReaderOptions(maximumChunkFrames: 1_000, maximumBufferedFrames: 20_000)
        )
        let chunks = try await collect(reader)
        assertChunks(
            chunks,
            expected: expected,
            startFrame: 11_025
        )
        XCTAssertEqual(deck.renderedFrame, frameBeforeReading)
        XCTAssertEqual(deck.currentTime, timeBeforeReading, accuracy: 1e-9)
        XCTAssertEqual(deck.state, .playing(entryID: "a"))

        // A silent, ready prefetched deck's reader does not consume its ring.
        let entryB = AudioEntry(
            id: "b",
            source: .file(url: TestFixtures.url("pair_b_lame.mp3"))
        )
        let expectedB = try decodeReferenceFixture("pair_b_lame.mp3")
        let deckB = try XCTUnwrap(mixer.makeDeck(id: "b"))
        deckB.prepare(entryB)
        let readyB = await waitUntil(timeout: 5.0) {
            if case .ready(let id) = deckB.state { return id == "b" }
            return false
        }
        XCTAssertTrue(readyB)
        let bufferedB = await waitUntil(timeout: 5.0) { deckB.hasBufferedFullEntry }
        XCTAssertTrue(bufferedB)
        let prefetchedReader = mixer.makePCMReader(for: entryB)
        assertChunks(try await collect(prefetchedReader), expected: expectedB)
        XCTAssertEqual(deckB.state, .ready(entryID: "b"))
        XCTAssertEqual(deckB.renderedFrame, 0)
        XCTAssertEqual(deckB.currentTime, 0)
        deckB.start()
        let outputB = try renderFrames(mixer, count: 512)
        // Deck A is also still playing at rate 0.5, so verify B's ring by
        // checking its own timeline and that it runs without underrun.
        XCTAssertEqual(deckB.renderedFrame, 512)
        XCTAssertFalse(deckB.lastRenderUnderrun)
        XCTAssertFalse(mixer.lastRenderUnderrun)
        XCTAssertGreaterThan(outputB.left.map { abs($0) }.max() ?? 0, 0.01)
        deck.stop()
        deckB.stop()
    }

    func testActiveReaderOverflowDoesNotStallPlayback() async throws {
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let mixer = DabMixer(
            configuration: configuration(),
            mode: .manualRendering,
            maximumDeckCount: 2,
            declickFrameCount: 0
        )
        let entry = AudioEntry(
            id: "delayed",
            resolver: { _ in
                try await Task.sleep(nanoseconds: 50_000_000)
                return .file(url: TestFixtures.url("pair_a_lame.mp3"))
            }
        )
        let deck = try XCTUnwrap(mixer.makeDeck(id: "delayed"))
        deck.prepare(entry)
        let reader = mixer.makePCMReader(
            for: entry,
            options: DabPCMReaderOptions(
                channelLayout: .stereo,
                maximumChunkFrames: 256,
                maximumBufferedFrames: 512
            )
        )
        // Wait until the deck has decoded the whole entry while the slow
        // reader never consumes: the small bounded queue overflows and closes
        // only that reader, while the deck's ring/decode path is unaffected.
        let ready = await waitUntil(timeout: 5.0) {
            if case .ready(let id) = deck.state { return id == "delayed" }
            return false
        }
        XCTAssertTrue(ready)
        let buffered = await waitUntil(timeout: 5.0) { deck.hasBufferedFullEntry }
        XCTAssertTrue(buffered)
        do {
            _ = try await reader.nextChunk()
            XCTFail("expected buffer overflow")
        } catch let error as DabPCMReaderError {
            XCTAssertEqual(error.code, .bufferOverflow)
        }
        XCTAssertEqual(deck.state, .ready(entryID: "delayed"))
        XCTAssertEqual(deck.renderedFrame, 0)
        deck.start()
        let output = try renderFrames(mixer, count: 512)
        for index in 0..<512 {
            XCTAssertEqual(output.left[index], expected.left[index], accuracy: 1e-6)
            XCTAssertEqual(output.right[index], expected.right[index], accuracy: 1e-6)
        }
        XCTAssertFalse(mixer.lastRenderUnderrun)
        XCTAssertEqual(deck.state, .playing(entryID: "delayed"))
    }

    func testFullEntryPrefetchedReaderReachesEOFWithoutSecondDecodeAndPreservesPlayback() async throws {
        let config = configuration(
            targetBufferDuration: 0.5,
            retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
        )
        let longFixture = "markers_15s.flac"
        let entry = AudioEntry(
            id: "long",
            source: .file(url: TestFixtures.url(longFixture))
        )
        let expected = try decodeReferenceFixture(longFixture)
        XCTAssertGreaterThan(expected.frameCount, 32_768)
        let counter = PCMByteSourceFactoryCounter()
        let mixer = DabMixer(
            configuration: config,
            mode: .manualRendering,
            maximumDeckCount: 2,
            declickFrameCount: 0,
            byteSourceFactory: { source, _ in
                counter.increment()
                guard case .file(let url) = source else { throw CancellationError() }
                return try FileByteSource(url: url)
            }
        )
        let deck = try XCTUnwrap(mixer.makeDeck(id: "long"))
        deck.prepare(entry)
        let ready = await waitUntil(timeout: 5.0) {
            if case .ready(let id) = deck.state { return id == "long" }
            return false
        }
        XCTAssertTrue(ready)
        let ringFilled = await waitUntil(timeout: 5.0) {
            (deck.bufferedTime ?? 0) >= 0.7
        }
        XCTAssertTrue(ringFilled)
        let bufferedBefore = try XCTUnwrap(deck.bufferedTime)
        XCTAssertEqual(counter.value, 1)

        // Probe reuses the opened producer metadata and does not resolve or
        // open another byte source.
        let info = try await mixer.probePCMEntry(entry)
        XCTAssertTrue(info.isFinite)
        XCTAssertTrue(info.isSeekable)
        XCTAssertEqual(try XCTUnwrap(info.duration), 15.0, accuracy: 0.1)
        XCTAssertEqual(counter.value, 1)

        let reader = mixer.makePCMReader(
            for: entry,
            options: DabPCMReaderOptions(
                channelLayout: .stereo,
                maximumChunkFrames: 4_096,
                maximumBufferedFrames: 600_000,
                mode: .fullEntry
            )
        )
        XCTAssertEqual(counter.value, 1)
        let chunks = try await collect(reader)
        XCTAssertEqual(counter.value, 1)
        assertChunks(chunks, expected: expected)
        XCTAssertEqual(deck.state, .ready(entryID: "long"))
        XCTAssertEqual(deck.renderedFrame, 0)
        XCTAssertEqual(try XCTUnwrap(deck.bufferedTime), bufferedBefore, accuracy: 1e-6)
        XCTAssertEqual(counter.value, 1)

        // The prefetched ring still starts at frame zero and the spooled
        // overflow is pumped into the unchanged playback path as it drains.
        deck.start()
        var renderedLeft: [Float] = []
        var renderedRight: [Float] = []
        while renderedLeft.count < expected.frameCount {
            let remaining = expected.frameCount - renderedLeft.count
            let chunk = try renderFrames(mixer, count: min(4_096, remaining))
            renderedLeft.append(contentsOf: chunk.left)
            renderedRight.append(contentsOf: chunk.right)
            await Task.yield()
        }
        var maxDiff: Float = 0
        for index in 0..<expected.frameCount {
            maxDiff = max(maxDiff, abs(renderedLeft[index] - expected.left[index]))
            maxDiff = max(maxDiff, abs(renderedRight[index] - expected.right[index]))
        }
        XCTAssertLessThan(maxDiff, 1e-5)
        XCTAssertFalse(mixer.lastRenderUnderrun)
        let ended = await waitUntil(timeout: 5.0) {
            if case .ended(let id) = deck.state { return id == "long" }
            return false
        }
        XCTAssertTrue(ended)
    }

    func testFullEntryReaderCancellationAndOverflowDoNotAlterPrefetchedPlayback() async throws {
        let config = configuration(
            targetBufferDuration: 0.25,
            retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
        )
        let fixture = "markers_3s.flac"
        let expected = try decodeReferenceFixture(fixture)
        let entry = AudioEntry(
            id: "long3",
            source: .file(url: TestFixtures.url(fixture))
        )

        // Cancel a full-entry reader after receiving a chunk: the prefetched
        // ring and playback remain usable and sample-exact.
        let counter = PCMByteSourceFactoryCounter()
        let mixer = DabMixer(
            configuration: config,
            mode: .manualRendering,
            maximumDeckCount: 2,
            declickFrameCount: 0,
            byteSourceFactory: { source, _ in
                counter.increment()
                guard case .file(let url) = source else { throw CancellationError() }
                return try FileByteSource(url: url)
            }
        )
        let deck = try XCTUnwrap(mixer.makeDeck(id: "long3"))
        deck.prepare(entry)
        let ready = await waitUntil(timeout: 5.0) {
            if case .ready(let id) = deck.state { return id == "long3" }
            return false
        }
        XCTAssertTrue(ready)
        let ringFilled = await waitUntil(timeout: 5.0) {
            (deck.bufferedTime ?? 0) >= 0.3
        }
        XCTAssertTrue(ringFilled)
        let bufferedBefore = try XCTUnwrap(deck.bufferedTime)
        let reader = mixer.makePCMReader(
            for: entry,
            options: DabPCMReaderOptions(mode: .fullEntry)
        )
        let first = try await reader.nextChunk()
        XCTAssertEqual(first?.startFrame, 0)
        reader.cancel()
        let afterCancel = try await reader.nextChunk()
        XCTAssertNil(afterCancel)
        XCTAssertEqual(counter.value, 1)
        XCTAssertEqual(deck.state, .ready(entryID: "long3"))
        XCTAssertEqual(deck.renderedFrame, 0)
        XCTAssertEqual(try XCTUnwrap(deck.bufferedTime), bufferedBefore, accuracy: 1e-6)

        deck.start()
        let head = try renderFrames(mixer, count: 4_096)
        for index in 0..<4_096 {
            XCTAssertEqual(head.left[index], expected.left[index], accuracy: 1e-5)
            XCTAssertEqual(head.right[index], expected.right[index], accuracy: 1e-5)
        }
        XCTAssertFalse(deck.lastRenderUnderrun)
        deck.stop()

        // A slow full-entry reader overflow closes only that reader; the deck
        // remains ready and its prefetched ring is still intact.
        deck.prepare(entry)
        let readyAgain = await waitUntil(timeout: 5.0) {
            if case .ready(let id) = deck.state { return id == "long3" }
            return false
        }
        XCTAssertTrue(readyAgain)
        let ringFilledAgain = await waitUntil(timeout: 5.0) {
            (deck.bufferedTime ?? 0) >= 0.3
        }
        XCTAssertTrue(ringFilledAgain)
        let slowReader = mixer.makePCMReader(
            for: entry,
            options: DabPCMReaderOptions(
                maximumChunkFrames: 256,
                maximumBufferedFrames: 512,
                mode: .fullEntry
            )
        )
        do {
            _ = try await slowReader.nextChunk()
            XCTFail("expected overflow")
        } catch let error as DabPCMReaderError {
            XCTAssertEqual(error.code, .bufferOverflow)
        }
        XCTAssertEqual(deck.state, .ready(entryID: "long3"))
        deck.start()
        let headAgain = try renderFrames(mixer, count: 4_096)
        for index in 0..<4_096 {
            XCTAssertEqual(headAgain.left[index], expected.left[index], accuracy: 1e-5)
        }
        XCTAssertFalse(deck.lastRenderUnderrun)
        deck.stop()
    }

    func testProbeSourceCharacteristicsForLocalRemoteFixedAndICY() async throws {
        let recorder = PCMResolverRecorder()
        let localEntry = AudioEntry(
            id: "probe-local",
            resolver: { reason in
                recorder.record(reason)
                return .file(url: TestFixtures.url("pair_a_lame.mp3"))
            }
        )
        let localInfo = try await DabPCMReader.probe(
            entry: localEntry,
            configuration: configuration()
        )
        XCTAssertTrue(localInfo.isFinite)
        XCTAssertTrue(localInfo.isSeekable)
        XCTAssertEqual(try XCTUnwrap(localInfo.duration), 0.5, accuracy: 0.02)
        XCTAssertEqual(recorder.reasons, ["prefetch"])

        let server = try LocalTestServer()
        defer { server.stop() }
        let fixedInfo = try await DabPCMReader.probe(
            entry: AudioEntry(
                id: "probe-remote",
                source: .remote(url: server.url(for: "pair_a_lame.mp3"), headers: [:])
            ),
            configuration: configuration()
        )
        XCTAssertTrue(fixedInfo.isFinite)
        XCTAssertTrue(fixedInfo.isSeekable)
        XCTAssertEqual(try XCTUnwrap(fixedInfo.duration), 0.5, accuracy: 0.02)

        let icyInfo = try await DabPCMReader.probe(
            entry: AudioEntry(
                id: "probe-icy",
                source: .remote(
                    url: server.url(for: "pair_a_lame.mp3", queryItems: [
                        URLQueryItem(name: "icy", value: "1"),
                        URLQueryItem(name: "metaint", value: "2048")
                    ]),
                    headers: [:]
                )
            ),
            configuration: configuration()
        )
        XCTAssertFalse(icyInfo.isFinite)
        XCTAssertFalse(icyInfo.isSeekable)
        XCTAssertNil(icyInfo.duration)

        do {
            _ = try await DabPCMReader.probe(
                entry: AudioEntry(id: "probe-invalid"),
                configuration: configuration()
            )
            XCTFail("expected invalid source")
        } catch let error as DabPCMReaderError {
            XCTAssertEqual(error.code, .invalidSource)
        }
        do {
            _ = try await DabPCMReader.probe(
                entry: AudioEntry(
                    id: "probe-resolver-fail",
                    resolver: { _ in throw NSError(domain: "Probe", code: 1) }
                ),
                configuration: configuration()
            )
            XCTFail("expected resolver failure")
        } catch let error as DabPCMReaderError {
            XCTAssertEqual(error.code, .resolverFailed)
        }
    }

    func testPlaybackStopSeekAndFailureInterruptReaders() async throws {
        // Terminal resolver failure is delivered as a structured reader error.
        let badEntry = AudioEntry(
            id: "bad",
            resolver: { _ in throw NSError(domain: "PCMReaderTest", code: 9) }
        )
        let badPlayer = DabPlayer(
            configuration: configuration(),
            mode: .manualRendering
        )
        badPlayer.play(badEntry)
        let badReader = badPlayer.makePCMReader(for: badEntry)
        do {
            _ = try await badReader.nextChunk()
            XCTFail("expected resolver failure")
        } catch let error as DabPCMReaderError {
            XCTAssertEqual(error.code, .resolverFailed)
        }
        let failed = await waitUntil {
            if case .failed = badPlayer.state { return true }
            return false
        }
        XCTAssertTrue(failed)

        // Stopping playback interrupts an attached reader after queued chunks.
        let expected = try decodeReferenceFixture("pair_a_lame.mp3")
        let stopPlayer = DabPlayer(
            configuration: configuration(targetBufferDuration: 0.1),
            mode: .manualRendering
        )
        let stopEntry = AudioEntry(
            id: "stop-interrupt",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        stopPlayer.play(stopEntry)
        let playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = stopPlayer.state { return id == "stop-interrupt" }
            return false
        }
        XCTAssertTrue(playing)
        let stopReader = stopPlayer.makePCMReader(for: stopEntry)
        stopPlayer.stop(clearQueue: true)
        XCTAssertEqual(stopPlayer.state, .stopped)
        var stopError: DabPCMReaderError?
        while true {
            do {
                let chunk = try await stopReader.nextChunk()
                if chunk == nil { break }
            } catch let error as DabPCMReaderError {
                stopError = error
                break
            }
        }
        XCTAssertEqual(stopError?.code, .sourceInterrupted)

        // Seeking creates a new producer generation; old readers are
        // interrupted and new readers follow the new seek base timeline.
        let mixer = DabMixer(
            configuration: configuration(targetBufferDuration: 0.1),
            mode: .manualRendering,
            maximumDeckCount: 2,
            declickFrameCount: 0
        )
        let entry = AudioEntry(
            id: "seek",
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        )
        let deck = try XCTUnwrap(mixer.makeDeck(id: "seek"))
        deck.prepare(entry)
        let ready = await waitUntil(timeout: 5.0) {
            if case .ready(let id) = deck.state { return id == "seek" }
            return false
        }
        XCTAssertTrue(ready)
        let oldReader = mixer.makePCMReader(for: entry)
        deck.seek(to: 0.25)
        var seekError: DabPCMReaderError?
        while true {
            do {
                let chunk = try await oldReader.nextChunk()
                if chunk == nil { break }
            } catch let error as DabPCMReaderError {
                seekError = error
                break
            }
        }
        XCTAssertEqual(seekError?.code, .sourceInterrupted)
        let settled = await waitUntil(timeout: 5.0) {
            if case .ready(let id) = deck.state { return id == "seek" }
            return false
        }
        XCTAssertTrue(settled)
        let newReader = mixer.makePCMReader(for: entry)
        let maybeFirstChunk = try await newReader.nextChunk()
        let firstChunk = try XCTUnwrap(maybeFirstChunk)
        XCTAssertEqual(firstChunk.startFrame, 11_025)
        XCTAssertGreaterThan(firstChunk.frameCount, 0)
        for index in 0..<min(firstChunk.frameCount, 1_024) {
            XCTAssertEqual(
                firstChunk.left[index],
                expected.left[11_025 + index],
                accuracy: 1e-6
            )
        }
        newReader.cancel()
        let afterCancel = try await newReader.nextChunk()
        XCTAssertNil(afterCancel)
    }
}
