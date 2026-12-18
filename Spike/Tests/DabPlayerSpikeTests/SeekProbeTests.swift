import AudioToolbox
import XCTest
@testable import DabPlayerSpike

final class SeekProbeTests: XCTestCase {
    func testMidFileSeekLatencyAndAccuracyOverHTTP() throws {
        let server = try LocalFixtureServer(rateBytesPerSecond: 64_000)
        defer { server.stop() }

        let targetFrame: Int64 = 319_725 // 7.25 s in the 15 s marker track
        let cases: [(name: String, hint: AudioFileTypeID)] = [
            ("markers_15s_lame.mp3", kAudioFileMP3Type),
            ("markers_15s_end_moov.m4a", kAudioFileMPEG4Type),
        ]

        for testCase in cases {
            let result = try SeekProbe.measure(
                url: server.url(for: testCase.name),
                fixtureName: testCase.name,
                targetFrame: targetFrame,
                fileTypeHint: testCase.hint
            )
            printResult(result)

            XCTAssertEqual(result.collectedFrames, 16_384, testCase.name)
            XCTAssertEqual(result.positionErrorFrames, 0, testCase.name)
            XCTAssertEqual(result.alignedMaxAbsDiff, 0, accuracy: 1e-6, testCase.name)
            XCTAssertGreaterThan(result.seekBytesToFirstChunk, 0, testCase.name)
            XCTAssertGreaterThan(result.seekRequestsToFirstChunk, 0, testCase.name)
            XCTAssertGreaterThan(result.seekTimeToFirstChunk, 0, testCase.name)
            XCTAssertLessThan(result.seekTimeToFirstChunk, 2.0, testCase.name)
            XCTAssertLessThanOrEqual(result.seekBytesTotal, Int(result.fileSize), testCase.name)
        }
    }

    private func printResult(_ result: SeekProbeResult) {
        func describe(_ log: [RangeFetchRecord]) -> String {
            let first = log.first.map { "[\($0.start)...\($0.endInclusive):\($0.bytes)]" } ?? "nil"
            let last = log.last.map { "[\($0.start)...\($0.endInclusive):\($0.bytes)]" } ?? "nil"
            return "first=\(first) last=\(last)"
        }
        print(
            "SEEK_METRIC \(result.fixture): fileSize=\(result.fileSize) "
                + "targetFrame=\(result.targetFrame) targetTime=\(String(format: "%.2f", result.targetTime))s "
                + "openTime=\(String(format: "%.3f", result.openTime))s openBytes=\(result.openBytes) "
                + "openReq=\(result.openPayloadRequests) preSeekBytes=\(result.bytesBeforeSeek) "
                + "preSeekReq=\(result.requestsBeforeSeek) preSeekLog(\(result.preSeekFetchLog.count)) \(describe(result.preSeekFetchLog)) "
                + "seekCallTime=\(String(format: "%.4f", result.seekCallTime))s "
                + "seekFirstChunkTime=\(String(format: "%.3f", result.seekTimeToFirstChunk))s "
                + "seekFirstBytes=\(result.seekBytesToFirstChunk) seekFirstReq=\(result.seekRequestsToFirstChunk) "
                + "seekCollectTime=\(String(format: "%.3f", result.seekCollectTime))s "
                + "seekTotalBytes=\(result.seekBytesTotal) seekTotalReq=\(result.seekTotalRequests) "
                + "posErrFrames=\(result.positionErrorFrames) refOnset=\(result.referenceOnsetOffset) "
                + "seekOnset=\(result.seekedOnsetOffset) alignedMaxDiff=\(result.alignedMaxAbsDiff) "
                + "seekFetchLog(\(result.seekFetchLog.count)) \(describe(result.seekFetchLog))"
        )
    }
}
