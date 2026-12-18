import AVFoundation
import XCTest
@testable import DabPlayerSpike

final class SpikeProbeTests: XCTestCase {
    func testManualRenderingModeIsAvailable() {
        XCTAssertTrue(SpikeProbe.manualRenderingModeIsAvailable())
    }

    func testAudioEngineCanBeCreated() {
        let engine = AVAudioEngine()
        XCTAssertNotNil(engine.outputNode)
    }
}
