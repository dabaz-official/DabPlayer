import Foundation

/// Optional off-render decoded PCM reader for an `AudioEntry`.
///
/// Create a reader attached to an active or prefetched entry through
/// `DabPlayer.makePCMReader(for:options:)` or
/// `DabMixer.makePCMReader(for:options:)` to reuse that entry's existing
/// resolver/decoder/network path without opening a second connection. Create a
/// standalone reader with ``open(entry:configuration:options:)`` for an entry
/// that is not being played; standalone decoding is independent and uses
/// `.prefetch` as its initial resolver reason.
///
/// A reader is a single logical consumer (`for try await chunk in reader` or
/// `nextChunk()`); create multiple readers on the same entry for multiple
/// independent consumers. Chunks are `Sendable` values safe to consume off
/// the main actor and never touch the audio render path. `cancel()`/`close()`
/// or task cancellation unblocks promptly and never stops or alters playback.
public final class DabPCMReader: AsyncSequence, @unchecked Sendable {
    /// Delivered chunk type.
    public typealias Element = DabPCMChunk

    private let channel: PCMReaderChannel
    private let standaloneSession: PCMStandaloneSession?

    init(channel: PCMReaderChannel, session: PCMStandaloneSession?) {
        self.channel = channel
        self.standaloneSession = session
    }

    /// Output sample rate for this reader's PCM chunks.
    public var sampleRate: Double {
        channel.sampleRate
    }

    /// Output channel count (`1` for `.mono`, `2` for `.stereo`).
    public var channelCount: Int {
        channel.options.channelLayout == .mono ? 1 : 2
    }

    /// Latest known entry media duration in seconds, or nil when unknown.
    public var duration: TimeInterval? {
        channel.currentDuration
    }

    /// Returns the next ordered chunk, or nil after natural end-of-stream or
    /// after `cancel()`/`close()`. Throws `DabPCMReaderError` for terminal
    /// source/decoder failures or a bounded-buffer overflow.
    public func nextChunk() async throws -> DabPCMChunk? {
        try await channel.next()
    }

    /// Cancels this reader promptly without affecting playback. Idempotent.
    public func cancel() {
        channel.cancel()
        standaloneSession?.cancel()
    }

    /// Alias of `cancel()`.
    public func close() {
        cancel()
    }

    deinit {
        channel.cancel()
        standaloneSession?.cancel()
    }

    /// Async chunk iterator; a reader is intended for one logical consumer.
    public struct AsyncIterator: AsyncIteratorProtocol, Sendable {
        private let reader: DabPCMReader

        init(reader: DabPCMReader) {
            self.reader = reader
        }

        public mutating func next() async throws -> DabPCMChunk? {
            try await reader.nextChunk()
        }
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(reader: self)
    }

    /// Opens a standalone decode-only reader for `entry` with no audio output
    /// engine. The decode runs independently of any playback; use
    /// `DabPlayer`/`DabMixer` factories to reuse an active/prefetched decode
    /// instead. The output rate is `configuration.outputSampleRate` or
    /// 44,100 Hz when unspecified.
    public static func open(
        entry: AudioEntry,
        configuration: DabPlayerConfiguration = .init(),
        options: DabPCMReaderOptions = .init()
    ) -> DabPCMReader {
        let sampleRate = configuration.outputSampleRate ?? 44_100
        let target = Swift.max(
            1_024,
            Int((configuration.targetBufferDuration * sampleRate).rounded(.up))
        )
        var capacity = 1
        let minimum = Swift.max(target, options.maximumChunkFrames)
        while capacity < minimum {
            capacity <<= 1
        }
        guard let ring = PCMRingBuffer(capacityFrames: capacity) else {
            return makeFailedReader(
                error: DabPCMReaderError(
                    code: .unavailable,
                    message: "Could not allocate PCM buffer for analysis reader"
                ),
                sampleRate: sampleRate,
                options: options
            )
        }
        let hub = PCMSourceHub(sampleRate: sampleRate, retainHistory: false)
        let channel = hub.attach(options: options)
        let state = PCMStandaloneProducerState(hub: hub)
        let producer = PlaybackProducer(
            entry: entry,
            configuration: configuration,
            sampleRate: sampleRate,
            ring: ring,
            startupFrames: 1,
            startFrame: 0,
            generation: 1,
            initialResolveReason: .prefetch,
            onEvent: { event, _ in
                state.handle(event)
            }
        )
        let producerTask = Task.detached(priority: .utility) {
            await producer.run()
        }
        let drainTask = Task.detached(priority: .utility) {
            await PCMStandaloneDecoder.drain(
                ring: ring,
                hub: hub,
                channel: channel,
                state: state,
                options: options,
                sampleRate: sampleRate
            )
        }
        let session = PCMStandaloneSession(
            hub: hub,
            producerTask: producerTask,
            drainTask: drainTask
        )
        channel.onCancel = { [weak session] in
            session?.cancel()
        }
        return DabPCMReader(channel: channel, session: session)
    }

    static func makeFailedReader(
        error: DabPCMReaderError,
        sampleRate: Double,
        options: DabPCMReaderOptions
    ) -> DabPCMReader {
        let channel = PCMReaderChannel(sampleRate: sampleRate, options: options)
        channel.applyHubTerminal(.failed(error))
        return DabPCMReader(channel: channel, session: nil)
    }
}

private final class PCMStandaloneProducerState: @unchecked Sendable {
    private let lock = NSLock()
    private var duration: TimeInterval?
    private var finished = false
    private var failure: PlayerError?
    private let hub: PCMSourceHub

    init(hub: PCMSourceHub) {
        self.hub = hub
    }

    func handle(_ event: PipelineEvent) {
        switch event {
        case .opened(let openedDuration, _, _, _, _):
            let normalized: TimeInterval?
            if openedDuration.isFinite, openedDuration > 0 {
                normalized = openedDuration
            } else {
                normalized = nil
            }
            lock.lock()
            duration = normalized
            lock.unlock()
            hub.updateStreamInfo(duration: normalized)
        case .finished:
            lock.lock()
            finished = true
            lock.unlock()
        case .failed(let error):
            lock.lock()
            failure = error
            lock.unlock()
        default:
            break
        }
    }

    func snapshot() -> (duration: TimeInterval?, finished: Bool, failure: PlayerError?) {
        lock.lock()
        defer { lock.unlock() }
        return (duration, finished, failure)
    }
}

private enum PCMStandaloneDecoder {
    static func drain(
        ring: PCMRingBuffer,
        hub: PCMSourceHub,
        channel: PCMReaderChannel,
        state: PCMStandaloneProducerState,
        options: DabPCMReaderOptions,
        sampleRate: Double
    ) async {
        let maximumChunk = options.maximumChunkFrames
        var left = [Float](repeating: 0, count: maximumChunk)
        var right = [Float](repeating: 0, count: maximumChunk)
        var nextFrame: Int64 = 0
        while !Task.isCancelled {
            let available = ring.availableRead
            if available == 0 {
                let snapshot = state.snapshot()
                if let failure = snapshot.failure {
                    hub.fail(failure)
                    return
                }
                if snapshot.finished {
                    hub.finish()
                    return
                }
                do {
                    try await Task.sleep(nanoseconds: 1_000_000)
                } catch {
                    return
                }
                continue
            }
            let wanted = min(available, maximumChunk)
            let got = left.withUnsafeMutableBufferPointer { leftBuffer in
                right.withUnsafeMutableBufferPointer { rightBuffer in
                    ring.read(
                        left: leftBuffer.baseAddress!,
                        right: rightBuffer.baseAddress!,
                        frameCount: wanted
                    )
                }
            }
            if got == 0 {
                continue
            }
            let snapshot = state.snapshot()
            let chunkLeft = Array(left[0..<got])
            let chunkRight = Array(right[0..<got])
            let canonical = CanonicalPCMChunk(
                left: chunkLeft,
                right: chunkRight,
                startFrame: nextFrame,
                entryDuration: snapshot.duration
            )
            nextFrame += Int64(got)
            let chunks = PCMChunkBuilder.chunks(
                from: canonical,
                sampleRate: sampleRate,
                options: options
            )
            var closed = false
            for chunk in chunks {
                while !Task.isCancelled {
                    let outcome = channel.tryEnqueuePrepared(chunk, overflowOnFull: false)
                    if outcome == .accepted {
                        break
                    }
                    if outcome == .closed {
                        closed = true
                        break
                    }
                    do {
                        try await Task.sleep(nanoseconds: 1_000_000)
                    } catch {
                        return
                    }
                }
                if closed || Task.isCancelled {
                    break
                }
            }
            if closed {
                return
            }
        }
    }
}

final class PCMStandaloneSession: @unchecked Sendable {
    private let hub: PCMSourceHub
    private let producerTask: Task<Void, Never>
    private let drainTask: Task<Void, Never>
    private let lock = NSLock()
    private var didCancel = false

    init(
        hub: PCMSourceHub,
        producerTask: Task<Void, Never>,
        drainTask: Task<Void, Never>
    ) {
        self.hub = hub
        self.producerTask = producerTask
        self.drainTask = drainTask
    }

    func cancel() {
        lock.lock()
        if didCancel {
            lock.unlock()
            return
        }
        didCancel = true
        lock.unlock()
        hub.interrupt()
        drainTask.cancel()
        producerTask.cancel()
    }
}
