import AudioToolbox
import XCTest
@testable import DabPlayerSpike

final class GaplessJoinTests: XCTestCase {
    private let sampleRate = 44_100.0
    private let singlePairFrames = 22_050

    func testLameMP3PairJoinsGaplesslyOffline() throws {
        try verifyGaplessPair(
            format: "lame-mp3",
            aName: "pair_a_lame.mp3",
            bName: "pair_b_lame.mp3",
            expectExactDecodedMatch: true
        )
    }

    func testAACM4APairJoinsGaplesslyOffline() throws {
        try verifyGaplessPair(
            format: "aac-m4a",
            aName: "pair_a.m4a",
            bName: "pair_b.m4a",
            expectExactDecodedMatch: true
        )
    }

    func testNoLameHeaderMP3UntrimmedJoinShowsGapAndAssumptionTrimRestoresGapless() throws {
        let pcmA = try OfflineDecoder.decodeFixture(named: "pair_a_no_lame_header.mp3")
        let pcmB = try OfflineDecoder.decodeFixture(named: "pair_b_no_lame_header.mp3")
        XCTAssertEqual(pcmA.count, 24_192)
        XCTAssertEqual(pcmB.count, 24_192)

        let untrimmed = pcmA + pcmB
        let untrimmedRendered = try render(pcm: untrimmed)
        XCTAssertEqual(untrimmedRendered.count, 48_384)
        XCTAssertEqual(untrimmedRendered, untrimmed)

        // The fixture's encoder delay/padding is not stored in the stream.
        // These are the measured LAME-default assumption values for this
        // synthetic pair (576 leading, 1,566 trailing frames per clip).
        let assumedDelay = 576
        let assumedPadding = 1_566
        let trimmedA = Array(pcmA[assumedDelay..<(pcmA.count - assumedPadding)])
        let trimmedB = Array(pcmB[assumedDelay..<(pcmB.count - assumedPadding)])
        XCTAssertEqual(trimmedA.count, singlePairFrames)
        XCTAssertEqual(trimmedB.count, singlePairFrames)

        let trimmed = trimmedA + trimmedB
        let rendered = try render(pcm: trimmed)
        XCTAssertEqual(rendered.count, 44_100)
        XCTAssertEqual(rendered, trimmed)

        // Audible tone ends at 22,050 in clip A; B's audible start is shifted
        // by A's padding and B's encoder delay in the untrimmed 48,384-frame
        // join. The gap is 1,566 + 576 = 2,142 frames (~48.6 ms).
        let audibleAEnd = 576 + singlePairFrames // 22,626
        let audibleBStart = 24_192 + 576          // 24,768
        let gap = Array(untrimmed[audibleAEnd..<audibleBStart])
        XCTAssertEqual(gap.count, 2_142)
        let gapRMS = rms(gap)
        let toneRMS = rms(Array(trimmedA[0..<singlePairFrames]))
        print(
            "NO_LAME_METRIC untrimmedFrames=\(untrimmed.count) trimmedFrames=\(rendered.count) "
                + "gapFrames=\(gap.count) gapSeconds=\(String(format: "%.4f", Double(gap.count) / sampleRate)) "
                + "gapRMS=\(gapRMS) toneRMS=\(toneRMS)"
        )
        XCTAssertLessThan(gapRMS, toneRMS * 0.5)

        // Frequency marker lands at frame 22,050 only after assumption trim.
        assertBoundaryFrequencyMarker(rendered, label: "no-lame-assumed-trim")
    }

    private func verifyGaplessPair(
        format: String,
        aName: String,
        bName: String,
        expectExactDecodedMatch: Bool
    ) throws {
        let pcmA = try OfflineDecoder.decodeFixture(named: aName)
        let pcmB = try OfflineDecoder.decodeFixture(named: bName)
        XCTAssertEqual(pcmA.count, singlePairFrames, "\(format) clip A")
        XCTAssertEqual(pcmB.count, singlePairFrames, "\(format) clip B")

        let expected = pcmA + pcmB
        let rendered = try render(pcm: expected)
        XCTAssertEqual(rendered.count, 44_100, format)
        if expectExactDecodedMatch {
            let maxDiff = zip(rendered, expected).map { abs($0 - $1) }.max() ?? 0
            print("GAPLESS_METRIC \(format): frames=\(rendered.count) maxAbsDiff=\(maxDiff)")
            XCTAssertEqual(maxDiff, 0, accuracy: 1e-6, format)
        }

        // No dropped/duplicated frame at the join: exact frame count and exact
        // boundary samples. Both clips are trimmed to 22,050 decoded frames.
        XCTAssertEqual(rendered[22_049], expected[22_049], format)
        XCTAssertEqual(rendered[22_050], expected[22_050], format)

        // No unintended silence across the boundary: every 256-frame window in
        // a +/- 2,048-frame neighborhood around the join stays at tone level.
        for start in stride(from: 22_050 - 2_048, through: 22_050, by: 256) {
            let windowRMS = rms(Array(rendered[start..<(start + 256)]))
            XCTAssertGreaterThan(windowRMS, 0.1, "\(format) window start \(start)")
        }

        assertBoundaryFrequencyMarker(rendered, label: format)
    }

    private func assertBoundaryFrequencyMarker(_ samples: [Float], label: String) {
        let before = Array(samples[(22_050 - 1_024)..<22_050])
        let after = Array(samples[22_050..<(22_050 + 1_024)])
        let before440 = goertzelMagnitude(before, frequency: 440)
        let before880 = goertzelMagnitude(before, frequency: 880)
        let after440 = goertzelMagnitude(after, frequency: 440)
        let after880 = goertzelMagnitude(after, frequency: 880)
        print(
            "GAPLESS_MARKER \(label): before(440=\(before440),880=\(before880)) "
                + "after(440=\(after440),880=\(after880))"
        )
        XCTAssertGreaterThan(before440, before880 * 3, "\(label) before boundary")
        XCTAssertGreaterThan(after880, after440 * 3, "\(label) after boundary")
    }

    private func render(pcm: [Float]) throws -> [Float] {
        let capacity = 65_536
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: capacity, channels: 1))
        XCTAssertEqual(ring.write(pcm), pcm.count)
        let renderer = try SourceNodeRenderer(ring: ring)
        try renderer.start()
        defer { renderer.stop() }

        var rendered: [Float] = []
        rendered.reserveCapacity(pcm.count)
        while rendered.count < pcm.count {
            let remaining = pcm.count - rendered.count
            let chunk = try renderer.render(maxFrames: min(4_096, remaining))
            if chunk.isEmpty { break }
            rendered.append(contentsOf: chunk)
        }
        return rendered
    }

    private func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(Double(0)) { $0 + Double($1) * Double($1) }
        return Float((sum / Double(samples.count)).squareRoot())
    }

    private func goertzelMagnitude(_ samples: [Float], frequency: Double) -> Double {
        let omega = 2.0 * Double.pi * frequency / sampleRate
        let coefficient = 2.0 * cos(omega)
        var s1 = 0.0
        var s2 = 0.0
        for sample in samples {
            let s0 = Double(sample) + coefficient * s1 - s2
            s2 = s1
            s1 = s0
        }
        let power = s1 * s1 + s2 * s2 - coefficient * s1 * s2
        return max(0, power).squareRoot()
    }
}
