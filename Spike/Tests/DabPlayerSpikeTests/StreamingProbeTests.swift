import AudioToolbox
import XCTest
@testable import DabPlayerSpike

final class StreamingProbeTests: XCTestCase {
    private let expectedLongFrames = 15 * 44_100

    func testWholeFileAndBlockCachedRangeWithThrottledServer() throws {
        let server = try LocalFixtureServer(rateBytesPerSecond: 128_000)
        defer { server.stop() }

        let url = server.url(for: "long_15s_end_moov.m4a")
        let whole = try StreamingProbe.measureWholeFile(url: url)
        let range = try StreamingProbe.measureBlockCachedRange(url: url, blockSize: 8192)

        printResult("trailing-moov whole-file", whole)
        printResult("trailing-moov range-8k", range)

        XCTAssertEqual(whole.fileSize, range.fileSize)
        XCTAssertEqual(whole.bytesBeforeFirstPCM, Int(whole.fileSize))
        XCTAssertEqual(whole.totalPayloadRequests, 1)
        XCTAssertEqual(whole.totalDecodedFrames, expectedLongFrames)
        XCTAssertEqual(range.totalDecodedFrames, expectedLongFrames)
        XCTAssertGreaterThan(range.firstNonZeroBlockFrames, 0)

        // Fetching tail moov + first blocks should be dramatically smaller and
        // faster than downloading the whole 15 s file before decoding.
        XCTAssertLessThan(range.bytesBeforeFirstPCM, whole.bytesBeforeFirstPCM / 8)
        XCTAssertLessThan(range.timeToFirstPCM, whole.timeToFirstPCM / 3)
        XCTAssertLessThanOrEqual(range.payloadRequestsBeforeFirstPCM, 3)
        XCTAssertEqual(range.headRequests, 1)
    }

    func testFaststartStartsWithFirstBlockAndTrailingMoovUsesTailBlocks() throws {
        let server = try LocalFixtureServer()
        defer { server.stop() }

        let faststart = try StreamingProbe.measureBlockCachedRange(
            url: server.url(for: "long_15s_faststart.m4a"),
            blockSize: 8192
        )
        let trailing = try StreamingProbe.measureBlockCachedRange(
            url: server.url(for: "long_15s_end_moov.m4a"),
            blockSize: 8192
        )

        printResult("faststart range-8k", faststart)
        printResult("trailing-moov range-8k", trailing)

        XCTAssertEqual(faststart.totalDecodedFrames, expectedLongFrames)
        XCTAssertEqual(trailing.totalDecodedFrames, expectedLongFrames)
        XCTAssertLessThanOrEqual(faststart.bytesBeforeFirstPCM, 8192)
        XCTAssertGreaterThan(trailing.bytesBeforeFirstPCM, faststart.bytesBeforeFirstPCM)
        XCTAssertLessThan(trailing.bytesBeforeFirstPCM, Int(trailing.fileSize) / 8)
        XCTAssertLessThanOrEqual(trailing.payloadRequestsBeforeFirstPCM, 3)
    }

    func testBlockSizeTradeoffOnTrailingMoov() throws {
        let server = try LocalFixtureServer()
        defer { server.stop() }
        let url = server.url(for: "long_15s_end_moov.m4a")

        var results: [StreamingStartupResult] = []
        for blockSize in [4096, 8192, 16_384, 32_768] {
            let result = try StreamingProbe.measureBlockCachedRange(url: url, blockSize: blockSize)
            printResult("tradeoff block=\(blockSize)", result)
            XCTAssertEqual(result.totalDecodedFrames, expectedLongFrames)
            XCTAssertLessThan(result.bytesBeforeFirstPCM, Int(result.fileSize) / 3)
            results.append(result)
        }

        // Smaller blocks reduce startup bytes on this fixture while increasing
        // the number of Range requests needed to stream the whole file.
        let smallest = try XCTUnwrap(results.first)
        let largest = try XCTUnwrap(results.last)
        XCTAssertLessThan(smallest.bytesBeforeFirstPCM, largest.bytesBeforeFirstPCM)
        XCTAssertGreaterThan(smallest.totalPayloadRequests, largest.totalPayloadRequests)
    }

    func testM4AFixturesDecodeExpectedFramesOffline() throws {
        let cases: [(String, Int)] = [
            ("pair_a.m4a", 22_050),
            ("pair_b.m4a", 22_050),
            ("markers_3s_faststart.m4a", 132_300),
            ("markers_3s_end_moov.m4a", 132_300),
            ("long_15s_faststart.m4a", expectedLongFrames),
            ("long_15s_end_moov.m4a", expectedLongFrames),
        ]
        let fixtures = LocalFixtureServer.fixturesDirectory
        for (name, expectedFrames) in cases {
            let data = try Data(contentsOf: fixtures.appendingPathComponent(name))
            let source = MemoryByteSource(data: data)
            let audio = try CallbackAudioFile(source: source, fileTypeHint: kAudioFileMPEG4Type)
            try audio.configurePCMOutput()
            var frames = 0
            while true {
                let chunk = try audio.readPCM(maxFrames: 4096)
                if chunk.isEmpty { break }
                frames += chunk.count
            }
            XCTAssertEqual(frames, expectedFrames, name)
        }
    }

    private func printResult(_ label: String, _ result: StreamingStartupResult) {
        let bytes = result.bytesBeforeFirstPCM
        let time = String(format: "%.3f", result.timeToFirstPCM)
        let log = result.fetchLogBeforeFirstPCM
            .map { "[\($0.start)...\($0.endInclusive):\($0.bytes)]" }
            .joined(separator: " ")
        print(
            "SPIKE_METRIC \(label): bytesFirst=\(bytes) timeFirst=\(time)s "
                + "reqFirst=\(result.payloadRequestsBeforeFirstPCM) head=\(result.headRequests) "
                + "frames=\(result.totalDecodedFrames) totalBytes=\(result.totalBytesFetched) "
                + "totalReq=\(result.totalPayloadRequests) log=\(log)"
        )
    }
}
