import AudioToolbox
import XCTest
@testable import DabPlayerSpike

final class DecodeProbeTests: XCTestCase {
    func testExtAudioFileTrimsTaggedMP3AndM4AFixtures() throws {
        let cases: [(name: String, frames: Int)] = [
            ("pair_a_lame.mp3", 22_050),
            ("pair_b_lame.mp3", 22_050),
            ("markers_3s_lame.mp3", 132_300),
            ("pair_a_no_lame_header.mp3", 24_192),
            ("pair_b_no_lame_header.mp3", 24_192),
            ("pair_a.m4a", 22_050),
            ("pair_b.m4a", 22_050),
            ("markers_3s_end_moov.m4a", 132_300),
            ("markers_15s_lame.mp3", 661_500),
            ("markers_15s_end_moov.m4a", 661_500),
        ]
        for testCase in cases {
            let pcm = try OfflineDecoder.decodeFixture(named: testCase.name)
            let peak = pcm.reduce(Float(0)) { max($0, abs($1)) }
            print("DECODE_COUNT \(testCase.name): frames=\(pcm.count) peak=\(peak)")
            XCTAssertEqual(pcm.count, testCase.frames, testCase.name)
            XCTAssertGreaterThan(peak, 0, testCase.name)
        }
    }
}
