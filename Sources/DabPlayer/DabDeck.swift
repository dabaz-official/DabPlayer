import CDabPlayerRing
import Foundation

private enum DeckSeekSettleTarget {
    case ready
    case paused
    case playing
}

private final class DeckManaged: @unchecked Sendable {
    let token: UInt64
    let entry: AudioEntry
    let ring: PCMRingBuffer
    let pcmHub: PCMSourceHub
    var timeline: DeckTimelineHandle?
    var producerTask: Task<Void, Never>?
    let isSeek: Bool
    var seekBaseTime: TimeInterval
    var seekStartFrame: Int64
    var pendingInitialStartTime: TimeInterval?
    var resolvedSource: AudioSource?
    var resolvedByteSource: (any ByteSource)?
    var duration: TimeInterval = 0
    var isSeekable = false
    var startupReady = false
    var producerFinished = false
    var totalDecodedFrames: Int64 = 0
    var pendingMetadata: [[String: String]] = []
    var shouldPlay = false
    var scheduledStartBusFrame: Int64?
    var settleTarget: DeckSeekSettleTarget = .ready
    var pauseSettled = false

    init(
        token: UInt64,
        entry: AudioEntry,
        ring: PCMRingBuffer,
        pcmHub: PCMSourceHub,
        timeline: DeckTimelineHandle?,
        isSeek: Bool,
        seekBaseTime: TimeInterval,
        seekStartFrame: Int64,
        pendingInitialStartTime: TimeInterval?,
        shouldPlay: Bool,
        scheduledStartBusFrame: Int64?,
        settleTarget: DeckSeekSettleTarget
    ) {
        self.token = token
        self.entry = entry
        self.ring = ring
        self.pcmHub = pcmHub
        self.timeline = timeline
        self.isSeek = isSeek
        self.seekBaseTime = seekBaseTime
        self.seekStartFrame = seekStartFrame
        self.pendingInitialStartTime = pendingInitialStartTime
        self.shouldPlay = shouldPlay
        self.scheduledStartBusFrame = scheduledStartBusFrame
        self.settleTarget = settleTarget
    }
}

/// One independent playback deck mixed into a shared `DabMixer` bus.
///
/// All transport calls are main-actor synchronous requests. Loading,
/// resolution, decoding, and rendering run asynchronously; the deck holds its
/// own PCM ring, audio clock, gain state, progress, and error reporting.
@MainActor
public final class DabDeck {
    /// Stable deck id within the mixer.
    public let id: DeckID
    /// Current public state of this deck.
    public private(set) var state: DeckState = .idle
    /// Entry currently loaded on this deck; retained for `.ended` and `.failed`
    /// info until `stop()`, `unload()`, `release()`, or a new `prepare`.
    public private(set) var currentEntry: AudioEntry?
    /// Alias for `currentEntry`.
    public var entry: AudioEntry? { currentEntry }
    /// Entry id alias for convenience.
    public var entryID: String? { currentEntry?.id }
    /// Entry duration in seconds; zero when unknown or not loaded.
    public private(set) var duration: TimeInterval = 0
    /// Whether the loaded entry supports seeking.
    public private(set) var isSeekable = false
    /// Scalar deck gain in `0...1`.
    public var gain: Float {
        get { gainStorage }
        set {
            guard !released else { return }
            let value = newValue.isFinite ? newValue : 1
            let clamped = min(max(value, 0), 1)
            gainStorage = clamped
            if gainEnvelope != nil {
                setScheduleInternal(nil)
            }
            control.setScalarGain(clamped)
        }
    }
    /// Currently scheduled gain envelope, or nil when scalar gain applies.
    public private(set) var gainEnvelope: DeckGainEnvelope?

    /// Scalar pitch-preserving playback rate for this deck, default `1.0`.
    ///
    /// Values are clamped to `DeckPlaybackRateRange.minimum...maximum`
    /// (`0.25...4.0`); non-finite values become `1.0`. Setting this property
    /// clears any scheduled `playbackRateSteps` and continuous
    /// `playbackRateRamp` and applies the scalar rate to subsequent rendered
    /// frames. A value of `1.0` uses the exact direct PCM path when no non-unit
    /// rate has been engaged for the current entry.
    public var playbackRate: Float {
        get { playbackRateStorage }
        set {
            guard !released else { return }
            let clamped = DeckPlaybackRateRange.clamp(newValue)
            playbackRateStorage = clamped
            control.setPlaybackRate(clamped)
            clearRateAutomationInternal()
        }
    }

    /// Scheduled bus-frame playback-rate steps in ascending bus-frame order.
    /// Empty when only scalar `playbackRate` applies or a continuous ramp is
    /// active.
    public private(set) var playbackRateSteps: [DeckPlaybackRatePoint] = []

    /// Active continuous bus-frame playback-rate ramp, or nil when none is
    /// scheduled. A ramp and discrete `playbackRateSteps` are mutually
    /// exclusive through the public API.
    public private(set) var playbackRateRamp: DeckPlaybackRateRamp? = nil

    /// Normalized low-pass filter automation points in ascending mixed-bus
    /// frame order (duplicate frames keep the last supplied point). Empty when
    /// no schedule is set; a schedule containing only bypass points leaves the
    /// output sample-exact dry.
    public private(set) var filterPoints: [DeckFilterPoint] = []
    /// Whether the most recent render buffer for this deck had missing data.
    public var lastRenderUnderrun: Bool {
        control.lastRenderUnderrun
    }

    /// Current playback position in seconds on the deck's local entry timeline.
    public var currentTime: TimeInterval {
        switch state {
        case .idle, .stopped:
            return 0
        case .ended:
            return terminalTime
        case .failed:
            return terminalTime
        default:
            guard let managed else { return 0 }
            let mediaFrames = control.mediaPositionFrames
            var position = managed.seekBaseTime + mediaFrames / sampleRate
            if managed.duration > 0 {
                position = min(position, managed.duration)
            }
            return max(0, position)
        }
    }

    /// Rendered timeline position in seconds; alias for `currentTime` in the
    /// same `PlayerClock` rendered-time domain.
    public var renderedTime: TimeInterval { currentTime }

    /// Absolute output-rate PCM frame on the entry timeline. Frame zero is the
    /// first entry frame; seek positions are reflected as frame offsets. This
    /// read is lock-free and frame-accurate between renders.
    public var renderedFrame: Int64 {
        switch state {
        case .idle, .stopped:
            return 0
        case .ended, .failed:
            return terminalFrame
        default:
            guard let managed else { return 0 }
            let mediaFrames = max(0, control.mediaPositionFrames)
            let frame = managed.seekStartFrame + Int64(mediaFrames.rounded(.down))
            if managed.duration > 0 {
                let maximum = Int64((managed.duration * sampleRate).rounded())
                return min(max(0, frame), maximum)
            }
            return max(0, frame)
        }
    }

    /// Absolute buffered position on the `currentTime` timeline, or nil when
    /// unknown/not applicable.
    public var bufferedTime: TimeInterval? {
        switch state {
        case .idle, .stopped, .ended, .failed:
            return nil
        default:
            guard let managed, managed.duration > 0 else { return nil }
            let buffered = managed.seekBaseTime
                + Double(managed.ring.framesWritten) / sampleRate
            return min(managed.duration, max(managed.seekBaseTime, buffered))
        }
    }

    /// Lightweight pull snapshot of this deck's audio-clock timeline in the
    /// same `PlayerClock` domain as `DabPlayer.clock()`. Returns nil only when
    /// the mixer's audio engine is unavailable or the deck was released.
    public func clock() -> PlayerClock? {
        guard !released, mixer?.engine != nil else { return nil }
        var snapshot = DRPlayerClockSnapshot()
        DRPlayerClockRead(control.clockHandle, &snapshot)
        let latency = max(0, DRPlayerClockOutputLatency(control.clockHandle))
        return PlayerClock(snapshot: snapshot, outputLatency: latency)
    }

    /// Rendered timeline position at any monotonic host time in seconds.
    public func renderedTime(atHostTime hostTime: TimeInterval) -> TimeInterval? {
        clock()?.renderedTime(atHostTime: hostTime)
    }

    /// Audible timeline position at any monotonic host time in seconds.
    public func audibleTime(atHostTime hostTime: TimeInterval) -> TimeInterval? {
        clock()?.audibleTime(atHostTime: hostTime)
    }

    private(set) var released = false
    let control: DeckMixControl
    let slot: Int

    /// Internal test observation: the producer has decoded/written every frame.
    internal var hasBufferedFullEntry: Bool {
        guard let managed else { return false }
        return managed.producerFinished
            && Int64(managed.ring.framesWritten) >= managed.totalDecodedFrames
    }
    private weak var mixer: DabMixer?
    private let sampleRate: Double
    private var gainStorage: Float = 1.0
    private var playbackRateStorage: Float = 1.0
    private var managed: DeckManaged?
    private var scheduleHandle: GainScheduleHandle?
    private var rateScheduleHandle: RateScheduleHandle?
    private var rateRampHandle: RateRampHandle?
    private var filterScheduleHandle: FilterScheduleHandle?
    private var nextTokenGenerator: UInt64 = 0
    private var terminalTime: TimeInterval = 0
    private var terminalFrame: Int64 = 0

    init(id: DeckID, mixer: DabMixer, control: DeckMixControl, slot: Int) {
        self.id = id
        self.mixer = mixer
        self.control = control
        self.slot = slot
        self.sampleRate = mixer.sampleRate
        control.setDeclickFrames(mixer.declickFrameCount)
        control.setScalarGain(gainStorage)
        control.setPlaybackRate(playbackRateStorage)
    }

    deinit {
        managed?.pcmHub.interrupt()
        managed?.producerTask?.cancel()
    }

    // MARK: - Transport

    /// Loads and prewarms `entry` to the ready (silent, buffered, paused at the
    /// prepared position) state without producing audible output. Replaces any
    /// current entry and clears any previous gain envelope; scalar `gain` is
    /// retained.
    public func prepare(_ entry: AudioEntry, from time: TimeInterval = 0) {
        let requested = time.isFinite ? max(0, time) : 0
        prepareInternal(
            entry,
            initialTime: requested > 0 ? requested : nil,
            shouldPlay: false,
            scheduledStartBusFrame: nil
        )
    }

    /// Frame-addressed variant of `prepare(_:from:)`.
    public func prepare(_ entry: AudioEntry, fromFrame frame: Int64) {
        let clamped = max(0, frame)
        prepareInternal(
            entry,
            initialTime: clamped > 0 ? Double(clamped) / sampleRate : nil,
            shouldPlay: false,
            scheduledStartBusFrame: nil
        )
    }

    /// Alias of `prepare(_:from:)`.
    public func load(_ entry: AudioEntry, from time: TimeInterval = 0) {
        prepare(entry, from: time)
    }

    /// Loads `entry` and starts it as soon as the startup buffer is ready.
    public func play(_ entry: AudioEntry, from time: TimeInterval = 0) {
        let requested = time.isFinite ? max(0, time) : 0
        prepareInternal(
            entry,
            initialTime: requested > 0 ? requested : nil,
            shouldPlay: true,
            scheduledStartBusFrame: nil
        )
    }

    /// Starts a ready or paused deck from its current position. If the deck is
    /// still loading/buffering, playback is queued and starts on readiness.
    public func start() {
        requestPlay(scheduledStartBusFrame: nil)
    }

    /// Starts a ready or paused deck at an exact absolute mixed-bus output
    /// frame. Frames before that bus frame remain silent; the deck consumes
    /// from its first entry frame at the scheduled boundary.
    public func start(atBusFrame frame: Int64) {
        requestPlay(scheduledStartBusFrame: max(0, frame))
    }

    /// Starts at an absolute mixed-bus time in seconds.
    public func start(atBusTime time: TimeInterval) {
        guard time.isFinite else {
            start(atBusFrame: 0)
            return
        }
        let frame = Int64((max(0, time) * sampleRate).rounded())
        start(atBusFrame: frame)
    }

    /// Resumes a paused deck. Equivalent to `start()` for paused state.
    public func resume() {
        guard case .paused = state else { return }
        requestPlay(scheduledStartBusFrame: nil)
    }

    /// Pauses the deck. The short declick tail (if configured) may consume a
    /// bounded number of frames before the position freezes.
    public func pause() {
        guard !released, case .playing(let entryID) = state, let managed else {
            return
        }
        let pauseSnapshot = progressSnapshot()
        control.setPlaying(false, startBusFrame: 0)
        managed.shouldPlay = false
        managed.scheduledStartBusFrame = nil
        managed.pauseSettled = false
        syncClockFrozen(time: currentTime, duration: duration)
        state = .paused(entryID: entryID)
        emit(.progress(pauseSnapshot))
        emit(.stateChanged(state))
        mixer?.updateTimer()
    }

    /// Stops this deck and clears its active entry. Other decks keep playing.
    public func stop() {
        guard !released else { return }
        guard state != .idle && state != .stopped else {
            detachManagedIfIdle()
            return
        }
        let previousState = state
        let hadEntry = currentEntry != nil
        let finalSnapshot = progressSnapshot()
        managed?.pcmHub.interrupt()
        managed?.producerTask?.cancel()
        managed?.producerTask = nil
        managed?.shouldPlay = false
        managed?.scheduledStartBusFrame = nil
        control.setPlaying(false, startBusFrame: 0)
        setScheduleInternal(nil)
        clearRateAutomationInternal()
        clearFilterScheduleInternal()
        terminalTime = 0
        terminalFrame = 0
        state = .stopped
        currentEntry = nil
        duration = 0
        isSeekable = false
        syncClockFrozen(time: 0, duration: 0)
        if previousState != .idle && previousState != .stopped {
            emit(.progress(finalSnapshot))
        }
        emit(.stateChanged(.stopped))
        if hadEntry {
            emit(.currentEntryChanged(entryID: nil))
        }
        if !control.consuming {
            detachManagedNow()
        }
        mixer?.updateTimer()
    }

    /// Stops immediately and releases the loaded entry/ring; the deck remains
    /// reusable and returns to `.idle`. No declick tail is rendered by unload.
    public func unload() {
        guard !released else { return }
        let hadEntry = currentEntry != nil
        let previousState = state
        detachManagedNow()
        setScheduleInternal(nil)
        clearRateAutomationInternal()
        clearFilterScheduleInternal()
        control.setPlaying(false, startBusFrame: 0)
        terminalTime = 0
        terminalFrame = 0
        currentEntry = nil
        duration = 0
        isSeekable = false
        state = .idle
        syncClockFrozen(time: 0, duration: 0)
        if previousState != .idle {
            emit(.stateChanged(.idle))
        }
        if hadEntry {
            emit(.currentEntryChanged(entryID: nil))
        }
        mixer?.updateTimer()
    }

    /// Stops and removes this deck from its mixer. The deck becomes inert;
    /// other decks remain unaffected. The mixer slot can be reused.
    public func release() {
        guard !released else { return }
        mixer?.removeDeck(id)
    }

    /// Seek to `time` in seconds on the current entry timeline. Clamped to
    /// `0...duration`; ignored when not seekable, no entry is active, or the
    /// position is non-finite. Preserves playing/paused/ready intent and
    /// settles through `.buffering`.
    public func seek(to time: TimeInterval) {
        guard !released,
              let mixer,
              let current = managed,
              let entry = currentEntry,
              time.isFinite,
              isSeekable,
              duration > 0
        else {
            return
        }
        let settleTarget: DeckSeekSettleTarget
        switch state {
        case .playing:
            settleTarget = .playing
        case .paused:
            settleTarget = .paused
        case .ready:
            settleTarget = .ready
        default:
            return
        }
        let clamped = min(max(time, 0), duration)
        let targetFrame = Int64((clamped * sampleRate).rounded())
        clearRateAutomationInternal()
        clearFilterScheduleInternal()

        current.pcmHub.interrupt()
        current.producerTask?.cancel()
        guard let ring = PCMRingBuffer(capacityFrames: mixer.ringCapacity()) else {
            failDeck(
                PlayerError(code: .audioOutput, message: "Could not allocate PCM buffer"),
                entryID: entry.id
            )
            return
        }
        ring.timelineBaseTime = clamped
        ring.timelineDuration = duration
        guard let timeline = DeckTimelineHandle(ring: ring, baseFrame: targetFrame) else {
            failDeck(
                PlayerError(code: .audioOutput, message: "Could not allocate deck timeline"),
                entryID: entry.id
            )
            return
        }
        control.setPlaying(false, startBusFrame: 0)
        let oldTimeline = current.timeline
        control.replaceTimeline(timeline)
        if let oldTimeline {
            mixer.retireTimeline(oldTimeline)
        }

        let token = allocateToken()
        let hub = PCMSourceHub(sampleRate: sampleRate, historyFrames: ring.capacityFrames, playbackRing: ring)
        mixer.registerPCMHub(hub)
        let newManaged = DeckManaged(
            token: token,
            entry: entry,
            ring: ring,
            pcmHub: hub,
            timeline: timeline,
            isSeek: true,
            seekBaseTime: clamped,
            seekStartFrame: targetFrame,
            pendingInitialStartTime: nil,
            shouldPlay: settleTarget == .playing,
            scheduledStartBusFrame: nil,
            settleTarget: settleTarget
        )
        newManaged.resolvedSource = current.resolvedSource
        newManaged.resolvedByteSource = current.resolvedByteSource
        managed = newManaged

        state = .buffering(entryID: entry.id)
        syncClockFrozen(time: clamped, duration: duration)
        emit(.stateChanged(state))
        emit(.progress(progressSnapshot()))

        let producer = PlaybackProducer(
            entry: entry,
            configuration: mixer.configuration,
            sampleRate: sampleRate,
            ring: ring,
            startupFrames: mixer.startupThreshold(capacity: ring.capacityFrames),
            startFrame: targetFrame,
            generation: token,
            initialResolveReason: .initialLoad,
            byteSourceFactory: mixer.byteSourceFactory,
            initialSource: current.resolvedSource,
            initialByteSource: current.resolvedByteSource,
            pcmHub: hub
        ) { [weak self] event, eventToken in
            await self?.handle(event: event, generation: eventToken)
        }
        newManaged.producerTask = Task.detached(priority: .userInitiated) {
            await producer.run()
        }
        mixer.updateTimer()
    }

    // MARK: - Gain envelope

    /// Schedules a sample-level gain envelope. `nil` or an empty envelope
    /// clears automation and returns to scalar `gain`.
    public func setGainEnvelope(_ envelope: DeckGainEnvelope?) {
        guard !released else { return }
        if let envelope, !envelope.points.isEmpty {
            guard let handle = GainScheduleHandle(envelope: envelope) else { return }
            let old = scheduleHandle
            control.setSchedule(handle)
            scheduleHandle = handle
            gainEnvelope = envelope
            if let old {
                mixer?.retireSchedule(old)
            }
        } else {
            setScheduleInternal(nil)
        }
    }

    private func setScheduleInternal(_ schedule: GainScheduleHandle?) {
        let old = scheduleHandle
        control.setSchedule(schedule)
        scheduleHandle = schedule
        gainEnvelope = schedule?.envelope
        if let old {
            mixer?.retireSchedule(old)
        }
    }

    // MARK: - Playback rate schedule

    /// Schedules a pitch-preserving playback-rate step at an absolute mixed-bus
    /// output frame. The step is applied by the render callback at every output
    /// frame whose bus frame is at or after `frame`; multiple steps form an
    /// ascending schedule and a later call at the same bus frame replaces the
    /// earlier step. A step whose frame is already past applies on the next
    /// rendered output frame. Build the schedule before `start(atBusFrame:)` to
    /// set the rate from the deck's first consumed entry frame, or schedule a
    /// restore to `1.0` at a transition end frame.
    ///
    /// Scheduling a discrete step clears any active continuous
    /// `playbackRateRamp`. Scheduled steps are retained across pause/resume but
    /// cleared by `playbackRate = ...`, `seek(to:)`, `prepare`/`load`, `stop()`,
    /// `unload()`, failure, natural end, and `release()`. Scalar
    /// `playbackRate` is retained across `prepare`/`stop`/failure/natural end
    /// until changed explicitly.
    public func setPlaybackRate(_ rate: Float, atBusFrame frame: Int64) {
        guard !released else { return }
        clearRateRampInternal()
        let point = DeckPlaybackRatePoint(busFrame: frame, rate: rate)
        var steps = playbackRateSteps
        if let index = steps.firstIndex(where: { $0.busFrame == point.busFrame }) {
            steps[index] = point
        } else {
            steps.append(point)
            steps.sort { $0.busFrame < $1.busFrame }
        }
        publishRateSteps(steps)
    }

    /// Convenience for `setPlaybackRate(_:atBusFrame:)` using an absolute
    /// mixed-bus time in seconds.
    public func setPlaybackRate(_ rate: Float, atBusTime time: TimeInterval) {
        guard !released else { return }
        guard time.isFinite else {
            setPlaybackRate(rate, atBusFrame: 0)
            return
        }
        let frame = Int64((max(0, time) * sampleRate).rounded())
        setPlaybackRate(rate, atBusFrame: frame)
    }

    /// Clears all scheduled playback-rate automation (discrete
    /// `playbackRateSteps` and any continuous `playbackRateRamp`) without
    /// changing the scalar `playbackRate`.
    public func clearPlaybackRateSchedule() {
        guard !released else { return }
        clearRateAutomationInternal()
    }

    /// Replaces all playback-rate automation with one continuous linear ramp.
    ///
    /// The ramp is evaluated by the render callback at every output frame from
    /// the absolute mixed-bus frame: `startRate` at `startBusFrame`, linear
    /// interpolation per output frame, `endRate` exactly at `endBusFrame`, and
    /// `endRate` held afterward until the ramp is cleared or replaced. A
    /// degenerate ramp with `endBusFrame <= startBusFrame` applies `endRate` as
    /// a step at `startBusFrame`. Before the ramp starts, the scalar
    /// `playbackRate` applies (set it equal to `startRate` for a continuous
    /// handoff). Points already past apply from the next rendered output frame.
    ///
    /// Publishing a ramp clears any discrete `playbackRateSteps` schedule; a
    /// new ramp replaces the previous ramp. The ramp is retained across
    /// pause/resume but cleared by `playbackRate = ...`, any discrete
    /// `setPlaybackRate(_:atBusFrame:)`, `clearPlaybackRateSchedule()`,
    /// `seek(to:)`, `prepare`/`load`, `stop()`, `unload()`, failure, natural
    /// end, and `release()`. To settle a completed ramp whose `endRate` is
    /// `1.0` without a rate discontinuity, call `playbackRate = 1.0` at or
    /// after `endBusFrame`: the setter commits the scalar value before clearing
    /// the ramp, and the effective rate is already `endRate` at that frame.
    public func setPlaybackRateRamp(_ ramp: DeckPlaybackRateRamp) {
        guard !released else { return }
        let normalized = ramp.sanitized()
        guard let handle = RateRampHandle(ramp: normalized) else { return }
        let old = rateRampHandle
        control.setRateRamp(handle)
        rateRampHandle = handle
        playbackRateRamp = normalized
        if let old {
            mixer?.retireRateRamp(old)
        }
        clearRateScheduleInternal()
    }

    /// Clears the continuous playback-rate ramp without changing scalar
    /// `playbackRate`; effective rate returns to the scalar (or any remaining
    /// step schedule, which is normally empty while a ramp is active) from the
    /// next rendered output frame. After a completed ramp, either call
    /// `playbackRate = endRate` instead (preferred) or set scalar
    /// `playbackRate` to the desired rate before clearing.
    public func clearPlaybackRateRamp() {
        guard !released else { return }
        clearRateRampInternal()
    }

    private func publishRateSteps(_ steps: [DeckPlaybackRatePoint]) {
        if steps.isEmpty {
            clearRateScheduleInternal()
            return
        }
        guard let handle = RateScheduleHandle(points: steps) else { return }
        let old = rateScheduleHandle
        control.setRateSchedule(handle)
        rateScheduleHandle = handle
        playbackRateSteps = steps
        if let old {
            mixer?.retireRateSchedule(old)
        }
    }

    private func clearRateScheduleInternal() {
        let old = rateScheduleHandle
        control.setRateSchedule(nil)
        rateScheduleHandle = nil
        playbackRateSteps = []
        if let old {
            mixer?.retireRateSchedule(old)
        }
    }

    private func clearRateRampInternal() {
        let old = rateRampHandle
        control.setRateRamp(nil)
        rateRampHandle = nil
        playbackRateRamp = nil
        if let old {
            mixer?.retireRateRamp(old)
        }
    }

    private func clearRateAutomationInternal() {
        clearRateScheduleInternal()
        clearRateRampInternal()
    }

    // MARK: - Low-pass filter automation

    /// Replaces this deck's low-pass filter automation schedule with `points`.
    ///
    /// Points use absolute mixed-bus output frames. The schedule is normalized
    /// to ascending frame order; duplicate frames keep the last supplied point;
    /// empty input clears the schedule and returns the deck to exact bypass.
    /// Between consecutive finite points cutoff interpolates exponentially
    /// (log-frequency) per output frame; before the first point the deck is
    /// bypassed; after the last point its state is held. Explicit bypass points
    /// fade the wet mix out over a bounded smoothing window ending at the
    /// bypass point and then keep exact dry output; finite runs starting after
    /// bypass fade the wet mix in over the same window from the first finite
    /// point. Scheduling before `start(atBusFrame:)` or while playing applies
    /// at the first rendered frame whose bus frame is at/after the point
    /// (points already past apply on the next rendered frame).
    public func setFilterPoints(_ points: [DeckFilterPoint]) {
        guard !released else { return }
        if points.isEmpty {
            clearFilterScheduleInternal()
            return
        }
        let sanitized = points.map { $0.sanitized() }
        let ordered = sanitized.enumerated().sorted { lhs, rhs in
            if lhs.element.busFrame != rhs.element.busFrame {
                return lhs.element.busFrame < rhs.element.busFrame
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
        var normalized: [DeckFilterPoint] = []
        normalized.reserveCapacity(ordered.count)
        for point in ordered {
            if let last = normalized.last, last.busFrame == point.busFrame {
                normalized[normalized.count - 1] = point
            } else {
                normalized.append(point)
            }
        }
        guard let handle = FilterScheduleHandle(points: normalized) else { return }
        let old = filterScheduleHandle
        control.setFilterSchedule(handle)
        filterScheduleHandle = handle
        filterPoints = normalized
        if let old {
            mixer?.retireFilterSchedule(old)
        }
    }

    /// Clears the filter schedule and returns the deck to exact bypass from
    /// the next rendered output frame.
    public func clearFilterPoints() {
        guard !released else { return }
        clearFilterScheduleInternal()
    }

    private func clearFilterScheduleInternal() {
        let old = filterScheduleHandle
        control.setFilterSchedule(nil)
        filterScheduleHandle = nil
        filterPoints = []
        if let old {
            mixer?.retireFilterSchedule(old)
        }
    }

    // MARK: - Preparation internals

    private func prepareInternal(
        _ entry: AudioEntry,
        initialTime: TimeInterval?,
        shouldPlay: Bool,
        scheduledStartBusFrame: Int64?
    ) {
        guard !released, let mixer, mixer.engine != nil else {
            return
        }
        let previousEntryID = currentEntry?.id
        cancelManagedForReplacement()
        clearRateAutomationInternal()
        clearFilterScheduleInternal()
        currentEntry = entry
        duration = 0
        isSeekable = false
        terminalTime = 0
        terminalFrame = 0
        state = .loading(entryID: entry.id)
        syncClockFrozen(time: 0, duration: 0)

        if previousEntryID != entry.id {
            emit(.currentEntryChanged(entryID: entry.id))
        }
        emit(.stateChanged(state))

        guard entry.source != nil || entry.resolver != nil else {
            failDeck(
                PlayerError(
                    code: .invalidSource,
                    message: "AudioEntry has neither source nor resolver"
                ),
                entryID: entry.id
            )
            return
        }
        guard let ring = PCMRingBuffer(capacityFrames: mixer.ringCapacity()) else {
            failDeck(
                PlayerError(code: .audioOutput, message: "Could not allocate PCM buffer"),
                entryID: entry.id
            )
            return
        }
        ring.timelineBaseTime = 0
        ring.timelineDuration = 0
        guard let timeline = DeckTimelineHandle(ring: ring, baseFrame: 0) else {
            failDeck(
                PlayerError(code: .audioOutput, message: "Could not allocate deck timeline"),
                entryID: entry.id
            )
            return
        }
        control.replaceTimeline(timeline)
        control.setScalarGain(gainStorage)
        control.setPlaybackRate(playbackRateStorage)

        do {
            try mixer.startEngineIfNeeded()
        } catch {
            failDeck(
                PlayerError(
                    code: .audioOutput,
                    message: "Could not start audio output",
                    underlyingDescription: String(describing: error)
                ),
                entryID: entry.id
            )
            return
        }

        let token = allocateToken()
        let hub = PCMSourceHub(sampleRate: sampleRate, historyFrames: ring.capacityFrames, playbackRing: ring)
        mixer.registerPCMHub(hub)
        let newManaged = DeckManaged(
            token: token,
            entry: entry,
            ring: ring,
            pcmHub: hub,
            timeline: timeline,
            isSeek: false,
            seekBaseTime: 0,
            seekStartFrame: 0,
            pendingInitialStartTime: initialTime,
            shouldPlay: shouldPlay,
            scheduledStartBusFrame: scheduledStartBusFrame,
            settleTarget: .ready
        )
        managed = newManaged

        let producer = PlaybackProducer(
            entry: entry,
            configuration: mixer.configuration,
            sampleRate: sampleRate,
            ring: ring,
            startupFrames: mixer.startupThreshold(capacity: ring.capacityFrames),
            startFrame: 0,
            initialStartTime: initialTime,
            generation: token,
            initialResolveReason: .initialLoad,
            byteSourceFactory: mixer.byteSourceFactory,
            pcmHub: hub
        ) { [weak self] event, eventToken in
            await self?.handle(event: event, generation: eventToken)
        }
        newManaged.producerTask = Task.detached(priority: .userInitiated) {
            await producer.run()
        }
        mixer.updateTimer()
    }

    private func cancelManagedForReplacement() {
        if let managed {
            managed.pcmHub.interrupt()
            managed.producerTask?.cancel()
            managed.producerTask = nil
        }
        control.replaceTimeline(nil)
        if let oldTimeline = managed?.timeline {
            mixer?.retireTimeline(oldTimeline)
            managed?.timeline = nil
        }
        managed = nil
        setScheduleInternal(nil)
    }

    private func detachManagedNow() {
        guard let managed else { return }
        managed.pcmHub.interrupt()
        managed.producerTask?.cancel()
        managed.producerTask = nil
        control.replaceTimeline(nil)
        if let timeline = managed.timeline {
            mixer?.retireTimeline(timeline)
            managed.timeline = nil
        }
        self.managed = nil
    }

    private func detachManagedIfIdle() {
        guard managed != nil, !control.consuming else { return }
        detachManagedNow()
    }

    private func allocateToken() -> UInt64 {
        nextTokenGenerator &+= 1
        return nextTokenGenerator
    }

    // MARK: - Start/resume internals

    private func requestPlay(scheduledStartBusFrame: Int64?) {
        guard !released, let mixer else { return }
        switch state {
        case .ready, .paused:
            guard let managed else { return }
            do {
                try mixer.startEngineIfNeeded()
            } catch {
                failDeck(
                    PlayerError(
                        code: .audioOutput,
                        message: "Could not start audio output",
                        underlyingDescription: String(describing: error)
                    ),
                    entryID: managed.entry.id
                )
                return
            }
            beginPlaying(managed, scheduledStartBusFrame: scheduledStartBusFrame)
            mixer.updateTimer()
        case .loading, .buffering:
            guard let managed else { return }
            managed.shouldPlay = true
            managed.scheduledStartBusFrame = scheduledStartBusFrame
        case .playing:
            if let scheduledStartBusFrame, let managed,
               scheduledStartBusFrame > mixer.currentBusFrame() {
                managed.scheduledStartBusFrame = scheduledStartBusFrame
            }
        default:
            return
        }
    }

    private func beginPlaying(_ managed: DeckManaged, scheduledStartBusFrame: Int64?) {
        guard let mixer else { return }
        let currentBus = mixer.currentBusFrame()
        let targetBus = scheduledStartBusFrame ?? currentBus
        let isFutureScheduled = scheduledStartBusFrame != nil && targetBus > currentBus
        control.setPlaying(true, startBusFrame: targetBus)
        managed.shouldPlay = true
        managed.scheduledStartBusFrame = nil
        managed.pauseSettled = false
        state = .playing(entryID: managed.entry.id)
        let clockRate = Double(DeckPlaybackRateRange.clamp(playbackRateStorage))
        if isFutureScheduled {
            syncClockFrozen(time: currentTime, duration: duration)
            DRPlayerClockSetPlaybackRate(control.clockHandle, clockRate)
            DRPlayerClockSetAdvancingAllowed(control.clockHandle, 1)
        } else {
            syncClockAdvancing(time: currentTime, duration: duration)
        }
        emit(.stateChanged(state))
        mixer.updateTimer()
    }

    // MARK: - Producer events

    private func handle(event: PipelineEvent, generation: UInt64) {
        guard !released, let managed, managed.token == generation else { return }
        switch event {
        case .opened(
            let openedDuration,
            let seekable,
            _,
            let source,
            let byteSource
        ):
            managed.duration = max(0, openedDuration)
            managed.isSeekable = seekable
            managed.resolvedSource = source
            managed.resolvedByteSource = byteSource
            if let requested = managed.pendingInitialStartTime {
                managed.pendingInitialStartTime = nil
                if managed.isSeekable, managed.duration > 0 {
                    let clamped = min(max(requested, 0), managed.duration)
                    if clamped > 0 {
                        managed.seekBaseTime = clamped
                        managed.seekStartFrame = Int64((clamped * sampleRate).rounded())
                    }
                }
            }
            managed.ring.timelineBaseTime = managed.seekBaseTime
            managed.ring.timelineDuration = managed.duration
            if let oldTimeline = managed.timeline,
               oldTimeline.baseFrame != managed.seekStartFrame,
               let newTimeline = DeckTimelineHandle(
                   ring: managed.ring,
                   baseFrame: managed.seekStartFrame
               ) {
                control.replaceTimeline(newTimeline)
                managed.timeline = newTimeline
                mixer?.retireTimeline(oldTimeline)
            }
            duration = managed.duration
            isSeekable = managed.isSeekable
            syncClockFrozen(time: currentTime, duration: duration)
        case .startupReady:
            managed.startupReady = true
            flushPendingMetadata(for: managed)
            if managed.shouldPlay {
                beginPlaying(
                    managed,
                    scheduledStartBusFrame: managed.scheduledStartBusFrame
                )
                emit(.progress(progressSnapshot()))
            } else if managed.isSeek && managed.settleTarget == .paused {
                state = .paused(entryID: managed.entry.id)
                syncClockFrozen(time: currentTime, duration: duration)
                emit(.progress(progressSnapshot()))
                emit(.stateChanged(state))
                mixer?.updateTimer()
            } else {
                state = .ready(entryID: managed.entry.id)
                syncClockFrozen(time: currentTime, duration: duration)
                emit(.progress(progressSnapshot()))
                emit(.stateChanged(state))
                mixer?.updateTimer()
            }
        case .retrying(_, _, _):
            if case .playing(let entryID) = state {
                state = .buffering(entryID: entryID)
                emit(.stateChanged(state))
            }
        case .resumed:
            if case .buffering(let entryID) = state,
               managed.startupReady,
               managed.shouldPlay {
                state = .playing(entryID: entryID)
                syncClockAdvancing(time: currentTime, duration: duration)
                emit(.stateChanged(state))
            }
        case .failed(let error):
            failDeck(error, entryID: managed.entry.id)
        case .finished(let frames):
            managed.producerFinished = true
            managed.totalDecodedFrames = max(0, frames)
            if case .playing = state, managed.producerFinished,
               control.mediaPositionFrames >= Double(managed.totalDecodedFrames) - 1e-6 {
                _ = maybeFinishNaturalEnd(managed)
            }
        case .metadata(let fields):
            if state.isAudibleOrReady {
                emit(.metadata(fields))
            } else {
                if managed.pendingMetadata.count >= 128 {
                    managed.pendingMetadata.removeFirst()
                }
                managed.pendingMetadata.append(fields)
            }
        }
    }

    private func flushPendingMetadata(for managed: DeckManaged) {
        guard !managed.pendingMetadata.isEmpty else { return }
        let pending = managed.pendingMetadata
        managed.pendingMetadata.removeAll(keepingCapacity: true)
        for fields in pending {
            emit(.metadata(fields))
        }
    }

    // MARK: - End, failure, and progress

    private func maybeFinishNaturalEnd(_ managed: DeckManaged) -> Bool {
        guard case .playing(let entryID) = state else { return false }
        let mediaFrames = max(0, control.mediaPositionFrames)
        let exhausted = control.naturalEnded
            || (managed.producerFinished &&
                mediaFrames >= Double(managed.totalDecodedFrames) - 1e-6)
        guard exhausted, managed.startupReady else { return false }
        finishNaturalEnd(managed, entryID: entryID)
        return true
    }

    private func finishNaturalEnd(_ managed: DeckManaged, entryID: String) {
        let mediaFrames = max(0, control.mediaPositionFrames)
        var finalTime = managed.seekBaseTime + mediaFrames / sampleRate
        if managed.duration > 0 {
            finalTime = min(finalTime, managed.duration)
        }
        finalTime = max(0, finalTime)
        let finalFrame = managed.seekStartFrame + Int64(mediaFrames.rounded(.down))
        let finalSnapshot = DeckProgress(
            currentTime: finalTime,
            duration: duration,
            bufferedTime: nil,
            renderedFrame: finalFrame
        )
        terminalTime = finalTime
        terminalFrame = finalFrame
        detachManagedNow()
        setScheduleInternal(nil)
        clearRateAutomationInternal()
        clearFilterScheduleInternal()
        state = .ended(entryID: entryID)
        syncClockFrozen(time: finalTime, duration: duration)
        emit(.progress(finalSnapshot))
        emit(.stateChanged(state))
        emit(.ended(entryID: entryID))
        mixer?.updateTimer()
    }

    private func failDeck(_ error: PlayerError, entryID: String?) {
        guard case .failed = state else {
            let failedID = entryID ?? currentEntry?.id
            let snapshot = progressSnapshot()
            managed?.pcmHub.interrupt()
            managed?.producerTask?.cancel()
            managed?.producerTask = nil
            managed?.shouldPlay = false
            managed?.scheduledStartBusFrame = nil
            control.setPlaying(false, startBusFrame: 0)
            setScheduleInternal(nil)
            clearRateAutomationInternal()
            clearFilterScheduleInternal()
            terminalTime = currentTime
            terminalFrame = renderedFrame
            state = .failed(entryID: failedID, error: error)
            syncClockFrozen(time: terminalTime, duration: duration)
            emit(.progress(snapshot))
            emit(.stateChanged(state))
            emit(.failed(entryID: failedID, error: error))
            if !control.consuming {
                detachManagedNow()
            }
            mixer?.updateTimer()
            return
        }
    }

    func failForOutputUnavailable(_ description: String) {
        guard !released else { return }
        guard case .failed = state else {
            let error = PlayerError(
                code: .audioOutput,
                message: "Audio output route is unavailable",
                underlyingDescription: description
            )
            failDeck(error, entryID: currentEntry?.id)
            return
        }
    }

    func progressTick() {
        guard !released else { return }
        if let managed {
            if case .playing = state {
                if !maybeFinishNaturalEnd(managed) {
                    if control.lastRenderUnderrun,
                       managed.shouldPlay,
                       control.consuming {
                        state = .buffering(entryID: managed.entry.id)
                        emit(.stateChanged(state))
                    } else {
                        emit(.progress(progressSnapshot()))
                    }
                }
            } else if case .buffering(let entryID) = state,
                      managed.startupReady,
                      managed.shouldPlay,
                      control.consuming,
                      !control.lastRenderUnderrun {
                state = .playing(entryID: entryID)
                syncClockAdvancing(time: currentTime, duration: duration)
                emit(.stateChanged(state))
            } else if case .paused = state,
                      !control.consuming,
                      !managed.pauseSettled {
                managed.pauseSettled = true
                syncClockFrozen(time: currentTime, duration: duration)
                emit(.progress(progressSnapshot()))
            }
        }
        switch state {
        case .stopped, .failed:
            if managed != nil, !control.consuming {
                detachManagedNow()
                mixer?.updateTimer()
            }
        default:
            break
        }
    }

    var needsProgressTimer: Bool {
        guard !released else { return false }
        switch state {
        case .loading, .ready, .buffering, .playing, .paused:
            return true
        case .idle, .stopped, .ended, .failed:
            return managed != nil && control.consuming
        }
    }

    private func progressSnapshot() -> DeckProgress {
        DeckProgress(
            currentTime: currentTime,
            duration: duration,
            bufferedTime: bufferedTime,
            renderedFrame: renderedFrame
        )
    }

    // MARK: - Clock and events

    private func syncClockFrozen(time: TimeInterval, duration: TimeInterval) {
        writeClockControl(
            renderedTime: time,
            duration: duration,
            isAdvancing: false,
            playbackRate: 1.0
        )
    }

    private func syncClockAdvancing(time: TimeInterval, duration: TimeInterval) {
        writeClockControl(
            renderedTime: time,
            duration: duration,
            isAdvancing: true,
            playbackRate: Double(DeckPlaybackRateRange.clamp(playbackRateStorage))
        )
    }

    private func writeClockControl(
        renderedTime: TimeInterval,
        duration: TimeInterval,
        isAdvancing: Bool,
        playbackRate: Double
    ) {
        let sanitizedTime = renderedTime.isFinite ? max(0, renderedTime) : 0
        let sanitizedDuration = duration.isFinite ? max(0, duration) : 0
        let clampedTime: TimeInterval
        if sanitizedDuration > 0 {
            clampedTime = min(sanitizedTime, sanitizedDuration)
        } else {
            clampedTime = sanitizedTime
        }
        let hostTime = mixer?.engine?.currentHostTime() ?? 0
        DRPlayerClockSetPlaybackRate(control.clockHandle, playbackRate)
        if isAdvancing {
            DRPlayerClockSetAdvancingAllowed(control.clockHandle, 1)
        } else {
            DRPlayerClockSetAdvancingAllowed(control.clockHandle, 0)
        }
        DRPlayerClockPublishControl(
            control.clockHandle,
            clampedTime,
            hostTime,
            sanitizedDuration,
            isAdvancing ? playbackRate : 0,
            isAdvancing ? 1 : 0
        )
    }

    func pumpPlaybackSpoolIfNeeded() {
        guard !released, let managed else { return }
        managed.pcmHub.pumpPlaybackSpoolIfNeeded()
    }

    func pcmSourceInfo(forEntryID id: String) -> DabPCMSourceInfo? {
        guard !released,
              currentEntry?.id == id,
              let managed,
              managed.entry.id == id
        else {
            return nil
        }
        return managed.pcmHub.sourceInfo
    }

    func makePCMReader(
        forEntryID id: String,
        options: DabPCMReaderOptions
    ) -> DabPCMReader? {
        guard !released,
              currentEntry?.id == id,
              let managed,
              managed.entry.id == id
        else {
            return nil
        }
        return DabPCMReader(
            channel: managed.pcmHub.attach(options: options),
            session: nil
        )
    }

    private func emit(_ event: DeckEvent) {
        mixer?.emit(deckID: id, event: event)
    }

    // MARK: - Mixer lifecycle

    func performRelease() {
        guard !released else { return }
        released = true
        detachManagedNow()
        setScheduleInternal(nil)
        clearRateAutomationInternal()
        clearFilterScheduleInternal()
        control.setPlaying(false, startBusFrame: 0)
        state = .idle
        currentEntry = nil
        duration = 0
        isSeekable = false
        terminalTime = 0
        terminalFrame = 0
        syncClockFrozen(time: 0, duration: 0)
    }
}

private extension DeckState {
    var isAudibleOrReady: Bool {
        switch self {
        case .ready, .playing, .paused, .buffering:
            return true
        default:
            return false
        }
    }
}
