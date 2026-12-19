import XCTest
@testable import DabPlayer

@MainActor
final class ICYMetadataTests: XCTestCase {
    private let staticFields: [String: String] = [
        "icy-name": "DabPlayer Test Radio",
        "icy-genre": "Synthwave",
        "icy-br": "128",
        "ice-url": "http://example.test/radio",
    ]

    private let titles: [(title: String, url: String)] = [
        ("Artist One - Song One", "http://example.test/song-one"),
        ("Artist Two - Song Two", "http://example.test/song-two"),
        ("Artist Three - O'Reilly", "http://example.test/song-three"),
        ("Artist Four - 你好", "http://example.test/song-four"),
    ]

    func testParserHeaderFieldsAndMetadataBlocks() throws {
        let headers = ICYMetadataParser.headerFields(from: [
            "Icy-Name": " Station ",
            "ice-genre": "Jazz",
            "icy-br": "128",
            "icy-metaint": "4096",
            "Content-Type": "audio/mpeg",
            "icy-empty": "   ",
        ])
        XCTAssertEqual(headers, [
            "icy-name": "Station",
            "ice-genre": "Jazz",
            "icy-br": "128",
        ])

        let first = "StreamTitle='Artist - O'Reilly';StreamUrl='http://example.test/x';"
        let padded = Data(first.utf8) + Data(repeating: 0, count: 19)
        XCTAssertEqual(ICYMetadataParser.parseMetadataBlock(padded), [
            "StreamTitle": "Artist - O'Reilly",
            "StreamUrl": "http://example.test/x",
        ])

        let unicode = Data("StreamTitle='你好';".utf8) + Data(repeating: 0, count: 9)
        XCTAssertEqual(ICYMetadataParser.parseMetadataBlock(unicode), ["StreamTitle": "你好"])

        var latin1 = Data("StreamTitle='Caf".utf8)
        latin1.append(0xE9)
        latin1.append(contentsOf: Data("';".utf8))
        XCTAssertEqual(ICYMetadataParser.parseMetadataBlock(latin1), ["StreamTitle": "Café"])

        let escaped = Data("StreamTitle='Bob\\'s Song';".utf8)
        XCTAssertEqual(ICYMetadataParser.parseMetadataBlock(escaped), ["StreamTitle": "Bob's Song"])
        XCTAssertEqual(ICYMetadataParser.parseMetadataBlock(Data(repeating: 0, count: 32)), [:])
    }

    func testDemuxerSplitsAudioAndMetadataAcrossChunks() throws {
        func block(_ text: String) -> Data {
            let bytes = [UInt8](text.utf8)
            let units = max(1, (bytes.count + 15) / 16)
            var padded = bytes
            padded.append(contentsOf: [UInt8](repeating: 0, count: units * 16 - bytes.count))
            return Data([UInt8(units)] + padded)
        }

        let audio = Data((0..<16).map { UInt8($0) })
        let firstBlock = block("StreamTitle='First';")
        let secondBlock = block("StreamTitle='Second';StreamUrl='http://example.test/u';")
        var stream = Data()
        stream.append(audio[0..<4])
        stream.append(firstBlock)
        stream.append(audio[4..<8])
        stream.append(UInt8(0)) // zero-length block means no metadata change
        stream.append(audio[8..<12])
        stream.append(secondBlock)
        stream.append(audio[12..<16])

        var demuxer = ICYStreamDemuxer(metaint: 4)
        var collectedAudio = Data()
        var blocks: [Data] = []
        var position = 0
        let sizes = [1, 2, 3, 5, 7, 11]
        var sizeIndex = 0
        while position < stream.count {
            let take = min(sizes[sizeIndex % sizes.count], stream.count - position)
            sizeIndex += 1
            let chunk = stream.subdata(in: position..<(position + take))
            let result = demuxer.consume(chunk)
            XCTAssertEqual(result.consumed, take)
            collectedAudio.append(result.audio)
            blocks.append(contentsOf: result.metadataBlocks)
            position += take
        }
        XCTAssertEqual(collectedAudio, audio)
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(ICYMetadataParser.parseMetadataBlock(blocks[0]), ["StreamTitle": "First"])
        XCTAssertEqual(ICYMetadataParser.parseMetadataBlock(blocks[1]), [
            "StreamTitle": "Second",
            "StreamUrl": "http://example.test/u",
        ])
    }

    func testStreamingSourceDemuxesAudioAndEmitsMetadataOverLocalHTTP() throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let fixture = "pair_a_lame.mp3"
        let original = try Data(contentsOf: TestFixtures.url(fixture))
        let url = server.url(for: fixture, queryItems: [
            URLQueryItem(name: "icy", value: "1"),
            URLQueryItem(name: "metaint", value: "2048"),
        ])
        let source = try HTTPRemoteByteSourceFactory.make(
            url: url,
            headers: ["X-Test-Header": "value"]
        )
        XCTAssertTrue(source is ICYStreamingByteSource)
        XCTAssertFalse(source.isSeekable)
        XCTAssertTrue(try source.read(at: Int64.max - 128, count: 4).isEmpty)

        var collected = Data()
        var offset: Int64 = 0
        while true {
            let chunk = try source.read(at: offset, count: 4_096)
            if chunk.isEmpty { break }
            collected.append(chunk)
            offset += Int64(chunk.count)
            XCTAssertLessThanOrEqual(collected.count, original.count)
        }
        XCTAssertEqual(collected, original)

        let events = source.drainMetadataEvents()
        XCTAssertEqual(events.count, 5)
        XCTAssertEqual(events[0], staticFields)
        for (index, expectedTitle) in titles.enumerated() {
            var snapshot = staticFields
            snapshot["StreamTitle"] = expectedTitle.title
            snapshot["StreamUrl"] = expectedTitle.url
            XCTAssertEqual(events[index + 1], snapshot)
        }
        XCTAssertTrue(source.drainMetadataEvents().isEmpty)
    }

    func testFacadeICYStreamDecodesAudioAndEmitsMetadataEvents() async throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let fixture = "pair_a_lame.mp3"
        let expected = try decodeReferenceFixture(fixture)
        let url = server.url(for: fixture, queryItems: [
            URLQueryItem(name: "icy", value: "1"),
            URLQueryItem(name: "metaint", value: "2048"),
        ])
        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 1.0,
                outputSampleRate: 44_100,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            ),
            mode: .manualRendering
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)

        player.play(AudioEntry(
            id: "icy",
            source: .remote(url: url, headers: ["X-Test-Header": "value"])
        ))
        let playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "icy" }
            return false
        }
        XCTAssertTrue(playing)
        XCTAssertFalse(player.isSeekable)
        XCTAssertEqual(player.duration, 0)

        let metadataArrived = await waitUntil(timeout: 5.0) {
            recorder.metadataEvents.count >= 5
        }
        XCTAssertTrue(metadataArrived)
        XCTAssertEqual(recorder.metadataEvents.count, 5)
        let entryChangeIndex = recorder.events.firstIndex { event in
            if case .currentEntryChanged(let entryID) = event { return entryID == "icy" }
            return false
        }
        let firstMetadataIndex = recorder.events.firstIndex { event in
            if case .metadata = event { return true }
            return false
        }
        XCTAssertNotNil(entryChangeIndex)
        XCTAssertNotNil(firstMetadataIndex)
        if let entryChangeIndex, let firstMetadataIndex {
            XCTAssertLessThan(entryChangeIndex, firstMetadataIndex)
        }
        XCTAssertEqual(recorder.metadataEvents[0], staticFields)
        for (index, expectedTitle) in titles.enumerated() {
            var snapshot = staticFields
            snapshot["StreamTitle"] = expectedTitle.title
            snapshot["StreamUrl"] = expectedTitle.url
            XCTAssertEqual(recorder.metadataEvents[index + 1], snapshot)
        }

        let buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(expected.frameCount)
        }
        XCTAssertTrue(buffered)

        player.seek(to: 0.25)
        XCTAssertEqual(player.state, .playing(entryID: "icy"))

        var renderedLeft: [Float] = []
        var renderedRight: [Float] = []
        while renderedLeft.count < expected.frameCount {
            let remaining = expected.frameCount - renderedLeft.count
            let chunk = try engine.renderOffline(maxFrames: min(4_096, remaining))
            renderedLeft.append(contentsOf: chunk.left)
            renderedRight.append(contentsOf: chunk.right)
        }
        XCTAssertEqual(renderedLeft, expected.left)
        XCTAssertEqual(renderedRight, expected.right)

        let stopped = await waitUntil(timeout: 5.0) {
            player.state == .stopped
        }
        XCTAssertTrue(stopped)
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testICYStreamReconnectsAfterMidStreamDrop() async throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let fixture = "pair_a_lame.mp3"
        let expected = try decodeReferenceFixture(fixture)
        let url = server.url(for: fixture, queryItems: [
            URLQueryItem(name: "icy", value: "1"),
            URLQueryItem(name: "metaint", value: "2048"),
            URLQueryItem(name: "drop_after_bytes", value: "4096"),
            URLQueryItem(name: "drop_once", value: "1"),
        ])
        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 1.0,
                outputSampleRate: 44_100,
                retryPolicy: RetryPolicy(maxRetries: 1, initialDelay: 0.02, maxDelay: 0.02)
            ),
            mode: .manualRendering
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let reasons = ResolverRecorder()
        let entry = AudioEntry(id: "icy-retry", resolver: { reason in
            reasons.record(reason)
            return .remote(url: url, headers: [:])
        })
        player.play(entry)

        let active = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "icy-retry" }
            return player.state == .stopped
        }
        XCTAssertTrue(active)
        let recovered = await waitUntil(timeout: 5.0) {
            reasons.reasons.count >= 2 && engine.framesWritten >= UInt64(expected.frameCount)
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(reasons.reasons.count, 2)
        if case .initialLoad = reasons.reasons[0] {
            // expected first connection
        } else {
            XCTFail("first connection should resolve with initialLoad")
        }
        if case .retry(let attempt) = reasons.reasons[1] {
            XCTAssertEqual(attempt, 1)
        } else {
            XCTFail("mid-stream drop should reconnect with retry(1)")
        }
        XCTAssertTrue(recorder.failures.isEmpty)

        var rendered = 0
        while player.state != .stopped && rendered < 400 {
            _ = try engine.renderOffline(maxFrames: 4_096)
            rendered += 1
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(player.state, .stopped)
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertEqual(recorder.entryChangeIDs, ["icy-retry", nil])
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testICYStreamSurvivesRepeatedDropsAndKeepsMonotonicTimeline() async throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let fixture = "pair_a_lame.mp3"
        let expected = try decodeReferenceFixture(fixture)
        let url = server.url(for: fixture, queryItems: [
            URLQueryItem(name: "icy", value: "1"),
            URLQueryItem(name: "metaint", value: "2048"),
            URLQueryItem(name: "drop_after_bytes", value: "4096"),
            URLQueryItem(name: "drop_count", value: "2"),
            URLQueryItem(name: "drop_delay_ms", value: "200"),
        ])
        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 1.0,
                outputSampleRate: 44_100,
                retryPolicy: RetryPolicy(maxRetries: 1, initialDelay: 0.01, maxDelay: 0.01)
            ),
            mode: .manualRendering
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let reasons = ResolverRecorder()
        player.play(AudioEntry(id: "icy-repeated", resolver: { reason in
            reasons.record(reason)
            return .remote(url: url, headers: [:])
        }))

        let active = await waitUntil(timeout: 5.0) {
            if case .playing = player.state { return true }
            return player.state == .stopped
        }
        XCTAssertTrue(active)
        let recovered = await waitUntil(timeout: 5.0) {
            reasons.reasons.count >= 3 && engine.framesWritten >= UInt64(expected.frameCount)
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(reasons.reasons.count, 3)
        XCTAssertTrue(recorder.failures.isEmpty)
        if case .initialLoad = reasons.reasons[0] {
            // expected initial load
        } else {
            XCTFail("first connection should resolve with initialLoad")
        }
        for reason in reasons.reasons.dropFirst() {
            if case .retry(let attempt) = reason {
                XCTAssertEqual(attempt, 1)
            } else {
                XCTFail("each reconnect should resolve with retry(1)")
            }
        }

        var rendered = 0
        while player.state != .stopped && rendered < 400 {
            _ = try engine.renderOffline(maxFrames: 4_096)
            rendered += 1
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(player.state, .stopped)
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertEqual(recorder.entryChangeIDs, ["icy-repeated", nil])
        XCTAssertTrue(recorder.failures.isEmpty)
        var previousTime: TimeInterval = -1
        for progress in recorder.progressEvents {
            XCTAssertGreaterThanOrEqual(progress.currentTime + 0.001, previousTime)
            previousTime = progress.currentTime
        }
    }

    func testSequentialFactoryPreferFlagOpensStreamingSourceDirectly() throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let fixture = "pair_a_lame.mp3"
        let original = try Data(contentsOf: TestFixtures.url(fixture))
        let source = try HTTPRemoteByteSourceFactory.make(
            url: server.url(for: fixture),
            headers: [:],
            preferSequential: true
        )
        XCTAssertTrue(source is ICYStreamingByteSource)
        XCTAssertFalse(source.isSeekable)
        var collected = Data()
        var offset: Int64 = 0
        while true {
            let chunk = try source.read(at: offset, count: 4_096)
            if chunk.isEmpty { break }
            collected.append(chunk)
            offset += Int64(chunk.count)
            XCTAssertLessThanOrEqual(collected.count, original.count)
        }
        XCTAssertEqual(collected, original)
    }

    func testLiveSequentialStreamDoesNotPreloadNextOrRepeatEntry() async throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let liveURL = server.url(for: "markers_15s_lame.mp3", queryItems: [
            URLQueryItem(name: "icy", value: "1"),
            URLQueryItem(name: "metaint", value: "8192"),
        ])

        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 0.5,
                outputSampleRate: 44_100,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            ),
            mode: .manualRendering
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let nextReasons = ResolverRecorder()
        let entryA = AudioEntry(
            id: "live-a",
            source: .remote(url: liveURL, headers: [:])
        )
        let entryB = AudioEntry(id: "live-b", resolver: { reason in
            nextReasons.record(reason)
            return .remote(url: liveURL, headers: [:])
        })
        player.setQueue([entryA, entryB], startingAt: 0)
        let playingA = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "live-a" }
            return false
        }
        XCTAssertTrue(playingA)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(player.preloadedNextEntryID)
        XCTAssertTrue(nextReasons.reasons.isEmpty)
        XCTAssertTrue(recorder.failures.isEmpty)
        player.stop(clearQueue: true)

        let loopPlayer = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 0.5,
                outputSampleRate: 44_100,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            ),
            mode: .manualRendering
        )
        let loopReasons = ResolverRecorder()
        let loopRecorder = EventRecorder()
        loopPlayer.delegate = loopRecorder
        loopPlayer.loopMode = .one
        loopPlayer.play(AudioEntry(id: "live-loop", resolver: { reason in
            loopReasons.record(reason)
            return .remote(url: liveURL, headers: [:])
        }))
        let loopPlaying = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = loopPlayer.state { return id == "live-loop" }
            return false
        }
        XCTAssertTrue(loopPlaying)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(loopPlayer.preloadedNextEntryID)
        XCTAssertEqual(loopReasons.reasons.count, 1)
        XCTAssertTrue(loopRecorder.failures.isEmpty)
        loopPlayer.stop(clearQueue: true)
    }

    func testStoppingSlowICYStreamCancelsWithoutLateFailure() async throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let fixture = "pair_a_lame.mp3"
        let url = server.url(for: fixture, queryItems: [
            URLQueryItem(name: "icy", value: "1"),
            URLQueryItem(name: "metaint", value: "2048"),
            URLQueryItem(name: "delay_ms", value: "40"),
        ])
        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 1.0,
                outputSampleRate: 44_100,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            ),
            mode: .manualRendering
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let entry = AudioEntry(id: "icy-slow", source: .remote(url: url, headers: [:]))
        player.play(entry)

        let playing = await waitUntil(timeout: 3.0) {
            if case .playing(let id) = player.state { return id == "icy-slow" }
            return false
        }
        XCTAssertTrue(playing)
        player.stop(clearQueue: true)
        XCTAssertEqual(player.state, .stopped)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(player.state, .stopped)
        XCTAssertTrue(recorder.failures.isEmpty)
        XCTAssertEqual(recorder.queueEndedCount, 0)
        XCTAssertEqual(recorder.entryChangeIDs.last ?? nil, nil)
    }
}
