import Foundation

/// Main-actor playback facade. All transport methods issue synchronous
/// requests; asynchronous loading, decoding, and audio rendering report
/// through `state`, properties, and ordered delegate events on the main actor.
@MainActor
public final class DabPlayer {
    private let configuration: DabPlayerConfiguration
    /// Internal for manual-rendering tests; not part of the public API.
    let engine: PlaybackEngine?
    let sampleRate: Double

    /// Event delegate; methods are called on the main actor in event order.
    public weak var delegate: (any DabPlayerDelegate)?

    /// Current public playback state.
    public private(set) var state: PlayerState = .idle
    /// Entry that became audible, or nil before startup or after stop/end.
    public private(set) var currentEntry: AudioEntry?
    /// Current playback position in seconds.
    public private(set) var currentTime: TimeInterval = 0
    /// Active entry duration in seconds; updated when the container is opened.
    public private(set) var duration: TimeInterval = 0
    /// Absolute buffered-audio position on the `currentTime` timeline, or nil.
    public private(set) var bufferedTime: TimeInterval?
    /// Whether the active entry supports seeking.
    public private(set) var isSeekable: Bool = false

    private var volumeStorage: Float = 1.0
    private var rateStorage: Float = 1.0

    /// Player-level gain in `0...1`. Values outside the range are clamped.
    public var volume: Float {
        get { volumeStorage }
        set {
            volumeStorage = min(max(newValue.isFinite ? newValue : 1.0, 0), 1)
            engine?.setVolume(volumeStorage)
        }
    }

    /// Playback rate, `1.0` at normal speed. Phase 1 clamps to `0.25...4.0`.
    public var rate: Float {
        get { rateStorage }
        set {
            let value = newValue.isFinite ? newValue : 1.0
            rateStorage = min(max(value, 0.25), 4.0)
            engine?.setRate(rateStorage)
        }
    }

    /// Linear queue repeat behavior.
    public var loopMode: LoopMode = .off

    private var generation: UInt64 = 0
    private var producerTask: Task<Void, Never>?
    private var activeEntry: AudioEntry?
    private var activeRing: PCMRingBuffer?
    private var activeBaseTime: TimeInterval = 0
    private var activeStartFrame: Int64 = 0
    private var didStartEngineForGeneration = false
    private var didEmitEntryChangeForGeneration = false
    private var pendingPausedForGeneration = false
    private var seekSettlePendingForGeneration = false
    private var producerFinished = false
    private var totalDecodedFrames: Int64 = 0
    private var completionHandled = false

    private var queueEntries: [AudioEntry] = []
    private var queueIndex: Int = 0
    private var progressTask: Task<Void, Never>?

    /// Create a player with `configuration`. Must be called on the main actor.
    public convenience init(configuration: DabPlayerConfiguration = .init()) {
        self.init(configuration: configuration, mode: .realtime)
    }

    internal init(configuration: DabPlayerConfiguration = .init(), mode: PlaybackEngineMode) {
        self.configuration = configuration
        let engine = try? PlaybackEngine(
            sampleRate: configuration.outputSampleRate,
            mode: mode
        )
        self.engine = engine
        self.sampleRate = engine?.sampleRate ?? configuration.outputSampleRate ?? 44_100
    }

    deinit {
        producerTask?.cancel()
        progressTask?.cancel()
        engine?.stop()
    }

    // MARK: - Transport

    /// Replace the queue with `entry` and start it.
    public func play(_ entry: AudioEntry) {
        queueEntries = [entry]
        queueIndex = 0
        startEntry(
            entry,
            startFrame: 0,
            baseTime: 0,
            paused: false,
            isSeek: false
        )
    }

    /// Replace the queue and start the entry at `startingAt`.
    public func setQueue(_ entries: [AudioEntry], startingAt index: Int) {
        guard !entries.isEmpty, entries.indices.contains(index) else { return }
        queueEntries = entries
        queueIndex = index
        startEntry(
            entries[index],
            startFrame: 0,
            baseTime: 0,
            paused: false,
            isSeek: false
        )
    }

    /// Append entries after the current queue without interrupting playback.
    public func appendToQueue(_ entries: [AudioEntry]) {
        queueEntries.append(contentsOf: entries)
    }

    /// Replace entries after the current queue index without interrupting
    /// playback. When no queue exists yet, installs `entries` as the queue.
    public func replaceUpcoming(_ entries: [AudioEntry]) {
        guard !queueEntries.isEmpty else {
            queueEntries = entries
            return
        }
        let insertionIndex = min(queueIndex + 1, queueEntries.count)
        queueEntries.replaceSubrange(insertionIndex..<queueEntries.count, with: entries)
    }

    /// Pause the active entry. No-op unless playing or buffering.
    public func pause() {
        switch state {
        case .playing(let entryID), .buffering(let entryID):
            guard didStartEngineForGeneration else { return }
            engine?.pause()
            updatePlaybackPosition()
            emitProgress()
            setState(.paused(entryID: entryID))
        default:
            return
        }
    }

    /// Resume a paused entry.
    public func resume() {
        guard case .paused(let entryID) = state else { return }
        guard let engine else {
            handleFailure(PlayerError(code: .audioOutput, message: "Audio engine is unavailable"))
            return
        }
        do {
            try engine.resume()
        } catch {
            handleFailure(PlayerError(
                code: .audioOutput,
                message: "Could not resume audio output",
                underlyingDescription: String(describing: error)
            ))
            return
        }
        state = .playing(entryID: entryID)
        emit(.stateChanged(state))
        ensureProgressTimer()
    }

    /// Stop playback. When `clearQueue` is true the queue is also cleared.
    public func stop(clearQueue: Bool = true) {
        let shouldEmitFinalProgress: Bool
        switch state {
        case .playing, .paused, .buffering, .loading:
            shouldEmitFinalProgress = activeEntry != nil
        case .idle, .stopped, .failed:
            shouldEmitFinalProgress = false
        }
        if shouldEmitFinalProgress {
            updatePlaybackPosition()
            emitProgress()
        }

        generation &+= 1
        producerTask?.cancel()
        producerTask = nil
        engine?.stop()
        activeRing = nil
        activeEntry = nil
        producerFinished = false
        completionHandled = false
        totalDecodedFrames = 0
        didStartEngineForGeneration = false
        pendingPausedForGeneration = false
        seekSettlePendingForGeneration = false
        cancelProgressTimer()

        let hadCurrent = currentEntry != nil
        currentEntry = nil
        currentTime = 0
        duration = 0
        bufferedTime = nil
        isSeekable = false
        if clearQueue {
            queueEntries.removeAll()
            queueIndex = 0
        }
        if state != .stopped || hadCurrent {
            state = .stopped
            emit(.stateChanged(.stopped))
        }
        if hadCurrent {
            emit(.currentEntryChanged(entryID: nil))
        }
    }

    /// Seek to `time` in seconds. Clamped to `0...duration` and ignored when
    /// the active entry is not seekable or no entry is active.
    public func seek(to time: TimeInterval) {
        guard let entry = activeEntry else { return }
        switch state {
        case .playing, .paused, .buffering:
            break
        default:
            return
        }
        guard isSeekable, duration > 0, time.isFinite else { return }
        let clamped = min(max(time, 0), duration)
        let wasPaused: Bool
        if case .paused = state {
            wasPaused = true
        } else {
            wasPaused = false
        }
        let targetFrame = Int64((clamped * sampleRate).rounded())
        startEntry(
            entry,
            startFrame: targetFrame,
            baseTime: clamped,
            paused: wasPaused,
            isSeek: true
        )
    }

    /// Skip to the next queue entry, wrapping for `loopMode == .all`; ends the
    /// queue when no next entry is available.
    public func skipToNext() {
        guard activeEntry != nil || !queueEntries.isEmpty else { return }
        if queueIndex + 1 < queueEntries.count {
            queueIndex += 1
            startEntry(
                queueEntries[queueIndex],
                startFrame: 0,
                baseTime: 0,
                paused: false,
                isSeek: false
            )
            return
        }
        if loopMode == .all, !queueEntries.isEmpty {
            queueIndex = 0
            startEntry(
                queueEntries[0],
                startFrame: 0,
                baseTime: 0,
                paused: false,
                isSeek: false
            )
            return
        }
        finishQueuePlayback(emitFinalProgress: true)
    }

    /// Skip to the previous queue entry, or restart the current entry at the
    /// queue start.
    public func skipToPrevious() {
        guard activeEntry != nil || !queueEntries.isEmpty else { return }
        if queueIndex > 0 {
            queueIndex -= 1
            startEntry(
                queueEntries[queueIndex],
                startFrame: 0,
                baseTime: 0,
                paused: false,
                isSeek: false
            )
            return
        }
        guard let entry = activeEntry ?? queueEntries.first else { return }
        queueIndex = 0
        startEntry(
            entry,
            startFrame: 0,
            baseTime: 0,
            paused: false,
            isSeek: false
        )
    }

    // MARK: - Start / seek

    private func startEntry(
        _ entry: AudioEntry,
        startFrame: Int64,
        baseTime: TimeInterval,
        paused: Bool,
        isSeek: Bool
    ) {
        generation &+= 1
        let currentGeneration = generation
        producerTask?.cancel()
        producerTask = nil
        completionHandled = false
        producerFinished = false
        totalDecodedFrames = 0
        didStartEngineForGeneration = false
        didEmitEntryChangeForGeneration = isSeek
        pendingPausedForGeneration = paused
        seekSettlePendingForGeneration = isSeek
        activeEntry = entry
        activeBaseTime = baseTime
        activeStartFrame = startFrame
        activeRing = nil
        bufferedTime = nil

        if !isSeek {
            currentTime = baseTime
            duration = 0
            isSeekable = false
        } else {
            currentTime = baseTime
        }

        guard let engine else {
            handleFailure(PlayerError(code: .audioOutput, message: "Audio engine is unavailable"))
            return
        }
        guard entry.source != nil || entry.resolver != nil else {
            handleFailure(PlayerError(
                code: .invalidSource,
                message: "AudioEntry has neither source nor resolver"
            ))
            return
        }

        engine.stop()
        let newState: PlayerState = isSeek
            ? .buffering(entryID: entry.id)
            : .loading(entryID: entry.id)
        setState(newState)
        ensureProgressTimer()

        let capacity = makeRingCapacity()
        guard let ring = PCMRingBuffer(capacityFrames: capacity) else {
            handleFailure(PlayerError(code: .audioOutput, message: "Could not allocate PCM buffer"))
            return
        }
        do {
            try engine.activate(ring: ring)
        } catch {
            handleFailure(PlayerError(
                code: .audioOutput,
                message: "Could not configure audio output",
                underlyingDescription: String(describing: error)
            ))
            return
        }
        activeRing = ring

        let startupThreshold = min(startupFrameThreshold, capacity)
        let producer = PlaybackProducer(
            entry: entry,
            configuration: configuration,
            sampleRate: sampleRate,
            ring: ring,
            startupFrames: startupThreshold,
            startFrame: startFrame,
            generation: currentGeneration
        ) { [weak self] event, eventGeneration in
            await self?.handle(event: event, generation: eventGeneration)
        }
        producerTask = Task.detached(priority: .userInitiated) {
            await producer.run()
        }
    }

    private var startupFrameThreshold: Int {
        max(1, Int((configuration.startupBufferDuration * sampleRate).rounded(.up)))
    }

    private func makeRingCapacity() -> Int {
        let target = max(1, Int((configuration.targetBufferDuration * sampleRate).rounded(.up)))
        var capacity = 1
        let minimum = max(1_024, target)
        while capacity < minimum {
            capacity <<= 1
        }
        return capacity
    }

    // MARK: - Producer events

    private func handle(event: PipelineEvent, generation eventGeneration: UInt64) {
        guard eventGeneration == generation else { return }
        switch event {
        case .opened(let openedDuration, let seekable):
            duration = max(0, openedDuration)
            isSeekable = seekable
        case .startupReady:
            handleStartupReady(eventGeneration: eventGeneration)
        case .retrying(_, _, _):
            switch state {
            case .playing(let entryID):
                setState(.buffering(entryID: entryID))
            case .buffering, .paused, .loading:
                break
            default:
                break
            }
        case .resumed:
            if case .buffering(let entryID) = state,
               didStartEngineForGeneration,
               !pendingPausedForGeneration {
                setState(.playing(entryID: entryID))
            }
        case .failed(let error):
            handleFailure(error)
        case .finished(let frames):
            producerFinished = true
            totalDecodedFrames = max(0, frames)
            if let ring = activeRing,
               Int64(ring.framesRead) >= totalDecodedFrames {
                progressTick()
            }
        }
    }

    private func handleStartupReady(eventGeneration: UInt64) {
        guard eventGeneration == generation, !didStartEngineForGeneration else { return }
        didStartEngineForGeneration = true
        guard let entryID = activeEntry?.id else { return }

        if pendingPausedForGeneration {
            state = .paused(entryID: entryID)
            emit(.stateChanged(state))
            if seekSettlePendingForGeneration {
                seekSettlePendingForGeneration = false
                updatePlaybackPosition()
                emitProgress()
            }
            return
        }

        guard let engine else {
            handleFailure(PlayerError(code: .audioOutput, message: "Audio engine is unavailable"))
            return
        }
        do {
            try engine.start()
        } catch {
            handleFailure(PlayerError(
                code: .audioOutput,
                message: "Could not start audio output",
                underlyingDescription: String(describing: error)
            ))
            return
        }

        state = .playing(entryID: entryID)
        if !didEmitEntryChangeForGeneration {
            didEmitEntryChangeForGeneration = true
            currentEntry = activeEntry
            emit(.currentEntryChanged(entryID: entryID))
        }
        emit(.stateChanged(.playing(entryID: entryID)))
        if seekSettlePendingForGeneration {
            seekSettlePendingForGeneration = false
            updatePlaybackPosition()
            emitProgress()
        }
    }

    private func handleFailure(_ error: PlayerError) {
        producerTask?.cancel()
        producerTask = nil
        engine?.stop()
        activeRing = nil
        producerFinished = false
        didStartEngineForGeneration = false
        cancelProgressTimer()
        let failedEntryID = activeEntry?.id
        let hadCurrent = currentEntry != nil
        if hadCurrent, currentEntry?.id != failedEntryID {
            currentEntry = nil
            emit(.currentEntryChanged(entryID: nil))
        }
        state = .failed(entryID: failedEntryID, error: error)
        emit(.stateChanged(state))
    }

    private func finishCurrentEntry() {
        guard !completionHandled else { return }
        completionHandled = true
        updatePlaybackPosition()
        emitProgress()

        if loopMode == .one, let entry = activeEntry {
            startEntry(entry, startFrame: 0, baseTime: 0, paused: false, isSeek: false)
            return
        }
        if queueIndex + 1 < queueEntries.count {
            queueIndex += 1
            startEntry(
                queueEntries[queueIndex],
                startFrame: 0,
                baseTime: 0,
                paused: false,
                isSeek: false
            )
            return
        }
        if loopMode == .all, !queueEntries.isEmpty {
            queueIndex = 0
            startEntry(
                queueEntries[0],
                startFrame: 0,
                baseTime: 0,
                paused: false,
                isSeek: false
            )
            return
        }
        finishQueuePlayback()
    }

    private func finishQueuePlayback(emitFinalProgress: Bool = false) {
        if emitFinalProgress, activeEntry != nil {
            updatePlaybackPosition()
            emitProgress()
        }
        generation &+= 1
        producerTask?.cancel()
        producerTask = nil
        engine?.stop()
        activeRing = nil
        activeEntry = nil
        producerFinished = false
        completionHandled = false
        totalDecodedFrames = 0
        didStartEngineForGeneration = false
        pendingPausedForGeneration = false
        seekSettlePendingForGeneration = false
        cancelProgressTimer()
        let hadCurrent = currentEntry != nil
        currentEntry = nil
        currentTime = 0
        duration = 0
        bufferedTime = nil
        isSeekable = false
        emit(.queueEnded)
        state = .stopped
        emit(.stateChanged(.stopped))
        if hadCurrent {
            emit(.currentEntryChanged(entryID: nil))
        }
    }

    // MARK: - Progress

    private func ensureProgressTimer() {
        guard progressTask == nil else { return }
        progressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 125_000_000)
                } catch {
                    break
                }
                guard let self, !Task.isCancelled else { break }
                self.progressTick()
            }
        }
    }

    private func cancelProgressTimer() {
        progressTask?.cancel()
        progressTask = nil
    }

    private func progressTick() {
        guard let ring = activeRing, activeEntry != nil else { return }
        updatePlaybackPosition(ring: ring)

        if didStartEngineForGeneration {
            switch state {
            case .playing(let entryID):
                if ring.lastRenderUnderrun {
                    setState(.buffering(entryID: entryID))
                }
            case .buffering(let entryID):
                if !ring.lastRenderUnderrun, !pendingPausedForGeneration {
                    setState(.playing(entryID: entryID))
                }
            default:
                break
            }
        }

        if case .playing = state {
            emitProgress()
        }

        if producerFinished,
           Int64(ring.framesRead) >= totalDecodedFrames,
           !completionHandled {
            switch state {
            case .playing, .buffering, .paused:
                finishCurrentEntry()
            default:
                break
            }
        }
    }

    private func updatePlaybackPosition() {
        updatePlaybackPosition(ring: activeRing)
    }

    private func updatePlaybackPosition(ring: PCMRingBuffer?) {
        let framesRead = Double(ring?.framesRead ?? 0)
        let framesWritten = Double(ring?.framesWritten ?? 0)
        var position = activeBaseTime + framesRead / sampleRate
        if duration > 0 {
            position = min(position, duration)
        }
        currentTime = max(0, position)

        if duration > 0 {
            let buffered = activeBaseTime + framesWritten / sampleRate
            bufferedTime = min(duration, max(activeBaseTime, buffered))
        } else {
            bufferedTime = nil
        }
    }

    private func emitProgress() {
        let progress = PlayerProgress(
            currentTime: currentTime,
            duration: duration,
            bufferedTime: bufferedTime
        )
        delegate?.dabPlayer(self, didEmit: .progress(progress))
    }

    private func setState(_ newState: PlayerState) {
        guard state != newState else { return }
        state = newState
        emit(.stateChanged(newState))
    }

    private func emit(_ event: PlayerEvent) {
        delegate?.dabPlayer(self, didEmit: event)
    }
}
