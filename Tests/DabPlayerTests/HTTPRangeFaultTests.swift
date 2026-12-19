import XCTest
@testable import DabPlayer

@MainActor
final class HTTPRangeFaultTests: XCTestCase {
    private func manualConfiguration(
        target: TimeInterval = 5.0,
        retryPolicy: RetryPolicy = RetryPolicy(maxRetries: 1, initialDelay: 0.02, maxDelay: 0.02)
    ) -> DabPlayerConfiguration {
        DabPlayerConfiguration(
            startupBufferDuration: 0.02,
            targetBufferDuration: target,
            outputSampleRate: 44_100,
            retryPolicy: retryPolicy
        )
    }

    private func renderPCM(_ player: DabPlayer, totalFrames: Int) throws -> StereoSamples {
        let engine = try XCTUnwrap(player.engine)
        var left: [Float] = []
        var right: [Float] = []
        while left.count < totalFrames {
            let remaining = totalFrames - left.count
            let chunk = try engine.renderOffline(maxFrames: min(4_096, remaining))
            XCTAssertEqual(chunk.frameCount, min(4_096, remaining))
            left.append(contentsOf: chunk.left)
            right.append(contentsOf: chunk.right)
        }
        return StereoSamples(left: left, right: right)
    }

    private func verifyMidStreamRangeRecovery(
        queryItems: [URLQueryItem],
        fixture: String = "stereo_pan.flac"
    ) async throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let reference = try decodeReferenceFixture(fixture)
        let resolver = ResolverRecorder()
        let url = server.url(for: fixture, queryItems: queryItems)
        let player = DabPlayer(
            configuration: manualConfiguration(),
            mode: .manualRendering
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        player.play(AudioEntry(id: "range-recover", resolver: { reason in
            resolver.record(reason)
            return .remote(url: url, headers: [:])
        }))

        let buffered = await waitUntil(timeout: 8.0) {
            engine.framesWritten >= UInt64(reference.frameCount)
        }
        XCTAssertTrue(buffered)
        XCTAssertTrue(recorder.stateChanges.contains(.buffering(entryID: "range-recover")))
        XCTAssertEqual(resolver.reasons.count, 2)
        if case .initialLoad = resolver.reasons[0] {
            // expected initial resolution
        } else {
            XCTFail("first resolution should be initialLoad")
        }
        if case .retry(let attempt) = resolver.reasons[1] {
            XCTAssertEqual(attempt, 1)
        } else {
            XCTFail("recovery resolution should be retry(1)")
        }
        XCTAssertTrue(recorder.failures.isEmpty)

        let rendered = try renderPCM(player, totalFrames: reference.frameCount)
        XCTAssertEqual(rendered.left, reference.left)
        XCTAssertEqual(rendered.right, reference.right)

        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(recorder.entryChangeIDs, ["range-recover", nil])
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testFacadeRemoteRecoversFromMidStreamRange503() async throws {
        try await verifyMidStreamRangeRecovery(queryItems: [
            URLQueryItem(name: "range_fail_after", value: "3"),
            URLQueryItem(name: "range_fail_remaining", value: "1"),
            URLQueryItem(name: "range_fail_mode", value: "status"),
            URLQueryItem(name: "range_fail_status", value: "503"),
        ])
    }

    func testFacadeRemoteRecoversFromTruncatedRangeBody() async throws {
        try await verifyMidStreamRangeRecovery(queryItems: [
            URLQueryItem(name: "range_fail_after", value: "3"),
            URLQueryItem(name: "range_fail_remaining", value: "1"),
            URLQueryItem(name: "range_fail_mode", value: "truncate"),
            URLQueryItem(name: "range_fail_truncate_bytes", value: "1024"),
        ])
    }

    func testNonFirstBlockRange200ExhaustsRetriesWithoutPoisoningCache() async throws {
        let server = try LocalTestServer()
        defer { server.stop() }
        let fixture = "stereo_pan.flac"
        let url = server.url(for: fixture, queryItems: [
            URLQueryItem(name: "range_fail_after", value: "3"),
            URLQueryItem(name: "range_fail_remaining", value: "-1"),
            URLQueryItem(name: "range_fail_mode", value: "ok200"),
        ])
        let resolver = ResolverRecorder()
        let player = DabPlayer(
            configuration: manualConfiguration(
                retryPolicy: RetryPolicy(maxRetries: 1, initialDelay: 0.01, maxDelay: 0.01)
            ),
            mode: .manualRendering
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        player.play(AudioEntry(id: "range-200", resolver: { reason in
            resolver.record(reason)
            return .remote(url: url, headers: [:])
        }))

        let failed = await waitUntil(timeout: 5.0) {
            if case .failed = player.state { return true }
            return false
        }
        XCTAssertTrue(failed)
        guard case .failed(let failedID, let error) = player.state else {
            XCTFail("expected failed state after retry exhaustion")
            return
        }
        XCTAssertEqual(failedID, "range-200")
        XCTAssertEqual(error.code, .network)
        XCTAssertTrue(error.underlyingDescription?.contains("unexpected HTTP status 200") == true)
        XCTAssertEqual(resolver.reasons.count, 2)
        if case .retry(let attempt) = resolver.reasons[1] {
            XCTAssertEqual(attempt, 1)
        } else {
            XCTFail("second resolution should be retry(1)")
        }
        XCTAssertEqual(recorder.failures.count, 1)
        XCTAssertEqual(recorder.queueEndedCount, 0)
        // The entry became audible before the mid-stream failure, so it remains
        // the failed active entry until a later transport command replaces it.
        XCTAssertEqual(player.currentEntry?.id, "range-200")
    }

    func testFacadeStopWhileRangeRequestStalledCancelsWithoutLateFailure() async throws {
        let server = try LocalTestServer()
        let fixture = "stereo_pan.flac"
        let url = server.url(for: fixture, queryItems: [
            URLQueryItem(name: "range_stall_ms", value: "2000"),
        ])
        let resolver = ResolverRecorder()
        let player = DabPlayer(
            configuration: manualConfiguration(
                target: 1.0,
                retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: 0.05, maxDelay: 0.1)
            ),
            mode: .manualRendering
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        player.play(AudioEntry(id: "stalled", resolver: { reason in
            resolver.record(reason)
            return .remote(url: url, headers: [:])
        }))

        let requested = await waitUntil(timeout: 2.0) { !resolver.reasons.isEmpty }
        XCTAssertTrue(requested)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(player.state, .loading(entryID: "stalled"))

        let stopStart = ProcessInfo.processInfo.systemUptime
        player.stop(clearQueue: true)
        let stopElapsed = ProcessInfo.processInfo.systemUptime - stopStart
        XCTAssertLessThan(stopElapsed, 0.2)
        XCTAssertEqual(player.state, .stopped)

        // Close the stalled server socket so URLSession unwinds; the cancelled
        // stale producer must not emit a terminal failure.
        server.stop()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(player.state, .stopped)
        XCTAssertEqual(resolver.reasons.count, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
        XCTAssertEqual(recorder.queueEndedCount, 0)
        XCTAssertTrue(recorder.entryChangeIDs.isEmpty)
        XCTAssertEqual(recorder.stateChanges.filter { $0 == .stopped }.count, 1)
    }
}
