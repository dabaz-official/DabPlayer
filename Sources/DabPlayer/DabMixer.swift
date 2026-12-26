import AVFoundation
import CDabPlayerRing
import Foundation

/// Rendering mode for a `DabMixer`.
public enum DabMixerRenderingMode: Sendable, Equatable {
    /// Real-time output through the shared system audio device.
    case realtime
    /// Offline rendering with no audio device; drive the mixer with
    /// ``DabMixer/renderOffline(frames:)``.
    case manualRendering
}

/// Stereo mixed-bus PCM frames produced by ``DabMixer/renderOffline(frames:)``.
public struct DabMixerRenderedFrames: Sendable, Equatable {
    /// Left-channel samples, one value per output frame.
    public let left: [Float]
    /// Right-channel samples, one value per output frame.
    public let right: [Float]

    /// Creates a rendered block from planar stereo samples.
    public init(left: [Float], right: [Float]) {
        self.left = left
        self.right = right
    }

    /// Number of stereo frames (the shorter channel length).
    public var frameCount: Int {
        min(left.count, right.count)
    }
}

/// Error thrown when offline manual rendering is unavailable or fails.
public struct DabMixerRenderingError: Error, Sendable, Equatable, LocalizedError {
    /// Diagnostic reason for the failure.
    public let message: String

    /// Creates a rendering error with a diagnostic message.
    public init(message: String) {
        self.message = message
    }

    /// Localized description matching `message`.
    public var errorDescription: String? { message }
}

/// Main-actor multi-deck mixer facade. Decks created from one mixer share one
/// `AVAudioEngine`, output graph, and stereo mix bus. Transport calls are
/// synchronous requests; loading, decoding, and rendering run asynchronously.
///
/// This type provides only deck playback and mix-bus mechanisms. Crossfade
/// policy, curves, beat analysis, and AutoMix belong to `DabMix` on top of it.
@MainActor
public final class DabMixer {
    /// Shared deck configuration (buffer sizing, output format, retry, MP3
    /// delay-assumption policy).
    public let configuration: DabPlayerConfiguration
    /// Output PCM sample rate shared by all decks.
    public let sampleRate: Double
    /// Maximum simultaneous active decks.
    public let maximumDeckCount: Int
    /// Frames used for click-free start/stop/scalar-gain declick ramps. Zero
    /// disables automatic declick ramps.
    public let declickFrameCount: Int
    /// Event delegate; called on the main actor in event order with deck ids.
    public weak var delegate: (any DabMixerDelegate)?

    let byteSourceFactory: PlaybackProducer.ByteSourceFactory?
    private let pcmHubStore = PCMHubStore()
    /// Internal for manual-rendering tests.
    let engine: MixPlaybackEngine?

    private var volumeStorage: Float = 1.0
    private var equalizerBandsStorage: [EqualizerBand] = []
    private var equalizerPreampGainStorage: Float = 0
    private var audioTapStorage: AudioFrameTap?
    private var deckStorage: [DeckID: DabDeck] = [:]
    private var deckOrder: [DeckID] = []
    private var slots: [Int: DabDeck] = [:]
    private var allControls: [DeckMixControl] = []
    private var progressTask: Task<Void, Never>?
    private var retiredTimelines: [(handle: DeckTimelineHandle, generation: UInt64)] = []
    private var retiredSchedules: [(handle: GainScheduleHandle, generation: UInt64)] = []
    private var retiredRateSchedules: [(handle: RateScheduleHandle, generation: UInt64)] = []
    private var retiredRateRamps: [(handle: RateRampHandle, generation: UInt64)] = []
    private var retiredFilterSchedules: [(handle: FilterScheduleHandle, generation: UInt64)] = []

    /// Creates a mixer with the given configuration, rendering mode, and deck
    /// limits.
    ///
    /// `.realtime` is the default and matches single-device playback behavior.
    /// `.manualRendering` configures an offline `AVAudioEngine` with no audio
    /// device; call ``renderOffline(frames:)`` to produce deterministic stereo
    /// output. Calling ``renderOffline(frames:)`` on a realtime mixer throws
    /// ``DabMixerRenderingError``.
    public convenience init(
        configuration: DabPlayerConfiguration = .init(),
        renderingMode: DabMixerRenderingMode = .realtime,
        maximumDeckCount: Int = 4,
        declickFrameCount: Int = 64
    ) {
        let mode: PlaybackEngineMode = renderingMode == .manualRendering
            ? .manualRendering
            : .realtime
        self.init(
            configuration: configuration,
            mode: mode,
            maximumDeckCount: maximumDeckCount,
            declickFrameCount: declickFrameCount,
            byteSourceFactory: nil
        )
    }

    internal init(
        configuration: DabPlayerConfiguration = .init(),
        mode: PlaybackEngineMode,
        maximumDeckCount: Int = 4,
        declickFrameCount: Int = 64,
        byteSourceFactory: PlaybackProducer.ByteSourceFactory? = nil
    ) {
        self.configuration = configuration
        self.maximumDeckCount = max(1, maximumDeckCount)
        self.declickFrameCount = max(0, declickFrameCount)
        self.byteSourceFactory = byteSourceFactory
        let engine = try? MixPlaybackEngine(
            sampleRate: configuration.outputSampleRate,
            mode: mode,
            maximumDecks: max(1, maximumDeckCount),
            declickFrames: max(0, declickFrameCount)
        )
        self.engine = engine
        self.sampleRate = engine?.sampleRate ?? configuration.outputSampleRate ?? 44_100
        let hubStore = pcmHubStore
        engine?.onManualRender = {
            hubStore.pumpAll()
        }
        engine?.setVolume(volumeStorage)
        engine?.onOutputFailure = { [weak self] description in
            Task { @MainActor [weak self] in
                self?.handleOutputFailure(description)
            }
        }
        engine?.onOutputLatencyChanged = { [weak self] latency in
            Task { @MainActor [weak self] in
                self?.updateOutputLatency(latency)
            }
        }
    }

    deinit {
        progressTask?.cancel()
        engine?.stop()
        retiredTimelines.removeAll()
        retiredSchedules.removeAll()
        retiredRateSchedules.removeAll()
        retiredRateRamps.removeAll()
        retiredFilterSchedules.removeAll()
        deckStorage.removeAll()
        deckOrder.removeAll()
        slots.removeAll()
        allControls.removeAll()
    }

    // MARK: - Mix bus controls

    /// Master gain applied to the mixed output in `0...1`. Updates ramp over
    /// the mixer's declick window (or apply immediately when
    /// `declickFrameCount == 0`).
    public var volume: Float {
        get { volumeStorage }
        set {
            let value = newValue.isFinite ? newValue : 1.0
            volumeStorage = min(max(value, 0), 1)
            engine?.setVolume(volumeStorage)
        }
    }

    /// Parametric equalizer bands applied to the shared mixed output after the
    /// deck mix and before the master gain. At most 16 bands are retained; an
    /// empty array disables EQ and restores the direct path.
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

    /// Optional mixed-output PCM frame tap installed post-master on the shared
    /// main mixer. Callback semantics match `DabPlayer.audioTap`.
    public var audioTap: AudioFrameTap? {
        get { audioTapStorage }
        set {
            audioTapStorage = newValue
            engine?.setAudioTap(newValue)
        }
    }

    /// Number of mixed-bus output frames rendered since this mixer was created.
    public var renderedFrames: Int64 {
        Int64(engine?.renderedFrames ?? 0)
    }

    /// Whether the most recent mixed render reported underrun on any deck.
    public var lastRenderUnderrun: Bool {
        engine?.lastRenderUnderrun ?? false
    }

    /// Pull snapshot of the mixed output bus clock. The bus timeline starts at
    /// 0 when the mixer is created, advances at rate 1.0 while the engine is
    /// rendering, and reports an unknown duration (`duration == 0`).
    public func clock() -> PlayerClock? {
        guard let engine else { return nil }
        let snapshot = engine.currentClockSnapshot()
        return PlayerClock(
            renderedTime: snapshot.renderedTime,
            referenceHostTime: snapshot.referenceHostTime,
            duration: 0,
            playbackRate: snapshot.playbackRate,
            outputLatency: snapshot.outputLatency,
            isAdvancing: snapshot.isAdvancing
        )
    }

    /// Mixed-bus rendered timeline position at any monotonic host time.
    public func renderedTime(atHostTime hostTime: TimeInterval) -> TimeInterval? {
        clock()?.renderedTime(atHostTime: hostTime)
    }

    /// Mixed-bus audible timeline position at any monotonic host time.
    public func audibleTime(atHostTime hostTime: TimeInterval) -> TimeInterval? {
        clock()?.audibleTime(atHostTime: hostTime)
    }

    /// Renders the next `frames` mixed-output stereo frames in offline manual
    /// rendering mode.
    ///
    /// The mixer must have been created with
    /// ``DabMixerRenderingMode/manualRendering``. Rendering advances
    /// ``renderedFrames`` and each active deck exactly as real-time output
    /// would, including deck starts scheduled on the bus timeline, gain
    /// envelopes, declick ramps, master volume, pause/stop, and natural end.
    /// Non-positive `frames` returns an empty block. Failures are reported as
    /// ``DabMixerRenderingError``.
    @discardableResult
    public func renderOffline(frames: Int) throws -> DabMixerRenderedFrames {
        guard let engine else {
            throw DabMixerRenderingError(message: "Audio engine is unavailable")
        }
        guard frames > 0 else {
            return DabMixerRenderedFrames(left: [], right: [])
        }
        guard engine.isManualRendering else {
            throw DabMixerRenderingError(
                message: "manual rendering failed: offline rendering requires manual mode"
            )
        }
        do {
            try engine.startIfNeeded()
            var left: [Float] = []
            var right: [Float] = []
            left.reserveCapacity(frames)
            right.reserveCapacity(frames)
            var remaining = frames
            while remaining > 0 {
                let chunk = min(remaining, 4_096)
                let rendered = try engine.renderOffline(maxFrames: chunk)
                guard rendered.frameCount > 0 else { break }
                left.append(contentsOf: rendered.left)
                right.append(contentsOf: rendered.right)
                remaining -= rendered.frameCount
            }
            return DabMixerRenderedFrames(left: left, right: right)
        } catch let error as MixPlaybackEngineError {
            throw DabMixerRenderingError(message: error.description)
        } catch {
            throw DabMixerRenderingError(message: String(describing: error))
        }
    }

    // MARK: - Decoded PCM readers

    /// Preflights whether `entry` is a finite source with a known positive
    /// duration without streaming its decoded audio. Reuses an owning deck's
    /// already-opened producer metadata when available; otherwise performs an
    /// independent `.prefetch` resolver/header/container inspection via
    /// `DabPCMReader.probe`.
    public func probePCMEntry(_ entry: AudioEntry) async throws -> DabPCMSourceInfo {
        for deck in decks {
            if let info = deck.pcmSourceInfo(forEntryID: entry.id) {
                return info
            }
        }
        var readerConfiguration = configuration
        readerConfiguration.outputSampleRate = sampleRate
        return try await DabPCMReader.probe(
            entry: entry,
            configuration: readerConfiguration
        )
    }

    /// Creates a decoded PCM reader for `entry` for host/analysis consumption
    /// off the render path.
    ///
    /// If any deck currently owns `entry` (playing, loading, ready/prefetched,
    /// paused, or buffering), the reader attaches to that deck producer's
    /// decoded PCM hub and reuses its source resolution, decoder, retry, trim,
    /// seek/timeline, and network work without opening another connection.
    /// Otherwise it falls back to an independent standalone decode
    /// (`DabPCMReader.open(...)`). Reading or cancelling never alters deck
    /// state, playback, queue, rate, gain, or ring consumption.
    public func makePCMReader(
        for entry: AudioEntry,
        options: DabPCMReaderOptions = .init()
    ) -> DabPCMReader {
        for deck in decks {
            if let reader = deck.makePCMReader(
                forEntryID: entry.id,
                options: options
            ) {
                return reader
            }
        }
        var readerConfiguration = configuration
        readerConfiguration.outputSampleRate = sampleRate
        return DabPCMReader.open(
            entry: entry,
            configuration: readerConfiguration,
            options: options
        )
    }

    // MARK: - Deck lifecycle

    /// Creates a deck with `id`. Returns nil when `id` is already active or
    /// the mixer has reached `maximumDeckCount`.
    @discardableResult
    public func makeDeck(id: DeckID) -> DabDeck? {
        guard deckStorage[id] == nil else { return nil }
        guard let freeSlot = (0..<maximumDeckCount).first(where: { slots[$0] == nil }),
              let control = DeckMixControl(sampleRate: sampleRate)
        else {
            return nil
        }
        let deck = DabDeck(id: id, mixer: self, control: control, slot: freeSlot)
        DRPlayerClockSetOutputLatency(control.clockHandle, engine?.outputLatency ?? 0)
        allControls.append(control)
        slots[freeSlot] = deck
        deckStorage[id] = deck
        deckOrder.append(id)
        if let engine {
            DRMixBusSetDeck(engine.bus, Int32(freeSlot), control.handle)
        }
        return deck
    }

    /// Looks up an active deck by id.
    public func deck(_ id: DeckID) -> DabDeck? {
        deckStorage[id]
    }

    /// Active decks in creation order.
    public var decks: [DabDeck] {
        deckOrder.compactMap { deckStorage[$0] }
    }

    /// Removes and releases the active deck with `id`.
    public func removeDeck(_ id: DeckID) {
        guard let deck = deckStorage.removeValue(forKey: id) else { return }
        deckOrder.removeAll { $0 == id }
        if let engine {
            DRMixBusSetDeck(engine.bus, Int32(deck.slot), nil)
        }
        slots.removeValue(forKey: deck.slot)
        deck.performRelease()
        updateTimer()
    }

    // MARK: - Internal coordination for decks

    func startEngineIfNeeded() throws {
        guard let engine else {
            throw MixPlaybackEngineError.engineStartFailed("Audio engine is unavailable")
        }
        try engine.startIfNeeded()
    }

    func currentBusFrame() -> Int64 {
        Int64(engine?.renderedFrames ?? 0)
    }

    func ringCapacity() -> Int {
        let target = max(1, Int((configuration.targetBufferDuration * sampleRate).rounded(.up)))
        var capacity = 1
        let minimum = max(1_024, target)
        while capacity < minimum {
            capacity <<= 1
        }
        return capacity
    }

    func startupThreshold(capacity: Int) -> Int {
        let desired = max(1, Int((configuration.startupBufferDuration * sampleRate).rounded(.up)))
        return min(capacity, desired)
    }

    func registerPCMHub(_ hub: PCMSourceHub) {
        pcmHubStore.register(hub)
    }

    func emit(deckID: DeckID, event: DeckEvent) {
        delegate?.dabMixer(self, deckID: deckID, didEmit: event)
    }

    func retireTimeline(_ handle: DeckTimelineHandle) {
        let generation = engine?.renderGeneration ?? 0
        retiredTimelines.append((handle, generation))
        purgeRetired()
    }

    func retireSchedule(_ handle: GainScheduleHandle) {
        let generation = engine?.renderGeneration ?? 0
        retiredSchedules.append((handle, generation))
        purgeRetired()
    }

    func retireRateSchedule(_ handle: RateScheduleHandle) {
        let generation = engine?.renderGeneration ?? 0
        retiredRateSchedules.append((handle, generation))
        purgeRetired()
    }

    func retireRateRamp(_ handle: RateRampHandle) {
        let generation = engine?.renderGeneration ?? 0
        retiredRateRamps.append((handle, generation))
        purgeRetired()
    }

    func retireFilterSchedule(_ handle: FilterScheduleHandle) {
        let generation = engine?.renderGeneration ?? 0
        retiredFilterSchedules.append((handle, generation))
        purgeRetired()
    }

    private func purgeRetired() {
        let generation = engine?.renderGeneration ?? 0
        retiredTimelines.removeAll { entry in
            generation > entry.generation
        }
        retiredSchedules.removeAll { entry in
            generation > entry.generation
        }
        retiredRateSchedules.removeAll { entry in
            generation > entry.generation
        }
        retiredRateRamps.removeAll { entry in
            generation > entry.generation
        }
        retiredFilterSchedules.removeAll { entry in
            generation > entry.generation
        }
    }

    private func updateOutputLatency(_ latency: TimeInterval) {
        for control in allControls {
            DRPlayerClockSetOutputLatency(control.clockHandle, latency)
        }
    }

    private func handleOutputFailure(_ description: String) {
        for deck in decks {
            deck.failForOutputUnavailable(description)
        }
        engine?.stop()
    }

    // MARK: - Progress timer

    func updateTimer() {
        let needsTimer = decks.contains { $0.needsProgressTimer }
        if needsTimer {
            ensureProgressTimer()
        } else {
            cancelProgressTimer()
        }
    }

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
        engine?.refreshOutputLatency()
        purgeRetired()
        for deck in decks {
            deck.progressTick()
        }
        purgeRetired()
        updateTimer()
    }
}
