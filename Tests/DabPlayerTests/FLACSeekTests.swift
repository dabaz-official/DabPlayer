import AudioToolbox
import XCTest
@testable import DabPlayer

@MainActor
final class FLACSeekTests: XCTestCase {
    func testPlannerFindsAnchorsAndMatchesReferencePCM() throws {
        let cases: [(name: String, target: Int64, rate: Double)] = [
            ("markers_15s.flac", 319_725, 44_100),
            ("tone_15s.flac", 319_725, 44_100),
            ("tone_15s.flac", 317_952, 44_100), // exact frame-69 boundary
            ("pair_a.flac", 11_025, 44_100),
            ("markers_3s.flac", 33_075, 44_100),
            ("markers_3s.flac", 130_000, 44_100), // last partial block anchor
            ("stereo_pan.flac", 132_300, 44_100),
            ("hires_96k_24bit.flac", 96_000, 96_000),
            ("hires_96k_24bit.flac", 92_160, 96_000), // exact frame-20 boundary
        ]
        for testCase in cases {
            try verifyPlannedWindow(
                fixture: testCase.name,
                targetFrame: testCase.target,
                outputSampleRate: testCase.rate,
                label: "matching"
            )
        }
    }

    func testResampledPlansMatchReferencePCM() throws {
        let cases: [(name: String, target: Int64, rate: Double)] = [
            ("markers_15s.flac", 348_000, 48_000),
            ("markers_15s.flac", 528_000, 48_000),
            ("tone_15s.flac", 348_000, 48_000),
            ("tone_15s.flac", 576_000, 48_000),
            ("hires_96k_24bit.flac", 72_000, 48_000),
            ("hires_96k_24bit.flac", 46_080, 48_000), // warmup step-back
            ("hires_96k_24bit.flac", 95_000, 48_000), // last partial block anchor
            ("hires_96k_24bit.flac", 66_150, 44_100),
        ]
        for testCase in cases {
            try verifyPlannedWindow(
                fixture: testCase.name,
                targetFrame: testCase.target,
                outputSampleRate: testCase.rate,
                label: "resampled"
            )
        }
    }

    func testPlannerRejectsNonFLACUnsupportedRatesAndOutOfRangeTargets() throws {
        let m4a = try FileByteSource(url: TestFixtures.url("pair_a.m4a"))
        XCTAssertNil(try FLACSeekPlanner.makePlan(
            source: m4a,
            targetOutputFrame: 11_025,
            outputSampleRate: 44_100
        ))
        let flac = try FileByteSource(url: TestFixtures.url("pair_a.flac"))
        XCTAssertNil(try FLACSeekPlanner.makePlan(
            source: flac,
            targetOutputFrame: 22_050,
            outputSampleRate: 44_100.5
        ))
        XCTAssertNil(try FLACSeekPlanner.makePlan(
            source: flac,
            targetOutputFrame: -1,
            outputSampleRate: 44_100
        ))
        XCTAssertNil(try FLACSeekPlanner.makePlan(
            source: flac,
            targetOutputFrame: 1_000_000,
            outputSampleRate: 44_100
        ))
    }

    func testPlannerOverLocalHTTPUsesBoundedSeekBytes() throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let cases: [(
            fixture: String,
            target: Int64,
            rate: Double,
            maxPlanBytes: Int,
            maxPlanRequests: Int,
            maxTargetBytes: Int,
            maxTargetRequests: Int
        )] = [
            ("markers_15s.flac", 319_725, 44_100, 32_768, 4, 32_768, 4),
            ("markers_15s.flac", 348_000, 48_000, 32_768, 4, 49_152, 5),
            ("tone_15s.flac", 319_725, 44_100, 32_768, 4, 49_152, 5),
            ("tone_15s.flac", 348_000, 48_000, 32_768, 4, 81_920, 10),
            ("hires_96k_24bit.flac", 72_000, 48_000, 65_536, 8, 81_920, 10),
        ]
        for testCase in cases {
            let source = try HTTPRangeByteSource(
                url: server.url(for: testCase.fixture),
                headers: [:],
                blockSize: 8_192,
                maxCachedBlocks: 16
            )
            let reference = try decodeReferenceFixture(
                testCase.fixture,
                sampleRate: testCase.rate
            )
            let plan = try XCTUnwrap(try FLACSeekPlanner.makePlan(
                source: source,
                targetOutputFrame: testCase.target,
                outputSampleRate: testCase.rate
            ))
            let planBytes = source.fetchedPayloadBytes
            let planRequests = source.payloadRequestCount
            print(
                "FLAC_SEEK_HTTP fixture=\(testCase.fixture) target=\(testCase.target) "
                    + "rate=\(testCase.rate) planBytes=\(planBytes) "
                    + "planRequests=\(planRequests) anchor=\(plan.anchorByteOffset) "
                    + "discard=\(plan.discardFrames)"
            )
            XCTAssertLessThanOrEqual(planBytes, testCase.maxPlanBytes, testCase.fixture)
            XCTAssertLessThanOrEqual(planRequests, testCase.maxPlanRequests, testCase.fixture)

            let window = WindowedByteSource(
                base: source,
                startOffset: plan.anchorByteOffset,
                prefix: plan.headerPrefix,
                readCap: Int.max
            )
            let decoder = try PCMDecoder(
                source: window,
                preferredFileTypeHint: kAudioFileFLACType
            )
            _ = try decoder.configure(sampleRate: testCase.rate, queryDuration: false)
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
                        try decoder.readPlanar(
                            maxFrames: 4_096,
                            left: lb.baseAddress!,
                            right: rb.baseAddress!
                        )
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
            let target = Int(testCase.target)
            XCTAssertEqual(left, Array(reference.left[target..<(target + wanted)]), testCase.fixture)
            XCTAssertEqual(right, Array(reference.right[target..<(target + wanted)]), testCase.fixture)
            XCTAssertGreaterThan(firstPCMBytes, 0, testCase.fixture)
            XCTAssertLessThanOrEqual(firstPCMBytes, testCase.maxTargetBytes, testCase.fixture)
            XCTAssertLessThanOrEqual(firstPCMRequests, testCase.maxTargetRequests, testCase.fixture)
            XCTAssertLessThan(Int64(source.fetchedPayloadBytes), source.size, testCase.fixture)
        }
    }

    func testFacadeRemoteFLACSeekUsesFastWindowAndMatchesReference() async throws {
        let fixture = "markers_15s.flac"
        let outputSampleRate = 48_000.0
        let targetOutputFrame: Int64 = 348_000
        let expectedDuration: TimeInterval = 15.0
        let server = try LocalTestServer(rateBytesPerSecond: 128_000)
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
        let entry = AudioEntry(id: "flac-seek", resolver: { _ in .remote(url: url, headers: [:]) })
        player.play(entry)
        var playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "flac-seek" }
            return false
        }
        XCTAssertTrue(playing)
        XCTAssertFalse(player.lastCurrentOpenUsedFastSeek)
        XCTAssertEqual(player.duration, expectedDuration, accuracy: 0.02)

        player.seek(to: Double(targetOutputFrame) / outputSampleRate)
        XCTAssertEqual(player.state, .buffering(entryID: "flac-seek"))
        playing = await waitUntil(timeout: 5.0) {
            if case .playing(let id) = player.state { return id == "flac-seek" }
            return false
        }
        XCTAssertTrue(playing)
        XCTAssertTrue(player.lastCurrentOpenUsedFastSeek)
        XCTAssertEqual(player.duration, expectedDuration, accuracy: 0.02)
        XCTAssertEqual(
            player.currentTime,
            Double(targetOutputFrame) / outputSampleRate,
            accuracy: 0.05
        )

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

    private func verifyPlannedWindow(
        fixture: String,
        targetFrame: Int64,
        outputSampleRate: Double,
        label: String
    ) throws {
        let reference = try decodeReferenceFixture(fixture, sampleRate: outputSampleRate)
        let file = try FileByteSource(url: TestFixtures.url(fixture))
        let plan = try XCTUnwrap(try FLACSeekPlanner.makePlan(
            source: file,
            targetOutputFrame: targetFrame,
            outputSampleRate: outputSampleRate
        ))
        let outputRate = Int64(outputSampleRate.rounded())
        XCTAssertEqual(
            (plan.anchorSample * outputRate) % Int64(plan.sampleRate),
            0,
            "\(fixture) \(label)"
        )
        XCTAssertEqual(plan.totalTrimmedFrames, Int64(reference.frameCount), fixture)
        XCTAssertEqual(
            plan.duration,
            Double(reference.frameCount) / outputSampleRate,
            accuracy: 1e-9,
            fixture
        )
        if outputRate != Int64(plan.sampleRate) {
            XCTAssertTrue(
                plan.discardFrames >= 512 || plan.anchorSample == 0,
                "\(fixture) resampled warmup"
            )
        }
        let window = WindowedByteSource(
            base: file,
            startOffset: plan.anchorByteOffset,
            prefix: plan.headerPrefix,
            readCap: Int.max
        )
        let decoder = try PCMDecoder(source: window, preferredFileTypeHint: kAudioFileFLACType)
        _ = try decoder.configure(sampleRate: outputSampleRate, queryDuration: false)
        let start = Int(targetFrame)
        let wanted = min(8_192, reference.left.count - start)
        let pcm = try readAfterDiscard(
            decoder: decoder,
            discardFrames: plan.discardFrames,
            wantedFrames: wanted
        )
        XCTAssertEqual(pcm.frameCount, wanted, "\(fixture) \(label)")
        XCTAssertEqual(pcm.left, Array(reference.left[start..<(start + wanted)]), "\(fixture) \(label)")
        XCTAssertEqual(pcm.right, Array(reference.right[start..<(start + wanted)]), "\(fixture) \(label)")
        print(
            "FLAC_SEEK_PLAN fixture=\(fixture) label=\(label) target=\(targetFrame) "
                + "rate=\(outputSampleRate) anchorByte=\(plan.anchorByteOffset) "
                + "anchorSample=\(plan.anchorSample) discard=\(plan.discardFrames)"
        )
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
                    try decoder.readPlanar(
                        maxFrames: 4_096,
                        left: lb.baseAddress!,
                        right: rb.baseAddress!
                    )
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
