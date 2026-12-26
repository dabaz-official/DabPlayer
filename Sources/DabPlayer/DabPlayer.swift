import AVFoundation
import Foundation

private struct ManagedRingState {
    let token: UInt64
    let entry: AudioEntry
    let ring: PCMRingBuffer
    var producerTask: Task<Void, Never>?
    var isSeek: Bool
    var seekBaseTime: TimeInterval
    var seekStartFrame: Int64
    var pendingPaused: Bool
    var seekSettlePending: Bool
    var pendingInitialStartTime: TimeInterval?
    var resolvedSource: AudioSource?
    var resolvedByteSource: (any ByteSource)?
    var duration: TimeInterval = 0
    var isSeekable = false
    var startupReady = false
    var didStartEngine = false
    var didEmitEntryChange = false
    var producerFinished = false
    var totalDecodedFrames: Int64 = 0
    var plannedQueueIndex: Int?
    var pendingMetadata: [[String: String]] = []
    var pcmHub: PCMSourceHub?
}

/// Main-actor playback facade. All transport methods issue synchronous
/// requests; asynchronous loading, decoding, and audio rendering report
/// through `state`, properties, and ordered delegate events on the main actor.
@MainActor
public final class DabPlayer {
    private let configuration: DabPlayerConfiguration
    private let byteSourceFactory: PlaybackProducer.ByteSourceFactory?
    private let pcmHubStore = PCMHubStore()
    /// Internal for manual-rendering tests; not part of the public API.
    let engine: PlaybackEngine?
    let sampleRate: Double

    /// Event delegate; methods are called on the main actor in event order.
    public weak var delegate: (any DabPlayerDelegate)?

    /// Current public playback state.
    public private(set) var state: PlayerState = .idle
    /// Entry that became audible, or nil before startup or after stop/end.
    public private(set) var currentEntry: AudioEntry?
    /// Current playback position in seconds on the active entry's local
    /// rendered PCM timeline. Output-route presentation latency is not
    /// subtracted from this value.
    public private(set) var currentTime: TimeInterval = 0
    /// Active entry duration in seconds; updated when the container is opened.
    /// Zero means duration is unknown (for example a live sequential stream).
    public private(set) var duration: TimeInterval = 0
    /// Absolute buffered-audio position on the `currentTime` timeline, or nil
    /// when unknown or not applicable (for example sequential streams).
    public private(set) var bufferedTime: TimeInterval?
    /// Whether the active entry supports seeking. False before an entry opens
    /// and after stop/end.
    public private(set) var isSeekable: Bool = false

    /// Lightweight, allocation-free snapshot of the audio-clock-driven
    /// timeline. Safe to sample from a display link on the main actor; no
    /// high-frequency callback is installed. Returns nil only when the audio
    /// engine is unavailable.
    public func clock() -> PlayerClock? {
        guard let engine else { return nil }
        let snapshot = engine.currentClockSnapshot()
        return PlayerClock(
            renderedTime: snapshot.renderedTime,
            referenceHostTime: snapshot.referenceHostTime,
            duration: snapshot.duration,
            playbackRate: snapshot.playbackRate,
            outputLatency: snapshot.outputLatency,
            isAdvancing: snapshot.isAdvancing
        )
    }

    /// Rendered timeline position at any monotonic host time in seconds, or
    /// nil when the audio engine is unavailable.
    public func renderedTime(atHostTime hostTime: TimeInterval) -> TimeInterval? {
        clock()?.renderedTime(atHostTime: hostTime)
    }

    /// Audible timeline position at any monotonic host time in seconds,
    /// compensating for output-device latency, or nil when the audio engine is
    /// unavailable.
    public func audibleTime(atHostTime hostTime: TimeInterval) -> TimeInterval? {
        clock()?.audibleTime(atHostTime: hostTime)
    }

    /// Creates a decoded PCM reader for `entry` for host/analysis consumption
    /// off the render path.
    ///
    /// When `entry` matches the active or prefetched entry currently owned by
    /// this player, the reader attaches to that producer's decoded PCM hub and
    /// reuses its resolved source, decoder, retry, trim, and network work
    /// without opening another connection. Otherwise this falls back to an
    /// independent standalone decode (`DabPCMReader.open(...)`). Reading or
    /// cancelling the reader never alters playback state, progress, queue,
    /// rate, gain, trimming, seeking, or ring consumption.
    public func makePCMReader(
        for entry: AudioEntry,
        options: DabPCMReaderOptions = .init()
    ) -> DabPCMReader {
        if let hub = pcmHub(for: entry) {
            return DabPCMReader(channel: hub.attach(options: options), session: nil)
        }
        var readerConfiguration = configuration
        readerConfiguration.outputSampleRate = sampleRate
        return DabPCMReader.open(
            entry: entry,
            configuration: readerConfiguration,
            options: options
        )
    }

    /// Preflights whether `entry` is a finite source with a known positive
    /// duration without streaming its decoded audio. Reuses already-opened
    /// producer metadata when `entry` is active/prefetched; otherwise performs
    /// an independent `.prefetch` resolver/header/container inspection via
    /// `DabPCMReader.probe`.
    public func probePCMEntry(_ entry: AudioEntry) async throws -> DabPCMSourceInfo {
        if let hub = pcmHub(for: entry), let info = hub.sourceInfo {
            return info
        }
        return try await DabPCMReader.probe(
            entry: entry,
            configuration: configuration
        )
    }

    private func pcmHub(for entry: AudioEntry) -> PCMSourceHub? {
        if let token = currentToken,
           let state = managed[token],
           state.entry.id == entry.id,
           let hub = state.pcmHub {
            return hub
        }
        if let token = nextToken,
           let state = managed[token],
           state.entry.id == entry.id,
           let hub = state.pcmHub {
            return hub
        }
        for state in managed.values where state.entry.id == entry.id {
            if let hub = state.pcmHub {
                return hub
            }
        }
        return nil
    }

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

    /// Playback rate, `1.0` at normal speed. Clamped to `0.25...4.0`.
    public var rate: Float {
        get { rateStorage }
        set {
            let value = newValue.isFinite ? newValue : 1.0
            rateStorage = min(max(value, 0.25), 4.0)
            engine?.setRate(rateStorage)
        }
    }

    /// Linear queue repeat behavior.
    public var loopMode: LoopMode = .off {
        didSet {
            guard oldValue != loopMode, currentToken != nil else { return }
            reconcileAudibleEntrySwitch()
            startPreloadIfNeeded()
        }
    }

    /// Parametric equalizer bands applied to the mixed output. At most 16 bands
    /// are retained; an empty array disables EQ and restores the direct path.
    public var equalizerBands: [EqualizerBand] {
        get { equalizerBandsStorage }
        set {
            let clamped = Array(newValue.prefix(PlayerEffectLimits.maxEqualizerBands))
            equalizerBandsStorage = clamped
            engine?.setEqualizerBands(clamped)
        }
    }

    /// Overall equalizer gain in decibels, clamped to `-24...24`; non-finite
    /// input becomes `0`. It applies while ``equalizerBands`` is non-empty;
    /// an empty band list keeps the equalizer bypassed.
    public var equalizerPreampGain: Float {
        get { equalizerPreampGainStorage }
        set {
            let clamped = PlaybackEngine.clampEqualizerGain(newValue)
            equalizerPreampGainStorage = clamped
            engine?.setEqualizerPreampGain(clamped)
        }
    }

    /// Host-provided effect units installed after the built-in time-pitch and
    /// equalizer chain, in the order supplied. Units must be compatible with
    /// the player's stereo output format and must not be attached to another
    /// engine while installed here.
    public private(set) var customAudioUnits: [AVAudioUnit] = []

    /// Replace the custom effect-unit chain. Duplicate unit instances are
    /// collapsed to their first occurrence; passing an empty array detaches
    /// all custom units and restores the direct chain.
    public func setCustomAudioUnits(_ units: [AVAudioUnit]) {
        var seen = Set<ObjectIdentifier>()
        let unique = units.filter { seen.insert(ObjectIdentifier($0)).inserted }
        customAudioUnits = unique
        engine?.setCustomAudioUnits(unique)
    }

    /// Optional mixed-output PCM frame tap for hosts (for example a
    /// visualizer). The callback runs on the audio tap queue with pointers
    /// valid only for its duration; keep it fast and non-blocking.
    public var audioTap: AudioFrameTap? {
        didSet {
            engine?.setAudioTap(audioTap)
        }
    }

    /// Internal test observation: true when the current entry is fully
    /// decoded and a ready next ring is staged behind it in manual rendering.
    internal var hasReadyPreloadedNext: Bool {
        guard let engine,
              let currentTok = currentToken,
              let current = managed[currentTok],
              let nextTok = nextToken,
              let next = managed[nextTok]
        else {
            return false
        }
        return current.producerFinished
            && Int64(current.ring.framesRead) < current.totalDecodedFrames
            && next.startupReady
            && engine.routerCurrentHandle == current.ring.handle
    }

    /// Internal test observation: entry id of the staged preload, if any.
    internal var preloadedNextEntryID: String? {
        guard let token = nextToken else { return nil }
        return managed[token]?.entry.id
    }

    /// Internal test observation: whether the current entry's open used the
    /// byte-range MP3 seek planner.
    internal private(set) var lastCurrentOpenUsedFastSeek = false

    private var queueEntries: [AudioEntry] = []
    private var queueIndex: Int = 0

    private var equalizerBandsStorage: [EqualizerBand] = []
    private var equalizerPreampGainStorage: Float = 0
    private var progressTask: Task<Void, Never>?
    private var nextTokenGenerator: UInt64 = 0
    private var managed: [UInt64: ManagedRingState] = [:]
    private var currentToken: UInt64?
    private var nextToken: UInt64?
    private var nextPlannedIndex: Int?
    private var retiredRings: [PCMRingBuffer] = []
    private var completionHandled = false

    /// Create a player with `configuration`. Must be called on the main actor.
    /// On iOS, configure and activate the shared `AVAudioSession` before
    /// creating the player when relying on hardware-native output sampling.
    public convenience init(configuration: DabPlayerConfiguration = .init()) {
        self.init(configuration: configuration, mode: .realtime)
    }

    internal init(
        configuration: DabPlayerConfiguration = .init(),
        mode: PlaybackEngineMode,
        byteSourceFactory: PlaybackProducer.ByteSourceFactory? = nil
    ) {
        self.configuration = configuration
        self.byteSourceFactory = byteSourceFactory
        let engine = try? PlaybackEngine(
            sampleRate: configuration.outputSampleRate,
            mode: mode
        )
        self.engine = engine
        self.sampleRate = engine?.sampleRate ?? configuration.outputSampleRate ?? 44_100
        let hubStore = pcmHubStore
        engine?.onManualRender = {
            hubStore.pumpAll()
        }
        engine?.onOutputFailure = { [weak self] description in
            Task { @MainActor [weak self] in
                self?.handleOutputFailure(description)
            }
        }
    }

    deinit {
        for (_, state) in managed {
            state.pcmHub?.interrupt()
            state.producerTask?.cancel()
        }
        progressTask?.cancel()
        engine?.stop()
    }

    // MARK: - Transport

    /// Replace the queue with `entry` and start it. Any active entry and
    /// in-flight load/decode work are cancelled before the new entry loads.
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

    /// Replace the queue with `entry` and start at `time` seconds when the
    /// opened source is seekable. The requested position is clamped to the
    /// opened duration; non-finite or negative values start from zero. When
    /// the source is not seekable or its duration is unknown, playback starts
    /// from zero. The player opens the source first and restarts the entry at
    /// the resolved frame before audible startup, so the beginning is not
    /// played.
    public func play(_ entry: AudioEntry, from time: TimeInterval) {
        queueEntries = [entry]
        queueIndex = 0
        let requested = time.isFinite ? max(0, time) : 0
        startEntry(
            entry,
            startFrame: 0,
            baseTime: 0,
            paused: false,
            isSeek: false,
            pendingInitialStartTime: requested > 0 ? requested : nil
        )
    }

    /// Replace the queue and start the entry at `startingAt`. Empty arrays and
    /// out-of-range indices are ignored without changing state or emitting
    /// events.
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
        reconcileAudibleEntrySwitch()
        queueEntries.append(contentsOf: entries)
        if currentToken != nil {
            startPreloadIfNeeded()
        }
    }

    /// Replace entries after the current queue index without interrupting
    /// playback. When no queue exists yet, installs `entries` as the queue.
    public func replaceUpcoming(_ entries: [AudioEntry]) {
        reconcileAudibleEntrySwitch()
        guard !queueEntries.isEmpty else {
            queueEntries = entries
            return
        }
        let insertionIndex = min(queueIndex + 1, queueEntries.count)
        queueEntries.replaceSubrange(insertionIndex..<queueEntries.count, with: entries)
        if currentToken != nil {
            startPreloadIfNeeded()
        }
    }

    /// Pause the active entry. No-op unless playing or buffering.
    public func pause() {
        reconcileAudibleEntrySwitch()
        switch state {
        case .playing(let entryID), .buffering(let entryID):
            guard let engine,
                  let token = currentToken,
                  let managedState = managed[token],
                  managedState.didStartEngine
            else {
                return
            }
            engine.pause()
            updatePlaybackPosition()
            emitProgress()
            setState(.paused(entryID: entryID))
        default:
            return
        }
    }

    /// Resume a paused entry.
    public func resume() {
        reconcileAudibleEntrySwitch()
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
        if let token = currentToken {
            managed[token]?.pendingPaused = false
        }
        setState(.playing(entryID: entryID))
        ensureProgressTimer()
        startPreloadIfNeeded()
    }

    /// Stop playback. When `clearQueue` is true the queue is also cleared;
    /// otherwise queue entries and the current index are retained for a later
    /// transport command, while the active entry and timeline are reset.
    public func stop(clearQueue: Bool = true) {
        reconcileAudibleEntrySwitch()
        let shouldEmitFinalProgress: Bool
        switch state {
        case .playing, .paused, .buffering, .loading:
            shouldEmitFinalProgress = currentToken != nil
        case .idle, .stopped, .failed:
            shouldEmitFinalProgress = false
        }
        if shouldEmitFinalProgress {
            updatePlaybackPosition()
            emitProgress()
        }

        cancelManagedRingsAndEngine()
        cancelProgressTimer()
        completionHandled = false

        let hadCurrent = currentEntry != nil
        currentEntry = nil
        currentTime = 0
        duration = 0
        bufferedTime = nil
        isSeekable = false
        syncClock(renderedTime: 0, duration: 0, isAdvancing: false)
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
    /// the active entry is not seekable, no entry is active, or `time` is
    /// non-finite. The request is asynchronous; observe state/progress events
    /// for settle.
    public func seek(to time: TimeInterval) {
        reconcileAudibleEntrySwitch()
        guard let token = currentToken, let current = managed[token] else { return }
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
            current.entry,
            startFrame: targetFrame,
            baseTime: clamped,
            paused: wasPaused,
            isSeek: true,
            cachedSource: current.resolvedSource,
            cachedByteSource: current.resolvedByteSource
        )
    }

    /// Skip to the next queue entry, wrapping for `loopMode == .all`; ends the
    /// queue when no next entry is available.
    public func skipToNext() {
        reconcileAudibleEntrySwitch()
        guard currentToken != nil || !queueEntries.isEmpty else { return }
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
        reconcileAudibleEntrySwitch()
        guard currentToken != nil || !queueEntries.isEmpty else { return }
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
        let entry: AudioEntry
        if let token = currentToken, let current = managed[token] {
            entry = current.entry
        } else if let first = queueEntries.first {
            entry = first
        } else {
            return
        }
        queueIndex = 0
        startEntry(
            entry,
            startFrame: 0,
            baseTime: 0,
            paused: false,
            isSeek: false
        )
    }

    // MARK: - Session and preload management

    private func allocateToken() -> UInt64 {
        nextTokenGenerator &+= 1
        return nextTokenGenerator
    }

    private func ringCapacity() -> Int {
        let target = max(1, Int((configuration.targetBufferDuration * sampleRate).rounded(.up)))
        var capacity = 1
        let minimum = max(1_024, target)
        while capacity < minimum {
            capacity <<= 1
        }
        return capacity
    }

    private func startupThreshold(capacity: Int) -> Int {
        let desired = max(1, Int((configuration.startupBufferDuration * sampleRate).rounded(.up)))
        return min(capacity, desired)
    }

    private func plannedNextIndex() -> Int? {
        guard !queueEntries.isEmpty else { return nil }
        if loopMode == .one {
            return queueIndex
        }
        if queueIndex + 1 < queueEntries.count {
            return queueIndex + 1
        }
        if loopMode == .all {
            return 0
        }
        return nil
    }

    private func retireRing(_ ring: PCMRingBuffer) {
        retiredRings.append(ring)
        // A render callback that already loaded the old current pointer can
        // finish its current buffer; keeping the recent retirements alive
        // makes an atomic ring swap safe without stopping the engine.
        let retained = 8
        if retiredRings.count > retained {
            retiredRings.removeFirst(retiredRings.count - retained)
        }
    }

    private func retireManagedRingsKeepingEngine() {
        for (_, state) in managed {
            state.pcmHub?.interrupt()
            state.producerTask?.cancel()
            retireRing(state.ring)
        }
        managed.removeAll(keepingCapacity: true)
        currentToken = nil
        nextToken = nil
        nextPlannedIndex = nil
        completionHandled = false
        engine?.setNextRing(nil)
    }

    private func resetManagedSessionForNewEntry() {
        for (_, state) in managed {
            state.pcmHub?.interrupt()
            state.producerTask?.cancel()
            retireRing(state.ring)
        }
        managed.removeAll(keepingCapacity: true)
        currentToken = nil
        nextToken = nil
        nextPlannedIndex = nil
        completionHandled = false
        engine?.stop()
        engine?.setNextRing(nil)
    }

    private func cancelManagedRingsAndEngine() {
        for (_, state) in managed {
            state.pcmHub?.interrupt()
            state.producerTask?.cancel()
        }
        managed.removeAll(keepingCapacity: true)
        currentToken = nil
        nextToken = nil
        nextPlannedIndex = nil
        engine?.stop()
        engine?.clearRingsForStop()
        retiredRings.removeAll(keepingCapacity: true)
    }

    private func clearNextPreload() {
        if let token = nextToken {
            if let state = managed.removeValue(forKey: token) {
                state.pcmHub?.interrupt()
                state.producerTask?.cancel()
                retireRing(state.ring)
            }
        }
        nextToken = nil
        nextPlannedIndex = nil
        engine?.setNextRing(nil)
    }

    private func startPreloadIfNeeded() {
        guard let currentTok = currentToken,
              let current = managed[currentTok],
              current.startupReady,
              current.isSeekable
        else {
            if nextToken != nil {
                clearNextPreload()
            }
            return
        }
        guard let plannedIndex = plannedNextIndex(),
              queueEntries.indices.contains(plannedIndex)
        else {
            if nextToken != nil {
                clearNextPreload()
            }
            return
        }
        let plannedEntry = queueEntries[plannedIndex]
        if let nextTok = nextToken,
           let existing = managed[nextTok],
           existing.plannedQueueIndex == plannedIndex,
           existing.entry.id == plannedEntry.id {
            return
        }

        clearNextPreload()
        guard let ring = PCMRingBuffer(capacityFrames: ringCapacity()) else {
            return
        }
        ring.timelineBaseTime = 0
        ring.timelineDuration = 0
        let token = allocateToken()
        let capacity = ring.capacityFrames
        let threshold = startupThreshold(capacity: capacity)
        let hub = PCMSourceHub(sampleRate: sampleRate, historyFrames: ring.capacityFrames, playbackRing: ring)
        pcmHubStore.register(hub)
        var state = ManagedRingState(
            token: token,
            entry: plannedEntry,
            ring: ring,
            producerTask: nil,
            isSeek: false,
            seekBaseTime: 0,
            seekStartFrame: 0,
            pendingPaused: false,
            seekSettlePending: false,
            pendingInitialStartTime: nil,
            plannedQueueIndex: plannedIndex,
            pcmHub: hub
        )
        let producer = PlaybackProducer(
            entry: plannedEntry,
            configuration: configuration,
            sampleRate: sampleRate,
            ring: ring,
            startupFrames: threshold,
            startFrame: 0,
            generation: token,
            initialResolveReason: .prefetch,
            byteSourceFactory: byteSourceFactory,
            pcmHub: hub
        ) { [weak self] event, eventToken in
            await self?.handle(event: event, generation: eventToken)
        }
        state.producerTask = Task.detached(priority: .userInitiated) {
            await producer.run()
        }
        managed[token] = state
        nextToken = token
        nextPlannedIndex = plannedIndex
    }

    // MARK: - Start / seek

    private func startEntry(
        _ entry: AudioEntry,
        startFrame: Int64,
        baseTime: TimeInterval,
        paused: Bool,
        isSeek: Bool,
        pendingInitialStartTime: TimeInterval? = nil,
        cachedSource: AudioSource? = nil,
        cachedByteSource: (any ByteSource)? = nil
    ) {
        let timelineDuration = isSeek ? duration : 0
        let canRetargetRing = isSeek && (engine?.hasActiveSourceNode == true)
        if canRetargetRing {
            retireManagedRingsKeepingEngine()
        } else {
            resetManagedSessionForNewEntry()
        }

        if !isSeek {
            currentTime = baseTime
            duration = 0
            bufferedTime = nil
            isSeekable = false
        } else {
            currentTime = baseTime
            bufferedTime = nil
        }

        lastCurrentOpenUsedFastSeek = false
        guard let engine else {
            handleFailure(
                PlayerError(code: .audioOutput, message: "Audio engine is unavailable"),
                failedEntryID: entry.id
            )
            return
        }
        guard entry.source != nil || entry.resolver != nil else {
            handleFailure(
                PlayerError(
                    code: .invalidSource,
                    message: "AudioEntry has neither source nor resolver"
                ),
                failedEntryID: entry.id
            )
            return
        }
        guard let ring = PCMRingBuffer(capacityFrames: ringCapacity()) else {
            handleFailure(
                PlayerError(code: .audioOutput, message: "Could not allocate PCM buffer"),
                failedEntryID: entry.id
            )
            return
        }
        ring.timelineBaseTime = baseTime
        ring.timelineDuration = timelineDuration
        do {
            if canRetargetRing {
                engine.retargetCurrentRing(ring)
            } else {
                try engine.activate(ring: ring)
                // Activate replaced the source node and reset the router
                // current; old rings are no longer reachable from the render
                // callback because the engine was stopped.
                retiredRings.removeAll(keepingCapacity: true)
            }
        } catch {
            handleFailure(
                PlayerError(
                    code: .audioOutput,
                    message: "Could not configure audio output",
                    underlyingDescription: String(describing: error)
                ),
                failedEntryID: entry.id
            )
            return
        }

        let token = allocateToken()
        let capacity = ring.capacityFrames
        let threshold = startupThreshold(capacity: capacity)
        let hub = PCMSourceHub(sampleRate: sampleRate, historyFrames: ring.capacityFrames, playbackRing: ring)
        pcmHubStore.register(hub)
        var state = ManagedRingState(
            token: token,
            entry: entry,
            ring: ring,
            producerTask: nil,
            isSeek: isSeek,
            seekBaseTime: baseTime,
            seekStartFrame: startFrame,
            pendingPaused: paused,
            seekSettlePending: isSeek,
            pendingInitialStartTime: pendingInitialStartTime,
            pcmHub: hub
        )
        let producer = PlaybackProducer(
            entry: entry,
            configuration: configuration,
            sampleRate: sampleRate,
            ring: ring,
            startupFrames: threshold,
            startFrame: startFrame,
            initialStartTime: pendingInitialStartTime,
            generation: token,
            initialResolveReason: .initialLoad,
            byteSourceFactory: byteSourceFactory,
            initialSource: cachedSource,
            initialByteSource: cachedByteSource,
            pcmHub: hub
        ) { [weak self] event, eventToken in
            await self?.handle(event: event, generation: eventToken)
        }
        state.producerTask = Task.detached(priority: .userInitiated) {
            await producer.run()
        }
        managed[token] = state
        currentToken = token

        let newState: PlayerState = isSeek
            ? .buffering(entryID: entry.id)
            : .loading(entryID: entry.id)
        syncClock(renderedTime: baseTime, duration: timelineDuration, isAdvancing: false)
        setState(newState)
        ensureProgressTimer()
    }

    // MARK: - Producer events

    private func handle(event: PipelineEvent, generation eventToken: UInt64) {
        guard managed[eventToken] != nil else { return }
        switch event {
        case .opened(
            let openedDuration,
            let seekable,
            let fastSeekUsed,
            let source,
            let byteSource
        ):
            guard var state = managed[eventToken] else { return }
            state.duration = max(0, openedDuration)
            state.isSeekable = seekable
            state.resolvedSource = source
            state.resolvedByteSource = byteSource
            if let requested = state.pendingInitialStartTime {
                state.pendingInitialStartTime = nil
                if state.isSeekable, state.duration > 0 {
                    let clamped = min(max(requested, 0), state.duration)
                    if clamped > 0 {
                        state.seekBaseTime = clamped
                        state.seekStartFrame = Int64((clamped * sampleRate).rounded())
                        state.seekSettlePending = true
                    }
                }
            }
            state.ring.timelineBaseTime = state.seekBaseTime
            state.ring.timelineDuration = state.duration
            managed[eventToken] = state
            if eventToken == currentToken {
                duration = state.duration
                isSeekable = state.isSeekable
                lastCurrentOpenUsedFastSeek = fastSeekUsed
                updatePlaybackPosition()
                syncClock(renderedTime: currentTime, duration: duration, isAdvancing: false)
            }
        case .startupReady:
            handleStartupReady(eventToken: eventToken)
        case .retrying(_, _, _):
            guard eventToken == currentToken else { return }
            if case .playing(let entryID) = self.state {
                setState(.buffering(entryID: entryID))
            }
        case .resumed:
            guard eventToken == currentToken,
                  let managedState = managed[eventToken],
                  managedState.didStartEngine,
                  !managedState.pendingPaused
            else {
                return
            }
            if case .buffering(let entryID) = self.state {
                updatePlaybackPosition()
                setState(.playing(entryID: entryID))
            }
        case .failed(let error):
            if eventToken == currentToken, let managedState = managed[eventToken] {
                handleFailure(error, failedEntryID: managedState.entry.id)
            } else if eventToken == nextToken, let failedState = managed[eventToken] {
                if let engine,
                   let currentTok = currentToken,
                   let currentState = managed[currentTok],
                   engine.routerCurrentHandle == failedState.ring.handle {
                    // The render callback already crossed into the preloaded
                    // entry at the audible boundary before this failure landed.
                    performAudibleSwitch(
                        oldToken: currentTok,
                        oldState: currentState,
                        newToken: eventToken,
                        newState: failedState
                    )
                    handleFailure(error, failedEntryID: failedState.entry.id)
                } else {
                    if let removed = managed.removeValue(forKey: eventToken) {
                        removed.pcmHub?.interrupt()
                        removed.producerTask?.cancel()
                        retireRing(removed.ring)
                    }
                    nextToken = nil
                    nextPlannedIndex = nil
                    engine?.setNextRing(nil)
                }
            }
        case .finished(let frames):
            guard var managedState = managed[eventToken] else { return }
            managedState.producerFinished = true
            managedState.totalDecodedFrames = max(0, frames)
            managed[eventToken] = managedState
            if eventToken == currentToken,
               Int64(managedState.ring.framesRead) >= managedState.totalDecodedFrames {
                progressTick()
            }
        case .metadata(let fields):
            guard var managedState = managed[eventToken] else { return }
            if eventToken == currentToken,
               managedState.didEmitEntryChange || managedState.startupReady {
                emit(.metadata(fields))
            } else {
                if managedState.pendingMetadata.count >= 128 {
                    managedState.pendingMetadata.removeFirst()
                }
                managedState.pendingMetadata.append(fields)
                managed[eventToken] = managedState
            }
        }
    }

    private func flushPendingMetadata(for eventToken: UInt64) {
        guard let pending = managed[eventToken]?.pendingMetadata, !pending.isEmpty else {
            return
        }
        managed[eventToken]?.pendingMetadata.removeAll(keepingCapacity: true)
        for fields in pending {
            emit(.metadata(fields))
        }
    }

    private func handleStartupReady(eventToken: UInt64) {
        guard var managedState = managed[eventToken] else { return }
        if eventToken == currentToken {
            guard !managedState.didStartEngine else { return }
            managedState.didStartEngine = true
            managedState.startupReady = true
            managed[eventToken] = managedState

            let entryID = managedState.entry.id
            if managedState.pendingPaused {
                managed[eventToken]?.pendingPaused = false
                self.setState(.paused(entryID: entryID))
                flushPendingMetadata(for: eventToken)
                if managed[eventToken]?.seekSettlePending == true {
                    managed[eventToken]?.seekSettlePending = false
                    updatePlaybackPosition()
                    emitProgress()
                }
                startPreloadIfNeeded()
                return
            }

            guard let engine else {
                handleFailure(
                    PlayerError(code: .audioOutput, message: "Audio engine is unavailable"),
                    failedEntryID: entryID
                )
                return
            }
            do {
                try engine.startIfNeeded()
            } catch {
                handleFailure(PlayerError(
                    code: .audioOutput,
                    message: "Could not start audio output",
                    underlyingDescription: String(describing: error)
                ), failedEntryID: entryID)
                return
            }

            let shouldEmitEntry = !managedState.didEmitEntryChange
            if shouldEmitEntry {
                managed[eventToken]?.didEmitEntryChange = true
                currentEntry = managedState.entry
            }
            let previous = self.state
            let playingState = PlayerState.playing(entryID: entryID)
            updatePlaybackPosition()
            self.state = playingState
            syncClock(renderedTime: currentTime, duration: duration, isAdvancing: true)
            if shouldEmitEntry {
                emit(.currentEntryChanged(entryID: entryID))
            }
            if previous != playingState {
                emit(.stateChanged(playingState))
            }
            guard currentToken == eventToken else { return }
            if shouldEmitEntry || managed[eventToken]?.startupReady == true {
                flushPendingMetadata(for: eventToken)
            }
            if managed[eventToken]?.seekSettlePending == true {
                managed[eventToken]?.seekSettlePending = false
                updatePlaybackPosition()
                emitProgress()
            }
            startPreloadIfNeeded()
        } else if eventToken == nextToken {
            guard !managedState.startupReady else { return }
            managedState.startupReady = true
            managed[eventToken] = managedState
            guard nextToken == eventToken, let engine else { return }
            engine.setNextRing(managedState.ring)
            _ = promoteCurrentIfExhaustedAndNextReady()
        }
    }

    // MARK: - Audible boundary and fallback

    private func reconcileAudibleEntrySwitch() {
        guard let engine,
              let oldToken = currentToken,
              let oldState = managed[oldToken],
              let routerCurrent = engine.routerCurrentHandle,
              routerCurrent != oldState.ring.handle,
              let newToken = nextToken,
              let newState = managed[newToken],
              routerCurrent == newState.ring.handle
        else {
            return
        }
        performAudibleSwitch(
            oldToken: oldToken,
            oldState: oldState,
            newToken: newToken,
            newState: newState
        )
    }

    private func promoteCurrentIfExhaustedAndNextReady() -> Bool {
        guard let engine, engine.isManualRendering,
              let currentTok = currentToken,
              let current = managed[currentTok],
              current.producerFinished,
              Int64(current.ring.framesRead) >= current.totalDecodedFrames,
              let nextTok = nextToken,
              let next = managed[nextTok],
              next.startupReady
        else {
            return false
        }
        switch state {
        case .playing, .buffering:
            break
        default:
            return false
        }
        guard engine.promoteNextIfReady() else { return false }
        reconcileAudibleEntrySwitch()
        return true
    }

    private func performAudibleSwitch(
        oldToken: UInt64,
        oldState: ManagedRingState,
        newToken: UInt64,
        newState: ManagedRingState
    ) {
        guard currentToken == oldToken else { return }

        // Final progress snapshot for the entry that just ended audibly.
        let oldRead = Double(oldState.ring.framesRead)
        var oldPosition = oldState.seekBaseTime + oldRead / sampleRate
        if oldState.duration > 0 {
            oldPosition = min(oldPosition, oldState.duration)
        }
        currentTime = max(0, oldPosition)
        duration = oldState.duration
        if oldState.duration > 0 {
            let oldBuffered = oldState.seekBaseTime + Double(oldState.ring.framesWritten) / sampleRate
            bufferedTime = min(oldState.duration, max(oldState.seekBaseTime, oldBuffered))
        } else {
            bufferedTime = nil
        }
        emitProgress()
        guard currentToken == oldToken else { return }

        if let removed = managed.removeValue(forKey: oldToken) {
            removed.pcmHub?.interrupt()
            removed.producerTask?.cancel()
        }

        var promoted = newState
        promoted.didStartEngine = true
        promoted.startupReady = true
        promoted.didEmitEntryChange = true
        if let planned = promoted.plannedQueueIndex {
            queueIndex = planned
        }
        managed[newToken] = promoted
        currentToken = newToken
        nextToken = nil
        nextPlannedIndex = nil
        completionHandled = false

        currentEntry = promoted.entry
        duration = promoted.duration
        isSeekable = promoted.isSeekable

        let previousState = state
        let newPlayerState: PlayerState
        if case .paused = state {
            newPlayerState = .paused(entryID: promoted.entry.id)
        } else {
            newPlayerState = .playing(entryID: promoted.entry.id)
        }
        state = newPlayerState
        updatePlaybackPosition()
        let isAdvancing: Bool
        if case .playing = newPlayerState {
            isAdvancing = true
        } else {
            isAdvancing = false
        }
        syncClock(renderedTime: currentTime, duration: duration, isAdvancing: isAdvancing)
        emit(.currentEntryChanged(entryID: promoted.entry.id))
        if previousState != newPlayerState {
            emit(.stateChanged(newPlayerState))
        }
        guard currentToken == newToken else { return }
        flushPendingMetadata(for: newToken)
        startPreloadIfNeeded()
    }

    private func finishCurrentEntry() {
        guard !completionHandled,
              let token = currentToken,
              let current = managed[token]
        else {
            return
        }
        completionHandled = true
        updatePlaybackPosition()
        duration = current.duration
        emitProgress()
        guard currentToken == token else { return }

        if loopMode == .one {
            startEntry(
                current.entry,
                startFrame: 0,
                baseTime: 0,
                paused: false,
                isSeek: false
            )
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
        finishQueuePlayback(emitFinalProgress: false)
    }

    private func finishQueuePlayback(emitFinalProgress: Bool) {
        if emitFinalProgress, currentToken != nil, let state = managed[currentToken ?? 0] {
            updatePlaybackPosition()
            duration = state.duration
            emitProgress()
        }
        cancelManagedRingsAndEngine()
        cancelProgressTimer()
        completionHandled = false

        let hadCurrent = currentEntry != nil
        currentEntry = nil
        currentTime = 0
        duration = 0
        bufferedTime = nil
        isSeekable = false
        syncClock(renderedTime: 0, duration: 0, isAdvancing: false)
        emit(.queueEnded)
        state = .stopped
        emit(.stateChanged(.stopped))
        if hadCurrent {
            emit(.currentEntryChanged(entryID: nil))
        }
    }

    private func handleOutputFailure(_ description: String) {
        guard let token = currentToken,
              let active = managed[token],
              active.didStartEngine,
              let engine,
              !engine.engine.isRunning
        else {
            return
        }
        switch state {
        case .playing, .buffering:
            break
        default:
            return
        }
        handleFailure(
            PlayerError(
                code: .audioOutput,
                message: "Audio output route is unavailable",
                underlyingDescription: description
            ),
            failedEntryID: active.entry.id
        )
    }

    private func handleFailure(_ error: PlayerError, failedEntryID: String? = nil) {
        let failedID = failedEntryID ?? currentEntry?.id
        cancelManagedRingsAndEngine()
        cancelProgressTimer()
        bufferedTime = nil
        let hadCurrent = currentEntry != nil
        if hadCurrent, currentEntry?.id != failedID {
            currentEntry = nil
            emit(.currentEntryChanged(entryID: nil))
        }
        state = .failed(entryID: failedID, error: error)
        syncClock(renderedTime: currentTime, duration: duration, isAdvancing: false)
        emit(.stateChanged(state))
    }

    // MARK: - Progress

    private func ensureProgressTimer() {
        guard progressTask == nil else { return }
        progressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 125_000_000)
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
        guard let engine, currentToken != nil else { return }
        engine.refreshOutputLatency()
        reconcileAudibleEntrySwitch()
        if promoteCurrentIfExhaustedAndNextReady() {
            reconcileAudibleEntrySwitch()
        }
        guard let token = currentToken, let current = managed[token] else { return }
        updatePlaybackPosition()

        if current.didStartEngine {
            switch state {
            case .playing(let entryID):
                if engine.lastRenderUnderrun {
                    setState(.buffering(entryID: entryID))
                }
            case .buffering(let entryID):
                if !engine.lastRenderUnderrun, !current.pendingPaused {
                    setState(.playing(entryID: entryID))
                }
            default:
                break
            }
        }

        if case .playing = state {
            emitProgress()
        }

        guard currentToken == token, let refreshed = managed[token] else { return }
        guard refreshed.producerFinished,
              Int64(refreshed.ring.framesRead) >= refreshed.totalDecodedFrames,
              !completionHandled
        else {
            return
        }

        if let nextTok = nextToken, let nextState = managed[nextTok] {
            if engine.routerCurrentHandle == nextState.ring.handle {
                reconcileAudibleEntrySwitch()
            } else if nextState.startupReady {
                if promoteCurrentIfExhaustedAndNextReady() {
                    reconcileAudibleEntrySwitch()
                }
            } else if case .playing(let entryID) = state {
                setState(.buffering(entryID: entryID))
            }
        } else {
            finishCurrentEntry()
        }
    }

    private func updatePlaybackPosition() {
        guard let token = currentToken, let current = managed[token] else { return }
        let framesRead = Double(current.ring.framesRead)
        let framesWritten = Double(current.ring.framesWritten)
        var position = current.seekBaseTime + framesRead / sampleRate
        if current.duration > 0 {
            position = min(position, current.duration)
        }
        currentTime = max(0, position)

        if current.duration > 0 {
            let buffered = current.seekBaseTime + framesWritten / sampleRate
            bufferedTime = min(current.duration, max(current.seekBaseTime, buffered))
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
        syncClock()
        emit(.stateChanged(newState))
    }

    private func syncClock(
        renderedTime: TimeInterval? = nil,
        duration: TimeInterval? = nil,
        isAdvancing: Bool? = nil
    ) {
        guard let engine else { return }
        let advancing: Bool
        if let isAdvancing {
            advancing = isAdvancing
        } else if case .playing = state {
            advancing = true
        } else {
            advancing = false
        }
        let time = renderedTime ?? currentTime
        let resolvedDuration = duration ?? self.duration
        engine.publishClockTransition(
            renderedTime: time,
            duration: resolvedDuration,
            isAdvancing: advancing,
            playbackRate: advancing ? Double(rateStorage) : 0
        )
    }

    private func emit(_ event: PlayerEvent) {
        delegate?.dabPlayer(self, didEmit: event)
    }
}
