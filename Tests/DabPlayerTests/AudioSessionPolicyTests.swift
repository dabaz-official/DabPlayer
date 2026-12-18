import XCTest
@testable import DabPlayer

final class AudioSessionPolicyTests: XCTestCase {
    func testInterruptionBeganPausesOnlyActivePlaybackWhenEnabled() {
        var wasActive = false
        XCTAssertTrue(AudioSessionInterruptionPolicy.isActive(.playing(entryID: "a")))
        XCTAssertTrue(AudioSessionInterruptionPolicy.isActive(.buffering(entryID: "a")))
        XCTAssertFalse(AudioSessionInterruptionPolicy.isActive(.paused(entryID: "a")))
        XCTAssertFalse(AudioSessionInterruptionPolicy.isActive(.loading(entryID: "a")))
        XCTAssertFalse(AudioSessionInterruptionPolicy.isActive(.idle))
        XCTAssertFalse(AudioSessionInterruptionPolicy.isActive(.stopped))

        XCTAssertEqual(
            AudioSessionInterruptionPolicy.began(
                isActive: true,
                autoPause: true,
                wasActiveBeforeInterruption: &wasActive
            ),
            .pause
        )
        XCTAssertTrue(wasActive)
        XCTAssertEqual(
            AudioSessionInterruptionPolicy.began(
                isActive: false,
                autoPause: true,
                wasActiveBeforeInterruption: &wasActive
            ),
            .none
        )
        XCTAssertFalse(wasActive)

        wasActive = false
        XCTAssertEqual(
            AudioSessionInterruptionPolicy.began(
                isActive: true,
                autoPause: false,
                wasActiveBeforeInterruption: &wasActive
            ),
            .none
        )
        XCTAssertTrue(wasActive)
    }

    func testInterruptionEndedResumeRequiresSystemHintAndPreviousActivity() {
        var wasActive = true
        XCTAssertEqual(
            AudioSessionInterruptionPolicy.ended(
                shouldResumeFromSystem: true,
                autoResume: true,
                wasActiveBeforeInterruption: &wasActive
            ),
            .resume
        )
        XCTAssertFalse(wasActive)

        wasActive = true
        XCTAssertEqual(
            AudioSessionInterruptionPolicy.ended(
                shouldResumeFromSystem: false,
                autoResume: true,
                wasActiveBeforeInterruption: &wasActive
            ),
            .none
        )
        XCTAssertFalse(wasActive)

        wasActive = true
        XCTAssertEqual(
            AudioSessionInterruptionPolicy.ended(
                shouldResumeFromSystem: true,
                autoResume: false,
                wasActiveBeforeInterruption: &wasActive
            ),
            .none
        )
        XCTAssertFalse(wasActive)

        wasActive = false
        XCTAssertEqual(
            AudioSessionInterruptionPolicy.ended(
                shouldResumeFromSystem: true,
                autoResume: true,
                wasActiveBeforeInterruption: &wasActive
            ),
            .none
        )
    }
}
