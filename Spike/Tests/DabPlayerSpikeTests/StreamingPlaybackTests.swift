import AudioToolbox
import XCTest
@testable import DabPlayerSpike

final class StreamingPlaybackTests: XCTestCase {
    func testMP3AndTrailingMoovM4AStreamThroughEngine() throws {
        let server = try LocalFixtureServer(rateBytesPerSecond: 64_000)
        defer { server.stop() }

        let cases: [(name: String, hint: AudioFileTypeID, expectedFrames: Int)] = [
            ("pair_a_lame.mp3", kAudioFileMP3Type, 22_050),
            ("markers_3s_end_moov.m4a", kAudioFileMPEG4Type, 132_300),
        ]

        for testCase in cases {
            let result = try StreamingPlaybackProbe.measure(
                url: server.url(for: testCase.name),
                fixtureName: testCase.name,
                fileTypeHint: testCase.hint
            )
            printResult(result)

            XCTAssertEqual(result.renderedFrames, testCase.expectedFrames, testCase.name)
            XCTAssertEqual(result.decodedFrames, testCase.expectedFrames, testCase.name)
            XCTAssertEqual(result.maxAbsDiffFromExpected, 0, accuracy: 1e-6, testCase.name)
            XCTAssertGreaterThanOrEqual(result.startupObservedFrames, 4_096, testCase.name)
            XCTAssertLessThanOrEqual(result.peakRingOccupancyFrames, result.ringCapacityFrames, testCase.name)
            XCTAssertLessThanOrEqual(result.bytesBeforeStartup, Int(result.fileSize), testCase.name)
            XCTAssertGreaterThanOrEqual(result.payloadRequestsBeforeStartup, 1, testCase.name)
            XCTAssertNotNil(result.firstNonZeroRenderedFrame, testCase.name)
            XCTAssertNotNil(result.timeToFirstRenderedNonZero, testCase.name)
        }
    }

    func testBoundedBlockCacheDecodesStreamExactly() throws {
        let server = try LocalFixtureServer()
        defer { server.stop() }
        let result = try StreamingPlaybackProbe.measure(
            url: server.url(for: "long_15s_end_moov.m4a"),
            fixtureName: "long_15s_end_moov.m4a",
            fileTypeHint: kAudioFileMPEG4Type,
            ringCapacityFrames: 4_096,
            startupThresholdFrames: 4_096,
            blockSize: 8_192,
            maxCachedBlocks: 4
        )
        printResult(result)
        XCTAssertEqual(result.renderedFrames, 661_500)
        XCTAssertEqual(result.decodedFrames, 661_500)
        XCTAssertEqual(result.maxAbsDiffFromExpected, 0, accuracy: 1e-6)
        XCTAssertEqual(result.blockCacheCapacityBytes, 32_768)
        XCTAssertEqual(result.ringCapacityBytes, 16_384)
        XCTAssertLessThanOrEqual(result.peakRingOccupancyFrames, 4_096)
    }

    private func printResult(_ result: StreamingPlaybackResult) {
        let time = String(format: "%.3f", result.startupTime)
        let firstTime = result.timeToFirstRenderedNonZero.map { String(format: "%.3f", $0) } ?? "nil"
        print(
            "STREAM_METRIC \(result.fixture): fileSize=\(result.fileSize) "
                + "startupFrames=\(result.startupObservedFrames) startupTime=\(time)s "
                + "bytesAtStartup=\(result.bytesBeforeStartup) reqAtStartup=\(result.payloadRequestsBeforeStartup) "
                + "head=\(result.headRequestsBeforeStartup) ringCap=\(result.ringCapacityBytes)B "
                + "peakRing=\(result.peakRingOccupancyFrames)f cacheCap=\(result.blockCacheCapacityBytes ?? -1)B "
                + "decoded=\(result.decodedFrames) rendered=\(result.renderedFrames) "
                + "firstNonZeroFrame=\(result.firstNonZeroRenderedFrame.map(String.init) ?? "nil") "
                + "firstNonZeroTime=\(firstTime)s maxDiff=\(result.maxAbsDiffFromExpected)"
        )
    }
}
