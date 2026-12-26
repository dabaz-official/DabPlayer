import Foundation

struct CanonicalPCMChunk: Sendable {
    let left: [Float]
    let right: [Float]
    let startFrame: Int64
    let entryDuration: TimeInterval?

    var frameCount: Int {
        min(left.count, right.count)
    }
}

enum PCMChunkBuilder {
    static func chunks(
        from canonical: CanonicalPCMChunk,
        sampleRate: Double,
        options: DabPCMReaderOptions
    ) -> [DabPCMChunk] {
        let count = canonical.frameCount
        guard count > 0, sampleRate.isFinite, sampleRate > 0 else { return [] }
        let maximum = max(1, options.maximumChunkFrames)
        var result: [DabPCMChunk] = []
        result.reserveCapacity((count + maximum - 1) / maximum)
        var offset = 0
        while offset < count {
            let length = min(maximum, count - offset)
            let sliceLeft = Array(canonical.left[offset..<(offset + length)])
            let right: [Float]?
            let left: [Float]
            switch options.channelLayout {
            case .stereo:
                left = sliceLeft
                right = Array(canonical.right[offset..<(offset + length)])
            case .mono:
                var mono = [Float](repeating: 0, count: length)
                for index in 0..<length {
                    mono[index] = 0.5 * (
                        canonical.left[offset + index] + canonical.right[offset + index]
                    )
                }
                left = mono
                right = nil
            }
            result.append(DabPCMChunk(
                left: left,
                right: right,
                sampleRate: sampleRate,
                startFrame: canonical.startFrame + Int64(offset),
                entryDuration: canonical.entryDuration
            ))
            offset += length
        }
        return result
    }
}

enum PCMHubTerminal: Sendable {
    case finished
    case failed(DabPCMReaderError)
    case interrupted
}

enum PCMEnqueueOutcome {
    case accepted
    case full
    case closed
}

/// Thread-safe bounded per-reader delivery queue.
final class PCMReaderChannel: @unchecked Sendable {
    let sampleRate: Double
    let options: DabPCMReaderOptions
    weak var hub: PCMSourceHub?
    var onCancel: (@Sendable () -> Void)?

    private let lock = NSLock()
    private var queue: [DabPCMChunk] = []
    private var queuedFrames = 0
    private var terminal: PCMChannelTerminal?
    private var waiters: [CheckedContinuation<DabPCMChunk?, Error>] = []
    private var durationStorage: TimeInterval?

    private enum PCMChannelTerminal {
        case finished
        case failed(DabPCMReaderError)
        case cancelled
    }

    init(sampleRate: Double, options: DabPCMReaderOptions) {
        self.sampleRate = sampleRate
        self.options = options
    }

    var currentDuration: TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return durationStorage
    }

    func setDuration(_ duration: TimeInterval?) {
        lock.lock()
        durationStorage = duration
        lock.unlock()
    }

    var isTerminal: Bool {
        lock.lock()
        defer { lock.unlock() }
        return terminal != nil
    }

    func offerActive(_ canonical: CanonicalPCMChunk) {
        let chunks = PCMChunkBuilder.chunks(
            from: canonical,
            sampleRate: sampleRate,
            options: options
        )
        for chunk in chunks {
            let outcome = tryEnqueuePrepared(chunk, overflowOnFull: true)
            if outcome == .closed {
                return
            }
        }
    }

    func tryEnqueuePrepared(
        _ chunk: DabPCMChunk,
        overflowOnFull: Bool
    ) -> PCMEnqueueOutcome {
        lock.lock()
        if terminal != nil {
            lock.unlock()
            return .closed
        }
        if queuedFrames + chunk.frameCount > options.maximumBufferedFrames {
            if overflowOnFull {
                let error = DabPCMReaderError(
                    code: .bufferOverflow,
                    message: "PCM reader buffer overflowed; reader closed without affecting playback"
                )
                terminal = .failed(error)
                queue.removeAll(keepingCapacity: true)
                queuedFrames = 0
                let pending = waiters
                waiters.removeAll()
                lock.unlock()
                for waiter in pending {
                    waiter.resume(throwing: error)
                }
                return .closed
            }
            lock.unlock()
            return .full
        }
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            lock.unlock()
            waiter.resume(returning: chunk)
            return .accepted
        }
        queue.append(chunk)
        queuedFrames += chunk.frameCount
        lock.unlock()
        return .accepted
    }

    func applyHubTerminal(_ terminal: PCMHubTerminal) {
        lock.lock()
        if self.terminal != nil {
            lock.unlock()
            return
        }
        let pending = waiters
        waiters.removeAll()
        let failure: DabPCMReaderError?
        switch terminal {
        case .finished:
            self.terminal = .finished
            failure = nil
        case .failed(let error):
            self.terminal = .failed(error)
            failure = error
        case .interrupted:
            let error = DabPCMReaderError(
                code: .sourceInterrupted,
                message: "PCM source was interrupted before the entry finished"
            )
            self.terminal = .failed(error)
            failure = error
        }
        lock.unlock()
        for waiter in pending {
            if let failure {
                waiter.resume(throwing: failure)
            } else {
                waiter.resume(returning: nil)
            }
        }
    }

    func next() async throws -> DabPCMChunk? {
        if Task.isCancelled {
            cancel()
            return nil
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let chunk = popLocked() {
                    lock.unlock()
                    continuation.resume(returning: chunk)
                    return
                }
                if let terminal {
                    lock.unlock()
                    switch terminal {
                    case .finished, .cancelled:
                        continuation.resume(returning: nil)
                    case .failed(let error):
                        continuation.resume(throwing: error)
                    }
                    return
                }
                waiters.append(continuation)
                lock.unlock()
            }
        } onCancel: {
            cancel()
        }
    }

    private func popLocked() -> DabPCMChunk? {
        guard !queue.isEmpty else { return nil }
        let chunk = queue.removeFirst()
        queuedFrames = max(0, queuedFrames - chunk.frameCount)
        return chunk
    }

    func cancel() {
        lock.lock()
        if case .cancelled? = terminal {
            lock.unlock()
            return
        }
        terminal = .cancelled
        queue.removeAll(keepingCapacity: true)
        queuedFrames = 0
        let pending = waiters
        waiters.removeAll()
        let callback = onCancel
        onCancel = nil
        lock.unlock()
        hub?.detach(self)
        for waiter in pending {
            waiter.resume(returning: nil)
        }
        callback?()
    }
}


/// Serializes the producer background pump and manual-rendering pre-render
/// top-up when a full-entry analysis request has spilled playback PCM.
final class PCMPlaybackSpoolCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private let ring: PCMRingBuffer
    private var spool: PCMPlaybackSpool?

    init(ring: PCMRingBuffer) {
        self.ring = ring
    }

    func prepare() throws {
        lock.lock()
        defer { lock.unlock() }
        if spool == nil {
            spool = try PCMPlaybackSpool()
        }
    }

    func appendAndPump(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        frameCount: Int
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        if spool == nil {
            spool = try PCMPlaybackSpool()
        }
        try spool?.append(left: left, right: right, frameCount: frameCount)
        _ = try spool?.pump(into: ring)
    }

    var unwrittenFrames: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return spool?.unwrittenFrames ?? 0
    }

    func pump() throws {
        lock.lock()
        defer { lock.unlock() }
        guard let spool, spool.unwrittenFrames > 0 else { return }
        _ = try spool.pump(into: ring)
    }

    func pumpIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        guard let spool, spool.unwrittenFrames > 0 else { return }
        _ = try? spool.pump(into: ring)
    }

    func cleanup() {
        lock.lock()
        defer { lock.unlock() }
        spool?.cleanup()
        spool = nil
    }
}

/// Weakly tracks producer hubs for manual offline rendering so each offline
/// render step can top up spooled playback PCM deterministically without
/// touching the audio render callback.
final class PCMHubStore: @unchecked Sendable {
    private final class WeakHub {
        weak var value: PCMSourceHub?

        init(_ value: PCMSourceHub) {
            self.value = value
        }
    }

    private let lock = NSLock()
    private var hubs: [WeakHub] = []

    func register(_ hub: PCMSourceHub) {
        lock.lock()
        hubs.removeAll { $0.value == nil }
        hubs.append(WeakHub(hub))
        lock.unlock()
    }

    func pumpAll() {
        lock.lock()
        hubs.removeAll { $0.value == nil }
        let snapshot = hubs.compactMap(\.value)
        lock.unlock()
        for hub in snapshot {
            hub.pumpPlaybackSpoolIfNeeded()
        }
    }
}

/// Thread-safe fan-out hub owned by one playback producer (or a standalone
/// decode session). One producer publishes decoded PCM; any number of readers
/// attach with independent bounded queues.
final class PCMSourceHub: @unchecked Sendable {
    let sampleRate: Double
    let playbackSpool: PCMPlaybackSpoolCoordinator?
    private let historyLimitFrames: Int
    private let lock = NSLock()
    private var history: [CanonicalPCMChunk] = []
    private var historyFrames = 0
    private var subscribers: [ObjectIdentifier: PCMReaderChannel] = [:]
    private var currentDuration: TimeInterval?
    private var sourceInfoStorage: DabPCMSourceInfo?
    private var terminal: PCMHubTerminal?
    private var fullEntryRequestedStorage = false

    init(
        sampleRate: Double,
        retainHistory: Bool = true,
        historyFrames: Int? = nil,
        playbackRing: PCMRingBuffer? = nil
    ) {
        self.sampleRate = sampleRate > 0 && sampleRate.isFinite ? sampleRate : 44_100
        self.playbackSpool = playbackRing.map { PCMPlaybackSpoolCoordinator(ring: $0) }
        if !retainHistory {
            self.historyLimitFrames = 0
        } else if let historyFrames, historyFrames > 0 {
            self.historyLimitFrames = historyFrames
        } else {
            self.historyLimitFrames = min(
                max(4_096, Int((self.sampleRate * 2.0).rounded(.up))),
                131_072
            )
        }
    }

    /// Polled on the producer background task; true after any attached reader
    /// asked for `.fullEntry` decode-ahead.
    var requestsFullEntryAnalysis: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fullEntryRequestedStorage
    }

    func updateStreamInfo(duration: TimeInterval?, isSeekable: Bool? = nil) {
        let normalized: TimeInterval?
        if let duration, duration.isFinite, duration > 0 {
            normalized = duration
        } else {
            normalized = nil
        }
        lock.lock()
        currentDuration = normalized
        let seekable = isSeekable ?? sourceInfoStorage?.isSeekable ?? false
        sourceInfoStorage = DabPCMSourceInfo(
            isFinite: normalized != nil && seekable,
            isSeekable: seekable,
            duration: normalized
        )
        let channels = Array(subscribers.values)
        lock.unlock()
        for channel in channels {
            channel.setDuration(normalized)
        }
    }

    var sourceInfo: DabPCMSourceInfo? {
        lock.lock()
        defer { lock.unlock() }
        return sourceInfoStorage
    }

    func publish(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        frameCount: Int,
        startFrame: Int64,
        entryDuration: TimeInterval?
    ) {
        guard frameCount > 0 else { return }
        let leftSamples = Array(UnsafeBufferPointer(start: left, count: frameCount))
        let rightSamples = Array(UnsafeBufferPointer(start: right, count: frameCount))
        publish(CanonicalPCMChunk(
            left: leftSamples,
            right: rightSamples,
            startFrame: startFrame,
            entryDuration: entryDuration
        ))
    }

    func publish(_ chunk: CanonicalPCMChunk) {
        guard chunk.frameCount > 0 else { return }
        lock.lock()
        if terminal != nil {
            lock.unlock()
            return
        }
        if historyLimitFrames > 0 {
            history.append(chunk)
            historyFrames += chunk.frameCount
            while historyFrames > historyLimitFrames, !history.isEmpty {
                let removed = history.removeFirst()
                historyFrames -= removed.frameCount
            }
        }
        let channels = Array(subscribers.values)
        lock.unlock()

        var terminatedIDs: [ObjectIdentifier] = []
        for channel in channels {
            channel.offerActive(chunk)
            if channel.isTerminal {
                terminatedIDs.append(ObjectIdentifier(channel))
            }
        }
        if !terminatedIDs.isEmpty {
            lock.lock()
            for id in terminatedIDs {
                subscribers.removeValue(forKey: id)
            }
            lock.unlock()
        }
    }

    func pumpPlaybackSpoolIfNeeded() {
        playbackSpool?.pumpIfNeeded()
    }

    func finish() {
        applyTerminal(.finished)
    }

    func fail(_ error: PlayerError) {
        applyTerminal(.failed(DabPCMReaderError(playerError: error)))
    }

    func fail(_ error: DabPCMReaderError) {
        applyTerminal(.failed(error))
    }

    func interrupt() {
        applyTerminal(.interrupted)
    }

    private func applyTerminal(_ terminal: PCMHubTerminal) {
        lock.lock()
        if self.terminal != nil {
            lock.unlock()
            return
        }
        self.terminal = terminal
        let channels = Array(subscribers.values)
        subscribers.removeAll()
        lock.unlock()
        for channel in channels {
            channel.applyHubTerminal(terminal)
        }
    }

    func attach(options: DabPCMReaderOptions) -> PCMReaderChannel {
        lock.lock()
        if options.mode == .fullEntry {
            fullEntryRequestedStorage = true
        }
        let channel = PCMReaderChannel(sampleRate: sampleRate, options: options)
        channel.hub = self
        channel.setDuration(currentDuration)
        for chunk in history {
            channel.offerActive(chunk)
            if channel.isTerminal {
                break
            }
        }
        if !channel.isTerminal {
            if let terminal {
                channel.applyHubTerminal(terminal)
            } else {
                subscribers[ObjectIdentifier(channel)] = channel
            }
        }
        lock.unlock()
        return channel
    }

    func detach(_ channel: PCMReaderChannel) {
        lock.lock()
        subscribers.removeValue(forKey: ObjectIdentifier(channel))
        lock.unlock()
    }
}
