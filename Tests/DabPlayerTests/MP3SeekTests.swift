import AudioToolbox
import XCTest
@testable import DabPlayer

@MainActor
final class MP3SeekTests: XCTestCase {
    private let markersFixture = "markers_15s_lame.mp3"

    func testPlannerFindsAnchorWindowAndDiscardMatchesReferencePCM() throws {
        let reference = try decodeReferenceFixture(markersFixture)
        let file = try FileByteSource(url: TestFixtures.url(markersFixture))
        let targetFrame: Int64 = 319_725 // 7.25 s
        let plan = try XCTUnwrap(try MP3SeekPlanner.makePlan(
            source: file,
            targetOutputFrame: targetFrame,
            outputSampleRate: 44_100
        ))
        print(
            "MP3_SEEK_PLAN anchorByte=\(plan.anchorByteOffset) anchorFrame=\(plan.anchorFrameIndex) "
                + "discard=\(plan.discardFrames) duration=\(plan.duration)"
        )
        XCTAssertEqual(plan.duration, 15.0, accuracy: 0.02)
        XCTAssertGreaterThanOrEqual(plan.discardFrames, 4_608)

        let window = WindowedByteSource(base: file, startOffset: plan.anchorByteOffset, prefix: plan.headerPrefix)
        let decoder = try PCMDecoder(source: window, preferredFileTypeHint: kAudioFileMP3Type)
        _ = try decoder.configure(sampleRate: 44_100)
        let pcm = try readAfterDiscard(
            decoder: decoder,
            discardFrames: plan.discardFrames,
            wantedFrames: 16_384
        )
        let start = Int(targetFrame)
        XCTAssertEqual(pcm.frameCount, 16_384)
        XCTAssertEqual(pcm.left, Array(reference.left[start..<(start + 16_384)]))
        XCTAssertEqual(pcm.right, Array(reference.right[start..<(start + 16_384)]))
    }

    func testPlannerOnShortMP3AndNonMP3() throws {
        let pairReference = try decodeReferenceFixture("pair_a_lame.mp3")
        let pairFile = try FileByteSource(url: TestFixtures.url("pair_a_lame.mp3"))
        let target: Int64 = 11_025 // 0.25 s
        let plan = try XCTUnwrap(try MP3SeekPlanner.makePlan(
            source: pairFile,
            targetOutputFrame: target,
            outputSampleRate: 44_100
        ))
        let window = WindowedByteSource(base: pairFile, startOffset: plan.anchorByteOffset, prefix: plan.headerPrefix)
        let decoder = try PCMDecoder(source: window, preferredFileTypeHint: kAudioFileMP3Type)
        _ = try decoder.configure(sampleRate: 44_100)
        let available = 22_050 - Int(target)
        let pcm = try readAfterDiscard(
            decoder: decoder,
            discardFrames: plan.discardFrames,
            wantedFrames: available
        )
        let start = Int(target)
        XCTAssertEqual(pcm.frameCount, available)
        XCTAssertEqual(pcm.left, Array(pairReference.left[start..<22_050]))
        XCTAssertEqual(pcm.right, Array(pairReference.right[start..<22_050]))

        let m4a = try FileByteSource(url: TestFixtures.url("pair_a.m4a"))
        XCTAssertNil(try MP3SeekPlanner.makePlan(
            source: m4a,
            targetOutputFrame: 11_025,
            outputSampleRate: 44_100
        ))
    }

    func testUntaggedCBRPlannerMatchesReferenceAndAvoidsWholeFileFetch() throws {
        let fixture = "pair_a_no_lame_header.mp3"
        let reference = try decodeReferenceFixture(fixture)
        XCTAssertEqual(reference.frameCount, 24_192)
        let targetFrame: Int64 = 11_025 // 0.25 s
        let file = try FileByteSource(url: TestFixtures.url(fixture))
        let plan = try XCTUnwrap(try MP3SeekPlanner.makePlan(
            source: file,
            targetOutputFrame: targetFrame,
            outputSampleRate: 44_100
        ))
        XCTAssertTrue(plan.headerPrefix.isEmpty)
        XCTAssertEqual(plan.duration, Double(reference.frameCount) / 44_100, accuracy: 0.03)

        let window = WindowedByteSource(
            base: file,
            startOffset: plan.anchorByteOffset,
            prefix: plan.headerPrefix
        )
        let decoder = try PCMDecoder(source: window, preferredFileTypeHint: kAudioFileMP3Type)
        _ = try decoder.configure(sampleRate: 44_100, queryDuration: false)
        let available = reference.frameCount - Int(targetFrame)
        let pcm = try readAfterDiscard(
            decoder: decoder,
            discardFrames: plan.discardFrames,
            wantedFrames: available
        )
        let start = Int(targetFrame)
        XCTAssertEqual(pcm.frameCount, available)
        XCTAssertEqual(pcm.left, Array(reference.left[start..<reference.frameCount]))
        XCTAssertEqual(pcm.right, Array(reference.right[start..<reference.frameCount]))

        // Repeating the untagged fixture yields a long CBR stream; opening it
        // for duration and planning a seek must touch only bounded header and
        // anchor ranges, not the whole file.
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dabplayer-untagged-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let fixtureData = try Data(contentsOf: TestFixtures.url(fixture))
        let longName = "untagged-long.mp3"
        var repeated = Data()
        for _ in 0..<30 {
            repeated.append(fixtureData)
        }
        try repeated.write(to: temporaryDirectory.appendingPathComponent(longName))
        let server = try LocalTestServer(fixtures: temporaryDirectory)
        defer { server.stop() }
        let source = try HTTPRangeByteSource(
            url: server.url(for: longName),
            headers: [:],
            blockSize: 8_192,
            maxCachedBlocks: 16
        )
        let decoderForDuration = try PCMDecoder(source: source)
        let info = try decoderForDuration.configure(sampleRate: 44_100)
        XCTAssertEqual(info.duration, Double(reference.frameCount) * 30 / 44_100, accuracy: 0.05)
        XCTAssertLessThan(source.fetchedPayloadBytes, 64_000)
        XCTAssertLessThanOrEqual(source.payloadRequestCount, 4)

        let longPlan = try XCTUnwrap(try MP3SeekPlanner.makePlan(
            source: source,
            targetOutputFrame: 44_100 * 5,
            outputSampleRate: 44_100
        ))
        XCTAssertTrue(longPlan.headerPrefix.isEmpty)
        XCTAssertLessThan(source.fetchedPayloadBytes, 96_000)
        XCTAssertLessThanOrEqual(source.payloadRequestCount, 6)
    }

    func testUntaggedCBRPlannerResampledMatchesReference() throws {
        let fixture = "pair_a_no_lame_header.mp3"
        let reference = try decodeReferenceFixture(fixture, sampleRate: 48_000)
        let targetFrame: Int64 = 24_000 // 0.5 s at 48 kHz
        let file = try FileByteSource(url: TestFixtures.url(fixture))
        let plan = try XCTUnwrap(try MP3SeekPlanner.makePlan(
            source: file,
            targetOutputFrame: targetFrame,
            outputSampleRate: 48_000
        ))
        XCTAssertTrue(plan.headerPrefix.isEmpty)
        let window = WindowedByteSource(
            base: file,
            startOffset: plan.anchorByteOffset,
            prefix: plan.headerPrefix
        )
        let decoder = try PCMDecoder(source: window, preferredFileTypeHint: kAudioFileMP3Type)
        _ = try decoder.configure(sampleRate: 48_000, queryDuration: false)
        let wanted = min(8_192, reference.frameCount - Int(targetFrame))
        let pcm = try readAfterDiscard(
            decoder: decoder,
            discardFrames: plan.discardFrames,
            wantedFrames: wanted
        )
        let start = Int(targetFrame)
        XCTAssertEqual(pcm.frameCount, wanted)
        XCTAssertEqual(pcm.left, Array(reference.left[start..<(start + wanted)]))
        XCTAssertEqual(pcm.right, Array(reference.right[start..<(start + wanted)]))
    }

    func testInfoTagWithFFmpegEncoderNameUsesPlanAndMatchesReference() throws {
        let fixtureName = markersFixture
        var data = try Data(contentsOf: TestFixtures.url(fixtureName))
        let searchLimit = min(data.count, 2_048)
        let range = data.startIndex..<(data.startIndex + searchLimit)
        guard let lameRange = data.range(of: Data("LAME".utf8), options: [], in: range) else {
            XCTFail("fixture should contain a LAME tag")
            return
        }
        data.replaceSubrange(lameRange, with: Data("Lavc".utf8))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dabplayer-lavc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("lavc-info.mp3")
        try data.write(to: url)

        let reference = try decodeReferenceFixture(fixtureName)
        let targetFrame: Int64 = 319_725
        let source = try FileByteSource(url: url)
        let plan = try XCTUnwrap(try MP3SeekPlanner.makePlan(
            source: source,
            targetOutputFrame: targetFrame,
            outputSampleRate: 44_100
        ))
        XCTAssertEqual(plan.duration, 15.0, accuracy: 0.02)
        let window = WindowedByteSource(
            base: source,
            startOffset: plan.anchorByteOffset,
            prefix: plan.headerPrefix
        )
        let decoder = try PCMDecoder(source: window, preferredFileTypeHint: kAudioFileMP3Type)
        _ = try decoder.configure(sampleRate: 44_100, queryDuration: false)
        let pcm = try readAfterDiscard(
            decoder: decoder,
            discardFrames: plan.discardFrames,
            wantedFrames: 8_192
        )
        let start = Int(targetFrame)
        XCTAssertEqual(pcm.frameCount, 8_192)
        XCTAssertEqual(pcm.left, Array(reference.left[start..<(start + 8_192)]))
        XCTAssertEqual(pcm.right, Array(reference.right[start..<(start + 8_192)]))
    }

    func testPlannerOverLocalHTTPUsesBoundedSeekBytes() throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let source = try HTTPRangeByteSource(
            url: server.url(for: markersFixture),
            headers: [:],
            blockSize: 8_192,
            maxCachedBlocks: 16
        )
        let targetFrame: Int64 = 319_725
        let reference = try decodeReferenceFixture(markersFixture)
        let plan = try XCTUnwrap(try MP3SeekPlanner.makePlan(
            source: source,
            targetOutputFrame: targetFrame,
            outputSampleRate: 44_100
        ))
        let planBytes = source.fetchedPayloadBytes
        let planRequests = source.payloadRequestCount
        print("MP3_SEEK_HTTP planBytes=\(planBytes) planRequests=\(planRequests) anchor=\(plan.anchorByteOffset)")
        XCTAssertLessThanOrEqual(planBytes, 32_768)
        XCTAssertLessThanOrEqual(planRequests, 4)

        let window = WindowedByteSource(base: source, startOffset: plan.anchorByteOffset, prefix: plan.headerPrefix)
        let decoder = try PCMDecoder(source: window, preferredFileTypeHint: kAudioFileMP3Type)
        _ = try decoder.configure(sampleRate: 44_100)
        let wanted = 8_192
        var left: [Float] = []
        var right: [Float] = []
        var remainingDiscard = plan.discardFrames
        var firstPCMBytes = 0
        var firstPCMRequests = 0
        var chunkLeft = [Float](repeating: 0, count: 4_096)
        var chunkRight = [Float](repeating: 0, count: 4_096)
        while left.count < wanted {
            let count = try chunkLeft.withUnsafeMutableBufferPointer { lb in
                try chunkRight.withUnsafeMutableBufferPointer { rb in
                    try decoder.readPlanar(maxFrames: 4_096, left: lb.baseAddress!, right: rb.baseAddress!)
                }
            }
            if count == 0 { break }
            var start = 0
            if remainingDiscard > 0 {
                if Int64(count) <= remainingDiscard {
                    remainingDiscard -= Int64(count)
                    continue
                }
                start = Int(remainingDiscard)
                remainingDiscard = 0
                firstPCMBytes = source.fetchedPayloadBytes
                firstPCMRequests = source.payloadRequestCount
            }
            let take = min(count - start, wanted - left.count)
            left.append(contentsOf: chunkLeft[start..<(start + take)])
            right.append(contentsOf: chunkRight[start..<(start + take)])
        }
        print(
            "MP3_SEEK_HTTP firstPCMBytes=\(firstPCMBytes) firstPCMRequests=\(firstPCMRequests) "
                + "totalBytesAfterChunk=\(source.fetchedPayloadBytes) compared=\(left.count)"
        )
        let target = Int(targetFrame)
        XCTAssertEqual(left.count, wanted)
        XCTAssertEqual(left, Array(reference.left[target..<(target + wanted)]))
        XCTAssertEqual(right, Array(reference.right[target..<(target + wanted)]))
        XCTAssertLessThanOrEqual(firstPCMBytes, 49_152)
    }

    func testVBRPlannerOverLocalHTTPUsesBoundedSeekBytes() throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let fixture = "markers_10s_vbr.mp3"
        let source = try HTTPRangeByteSource(
            url: server.url(for: fixture),
            headers: [:],
            blockSize: 8_192,
            maxCachedBlocks: 16
        )
        let reference = try decodeReferenceFixture(fixture)
        let targetFrame: Int64 = 209_475
        let plan = try XCTUnwrap(try MP3SeekPlanner.makePlan(
            source: source,
            targetOutputFrame: targetFrame,
            outputSampleRate: 44_100
        ))
        let planBytes = source.fetchedPayloadBytes
        let planRequests = source.payloadRequestCount
        print("MP3_SEEK_VBR_HTTP planBytes=\(planBytes) planRequests=\(planRequests) anchor=\(plan.anchorByteOffset)")
        XCTAssertLessThanOrEqual(planBytes, 32_768)
        XCTAssertLessThanOrEqual(planRequests, 6)
        let window = WindowedByteSource(base: source, startOffset: plan.anchorByteOffset, prefix: plan.headerPrefix)
        let decoder = try PCMDecoder(source: window, preferredFileTypeHint: kAudioFileMP3Type)
        _ = try decoder.configure(sampleRate: 44_100, queryDuration: false)
        let pcm = try readAfterDiscard(decoder: decoder, discardFrames: plan.discardFrames, wantedFrames: 8_192)
        let start = Int(targetFrame)
        XCTAssertEqual(pcm.left, Array(reference.left[start..<(start + 8_192)]))
        XCTAssertEqual(pcm.right, Array(reference.right[start..<(start + 8_192)]))
    }

    func testVBRPlanLocatesExactAnchorAndMatchesReferencePCM() throws {
        let fixture = "markers_10s_vbr.mp3"
        let reference = try decodeReferenceFixture(fixture)
        XCTAssertEqual(reference.frameCount, 441_000)
        let file = try FileByteSource(url: TestFixtures.url(fixture))
        let targetFrame: Int64 = 209_475 // 4.75 s
        let plan = try XCTUnwrap(try MP3SeekPlanner.makePlan(
            source: file,
            targetOutputFrame: targetFrame,
            outputSampleRate: 44_100
        ))
        print(
            "MP3_SEEK_VBR anchorByte=\(plan.anchorByteOffset) anchorFrame=\(plan.anchorFrameIndex) "
                + "discard=\(plan.discardFrames) duration=\(plan.duration)"
        )
        XCTAssertEqual(plan.duration, 10.0, accuracy: 0.02)
        XCTAssertGreaterThanOrEqual(plan.discardFrames, 4_608)
        let window = WindowedByteSource(
            base: file,
            startOffset: plan.anchorByteOffset,
            prefix: plan.headerPrefix
        )
        let decoder = try PCMDecoder(source: window, preferredFileTypeHint: kAudioFileMP3Type)
        _ = try decoder.configure(sampleRate: 44_100, queryDuration: false)
        let pcm = try readAfterDiscard(
            decoder: decoder,
            discardFrames: plan.discardFrames,
            wantedFrames: 16_384
        )
        let start = Int(targetFrame)
        XCTAssertEqual(pcm.frameCount, 16_384)
        XCTAssertEqual(pcm.left, Array(reference.left[start..<(start + 16_384)]))
        XCTAssertEqual(pcm.right, Array(reference.right[start..<(start + 16_384)]))
    }

    func testResampledCBRPlanMatches48kReferencePCM() throws {
        let reference = try decodeReferenceFixture(markersFixture, sampleRate: 48_000)
        XCTAssertEqual(reference.frameCount, 720_000)
        let file = try FileByteSource(url: TestFixtures.url(markersFixture))
        let targetFrame: Int64 = 348_000 // 7.25 s at 48 kHz
        let plan = try XCTUnwrap(try MP3SeekPlanner.makePlan(
            source: file,
            targetOutputFrame: targetFrame,
            outputSampleRate: 48_000
        ))
        print(
            "MP3_SEEK_RESAMPLED anchorByte=\(plan.anchorByteOffset) anchorFrame=\(plan.anchorFrameIndex) "
                + "discard=\(plan.discardFrames) duration=\(plan.duration) total=\(plan.totalTrimmedFrames)"
        )
        XCTAssertEqual(plan.duration, 15.0, accuracy: 0.02)
        XCTAssertEqual(plan.totalTrimmedFrames, 720_000)
        let window = WindowedByteSource(
            base: file,
            startOffset: plan.anchorByteOffset,
            prefix: plan.headerPrefix
        )
        let decoder = try PCMDecoder(source: window, preferredFileTypeHint: kAudioFileMP3Type)
        _ = try decoder.configure(sampleRate: 48_000, queryDuration: false)
        let pcm = try readAfterDiscard(
            decoder: decoder,
            discardFrames: plan.discardFrames,
            wantedFrames: 16_384
        )
        let start = Int(targetFrame)
        XCTAssertEqual(pcm.frameCount, 16_384)
        XCTAssertEqual(pcm.left, Array(reference.left[start..<(start + 16_384)]))
        XCTAssertEqual(pcm.right, Array(reference.right[start..<(start + 16_384)]))
    }

    func testResampledVBRPlanMatches48kReferencePCM() throws {
        let fixture = "markers_10s_vbr.mp3"
        let reference = try decodeReferenceFixture(fixture, sampleRate: 48_000)
        XCTAssertEqual(reference.frameCount, 480_000)
        let file = try FileByteSource(url: TestFixtures.url(fixture))
        let targetFrame: Int64 = 96_000 // 2.0 s at 48 kHz; aligned TOC anchor exists nearby
        let plan = try XCTUnwrap(try MP3SeekPlanner.makePlan(
            source: file,
            targetOutputFrame: targetFrame,
            outputSampleRate: 48_000
        ))
        print(
            "MP3_SEEK_VBR_RESAMPLED anchorByte=\(plan.anchorByteOffset) anchorFrame=\(plan.anchorFrameIndex) "
                + "discard=\(plan.discardFrames) duration=\(plan.duration) total=\(plan.totalTrimmedFrames)"
        )
        let window = WindowedByteSource(
            base: file,
            startOffset: plan.anchorByteOffset,
            prefix: plan.headerPrefix
        )
        let decoder = try PCMDecoder(source: window, preferredFileTypeHint: kAudioFileMP3Type)
        _ = try decoder.configure(sampleRate: 48_000, queryDuration: false)
        let pcm = try readAfterDiscard(
            decoder: decoder,
            discardFrames: plan.discardFrames,
            wantedFrames: 16_384
        )
        let start = Int(targetFrame)
        XCTAssertEqual(pcm.frameCount, 16_384)
        XCTAssertEqual(pcm.left, Array(reference.left[start..<(start + 16_384)]))
        XCTAssertEqual(pcm.right, Array(reference.right[start..<(start + 16_384)]))
    }

    func testFacadeRemoteUntaggedSeekUsesFastWindowAndMatchesReference() async throws {
        let fixture = "pair_a_no_lame_header.mp3"
        let reference = try decodeReferenceFixture(fixture)
        let server = try LocalTestServer()
        defer { server.stop() }
        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 1.0,
                outputSampleRate: 44_100,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            ),
            mode: .manualRendering
        )
        let engine = try XCTUnwrap(player.engine)
        let resolver = ResolverRecorder()
        let url = server.url(for: fixture)
        player.play(AudioEntry(id: "untagged-seek", resolver: { reason in
            resolver.record(reason)
            return .remote(url: url, headers: [:])
        }))
        var playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "untagged-seek" }
            return false
        }
        XCTAssertTrue(playing)
        XCTAssertFalse(player.lastCurrentOpenUsedFastSeek)
        XCTAssertEqual(player.duration, Double(reference.frameCount) / 44_100, accuracy: 0.03)
        let initialBuffered = await waitUntil(timeout: 5.0) { engine.framesWritten >= 4_096 }
        XCTAssertTrue(initialBuffered)

        let targetFrame: Int64 = 11_025
        player.seek(to: Double(targetFrame) / 44_100)
        XCTAssertEqual(player.state, .buffering(entryID: "untagged-seek"))
        playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "untagged-seek" }
            return false
        }
        XCTAssertTrue(playing)
        XCTAssertTrue(player.lastCurrentOpenUsedFastSeek)
        XCTAssertEqual(player.duration, Double(reference.frameCount) / 44_100, accuracy: 0.03)

        let wanted = 8_192
        let buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(wanted)
        }
        XCTAssertTrue(buffered)
        let rendered = try renderPCM(player, totalFrames: wanted)
        let start = Int(targetFrame)
        XCTAssertEqual(rendered.left, Array(reference.left[start..<(start + wanted)]))
        XCTAssertEqual(rendered.right, Array(reference.right[start..<(start + wanted)]))
        XCTAssertEqual(resolver.reasons.count, 1)
        player.stop(clearQueue: true)
        XCTAssertEqual(player.state, .stopped)
    }

    func testFacadeRemoteMP3SeekUsesFastWindowAndMatchesReference() async throws {
        try await verifyRemoteSeekUsesFastWindow(
            fixture: markersFixture,
            outputSampleRate: 44_100,
            targetOutputFrame: 319_725,
            expectedDuration: 15.0
        )
    }

    func testFacadeRemoteVBRSeekUsesFastWindowAndMatchesReference() async throws {
        try await verifyRemoteSeekUsesFastWindow(
            fixture: "markers_10s_vbr.mp3",
            outputSampleRate: 44_100,
            targetOutputFrame: 209_475,
            expectedDuration: 10.0
        )
    }

    func testFacadeRemoteResampledSeekUsesFastWindowAndMatchesReference() async throws {
        try await verifyRemoteSeekUsesFastWindow(
            fixture: markersFixture,
            outputSampleRate: 48_000,
            targetOutputFrame: 348_000,
            expectedDuration: 15.0
        )
    }

    private func verifyRemoteSeekUsesFastWindow(
        fixture: String,
        outputSampleRate: Double,
        targetOutputFrame: Int64,
        expectedDuration: TimeInterval
    ) async throws {
        let server = try LocalTestServer(rateBytesPerSecond: 64_000)
        defer { server.stop() }
        let reference = try decodeReferenceFixture(fixture, sampleRate: outputSampleRate)
        let player = DabPlayer(
            configuration: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 1.0,
                outputSampleRate: outputSampleRate,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            ),
            mode: .manualRendering
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let url = server.url(for: fixture)
        let entry = AudioEntry(id: "seek", resolver: { _ in .remote(url: url, headers: [:]) })
        player.play(entry)
        var playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "seek" }
            return false
        }
        XCTAssertTrue(playing)
        XCTAssertFalse(player.lastCurrentOpenUsedFastSeek)
        XCTAssertEqual(player.duration, expectedDuration, accuracy: 0.02)

        player.seek(to: Double(targetOutputFrame) / outputSampleRate)
        XCTAssertEqual(player.state, .buffering(entryID: "seek"))
        playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "seek" }
            return false
        }
        XCTAssertTrue(playing)
        XCTAssertTrue(player.lastCurrentOpenUsedFastSeek)
        XCTAssertEqual(player.duration, expectedDuration, accuracy: 0.02)
        XCTAssertEqual(player.currentTime, Double(targetOutputFrame) / outputSampleRate, accuracy: 0.05)

        let wanted = 8_192
        let buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(wanted)
        }
        XCTAssertTrue(buffered)
        let rendered = try renderPCM(player, totalFrames: wanted)
        let start = Int(targetOutputFrame)
        XCTAssertEqual(rendered.left, Array(reference.left[start..<(start + wanted)]))
        XCTAssertEqual(rendered.right, Array(reference.right[start..<(start + wanted)]))

        player.stop(clearQueue: true)
        XCTAssertEqual(player.state, .stopped)
    }

    private func readAfterDiscard(
        decoder: PCMDecoder,
        discardFrames: Int64,
        wantedFrames: Int
    ) throws -> StereoSamples {
        var left: [Float] = []
        var right: [Float] = []
        var remainingDiscard = discardFrames
        var chunkLeft = [Float](repeating: 0, count: 4_096)
        var chunkRight = [Float](repeating: 0, count: 4_096)
        while left.count < wantedFrames {
            let count = try chunkLeft.withUnsafeMutableBufferPointer { lb in
                try chunkRight.withUnsafeMutableBufferPointer { rb in
                    try decoder.readPlanar(maxFrames: 4_096, left: lb.baseAddress!, right: rb.baseAddress!)
                }
            }
            if count == 0 { break }
            var start = 0
            if remainingDiscard > 0 {
                if Int64(count) <= remainingDiscard {
                    remainingDiscard -= Int64(count)
                    continue
                }
                start = Int(remainingDiscard)
                remainingDiscard = 0
            }
            let take = min(count - start, wantedFrames - left.count)
            left.append(contentsOf: chunkLeft[start..<(start + take)])
            right.append(contentsOf: chunkRight[start..<(start + take)])
        }
        return StereoSamples(left: left, right: right)
    }

    private func renderPCM(_ player: DabPlayer, totalFrames: Int) throws -> StereoSamples {
        let engine = try XCTUnwrap(player.engine)
        var left: [Float] = []
        var right: [Float] = []
        while left.count < totalFrames {
            let remaining = totalFrames - left.count
            let chunk = try engine.renderOffline(maxFrames: min(4_096, remaining))
            XCTAssertEqual(chunk.frameCount, min(4_096, remaining))
            left.append(contentsOf: chunk.left)
            right.append(contentsOf: chunk.right)
        }
        return StereoSamples(left: left, right: right)
    }
}
