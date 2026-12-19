import Foundation
import XCTest
@testable import DabPlayer

private final class ProducerEventRecorder: @unchecked Sendable {
    struct Recorded: Sendable {
        let event: PipelineEvent
        let generation: UInt64
        let time: TimeInterval
    }

    private let lock = NSLock()
    private var storage: [Recorded] = []

    func record(_ event: PipelineEvent, generation: UInt64) {
        let entry = Recorded(
            event: event,
            generation: generation,
            time: ProcessInfo.processInfo.systemUptime
        )
        lock.lock()
        storage.append(entry)
        lock.unlock()
    }

    var records: [Recorded] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var hasTerminalEvent: Bool {
        records.contains { record in
            if case .finished = record.event { return true }
            if case .failed = record.event { return true }
            return false
        }
    }

    var retryAttempts: [(attempt: Int, error: PlayerError, hasStarted: Bool)] {
        records.compactMap { record in
            if case .retrying(let attempt, let error, let hasStarted) = record.event {
                return (attempt, error, hasStarted)
            }
            return nil
        }
    }

    var finishedFrames: [Int64] {
        records.compactMap { record in
            if case .finished(let totalFrames) = record.event {
                return totalFrames
            }
            return nil
        }
    }

    var failures: [PlayerError] {
        records.compactMap { record in
            if case .failed(let error) = record.event {
                return error
            }
            return nil
        }
    }

    var resumedCount: Int {
        records.filter { record in
            if case .resumed = record.event { return true }
            return false
        }.count
    }

    var startupReadyCount: Int {
        records.filter { record in
            if case .startupReady = record.event { return true }
            return false
        }.count
    }

    var openedCount: Int {
        records.filter { record in
            if case .opened = record.event { return true }
            return false
        }.count
    }
}

private final class TimestampedResolverRecorder: @unchecked Sendable {
    struct Call: Sendable {
        let reason: ResolveReason
        let time: TimeInterval
    }

    private let lock = NSLock()
    private var storage: [Call] = []

    func record(_ reason: ResolveReason) {
        let call = Call(reason: reason, time: ProcessInfo.processInfo.systemUptime)
        lock.lock()
        storage.append(call)
        lock.unlock()
    }

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var valueStorage = 0

    func increment() -> Int {
        lock.lock()
        valueStorage += 1
        let result = valueStorage
        lock.unlock()
        return result
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return valueStorage
    }
}

private final class ScriptedReadFailureSource: ByteSource, @unchecked Sendable {
    let base: FileByteSource
    let failAtOffset: Int64
    let failError: ByteSourceError

    init(base: FileByteSource, failAtOffset: Int64, failError: ByteSourceError) {
        self.base = base
        self.failAtOffset = failAtOffset
        self.failError = failError
    }

    var size: Int64 { base.size }
    var isSeekable: Bool { base.isSeekable }

    func read(at offset: Int64, count: Int) throws -> Data {
        if offset >= failAtOffset {
            throw failError
        }
        return try base.read(at: offset, count: count)
    }
}

@MainActor
final class ProducerLifecycleTests: XCTestCase {
    private let fixtureURL = TestFixtures.url("pair_a.flac")

    private func manualConfiguration(
        retryPolicy: RetryPolicy = RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
    ) -> DabPlayerConfiguration {
        DabPlayerConfiguration(
            startupBufferDuration: 0.02,
            targetBufferDuration: 1.0,
            outputSampleRate: 44_100,
            retryPolicy: retryPolicy
        )
    }

    private func readAllFrames(_ ring: PCMRingBuffer) -> StereoSamples {
        var left: [Float] = []
        var right: [Float] = []
        var bufferLeft = [Float](repeating: 0, count: 4_096)
        var bufferRight = [Float](repeating: 0, count: 4_096)
        while true {
            let count = bufferLeft.withUnsafeMutableBufferPointer { lb in
                bufferRight.withUnsafeMutableBufferPointer { rb in
                    ring.read(
                        left: lb.baseAddress!,
                        right: rb.baseAddress!,
                        frameCount: 4_096
                    )
                }
            }
            if count == 0 { break }
            left.append(contentsOf: bufferLeft[0..<count])
            right.append(contentsOf: bufferRight[0..<count])
        }
        return StereoSamples(left: left, right: right)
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

    func testProducerRetriesMidStreamReadFailureAndResumesExactPCM() async throws {
        let reference = try decodeReferenceFixture("pair_a.flac")
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 32_768))
        let events = ProducerEventRecorder()
        let resolver = TimestampedResolverRecorder()
        let factoryCalls = LockedCounter()
        let fixtureURL = self.fixtureURL
        let configuration = manualConfiguration(
            retryPolicy: RetryPolicy(maxRetries: 1, initialDelay: 0.01, maxDelay: 0.01)
        )
        let entry = AudioEntry(id: "mid-stream", resolver: { reason in
            resolver.record(reason)
            return .file(url: fixtureURL)
        })
        let producer = PlaybackProducer(
            entry: entry,
            configuration: configuration,
            sampleRate: 44_100,
            ring: ring,
            startupFrames: 882,
            startFrame: 0,
            generation: 11,
            initialResolveReason: .initialLoad,
            byteSourceFactory: { _, _ in
                let attempt = factoryCalls.increment()
                let base = try FileByteSource(url: fixtureURL)
                if attempt == 1 {
                    return ScriptedReadFailureSource(
                        base: base,
                        failAtOffset: 5_634,
                        failError: .transport("simulated mid-stream read failure")
                    )
                }
                return base
            }
        ) { event, generation in
            events.record(event, generation: generation)
        }

        let producerTask = Task.detached { await producer.run() }
        let terminal = await waitUntil(timeout: 5.0) { events.hasTerminalEvent }
        XCTAssertTrue(terminal)
        producerTask.cancel()
        await producerTask.value

        let calls = resolver.calls
        XCTAssertEqual(calls.count, 2)
        if case .initialLoad = calls[0].reason {
            // expected initial resolution
        } else {
            XCTFail("first resolution should be initialLoad")
        }
        if case .retry(let attempt) = calls[1].reason {
            XCTAssertEqual(attempt, 1)
        } else {
            XCTFail("retry should resolve with retry(1)")
        }
        XCTAssertTrue(events.records.allSatisfy { $0.generation == 11 })
        XCTAssertEqual(events.openedCount, 1)
        XCTAssertEqual(events.startupReadyCount, 1)
        XCTAssertEqual(events.resumedCount, 1)
        XCTAssertEqual(events.failures.count, 0)
        XCTAssertEqual(events.finishedFrames, [Int64(reference.frameCount)])
        let retryAttempts = events.retryAttempts
        XCTAssertEqual(retryAttempts.count, 1)
        XCTAssertEqual(retryAttempts.first?.attempt, 1)
        XCTAssertEqual(retryAttempts.first?.error.code, .network)
        XCTAssertEqual(retryAttempts.first?.hasStarted, true)

        let records = events.records
        let openedIndex = records.firstIndex { if case .opened = $0.event { return true } else { return false } }
        let startupIndex = records.firstIndex { if case .startupReady = $0.event { return true } else { return false } }
        let retryingIndex = records.firstIndex { if case .retrying = $0.event { return true } else { return false } }
        let resumedIndex = records.firstIndex { if case .resumed = $0.event { return true } else { return false } }
        let finishedIndex = records.firstIndex { if case .finished = $0.event { return true } else { return false } }
        XCTAssertNotNil(openedIndex)
        XCTAssertNotNil(startupIndex)
        XCTAssertNotNil(retryingIndex)
        XCTAssertNotNil(resumedIndex)
        XCTAssertNotNil(finishedIndex)
        if let openedIndex, let startupIndex, let retryingIndex, let resumedIndex, let finishedIndex {
            XCTAssertLessThan(openedIndex, startupIndex)
            XCTAssertLessThan(startupIndex, retryingIndex)
            XCTAssertLessThan(retryingIndex, resumedIndex)
            XCTAssertLessThan(resumedIndex, finishedIndex)
        }
        XCTAssertTrue(ring.sourceEnded)
        XCTAssertEqual(Int(ring.framesWritten), reference.frameCount)

        let decoded = readAllFrames(ring)
        XCTAssertEqual(decoded.frameCount, reference.frameCount)
        XCTAssertEqual(decoded.left, reference.left)
        XCTAssertEqual(decoded.right, reference.right)
    }

    func testProducerRetriesBeforeStartupAndExhaustsWithBackoff() async throws {
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 4_096))
        let events = ProducerEventRecorder()
        let resolver = TimestampedResolverRecorder()
        let factoryCalls = LockedCounter()
        let fixtureURL = self.fixtureURL
        let configuration = manualConfiguration(
            retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: 0.05, maxDelay: 0.12)
        )
        let entry = AudioEntry(id: "exhaust", resolver: { reason in
            resolver.record(reason)
            return .file(url: fixtureURL)
        })
        let producer = PlaybackProducer(
            entry: entry,
            configuration: configuration,
            sampleRate: 44_100,
            ring: ring,
            startupFrames: 882,
            startFrame: 0,
            generation: 42,
            initialResolveReason: .initialLoad,
            byteSourceFactory: { _, _ in
                _ = factoryCalls.increment()
                throw ByteSourceError.transport("simulated transport outage")
            }
        ) { event, generation in
            events.record(event, generation: generation)
        }

        let producerTask = Task.detached { await producer.run() }
        let terminal = await waitUntil(timeout: 5.0) { events.hasTerminalEvent }
        XCTAssertTrue(terminal)
        producerTask.cancel()
        await producerTask.value

        let calls = resolver.calls
        XCTAssertEqual(calls.count, 3)
        if case .initialLoad = calls[0].reason {
            // expected initial resolution
        } else {
            XCTFail("first resolution should be initialLoad")
        }
        if case .retry(let attempt) = calls[1].reason {
            XCTAssertEqual(attempt, 1)
        } else {
            XCTFail("second resolution should be retry(1)")
        }
        if case .retry(let attempt) = calls[2].reason {
            XCTAssertEqual(attempt, 2)
        } else {
            XCTFail("third resolution should be retry(2)")
        }
        let firstGap = calls[1].time - calls[0].time
        let secondGap = calls[2].time - calls[1].time
        XCTAssertGreaterThanOrEqual(firstGap, 0.045)
        XCTAssertGreaterThanOrEqual(secondGap, 0.095)
        XCTAssertEqual(factoryCalls.value, 3)

        XCTAssertTrue(events.records.allSatisfy { $0.generation == 42 })
        XCTAssertEqual(events.openedCount, 0)
        XCTAssertEqual(events.startupReadyCount, 0)
        XCTAssertEqual(events.resumedCount, 0)
        XCTAssertTrue(events.finishedFrames.isEmpty)
        let retryAttempts = events.retryAttempts
        XCTAssertEqual(retryAttempts.count, 2)
        for (index, retry) in retryAttempts.enumerated() {
            XCTAssertEqual(retry.attempt, index + 1)
            XCTAssertEqual(retry.error.code, .network)
            XCTAssertEqual(retry.hasStarted, false)
            XCTAssertTrue(retry.error.underlyingDescription?.contains("simulated transport outage") == true)
        }
        let failures = events.failures
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures.first?.code, .network)
        XCTAssertTrue(failures.first?.underlyingDescription?.contains("simulated transport outage") == true)
        XCTAssertEqual(Int(ring.framesWritten), 0)
        XCTAssertFalse(ring.sourceEnded)
    }

    func testProducerDoesNotRetryNonRetryableDecodeConfigurationFailure() async throws {
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 4_096))
        let events = ProducerEventRecorder()
        let resolver = TimestampedResolverRecorder()
        let factoryCalls = LockedCounter()
        let fixtureURL = self.fixtureURL
        let configuration = manualConfiguration(
            retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: 0.5, maxDelay: 1.0)
        )
        let entry = AudioEntry(id: "decode-config", resolver: { reason in
            resolver.record(reason)
            return .file(url: fixtureURL)
        })
        let producer = PlaybackProducer(
            entry: entry,
            configuration: configuration,
            sampleRate: 44_100,
            ring: ring,
            startupFrames: 1,
            startFrame: 0,
            generation: 5,
            initialResolveReason: .initialLoad,
            byteSourceFactory: { _, _ in
                _ = factoryCalls.increment()
                throw PCMDecoderError.configureFailed(-50)
            }
        ) { event, generation in
            events.record(event, generation: generation)
        }

        let producerTask = Task.detached { await producer.run() }
        let terminal = await waitUntil(timeout: 3.0) { events.hasTerminalEvent }
        XCTAssertTrue(terminal)
        producerTask.cancel()
        await producerTask.value

        XCTAssertEqual(resolver.calls.count, 1)
        XCTAssertEqual(factoryCalls.value, 1)
        XCTAssertEqual(events.retryAttempts.count, 0)
        XCTAssertEqual(events.openedCount, 0)
        XCTAssertEqual(events.resumedCount, 0)
        XCTAssertEqual(events.failures.count, 1)
        XCTAssertEqual(events.failures.first?.code, .decode)
        XCTAssertEqual(events.failures.first?.message, "Could not configure audio decoding")
        XCTAssertTrue(events.records.allSatisfy { $0.generation == 5 })
    }

    func testProducerMidStreamRetryExhaustionPreservesStartedState() async throws {
        let reference = try decodeReferenceFixture("pair_a.flac")
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 32_768))
        let events = ProducerEventRecorder()
        let resolver = TimestampedResolverRecorder()
        let factoryCalls = LockedCounter()
        let fixtureURL = self.fixtureURL
        let configuration = manualConfiguration(
            retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: 0.01, maxDelay: 0.01)
        )
        let entry = AudioEntry(id: "mid-stream-exhaust", resolver: { reason in
            resolver.record(reason)
            return .file(url: fixtureURL)
        })
        let producer = PlaybackProducer(
            entry: entry,
            configuration: configuration,
            sampleRate: 44_100,
            ring: ring,
            startupFrames: 882,
            startFrame: 0,
            generation: 66,
            initialResolveReason: .initialLoad,
            byteSourceFactory: { _, _ in
                let attempt = factoryCalls.increment()
                if attempt == 1 {
                    return ScriptedReadFailureSource(
                        base: try FileByteSource(url: fixtureURL),
                        failAtOffset: 5_634,
                        failError: .transport("simulated mid-stream read failure")
                    )
                }
                throw ByteSourceError.transport("simulated persistent retry outage")
            }
        ) { event, generation in
            events.record(event, generation: generation)
        }

        let producerTask = Task.detached { await producer.run() }
        let terminal = await waitUntil(timeout: 5.0) { events.hasTerminalEvent }
        XCTAssertTrue(terminal)
        producerTask.cancel()
        await producerTask.value

        XCTAssertEqual(resolver.calls.count, 3)
        if case .initialLoad = resolver.calls[0].reason {
            // expected initial resolution
        } else {
            XCTFail("first resolution should be initialLoad")
        }
        for (index, call) in resolver.calls.dropFirst().enumerated() {
            if case .retry(let attempt) = call.reason {
                XCTAssertEqual(attempt, index + 1)
            } else {
                XCTFail("retry resolution should use retry(attempt:)")
            }
        }
        XCTAssertEqual(factoryCalls.value, 3)
        XCTAssertTrue(events.records.allSatisfy { $0.generation == 66 })
        XCTAssertEqual(events.openedCount, 1)
        XCTAssertEqual(events.startupReadyCount, 1)
        XCTAssertEqual(events.resumedCount, 0)
        XCTAssertTrue(events.finishedFrames.isEmpty)
        let retryAttempts = events.retryAttempts
        XCTAssertEqual(retryAttempts.count, 2)
        for (index, retry) in retryAttempts.enumerated() {
            XCTAssertEqual(retry.attempt, index + 1)
            XCTAssertEqual(retry.error.code, .network)
            XCTAssertEqual(retry.hasStarted, true)
        }
        XCTAssertEqual(events.failures.count, 1)
        XCTAssertEqual(events.failures.first?.code, .network)
        XCTAssertTrue(events.failures.first?.underlyingDescription?.contains("persistent") == true)
        XCTAssertGreaterThan(ring.framesWritten, 0)
        XCTAssertLessThan(Int(ring.framesWritten), reference.frameCount)
        XCTAssertFalse(ring.sourceEnded)
    }

    func testProducerCancellationDuringBackoffStopsWithoutFollowingThrough() async throws {
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 4_096))
        let events = ProducerEventRecorder()
        let resolver = TimestampedResolverRecorder()
        let factoryCalls = LockedCounter()
        let fixtureURL = self.fixtureURL
        let configuration = manualConfiguration(
            retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: 0.4, maxDelay: 0.8)
        )
        let entry = AudioEntry(id: "cancel-backoff", resolver: { reason in
            resolver.record(reason)
            return .file(url: fixtureURL)
        })
        let producer = PlaybackProducer(
            entry: entry,
            configuration: configuration,
            sampleRate: 44_100,
            ring: ring,
            startupFrames: 1,
            startFrame: 0,
            generation: 17,
            initialResolveReason: .initialLoad,
            byteSourceFactory: { _, _ in
                _ = factoryCalls.increment()
                throw ByteSourceError.transport("simulated outage during backoff")
            }
        ) { event, generation in
            events.record(event, generation: generation)
        }

        let producerTask = Task.detached { await producer.run() }
        let retryScheduled = await waitUntil(timeout: 2.0) { !events.retryAttempts.isEmpty }
        XCTAssertTrue(retryScheduled)
        producerTask.cancel()
        await producerTask.value
        try await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertEqual(resolver.calls.count, 1)
        XCTAssertEqual(factoryCalls.value, 1)
        XCTAssertEqual(events.retryAttempts.count, 1)
        XCTAssertEqual(events.failures.count, 0)
        XCTAssertTrue(events.finishedFrames.isEmpty)
        XCTAssertEqual(events.resumedCount, 0)
        XCTAssertEqual(events.openedCount, 0)
        XCTAssertEqual(Int(ring.framesWritten), 0)
    }

    func testProducerCancellationWhileRingIsFullStopsCleanly() async throws {
        let ring = try XCTUnwrap(PCMRingBuffer(capacityFrames: 1_024))
        let events = ProducerEventRecorder()
        let fixtureURL = self.fixtureURL
        let producer = PlaybackProducer(
            entry: AudioEntry(id: "cancel-ring", source: .file(url: fixtureURL)),
            configuration: manualConfiguration(),
            sampleRate: 44_100,
            ring: ring,
            startupFrames: 1,
            startFrame: 0,
            generation: 9,
            initialResolveReason: .initialLoad
        ) { event, generation in
            events.record(event, generation: generation)
        }

        let producerTask = Task.detached { await producer.run() }
        let filled = await waitUntil(timeout: 2.0) {
            ring.framesWritten == 1_024 && events.startupReadyCount == 1
        }
        XCTAssertTrue(filled)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(ring.framesWritten, 1_024)
        XCTAssertEqual(ring.framesRead, 0)

        producerTask.cancel()
        await producerTask.value
        try await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertEqual(ring.framesWritten, 1_024)
        XCTAssertFalse(ring.sourceEnded)
        XCTAssertTrue(events.finishedFrames.isEmpty)
        XCTAssertEqual(events.failures.count, 0)
        XCTAssertEqual(events.resumedCount, 0)
    }

    func testFacadeMidStreamFailureRecoversAndRendersExactPCM() async throws {
        let reference = try decodeReferenceFixture("pair_a.flac")
        let fixtureURL = self.fixtureURL
        let resolver = TimestampedResolverRecorder()
        let factoryCalls = LockedCounter()
        let player = DabPlayer(
            configuration: manualConfiguration(
                retryPolicy: RetryPolicy(maxRetries: 1, initialDelay: 0.01, maxDelay: 0.01)
            ),
            mode: .manualRendering,
            byteSourceFactory: { _, _ in
                let attempt = factoryCalls.increment()
                let base = try FileByteSource(url: fixtureURL)
                if attempt == 1 {
                    return ScriptedReadFailureSource(
                        base: base,
                        failAtOffset: 5_634,
                        failError: .transport("simulated mid-stream read failure")
                    )
                }
                return base
            }
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        player.play(AudioEntry(id: "recover", resolver: { reason in
            resolver.record(reason)
            return .file(url: fixtureURL)
        }))

        let buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(reference.frameCount)
        }
        XCTAssertTrue(buffered)
        let rendered = try renderPCM(player, totalFrames: reference.frameCount)
        XCTAssertEqual(rendered.left, reference.left)
        XCTAssertEqual(rendered.right, reference.right)

        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(resolver.calls.count, 2)
        if case .initialLoad = resolver.calls[0].reason {
            // expected initial resolution
        } else {
            XCTFail("first resolution should be initialLoad")
        }
        if case .retry(let attempt) = resolver.calls[1].reason {
            XCTAssertEqual(attempt, 1)
        } else {
            XCTFail("second resolution should be retry(1)")
        }
        XCTAssertEqual(factoryCalls.value, 2)
        XCTAssertTrue(recorder.stateChanges.contains(.buffering(entryID: "recover")))
        XCTAssertEqual(recorder.entryChangeIDs, ["recover", nil])
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testFacadeTerminalFailureRequiresNewTransportAndRecovers() async throws {
        let reference = try decodeReferenceFixture("pair_a.flac")
        let fixtureURL = self.fixtureURL
        let resolver = TimestampedResolverRecorder()
        let factoryCalls = LockedCounter()
        let player = DabPlayer(
            configuration: manualConfiguration(
                retryPolicy: RetryPolicy(maxRetries: 1, initialDelay: 0.01, maxDelay: 0.01)
            ),
            mode: .manualRendering,
            byteSourceFactory: { _, _ in
                let attempt = factoryCalls.increment()
                if attempt <= 2 {
                    throw ByteSourceError.transport("simulated persistent outage")
                }
                return try FileByteSource(url: fixtureURL)
            }
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        let engine = try XCTUnwrap(player.engine)
        player.play(AudioEntry(id: "boom", resolver: { reason in
            resolver.record(reason)
            return .file(url: fixtureURL)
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
        XCTAssertEqual(failedID, "boom")
        XCTAssertEqual(error.code, .network)
        XCTAssertEqual(resolver.calls.count, 2)
        if case .retry(let attempt) = resolver.calls[1].reason {
            XCTAssertEqual(attempt, 1)
        } else {
            XCTFail("second resolution should be retry(1)")
        }
        XCTAssertNil(player.currentEntry)
        XCTAssertEqual(recorder.failures.count, 1)
        XCTAssertEqual(recorder.queueEndedCount, 0)
        XCTAssertEqual(factoryCalls.value, 2)

        player.play(AudioEntry(id: "ok", source: .file(url: fixtureURL)))
        let buffered = await waitUntil(timeout: 5.0) {
            engine.framesWritten >= UInt64(reference.frameCount)
        }
        XCTAssertTrue(buffered)
        let rendered = try renderPCM(player, totalFrames: reference.frameCount)
        XCTAssertEqual(rendered.left, reference.left)
        XCTAssertEqual(rendered.right, reference.right)
        let stopped = await waitUntil(timeout: 5.0) { player.state == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(recorder.entryChangeIDs, ["ok", nil])
        XCTAssertEqual(recorder.queueEndedCount, 1)
    }

    func testFacadeStopDuringRetryBackoffCancelsPendingWork() async throws {
        let fixtureURL = self.fixtureURL
        let resolver = TimestampedResolverRecorder()
        let factoryCalls = LockedCounter()
        let player = DabPlayer(
            configuration: manualConfiguration(
                retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: 0.4, maxDelay: 0.8)
            ),
            mode: .manualRendering,
            byteSourceFactory: { _, _ in
                let attempt = factoryCalls.increment()
                if attempt == 1 {
                    return ScriptedReadFailureSource(
                        base: try FileByteSource(url: fixtureURL),
                        failAtOffset: 5_634,
                        failError: .transport("simulated outage before stop")
                    )
                }
                return try FileByteSource(url: fixtureURL)
            }
        )
        let recorder = EventRecorder()
        player.delegate = recorder
        player.play(AudioEntry(id: "stop-backoff", resolver: { reason in
            resolver.record(reason)
            return .file(url: fixtureURL)
        }))

        let retrying = await waitUntil(timeout: 3.0) {
            recorder.stateChanges.contains(.buffering(entryID: "stop-backoff"))
        }
        XCTAssertTrue(retrying)
        XCTAssertEqual(factoryCalls.value, 1)
        player.stop(clearQueue: true)
        XCTAssertEqual(player.state, .stopped)
        try await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertEqual(resolver.calls.count, 1)
        XCTAssertEqual(factoryCalls.value, 1)
        XCTAssertEqual(player.state, .stopped)
        XCTAssertTrue(recorder.failures.isEmpty)
        XCTAssertEqual(recorder.queueEndedCount, 0)
    }
}
