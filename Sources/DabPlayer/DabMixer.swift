import AVFoundation
import CDabPlayerRing
import Foundation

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
    /// Internal for manual-rendering tests.
    let engine: MixPlaybackEngine?

    private var volumeStorage: Float = 1.0
    private var audioTapStorage: AudioFrameTap?
    private var deckStorage: [DeckID: DabDeck] = [:]
    private var deckOrder: [DeckID] = []
    private var slots: [Int: DabDeck] = [:]
    private var allControls: [DeckMixControl] = []
    private var progressTask: Task<Void, Never>?
    private var retiredTimelines: [(handle: DeckTimelineHandle, generation: UInt64)] = []
    private var retiredSchedules: [(handle: GainScheduleHandle, generation: UInt64)] = []

    /// Creates a mixer with the given configuration and deck limits.
    public convenience init(
        configuration: DabPlayerConfiguration = .init(),
        maximumDeckCount: Int = 4,
        declickFrameCount: Int = 64
    ) {
        self.init(
            configuration: configuration,
            mode: .realtime,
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

    private func purgeRetired() {
        let generation = engine?.renderGeneration ?? 0
        retiredTimelines.removeAll { entry in
            generation > entry.generation
        }
        retiredSchedules.removeAll { entry in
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
