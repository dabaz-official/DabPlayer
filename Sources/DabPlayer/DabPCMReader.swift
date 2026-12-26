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

    /// Performs an asynchronous preflight check of `entry`'s source without
    /// streaming or decoding the full audio. Returns whether the source is a
    /// finite entry with a known positive media duration, whether it is
    /// seekable, and that duration.
    ///
    /// Sequential/ICY/unknown-duration responses are reported as
    /// `isFinite == false` without opening a long-lived playback stream body
    /// (the remote HEAD response is inspected for `icy-metaint` / unknown
    /// `Content-Length`). Local files and fixed Range responses are opened only
    /// enough to configure AudioToolbox and query container duration/seekability.
    /// The call resolves the entry with `.prefetch` and may perform HEAD/range
    /// probe requests; hosts should avoid calling it repeatedly for the same
    /// entry. For active/prefetched entries `DabPlayer`/`DabMixer`
    /// `probePCMEntry(_:)` reuse the already-opened producer metadata when
    /// available.
    public static func probe(
        entry: AudioEntry,
        configuration: DabPlayerConfiguration = .init()
    ) async throws -> DabPCMSourceInfo {
        let source: AudioSource
        do {
            if let resolver = entry.resolver {
                source = try await resolver(.prefetch)
            } else if let direct = entry.source {
                source = direct
            } else {
                throw DabPCMReaderError(
                    code: .invalidSource,
                    message: "AudioEntry has neither source nor resolver"
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as DabPCMReaderError {
            throw error
        } catch {
            let localized: String? = {
                if let localizedError = error as? LocalizedError,
                   let description = localizedError.errorDescription {
                    return description
                }
                let description = error.localizedDescription
                return description.isEmpty ? nil : description
            }()
            throw DabPCMReaderError(
                code: .resolverFailed,
                message: "AudioEntry resolver failed",
                underlyingDescription: String(describing: error),
                underlyingLocalizedDescription: localized
            )
        }

        let byteSource: any ByteSource
        do {
            switch source {
            case .file(let url):
                byteSource = try FileByteSource(url: url)
            case .remote(let url, let headers):
                guard let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https"
                else {
                    throw DabPCMReaderError(
                        code: .invalidSource,
                        message: "Remote source requires an http or https URL",
                        underlyingDescription: url.absoluteString
                    )
                }
                let icyHeaders = headersRequestingICYMetadata(headers)
                let head = try HTTPRangeClient.fetch(
                    url: url,
                    headers: icyHeaders,
                    method: "HEAD"
                )
                if head.statusCode == 200,
                   (head.header("icy-metaint") != nil ||
                    head.header("content-length") == nil) {
                    return DabPCMSourceInfo(
                        isFinite: false,
                        isSeekable: false,
                        duration: nil
                    )
                }
                if head.statusCode == 200,
                   let lengthText = head.header("content-length"),
                   let length = Int64(lengthText),
                   length >= 0 {
                    byteSource = try HTTPRangeByteSource(
                        url: url,
                        headers: headers,
                        preflight: head
                    )
                } else {
                    byteSource = try HTTPRemoteByteSourceFactory.make(
                        url: url,
                        headers: headers,
                        preferSequential: false
                    )
                }
            }
        } catch let error as DabPCMReaderError {
            throw error
        } catch let error as ByteSourceError {
            let mapped: DabPCMReaderError.Code
            switch error {
            case .invalidURL, .fileOpenFailed, .fileReadFailed:
                mapped = .invalidSource
            default:
                mapped = .network
            }
            throw DabPCMReaderError(
                code: mapped,
                message: error.description,
                underlyingDescription: String(describing: error)
            )
        } catch {
            throw DabPCMReaderError(
                code: .network,
                message: "Audio source preflight failed",
                underlyingDescription: String(describing: error)
            )
        }

        let sampleRate = configuration.outputSampleRate ?? 44_100
        do {
            let decoder = try PCMDecoder(source: byteSource)
            let info = try decoder.configure(
                sampleRate: sampleRate,
                queryDuration: true
            )
            let duration: TimeInterval? = (
                info.duration.isFinite && info.duration > 0
            ) ? info.duration : nil
            let seekable = info.isSeekable
            return DabPCMSourceInfo(
                isFinite: duration != nil && seekable,
                isSeekable: seekable,
                duration: duration
            )
        } catch let error as PCMDecoderError {
            let mapped: DabPCMReaderError.Code
            switch error {
            case .openFailed, .wrapFailed, .invalidSampleRate:
                mapped = .unsupportedFormat
            case .configureFailed, .propertyFailed, .seekFailed, .readFailed:
                mapped = .decode
            case .sourceReadFailed:
                mapped = .network
            }
            throw DabPCMReaderError(
                code: mapped,
                message: "Could not inspect audio source",
                underlyingDescription: String(describing: error)
            )
        } catch {
            throw DabPCMReaderError(
                code: .decode,
                message: "Could not inspect audio source",
                underlyingDescription: String(describing: error)
            )
        }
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
        case .opened(let openedDuration, let isSeekable, _, _, _):
            let normalized: TimeInterval?
            if openedDuration.isFinite, openedDuration > 0 {
                normalized = openedDuration
            } else {
                normalized = nil
            }
            lock.lock()
            duration = normalized
            lock.unlock()
            hub.updateStreamInfo(duration: normalized, isSeekable: isSeekable)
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
