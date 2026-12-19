import XCTest
@testable import DabPlayer

final class DecoderTests: XCTestCase {
    func testLocalMP3AndM4ADecodeCountsAndDuration() throws {
        let cases: [(name: String, frames: Int, duration: TimeInterval)] = [
            ("pair_a_lame.mp3", 22_050, 0.5),
            ("pair_b_lame.mp3", 22_050, 0.5),
            ("pair_a.m4a", 22_050, 0.5),
            ("pair_b.m4a", 22_050, 0.5),
            ("pair_a.flac", 22_050, 0.5),
            ("markers_3s_end_moov.m4a", 132_300, 3.0),
            ("markers_3s.flac", 132_300, 3.0),
        ]
        for testCase in cases {
            let source = try FileByteSource(url: TestFixtures.url(testCase.name))
            let decoder = try PCMDecoder(source: source)
            let info = try decoder.configure(sampleRate: 44_100)
            XCTAssertTrue(info.isSeekable, testCase.name)
            XCTAssertEqual(info.duration, testCase.duration, accuracy: 0.02, testCase.name)
            let pcm = try decodeAll(decoder)
            XCTAssertEqual(pcm.frameCount, testCase.frames, testCase.name)
            XCTAssertEqual(pcm.left, pcm.right, testCase.name)
            let peak = pcm.left.reduce(Float(0)) { max($0, abs($1)) }
            XCTAssertGreaterThan(peak, 0, testCase.name)
        }
    }

    func testRemoteSourcesDecodeOverLocalHTTPWithBoundedCache() throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let cases: [(name: String, frames: Int)] = [
            ("pair_a_lame.mp3", 22_050),
            ("pair_a.m4a", 22_050),
            ("pair_a.flac", 22_050),
            ("markers_3s_end_moov.m4a", 132_300),
            ("markers_3s.flac", 132_300),
        ]
        for testCase in cases {
            let source = try HTTPRangeByteSource(
                url: server.url(for: testCase.name),
                headers: ["X-Test-Header": "value"],
                blockSize: 8_192,
                maxCachedBlocks: 8
            )
            XCTAssertEqual(source.cacheCapacityBytes, 65_536, testCase.name)
            let decoder = try PCMDecoder(source: source)
            let info = try decoder.configure(sampleRate: 44_100)
            XCTAssertTrue(info.isSeekable, testCase.name)
            let pcm = try decodeAll(decoder)
            XCTAssertEqual(pcm.frameCount, testCase.frames, testCase.name)
            XCTAssertEqual(pcm.left, pcm.right, testCase.name)
        }
    }

    func testSeekToMidFileMatchesReferencePCM() throws {
        let cases: [(name: String, target: Int64)] = [
            ("pair_a_lame.mp3", 11_025),
            ("pair_a.m4a", 11_025),
            ("pair_a.flac", 11_025),
            ("markers_3s_end_moov.m4a", 33_075),
            ("markers_3s.flac", 33_075),
        ]
        for testCase in cases {
            let reference = try decodeReferenceFixture(testCase.name)
            let source = try FileByteSource(url: TestFixtures.url(testCase.name))
            let decoder = try PCMDecoder(source: source)
            _ = try decoder.configure(sampleRate: 44_100)
            try decoder.seek(toFrame: testCase.target)
            var left = [Float](repeating: 0, count: 4_096)
            var right = [Float](repeating: 0, count: 4_096)
            let count = try left.withUnsafeMutableBufferPointer { lb in
                try right.withUnsafeMutableBufferPointer { rb in
                    try decoder.readPlanar(
                        maxFrames: 4_096,
                        left: lb.baseAddress!,
                        right: rb.baseAddress!
                    )
                }
            }
            XCTAssertEqual(count, 4_096, testCase.name)
            let start = Int(testCase.target)
            let expectedLeft = Array(reference.left[start..<(start + count)])
            let expectedRight = Array(reference.right[start..<(start + count)])
            let maxDiff = zip(left[0..<count], expectedLeft).map { abs($0 - $1) }.max() ?? 0
            let maxDiffRight = zip(right[0..<count], expectedRight).map { abs($0 - $1) }.max() ?? 0
            XCTAssertEqual(maxDiff, 0, accuracy: 1e-6, testCase.name)
            XCTAssertEqual(maxDiffRight, 0, accuracy: 1e-6, testCase.name)
        }
    }

    func testHighResolution24BitAndStereoFLACDecode() throws {
        let hiresSource = try FileByteSource(url: TestFixtures.url("hires_96k_24bit.flac"))
        let native = try PCMDecoder(source: hiresSource)
        let nativeInfo = try native.configure(sampleRate: 96_000)
        XCTAssertTrue(nativeInfo.isSeekable)
        XCTAssertEqual(nativeInfo.duration, 2.0, accuracy: 1e-6)
        let nativePCM = try decodeAll(native)
        XCTAssertEqual(nativePCM.frameCount, 192_000)
        XCTAssertEqual(nativePCM.left, nativePCM.right)
        let nativePeak = nativePCM.left.reduce(Float(0)) { max($0, abs($1)) }
        XCTAssertGreaterThan(nativePeak, 0)

        let resampled = try PCMDecoder(source: hiresSource)
        let resampledInfo = try resampled.configure(sampleRate: 48_000)
        XCTAssertEqual(resampledInfo.duration, 2.0, accuracy: 1e-6)
        let resampledPCM = try decodeAll(resampled)
        XCTAssertEqual(resampledPCM.frameCount, 96_000)
        XCTAssertEqual(resampledPCM.left, resampledPCM.right)
        let resampledPeak = resampledPCM.left.reduce(Float(0)) { max($0, abs($1)) }
        XCTAssertGreaterThan(resampledPeak, 0)

        let stereoSource = try FileByteSource(url: TestFixtures.url("stereo_pan.flac"))
        let stereo = try PCMDecoder(source: stereoSource)
        let stereoInfo = try stereo.configure(sampleRate: 44_100)
        XCTAssertEqual(stereoInfo.duration, 4.0, accuracy: 1e-6)
        let stereoPCM = try decodeAll(stereo)
        XCTAssertEqual(stereoPCM.frameCount, 176_400)
        XCTAssertNotEqual(stereoPCM.left, stereoPCM.right)
        let stereoPeak = stereoPCM.left.reduce(Float(0)) { max($0, abs($1)) }
        XCTAssertGreaterThan(stereoPeak, 0)
    }

    func testResampledSystemSeekUsesFileTimeline() throws {
        let source = try FileByteSource(url: TestFixtures.url("markers_3s.flac"))
        let decoder = try PCMDecoder(source: source)
        _ = try decoder.configure(sampleRate: 48_000)
        try decoder.seek(toFrame: 72_000) // 1.5 s output, marker burst at 1.5 s
        var left = [Float](repeating: 0, count: 1_024)
        var right = [Float](repeating: 0, count: 1_024)
        let count = try left.withUnsafeMutableBufferPointer { lb in
            try right.withUnsafeMutableBufferPointer { rb in
                try decoder.readPlanar(maxFrames: 1_024, left: lb.baseAddress!, right: rb.baseAddress!)
            }
        }
        XCTAssertGreaterThan(count, 0)
        let peak = left[0..<count].reduce(Float(0)) { max($0, abs($1)) }
        XCTAssertGreaterThan(peak, 0)
    }

    private func decodeAll(_ decoder: PCMDecoder) throws -> StereoSamples {
        var left = [Float](repeating: 0, count: 4_096)
        var right = [Float](repeating: 0, count: 4_096)
        var outputLeft: [Float] = []
        var outputRight: [Float] = []
        while true {
            let count = try left.withUnsafeMutableBufferPointer { lb in
                try right.withUnsafeMutableBufferPointer { rb in
                    try decoder.readPlanar(maxFrames: 4_096, left: lb.baseAddress!, right: rb.baseAddress!)
                }
            }
            if count == 0 { break }
            outputLeft.append(contentsOf: left[0..<count])
            outputRight.append(contentsOf: right[0..<count])
        }
        return StereoSamples(left: outputLeft, right: outputRight)
    }
}
