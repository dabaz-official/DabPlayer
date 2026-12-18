import AVFoundation
import XCTest
@testable import DabPlayerSpike

final class AudioGraphComparisonTests: XCTestCase {
    func testSourceNodeAndPlayerNodeGaplessJoinMatchExpectedPCM() throws {
        let pcmA = try OfflineDecoder.decodeFixture(named: "pair_a_lame.mp3")
        let pcmB = try OfflineDecoder.decodeFixture(named: "pair_b_lame.mp3")
        XCTAssertEqual(pcmA.count, 22_050)
        XCTAssertEqual(pcmB.count, 22_050)
        let expected = pcmA + pcmB

        let sourceResult = try renderSourceNode(expected: expected, capacityFrames: 65_536)
        let playerResult = try renderPlayerNode(expected: expected, chunkFrames: nil)

        print("GRAPH_METRIC sourceNode frames=\(sourceResult.frames) maxAbsDiff=\(sourceResult.maxAbsDiff) boundaryBefore=\(sourceResult.boundaryBefore) boundaryAfter=\(sourceResult.boundaryAfter)")
        print("GRAPH_METRIC playerNode frames=\(playerResult.frames) maxAbsDiff=\(playerResult.maxAbsDiff) boundaryBefore=\(playerResult.boundaryBefore) boundaryAfter=\(playerResult.boundaryAfter)")

        XCTAssertEqual(sourceResult.frames, expected.count)
        XCTAssertEqual(playerResult.frames, expected.count)
        XCTAssertEqual(sourceResult.maxAbsDiff, 0, accuracy: 1e-6)
        XCTAssertEqual(playerResult.maxAbsDiff, 0, accuracy: 1e-6)
        XCTAssertEqual(sourceResult.boundaryBefore, expected[22_049])
        XCTAssertEqual(sourceResult.boundaryAfter, expected[22_050])
        XCTAssertEqual(playerResult.boundaryBefore, expected[22_049])
        XCTAssertEqual(playerResult.boundaryAfter, expected[22_050])

        // Sanity check the synthetic frequency change marker: 440 Hz before the
        // boundary and 880 Hz after it (zero crossings roughly double).
        XCTAssertLessThan(zeroCrossings(sourceResult.rendered, 20_000..<22_050), zeroCrossings(sourceResult.rendered, 22_050..<24_100) / 2 + 4)
    }

    func testPlayerNodeJoinsScheduledChunkBuffersExactly() throws {
        let pcmA = try OfflineDecoder.decodeFixture(named: "pair_a_lame.mp3")
        let pcmB = try OfflineDecoder.decodeFixture(named: "pair_b_lame.mp3")
        let expected = pcmA + pcmB

        let result = try renderPlayerNode(expected: expected, chunkFrames: 1_024)
        print("GRAPH_METRIC playerNodeChunked frames=\(result.frames) maxAbsDiff=\(result.maxAbsDiff)")
        XCTAssertEqual(result.frames, expected.count)
        XCTAssertEqual(result.maxAbsDiff, 0, accuracy: 1e-6)
    }

    func testSourceNodeRendersSilenceOnUnderrunAndResumesExactly() throws {
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 1_024, channels: 1))
        let renderer = try SourceNodeRenderer(ring: ring)
        try renderer.start()
        defer { renderer.stop() }

        let underrun = try renderer.render(maxFrames: 256)
        XCTAssertEqual(underrun.count, 256)
        XCTAssertTrue(underrun.allSatisfy { $0 == 0 })

        let expected = (0..<512).map { Float($0) * 0.001 }
        XCTAssertEqual(ring.write(expected), 512)
        let resumed = try renderer.render(maxFrames: 512)
        XCTAssertEqual(resumed.count, 512)
        XCTAssertEqual(resumed, expected)

        let secondUnderrun = try renderer.render(maxFrames: 128)
        XCTAssertEqual(secondUnderrun.count, 128)
        XCTAssertTrue(secondUnderrun.allSatisfy { $0 == 0 })
    }

    private func renderSourceNode(expected: [Float], capacityFrames: Int) throws -> GraphRenderResult {
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: capacityFrames, channels: 1))
        let renderer = try SourceNodeRenderer(ring: ring)
        try renderer.start()
        defer { renderer.stop() }

        XCTAssertEqual(ring.write(expected), expected.count)
        var rendered: [Float] = []
        rendered.reserveCapacity(expected.count)
        while rendered.count < expected.count {
            let remaining = expected.count - rendered.count
            let chunk = try renderer.render(maxFrames: min(4_096, remaining))
            if chunk.isEmpty { break }
            rendered.append(contentsOf: chunk)
        }
        return compare(rendered: rendered, expected: expected)
    }

    private func renderPlayerNode(expected: [Float], chunkFrames: Int?) throws -> GraphRenderResult {
        let renderer = try PlayerNodeRenderer()
        try renderer.start()
        defer { renderer.stop() }

        if let chunkFrames {
            var offset = 0
            while offset < expected.count {
                let end = min(offset + chunkFrames, expected.count)
                try renderer.schedule(Array(expected[offset..<end]))
                offset = end
            }
        } else {
            try renderer.schedule(expected)
        }
        renderer.play()

        var rendered: [Float] = []
        rendered.reserveCapacity(expected.count)
        var emptyPolls = 0
        while rendered.count < expected.count {
            let remaining = expected.count - rendered.count
            let chunk = try renderer.render(maxFrames: min(4_096, remaining))
            if chunk.isEmpty {
                emptyPolls += 1
                if emptyPolls > 20 { break }
                usleep(500)
                continue
            }
            emptyPolls = 0
            rendered.append(contentsOf: chunk)
        }
        return compare(rendered: rendered, expected: expected)
    }

    private func compare(rendered: [Float], expected: [Float]) -> GraphRenderResult {
        let count = min(rendered.count, expected.count)
        var maxDiff: Float = 0
        for index in 0..<count {
            maxDiff = max(maxDiff, abs(rendered[index] - expected[index]))
        }
        if rendered.count != expected.count {
            maxDiff = max(maxDiff, .infinity)
        }
        let boundaryBefore = rendered.count > 22_049 ? rendered[22_049] : Float.nan
        let boundaryAfter = rendered.count > 22_050 ? rendered[22_050] : Float.nan
        return GraphRenderResult(
            rendered: rendered,
            frames: rendered.count,
            maxAbsDiff: maxDiff,
            boundaryBefore: boundaryBefore,
            boundaryAfter: boundaryAfter
        )
    }

    private func zeroCrossings(_ samples: [Float], _ range: Range<Int>) -> Int {
        var count = 0
        var previous = samples[range.lowerBound]
        for index in (range.lowerBound + 1)..<range.upperBound {
            let current = samples[index]
            if (previous <= 0 && current > 0) || (previous >= 0 && current < 0) {
                count += 1
            }
            previous = current
        }
        return count
    }
}

private struct GraphRenderResult {
    let rendered: [Float]
    let frames: Int
    let maxAbsDiff: Float
    let boundaryBefore: Float
    let boundaryAfter: Float
}
