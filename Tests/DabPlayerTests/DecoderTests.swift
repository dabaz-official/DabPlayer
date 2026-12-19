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
