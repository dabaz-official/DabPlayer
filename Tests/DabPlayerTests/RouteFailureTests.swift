import XCTest
@testable import DabPlayer

@MainActor
final class RouteFailureTests: XCTestCase {
    private func manualConfiguration() -> DabPlayerConfiguration {
        DabPlayerConfiguration(
            startupBufferDuration: 0.02,
            targetBufferDuration: 1.0,
            outputSampleRate: 44_100,
            retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
        )
    }

    func testRouteRestartExhaustionReportsAudioOutputFailure() async throws {
        let player = DabPlayer(
            configuration: manualConfiguration(),
            mode: .manualRendering
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let entryID = "route-failure"
        player.play(AudioEntry(
            id: entryID,
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        ))
        let playing = await waitUntil(timeout: 3.0) {
            if case .playing(let id) = player.state { return id == entryID }
            return false
        }
        XCTAssertTrue(playing)

        engine.routeRestartMaxRetries = 0
        engine.routeRestartRetryDelay = 0.001
        engine.testStartFailure = { "simulated route restart failure" }
        engine.engine.stop()
        engine.simulateConfigurationChangeForTesting()

        let failed = await waitUntil(timeout: 2.0) {
            if case .failed = player.state { return true }
            return false
        }
        XCTAssertTrue(failed)
        guard case .failed(let failedID, let error) = player.state else {
            XCTFail("expected failed state")
            return
        }
        XCTAssertEqual(failedID, entryID)
        XCTAssertEqual(error.code, .audioOutput)
        XCTAssertEqual(error.message, "Audio output route is unavailable")
        XCTAssertTrue(error.underlyingDescription?.contains("simulated route restart failure") == true)
        XCTAssertFalse(engine.engine.isRunning)
        XCTAssertEqual(recorder.failures.count, 1)
        XCTAssertEqual(recorder.failures.first?.code, .audioOutput)
    }

    func testGraphRewireFailureReportsAudioOutputFailure() async throws {
        let player = DabPlayer(
            configuration: manualConfiguration(),
            mode: .manualRendering
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        let entryID = "rewire-failure"
        player.play(AudioEntry(
            id: entryID,
            source: .file(url: TestFixtures.url("pair_a_lame.mp3"))
        ))
        let playing = await waitUntil(timeout: 3.0) {
            if case .playing(let id) = player.state { return id == entryID }
            return false
        }
        XCTAssertTrue(playing)

        engine.testStartFailure = { "simulated graph restart failure" }
        player.rate = 2.0

        let failed = await waitUntil(timeout: 2.0) {
            if case .failed = player.state { return true }
            return false
        }
        XCTAssertTrue(failed)
        guard case .failed(let failedID, let error) = player.state else {
            XCTFail("expected failed state")
            return
        }
        XCTAssertEqual(failedID, entryID)
        XCTAssertEqual(error.code, .audioOutput)
        XCTAssertEqual(error.message, "Audio output route is unavailable")
        XCTAssertTrue(error.underlyingDescription?.contains("simulated graph restart failure") == true)
        XCTAssertFalse(engine.engine.isRunning)
        XCTAssertEqual(recorder.failures.count, 1)
    }
}
