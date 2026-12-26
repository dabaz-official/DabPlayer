import AudioToolbox
import Foundation

enum PipelineEvent: Sendable {
    case opened(
        duration: TimeInterval,
        isSeekable: Bool,
        fastSeekUsed: Bool,
        source: AudioSource,
        byteSource: any ByteSource
    )
    case startupReady
    case retrying(attempt: Int, error: PlayerError, hasStarted: Bool)
    case resumed
    case failed(PlayerError)
    case finished(totalFrames: Int64)
    case metadata([String: String])
}

private struct PlaybackFailure: Error, Sendable {
    let playerError: PlayerError
    let retryable: Bool
}

/// Background producer: resolves the entry source, opens the callback decoder,
/// and writes planar stereo PCM into the bounded ring until finished,
/// cancelled, or terminally failed. It never touches the render thread.
final class PlaybackProducer: @unchecked Sendable {
    /// Internal test seam for injecting byte sources at the network/file
    /// boundary; production callers leave this nil.
    typealias ByteSourceFactory = @Sendable (AudioSource, Bool) throws -> any ByteSource

    private let entry: AudioEntry
    private let configuration: DabPlayerConfiguration
    private let sampleRate: Double
    private let ring: PCMRingBuffer
    private let startupFrames: Int
    private let startFrame: Int64
    private let initialStartTime: TimeInterval?
    private let generation: UInt64
    private let initialResolveReason: ResolveReason
    private let byteSourceFactory: ByteSourceFactory?
    private let initialSource: AudioSource?
    private let initialByteSource: (any ByteSource)?
    private let pcmHub: PCMSourceHub?
    private let onEvent: @Sendable (PipelineEvent, UInt64) async -> Void

    init(
        entry: AudioEntry,
        configuration: DabPlayerConfiguration,
        sampleRate: Double,
        ring: PCMRingBuffer,
        startupFrames: Int,
        startFrame: Int64,
        initialStartTime: TimeInterval? = nil,
        generation: UInt64,
        initialResolveReason: ResolveReason,
        byteSourceFactory: ByteSourceFactory? = nil,
        initialSource: AudioSource? = nil,
        initialByteSource: (any ByteSource)? = nil,
        pcmHub: PCMSourceHub? = nil,
        onEvent: @escaping @Sendable (PipelineEvent, UInt64) async -> Void
    ) {
        self.entry = entry
        self.configuration = configuration
        self.sampleRate = sampleRate
        self.ring = ring
        self.startupFrames = max(1, startupFrames)
        self.startFrame = max(0, startFrame)
        if let initialStartTime, initialStartTime.isFinite, initialStartTime > 0 {
            self.initialStartTime = initialStartTime
        } else {
            self.initialStartTime = nil
        }
        self.generation = generation
        self.initialResolveReason = initialResolveReason
        self.byteSourceFactory = byteSourceFactory
        self.initialSource = initialSource
        self.initialByteSource = initialByteSource
        self.pcmHub = pcmHub
        self.onEvent = onEvent
    }

    func run() async {
        var didTerminate = false
        var analysisAhead = false
        var analysisAheadUnavailable = false
        let spoolCoordinator = pcmHub?.playbackSpool
        defer {
            spoolCoordinator?.cleanup()
            if !didTerminate {
                pcmHub?.interrupt()
            }
        }
        var framesWritten: Int64 = 0
        var didBecomeReady = false
        var didOpenOnce = false
        var isFirstResolve = true
        var retryAttempt = 0
        var recoveringAfterRetry = false
        var preferSequentialOnRetry = false
        var pendingInitialStartTime = initialStartTime
        var effectiveStartFrame = startFrame
        var pendingInitialSource = initialSource
        var pendingInitialByteSource = initialByteSource

        while !Task.isCancelled {
            var usedCachedSource = false
            var usedCachedByteSource = false
            do {
                let source: AudioSource
                if let cached = pendingInitialSource {
                    pendingInitialSource = nil
                    source = cached
                    usedCachedSource = true
                } else {
                    let reason: ResolveReason = isFirstResolve
                        ? initialResolveReason
                        : .retry(attempt: max(1, retryAttempt))
                    isFirstResolve = false
                    source = try await resolveSource(reason: reason)
                }
                let byteSource: any ByteSource
                if let cached = pendingInitialByteSource {
                    pendingInitialByteSource = nil
                    byteSource = cached
                    usedCachedByteSource = true
                } else {
                    byteSource = try makeByteSource(
                        source,
                        preferSequential: preferSequentialOnRetry
                    )
                    preferSequentialOnRetry = !byteSource.isSeekable
                }
                let resumeFrame = effectiveStartFrame + framesWritten
                let requestedInitialTime: TimeInterval? = (framesWritten == 0 && effectiveStartFrame == 0)
                    ? pendingInitialStartTime
                    : nil
                let requestedInitialFrame = requestedInitialTime.map {
                    Int64((max(0, $0) * sampleRate).rounded())
                }
                let seekFrame = resumeFrame > 0 ? resumeFrame : (requestedInitialFrame ?? 0)
                let appliesInitialStart = resumeFrame == 0 && requestedInitialTime != nil

                let decoder: PCMDecoder
                let openedDuration: TimeInterval
                let openedSeekable: Bool
                var framesToDiscard: Int64 = 0
                var usedFastSeek = false
                var maxOutputFrames: Int64?

                if seekFrame > 0,
                   byteSource.isSeekable,
                   let plan = try makeWindowedSeekPlan(
                       source: byteSource,
                       targetOutputFrame: seekFrame
                   ),
                   !(configuration.assumeEncoderDelay && plan.headerPrefix.isEmpty) {
                    let windowSource = WindowedByteSource(
                        base: byteSource,
                        startOffset: plan.anchorByteOffset,
                        prefix: plan.headerPrefix,
                        readCap: plan.windowReadCap
                    )
                    let windowDecoder = try PCMDecoder(
                        source: windowSource,
                        preferredFileTypeHint: plan.fileTypeHint
                    )
                    let windowInfo = try windowDecoder.configure(
                        sampleRate: sampleRate,
                        queryDuration: false
                    )
                    decoder = windowDecoder
                    openedDuration = plan.duration
                    openedSeekable = windowInfo.isSeekable
                    framesToDiscard = plan.discardFrames
                    usedFastSeek = true
                    if appliesInitialStart {
                        effectiveStartFrame = seekFrame
                        pendingInitialStartTime = nil
                    }
                    if plan.headerPrefix.isEmpty {
                        maxOutputFrames = nil
                    } else {
                        maxOutputFrames = max(0, plan.totalTrimmedFrames - effectiveStartFrame)
                    }
                } else {
                    let fullDecoder = try PCMDecoder(source: byteSource)
                    let decoderInfo = try fullDecoder.configure(sampleRate: sampleRate)
                    // A sequential stream (non-seekable ICY/live response) starts
                    // every connection at stream offset zero. On reconnect its
                    // fresh frames append after any already-buffered ring frames.
                    var appliedStartFrame = resumeFrame
                    if appliesInitialStart,
                       let requestedInitialTime,
                       byteSource.isSeekable,
                       decoderInfo.isSeekable,
                       decoderInfo.duration > 0 {
                        let clamped = min(max(requestedInitialTime, 0), decoderInfo.duration)
                        appliedStartFrame = Int64((clamped * sampleRate).rounded())
                    }
                    var seekTarget = byteSource.isSeekable ? appliedStartFrame : 0
                    var finalDuration = decoderInfo.duration
                    let outputBaseFrame: Int64 = appliesInitialStart
                        ? appliedStartFrame
                        : effectiveStartFrame

                    if configuration.assumeEncoderDelay,
                       let mp3Info = try MP3SeekPlanner.probe(byteSource),
                       mp3Info.tagKind == nil {
                        let leading = MP3TrimAssumptionPolicy.leadingOutputFrames(
                            sourceSampleRate: mp3Info.sampleRate,
                            outputSampleRate: sampleRate
                        )
                        if leading > 0 {
                            if !byteSource.isSeekable || appliedStartFrame == 0 {
                                framesToDiscard = leading
                            } else {
                                seekTarget = appliedStartFrame + leading
                            }
                            let rawTotalFrames = Int64(
                                max(0, (decoderInfo.duration * sampleRate).rounded())
                            )
                            if rawTotalFrames > 0 {
                                let maxAudibleFrames = max(0, rawTotalFrames - leading)
                                if let expectedFrames = MP3TrimAssumptionPolicy.expectedOutputFrames(
                                    duration: entry.expectedDuration,
                                    outputSampleRate: sampleRate
                                ) {
                                    let effectiveTotal = min(expectedFrames, maxAudibleFrames)
                                    maxOutputFrames = max(0, effectiveTotal - outputBaseFrame)
                                    finalDuration = Double(effectiveTotal) / sampleRate
                                } else {
                                    finalDuration = Double(maxAudibleFrames) / sampleRate
                                }
                            }
                        }
                    }
                    if seekTarget > 0 {
                        try fullDecoder.seek(toFrame: seekTarget)
                    }
                    if appliesInitialStart {
                        effectiveStartFrame = appliedStartFrame
                        pendingInitialStartTime = nil
                    }
                    decoder = fullDecoder
                    openedDuration = finalDuration
                    openedSeekable = decoderInfo.isSeekable
                }
                pcmHub?.updateStreamInfo(duration: openedDuration, isSeekable: openedSeekable)
                if !didOpenOnce {
                    didOpenOnce = true
                    await onEvent(
                        .opened(
                            duration: openedDuration,
                            isSeekable: openedSeekable,
                            fastSeekUsed: usedFastSeek,
                            source: source,
                            byteSource: byteSource
                        ),
                        generation
                    )
                }
                await emitMetadata(from: byteSource, generation: generation)

                let chunkFrames = 4_096
                var leftBuffer = [Float](repeating: 0, count: chunkFrames)
                var rightBuffer = [Float](repeating: 0, count: chunkFrames)

                while !Task.isCancelled {
                    var framesRead = try leftBuffer.withUnsafeMutableBufferPointer { left in
                        try rightBuffer.withUnsafeMutableBufferPointer { right in
                            try decoder.readPlanar(
                                maxFrames: chunkFrames,
                                left: left.baseAddress!,
                                right: right.baseAddress!
                            )
                        }
                    }
                    if Task.isCancelled { return }
                    await emitMetadata(from: byteSource, generation: generation)
                    if framesRead == 0 {
                        if analysisAhead, let spoolCoordinator {
                            pcmHub?.finish()
                            didTerminate = true
                            await finishAnalysisAhead(
                                coordinator: spoolCoordinator,
                                ring: ring,
                                totalFrames: framesWritten,
                                didBecomeReady: &didBecomeReady,
                                generation: generation
                            )
                            return
                        }
                        ring.markSourceEnded()
                        pcmHub?.finish()
                        didTerminate = true
                        if !didBecomeReady {
                            didBecomeReady = true
                            await onEvent(.startupReady, generation)
                        }
                        await onEvent(.finished(totalFrames: framesWritten), generation)
                        return
                    }

                    var offset = 0
                    if framesToDiscard > 0 {
                        if Int64(framesRead) <= framesToDiscard {
                            framesToDiscard -= Int64(framesRead)
                            continue
                        }
                        offset = Int(framesToDiscard)
                        framesToDiscard = 0
                    }
                    if let maxOutputFrames {
                        let remainingAllowed = maxOutputFrames - framesWritten
                        if remainingAllowed <= 0 {
                            if analysisAhead, let spoolCoordinator {
                                pcmHub?.finish()
                                didTerminate = true
                                await finishAnalysisAhead(
                                    coordinator: spoolCoordinator,
                                    ring: ring,
                                    totalFrames: framesWritten,
                                    didBecomeReady: &didBecomeReady,
                                    generation: generation
                                )
                                return
                            }
                            ring.markSourceEnded()
                            pcmHub?.finish()
                            didTerminate = true
                            if !didBecomeReady {
                                didBecomeReady = true
                                await onEvent(.startupReady, generation)
                            }
                            await onEvent(.finished(totalFrames: framesWritten), generation)
                            return
                        }
                        let available = Int64(framesRead - offset)
                        if available > remainingAllowed {
                            framesRead = offset + Int(remainingAllowed)
                        }
                    }
                    if offset >= framesRead {
                        continue
                    }
                    if recoveringAfterRetry {
                        recoveringAfterRetry = false
                        retryAttempt = 0
                        await onEvent(.resumed, generation)
                    }

                    while offset < framesRead {
                        if Task.isCancelled { return }
                        if !analysisAhead,
                           !analysisAheadUnavailable,
                           let pcmHub,
                           pcmHub.requestsFullEntryAnalysis {
                            if let spoolCoordinator {
                                do {
                                    try spoolCoordinator.prepare()
                                    analysisAhead = true
                                } catch {
                                    analysisAheadUnavailable = true
                                    pcmHub.fail(DabPCMReaderError(
                                        code: .decode,
                                        message: "Could not create analysis PCM spool"
                                    ))
                                }
                            } else {
                                analysisAheadUnavailable = true
                                pcmHub.fail(DabPCMReaderError(
                                    code: .decode,
                                    message: "Playback spool is unavailable"
                                ))
                            }
                        }
                        if analysisAhead, let spoolCoordinator {
                            let count = framesRead - offset
                            let chunkStartFrame = effectiveStartFrame + framesWritten
                            let entryDuration = openedDuration > 0 ? openedDuration : nil
                            if let pcmHub {
                                leftBuffer.withUnsafeBufferPointer { left in
                                    rightBuffer.withUnsafeBufferPointer { right in
                                        pcmHub.publish(
                                            left: left.baseAddress! + offset,
                                            right: right.baseAddress! + offset,
                                            frameCount: count,
                                            startFrame: chunkStartFrame,
                                            entryDuration: entryDuration
                                        )
                                    }
                                }
                            }
                            try leftBuffer.withUnsafeBufferPointer { left in
                                try rightBuffer.withUnsafeBufferPointer { right in
                                    try spoolCoordinator.appendAndPump(
                                        left: left.baseAddress! + offset,
                                        right: right.baseAddress! + offset,
                                        frameCount: count
                                    )
                                }
                            }
                            framesWritten += Int64(count)
                            offset = framesRead
                            if !didBecomeReady, Int(ring.framesWritten) >= startupFrames {
                                didBecomeReady = true
                                await onEvent(.startupReady, generation)
                            }
                            break
                        }
                        let written = leftBuffer.withUnsafeBufferPointer { left in
                            rightBuffer.withUnsafeBufferPointer { right in
                                ring.write(
                                    left: left.baseAddress! + offset,
                                    right: right.baseAddress! + offset,
                                    frameCount: framesRead - offset
                                )
                            }
                        }
                        if written == 0 {
                            do {
                                try await Task.sleep(nanoseconds: 5_000_000)
                            } catch {
                                return
                            }
                        } else {
                            if let pcmHub {
                                let chunkStartFrame = effectiveStartFrame + framesWritten
                                let entryDuration = openedDuration > 0 ? openedDuration : nil
                                leftBuffer.withUnsafeBufferPointer { left in
                                    rightBuffer.withUnsafeBufferPointer { right in
                                        pcmHub.publish(
                                            left: left.baseAddress! + offset,
                                            right: right.baseAddress! + offset,
                                            frameCount: written,
                                            startFrame: chunkStartFrame,
                                            entryDuration: entryDuration
                                        )
                                    }
                                }
                            }
                            offset += written
                            framesWritten += Int64(written)
                            if !didBecomeReady, Int(ring.framesWritten) >= startupFrames {
                                didBecomeReady = true
                                await onEvent(.startupReady, generation)
                            }
                        }
                    }
                    if let maxOutputFrames, framesWritten >= maxOutputFrames {
                        if analysisAhead, let spoolCoordinator {
                            pcmHub?.finish()
                            didTerminate = true
                            await finishAnalysisAhead(
                                coordinator: spoolCoordinator,
                                ring: ring,
                                totalFrames: framesWritten,
                                didBecomeReady: &didBecomeReady,
                                generation: generation
                            )
                            return
                        }
                        ring.markSourceEnded()
                        pcmHub?.finish()
                        didTerminate = true
                        if !didBecomeReady {
                            didBecomeReady = true
                            await onEvent(.startupReady, generation)
                        }
                        await onEvent(.finished(totalFrames: framesWritten), generation)
                        return
                    }
                }
                return
            } catch {
                if Task.isCancelled || error is CancellationError {
                    return
                }
                if usedCachedSource || usedCachedByteSource {
                    // A cached seek source or its byte cache can expire; fall
                    // through to fresh resolution before counting a retry.
                    continue
                }
                let failure = mapFailure(error)
                if failure.retryable, retryAttempt < configuration.retryPolicy.maxRetries {
                    retryAttempt += 1
                    recoveringAfterRetry = true
                    await onEvent(
                        .retrying(
                            attempt: retryAttempt,
                            error: failure.playerError,
                            hasStarted: didBecomeReady
                        ),
                        generation
                    )
                    let delay = retryDelay(attempt: retryAttempt)
                    if delay > 0 {
                        do {
                            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        } catch {
                            return
                        }
                    }
                    continue
                }
                pcmHub?.fail(failure.playerError)
                didTerminate = true
                await onEvent(.failed(failure.playerError), generation)
                return
            }
        }
    }

    private func finishAnalysisAhead(
        coordinator: PCMPlaybackSpoolCoordinator,
        ring: PCMRingBuffer,
        totalFrames: Int64,
        didBecomeReady: inout Bool,
        generation: UInt64
    ) async {
        var pumpFailed = false
        let responsiveUntil = DispatchTime.now().uptimeNanoseconds + 50_000_000
        while !Task.isCancelled && coordinator.unwrittenFrames > 0 {
            do {
                try coordinator.pump()
            } catch {
                pumpFailed = true
                break
            }
            if !didBecomeReady, Int(ring.framesWritten) >= startupFrames {
                didBecomeReady = true
                await onEvent(.startupReady, generation)
            }
            if coordinator.unwrittenFrames > 0 {
                if DispatchTime.now().uptimeNanoseconds < responsiveUntil {
                    await Task.yield()
                } else {
                    do {
                        try await Task.sleep(nanoseconds: 5_000_000)
                    } catch {
                        return
                    }
                }
            }
        }
        if Task.isCancelled {
            return
        }
        if pumpFailed {
            await onEvent(
                .failed(PlayerError(
                    code: .decode,
                    message: "Could not read analysis PCM spool",
                    underlyingDescription: "PCM spool I/O failed"
                )),
                generation
            )
            return
        }
        ring.markSourceEnded()
        if !didBecomeReady {
            didBecomeReady = true
            await onEvent(.startupReady, generation)
        }
        await onEvent(.finished(totalFrames: totalFrames), generation)
    }

    private struct WindowedSeekPlan {
        let anchorByteOffset: Int64
        let discardFrames: Int64
        let duration: TimeInterval
        let totalTrimmedFrames: Int64
        let headerPrefix: Data
        let fileTypeHint: AudioFileTypeID
        let windowReadCap: Int
    }

    private func makeWindowedSeekPlan(
        source: any ByteSource,
        targetOutputFrame: Int64
    ) throws -> WindowedSeekPlan? {
        if let plan = try FLACSeekPlanner.makePlan(
            source: source,
            targetOutputFrame: targetOutputFrame,
            outputSampleRate: sampleRate
        ) {
            // AudioToolbox's FLAC callback parser requires complete reads up to
            // its current request size; a capped short read can make it report
            // zero frames. Its read-ahead stays bounded by the decode path.
            return WindowedSeekPlan(
                anchorByteOffset: plan.anchorByteOffset,
                discardFrames: plan.discardFrames,
                duration: plan.duration,
                totalTrimmedFrames: plan.totalTrimmedFrames,
                headerPrefix: plan.headerPrefix,
                fileTypeHint: kAudioFileFLACType,
                windowReadCap: Int.max
            )
        }
        if let plan = try MP3SeekPlanner.makePlan(
            source: source,
            targetOutputFrame: targetOutputFrame,
            outputSampleRate: sampleRate
        ) {
            return WindowedSeekPlan(
                anchorByteOffset: plan.anchorByteOffset,
                discardFrames: plan.discardFrames,
                duration: plan.duration,
                totalTrimmedFrames: plan.totalTrimmedFrames,
                headerPrefix: plan.headerPrefix,
                fileTypeHint: kAudioFileMP3Type,
                windowReadCap: 8_192
            )
        }
        return nil
    }

    private func resolveSource(reason: ResolveReason) async throws -> AudioSource {
        if let resolver = entry.resolver {
            do {
                return try await resolver(reason)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let localizedDescription: String? = {
                    if let localizedError = error as? LocalizedError,
                       let description = localizedError.errorDescription {
                        return description
                    }
                    let description = error.localizedDescription
                    return description.isEmpty ? nil : description
                }()
                throw PlaybackFailure(
                    playerError: PlayerError(
                        code: .resolverFailed,
                        message: "AudioEntry resolver failed",
                        underlyingDescription: String(describing: error),
                        underlyingLocalizedDescription: localizedDescription
                    ),
                    retryable: true
                )
            }
        }
        if let source = entry.source {
            return source
        }
        throw PlaybackFailure(
            playerError: PlayerError(
                code: .invalidSource,
                message: "AudioEntry has neither source nor resolver"
            ),
            retryable: false
        )
    }

    private func makeByteSource(
        _ source: AudioSource,
        preferSequential: Bool
    ) throws -> any ByteSource {
        if let byteSourceFactory {
            do {
                return try byteSourceFactory(source, preferSequential)
            } catch let failure as PlaybackFailure {
                throw failure
            } catch let error as ByteSourceError {
                throw mapByteSourceError(error)
            } catch {
                throw error
            }
        }
        do {
            switch source {
            case .remote(let url, let headers):
                guard let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https"
                else {
                    throw PlaybackFailure(
                        playerError: PlayerError(
                            code: .invalidSource,
                            message: "Remote source requires an http or https URL",
                            underlyingDescription: url.absoluteString
                        ),
                        retryable: false
                    )
                }
                return try HTTPRemoteByteSourceFactory.make(
                    url: url,
                    headers: headers,
                    preferSequential: preferSequential
                )
            case .file(let url):
                return try FileByteSource(url: url)
            }
        } catch let failure as PlaybackFailure {
            throw failure
        } catch let error as ByteSourceError {
            throw mapByteSourceError(error)
        }
    }

    private func mapFailure(_ error: Error) -> PlaybackFailure {
        if let failure = error as? PlaybackFailure {
            return failure
        }
        if error is MP3SeekPlannerError || error is FLACSeekPlannerError {
            return PlaybackFailure(
                playerError: PlayerError(
                    code: .network,
                    message: "Network audio request failed while planning seek",
                    underlyingDescription: String(describing: error)
                ),
                retryable: true
            )
        }
        if let sourceError = error as? ByteSourceError {
            return mapByteSourceError(sourceError)
        }
        if let decoderError = error as? PCMDecoderError {
            switch decoderError {
            case .openFailed:
                return PlaybackFailure(
                    playerError: PlayerError(
                        code: .unsupportedFormat,
                        message: "Could not open audio container",
                        underlyingDescription: String(describing: decoderError)
                    ),
                    retryable: true
                )
            case .configureFailed, .propertyFailed:
                return PlaybackFailure(
                    playerError: PlayerError(
                        code: .decode,
                        message: "Could not configure audio decoding",
                        underlyingDescription: String(describing: decoderError)
                    ),
                    retryable: false
                )
            case .sourceReadFailed:
                return PlaybackFailure(
                    playerError: PlayerError(
                        code: .network,
                        message: "Audio byte source failed while decoding",
                        underlyingDescription: String(describing: decoderError)
                    ),
                    retryable: true
                )
            case .seekFailed:
                return PlaybackFailure(
                    playerError: PlayerError(
                        code: .seekUnavailable,
                        message: "Seeking is not available for this stream",
                        underlyingDescription: String(describing: decoderError)
                    ),
                    retryable: false
                )
            default:
                return PlaybackFailure(
                    playerError: PlayerError(
                        code: .decode,
                        message: "Audio decoding failed",
                        underlyingDescription: String(describing: decoderError)
                    ),
                    retryable: true
                )
            }
        }
        return PlaybackFailure(
            playerError: PlayerError(
                code: .decode,
                message: "Audio playback failed",
                underlyingDescription: String(describing: error)
            ),
            retryable: false
        )
    }

    private func mapByteSourceError(_ error: ByteSourceError) -> PlaybackFailure {
        switch error {
        case .fileOpenFailed, .fileReadFailed, .invalidURL:
            return PlaybackFailure(
                playerError: PlayerError(
                    code: .invalidSource,
                    message: "Audio source is not readable",
                    underlyingDescription: String(describing: error)
                ),
                retryable: false
            )
        default:
            return PlaybackFailure(
                playerError: PlayerError(
                    code: .network,
                    message: "Network audio request failed",
                    underlyingDescription: String(describing: error)
                ),
                retryable: true
            )
        }
    }

    private func retryDelay(attempt: Int) -> TimeInterval {
        let policy = configuration.retryPolicy
        let exponent = max(0, attempt - 1)
        let raw = policy.initialDelay * pow(2.0, Double(exponent))
        return min(policy.maxDelay, max(0, raw))
    }

    private func emitMetadata(from source: any ByteSource, generation: UInt64) async {
        for fields in source.drainMetadataEvents() {
            await onEvent(.metadata(fields), generation)
        }
    }
}
