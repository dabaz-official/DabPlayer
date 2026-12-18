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

    func testFacadeRemoteMP3SeekUsesFastWindowAndMatchesReference() async throws {
        let server = try LocalTestServer(rateBytesPerSecond: 64_000)
        defer { server.stop() }
        let reference = try decodeReferenceFixture(markersFixture)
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
        let url = server.url(for: markersFixture)
        let entry = AudioEntry(id: "seek", resolver: { _ in .remote(url: url, headers: [:]) })
        player.play(entry)
        var playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "seek" }
            return false
        }
        XCTAssertTrue(playing)
        XCTAssertFalse(player.lastCurrentOpenUsedFastSeek)
        XCTAssertEqual(player.duration, 15.0, accuracy: 0.02)

        let targetFrame: Int64 = 319_725
        player.seek(to: Double(targetFrame) / 44_100)
        XCTAssertEqual(player.state, .buffering(entryID: "seek"))
        playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "seek" }
            return false
        }
        XCTAssertTrue(playing)
        XCTAssertTrue(player.lastCurrentOpenUsedFastSeek)
        XCTAssertEqual(player.duration, 15.0, accuracy: 0.02)
        XCTAssertEqual(player.currentTime, Double(targetFrame) / 44_100, accuracy: 0.05)

        let wanted = 8_192
        let buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(wanted)
        }
        XCTAssertTrue(buffered)
        let rendered = try renderPCM(player, totalFrames: wanted)
        let start = Int(targetFrame)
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
