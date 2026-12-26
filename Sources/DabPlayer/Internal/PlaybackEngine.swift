import AVFoundation
import CDabPlayerRing
import Foundation
#if os(macOS)
import CoreAudio
#endif

enum PlaybackEngineMode: Sendable {
    case realtime
    case manualRendering
}

enum PlaybackEngineError: Error, CustomStringConvertible, Sendable {
    case formatCreationFailed
    case bufferCreationFailed
    case routerCreationFailed
    case clockCreationFailed
    case engineStartFailed(String)
    case manualRenderingFailed(String)

    var description: String {
        switch self {
        case .formatCreationFailed: return "failed to create stereo output format"
        case .bufferCreationFailed: return "failed to allocate audio buffer"
        case .routerCreationFailed: return "failed to allocate ring router"
        case .clockCreationFailed: return "failed to allocate playback clock"
        case .engineStartFailed(let reason): return "AVAudioEngine failed to start: \(reason)"
        case .manualRenderingFailed(let reason): return "manual rendering failed: \(reason)"
        }
    }
}

struct PlaybackEngineClockSnapshot: Sendable {
    let renderedTime: TimeInterval
    let referenceHostTime: TimeInterval
    let duration: TimeInterval
    let playbackRate: Double
    let isAdvancing: Bool
    let outputLatency: TimeInterval
}

struct StereoSamples: Sendable {
    var left: [Float]
    var right: [Float]

    var frameCount: Int { min(left.count, right.count) }
}

/// Owns AVAudioEngine and the AVAudioSourceNode pull graph. The render block
/// reads planar stereo Float32 PCM directly from the C SPSC ring with no locks,
/// allocations, or actor hops.
final class PlaybackEngine: @unchecked Sendable {
    let engine = AVAudioEngine()
    let format: AVAudioFormat
    let sampleRate: Double
    let isManualRendering: Bool

    private let maximumFrameCount: AVAudioFrameCount = 4_096
    private var sourceNode: AVAudioSourceNode?
    let router: PCMRingRouter
    private let timePitch = AVAudioUnitTimePitch()
    private let equalizer = AVAudioUnitEQ(numberOfBands: PlayerEffectLimits.maxEqualizerBands)
    private var timePitchAttached = false
    private var timePitchConnected = false
    private var equalizerAttached = false
    private var equalizerConnected = false
    private var equalizerBands: [EqualizerBand] = []
    private var equalizerPreampGain: Float = 0
    private var customUnits: [AVAudioUnit] = []
    private var customUnitsConnected = false
    private var audioTapHandler: AudioFrameTap?
    private var audioTapInstalled = false
    private var manualModeEnabled = false
    private var rateStorage: Float = 1.0
    private var volumeStorage: Float = 1.0
    private var configurationObserver: NSObjectProtocol?
    #if os(iOS)
    private var routeChangeObserver: NSObjectProtocol?
    #endif
    private var shouldBeRunning = false
    private var routeRestartGeneration: UInt64 = 0
    private let hostTimeScale: Double
    private let clockHandle: OpaquePointer
    private var lastOutputLatencyRefreshHostTime: TimeInterval = 0

    /// Invoked off the audio render callback before a manual-rendering step
    /// (used for deterministic playback spool top-up).
    var onManualRender: (@Sendable () -> Void)?
    /// Called off the render path when an intended engine restart fails.
    var onOutputFailure: (@Sendable (String) -> Void)?
    /// Internal test seams for simulating restart failures without hardware.
    var routeRestartMaxRetries = 20
    var routeRestartRetryDelay: TimeInterval = 0.1
    var testStartFailure: (@Sendable () -> String?)?

    init(sampleRate: Double?, mode: PlaybackEngineMode) throws {
        self.isManualRendering = mode == .manualRendering
        let resolvedSampleRate: Double
        if let sampleRate, sampleRate > 0 {
            resolvedSampleRate = sampleRate
        } else if mode == .manualRendering {
            resolvedSampleRate = 44_100
        } else {
            let hardwareRate = engine.outputNode.inputFormat(forBus: 0).sampleRate
            resolvedSampleRate = hardwareRate > 0 ? hardwareRate : 44_100
        }
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: resolvedSampleRate,
            channels: 2
        ) else {
            throw PlaybackEngineError.formatCreationFailed
        }
        guard let router = PCMRingRouter() else {
            throw PlaybackEngineError.routerCreationFailed
        }
        guard let clock = DRPlayerClockCreate() else {
            throw PlaybackEngineError.clockCreationFailed
        }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let scale = Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000.0
        self.hostTimeScale = scale > 0 ? scale : 1.0 / 1_000_000_000.0
        self.clockHandle = clock
        self.format = format
        self.sampleRate = resolvedSampleRate
        self.router = router
        DRPlayerClockSetPlaybackRate(clock, 1.0)
        DRPlayerClockSetAdvancingAllowed(clock, 0)
        let initialLatency = self.computeOutputLatency()
        DRPlayerClockSetOutputLatency(clock, initialLatency)
        self.publishClockControl(
            renderedTime: 0,
            hostTime: self.currentHostTime(),
            duration: 0,
            playbackRate: 0,
            isAdvancing: false
        )
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                self?.handleConfigurationChange()
            }
        }
        #if os(iOS)
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                self?.refreshOutputLatency(force: true)
            }
        }
        #endif
    }

    deinit {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        #if os(iOS)
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
        #endif
        engine.stop()
        DRPlayerClockDestroy(clockHandle)
    }

    func activate(ring: PCMRingBuffer) throws {
        shouldBeRunning = false
        routeRestartGeneration &+= 1
        engine.stop()
        disconnectGraphConnections()
        if let oldNode = sourceNode {
            engine.detach(oldNode)
            sourceNode = nil
        }
        if volumeStorage != 1.0 {
            engine.mainMixerNode.outputVolume = volumeStorage
        }
        let activeRouter = router
        activeRouter.setNext(nil)
        activeRouter.setCurrent(ring)
        resetClockTimeline(
            renderedTime: ring.timelineBaseTime,
            duration: ring.timelineDuration
        )

        let clock = clockHandle
        let tickScale = hostTimeScale
        let renderedSampleRate = sampleRate
        let node = AVAudioSourceNode(format: format) { _, timestamp, frameCount, audioBufferList -> OSStatus in
            let generation = DRPlayerClockControlGeneration(clock)
            let requested = Int(frameCount)
            var didUnderrun = false
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            if buffers.count < 2
                || buffers[0].mData == nil
                || buffers[1].mData == nil {
                didUnderrun = true
                activeRouter.setLastRenderUnderrun(true)
            } else {
                let leftData = buffers[0].mData!
                let rightData = buffers[1].mData!
                let left = leftData.assumingMemoryBound(to: Float.self)
                let right = rightData.assumingMemoryBound(to: Float.self)
                let read = activeRouter.read(left: left, right: right, frameCount: requested)
                if read < requested {
                    let missing = (requested - read) * MemoryLayout<Float>.size
                    memset(left + read, 0, missing)
                    memset(right + read, 0, missing)
                    activeRouter.setLastRenderUnderrun(true)
                    didUnderrun = true
                } else {
                    activeRouter.setLastRenderUnderrun(false)
                }
            }

            let framesRead = activeRouter.framesRead
            let renderedTime = max(
                0,
                activeRouter.currentTimelineBaseTime
                    + Double(framesRead) / renderedSampleRate
            )
            let hostTime: TimeInterval
            if timestamp.pointee.mFlags.contains(.hostTimeValid),
               timestamp.pointee.mHostTime != 0 {
                hostTime = Double(timestamp.pointee.mHostTime) * tickScale
            } else {
                hostTime = Double(mach_absolute_time()) * tickScale
            }
            let allowed = DRPlayerClockAdvancingAllowed(clock) != 0
            let preferredRate = DRPlayerClockPlaybackRate(clock)
            let isAdvancing = allowed && !didUnderrun
            DRPlayerClockPublishRenderAnchor(
                clock,
                generation,
                renderedTime,
                hostTime,
                max(0, activeRouter.currentTimelineDuration),
                isAdvancing ? preferredRate : 0,
                isAdvancing ? 1 : 0
            )
            return noErr
        }

        engine.attach(node)
        sourceNode = node
        configureGraphConnections()

        if isManualRendering, !manualModeEnabled {
            try engine.enableManualRenderingMode(
                .offline,
                format: format,
                maximumFrameCount: maximumFrameCount
            )
            manualModeEnabled = true
        }
        engine.mainMixerNode.outputVolume = volumeStorage
        engine.prepare()
        if audioTapHandler != nil {
            installTapIfNeeded()
        }
    }

    private func disconnectGraphConnections() {
        if let sourceNode {
            engine.disconnectNodeOutput(sourceNode)
        }
        if timePitchConnected {
            engine.disconnectNodeOutput(timePitch)
            timePitchConnected = false
        }
        if equalizerConnected {
            engine.disconnectNodeOutput(equalizer)
            equalizerConnected = false
        }
        if customUnitsConnected {
            for unit in customUnits {
                engine.disconnectNodeOutput(unit)
            }
            customUnitsConnected = false
        }
    }

    private func configureGraphConnections() {
        guard let sourceNode else { return }
        var previous: AVAudioNode = sourceNode
        if rateStorage != 1.0 {
            if !timePitchAttached {
                engine.attach(timePitch)
                timePitchAttached = true
            }
            timePitch.rate = rateStorage
            engine.connect(sourceNode, to: timePitch, format: format)
            previous = timePitch
            timePitchConnected = true
        }
        if !equalizerBands.isEmpty {
            if !equalizerAttached {
                engine.attach(equalizer)
                equalizerAttached = true
            }
            applyEqualizerBands()
            engine.connect(previous, to: equalizer, format: format)
            previous = equalizer
            equalizerConnected = true
        }
        if !customUnits.isEmpty {
            for unit in customUnits {
                engine.connect(previous, to: unit, format: format)
                previous = unit
            }
            customUnitsConnected = true
        }
        engine.connect(previous, to: engine.mainMixerNode, format: format)
    }

    private func applyEqualizerBands() {
        equalizer.globalGain = equalizerPreampGain
        let bands = equalizer.bands
        for index in 0..<bands.count {
            let band = bands[index]
            if index < equalizerBands.count {
                let configuration = equalizerBands[index]
                band.filterType = .parametric
                band.frequency = configuration.frequency
                band.bandwidth = configuration.bandwidth
                band.gain = configuration.gain
                band.bypass = !configuration.isEnabled
            } else {
                band.bypass = true
            }
        }
    }

    private func rewireGraphPreservingState() {
        guard sourceNode != nil else { return }
        routeRestartGeneration &+= 1
        let wasRunning = engine.isRunning || shouldBeRunning
        if wasRunning {
            engine.stop()
        }
        disconnectGraphConnections()
        configureGraphConnections()
        engine.mainMixerNode.outputVolume = volumeStorage
        engine.prepare()
        if wasRunning {
            do {
                try startHardwareEngine()
                shouldBeRunning = true
            } catch {
                reportOutputFailure("Failed to restart audio output after graph change: \(error)")
            }
        } else {
            shouldBeRunning = false
        }
    }

    /// Internal observation: whether a source node is installed and can be
    /// retargeted to a new ring without rebuilding the audio graph.
    var hasActiveSourceNode: Bool {
        sourceNode != nil
    }

    /// Internal test observation: identity of the installed source node.
    var sourceNodeIdentifier: ObjectIdentifier? {
        sourceNode.map { ObjectIdentifier($0) }
    }

    /// Swaps the ring the existing render callback reads without stopping or
    /// reconfiguring AVAudioEngine. The caller must keep the retired ring alive
    /// while a render callback could still be reading it.
    func retargetCurrentRing(_ ring: PCMRingBuffer) {
        router.setNext(nil)
        router.setCurrent(ring)
        resetClockTimeline(
            renderedTime: ring.timelineBaseTime,
            duration: ring.timelineDuration
        )
    }

    func startIfNeeded() throws {
        if engine.isRunning {
            shouldBeRunning = true
            return
        }
        try start()
    }

    func start() throws {
        do {
            try startHardwareEngine()
            shouldBeRunning = true
        } catch {
            throw PlaybackEngineError.engineStartFailed(String(describing: error))
        }
    }

    private func startHardwareEngine() throws {
        if let testStartFailure, let message = testStartFailure() {
            throw NSError(
                domain: "DabPlayerTest",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }
        try engine.start()
        refreshOutputLatency(force: true)
    }

    private func reportOutputFailure(_ description: String) {
        shouldBeRunning = false
        routeRestartGeneration &+= 1
        onOutputFailure?(description)
    }

    func simulateConfigurationChangeForTesting() {
        handleConfigurationChange()
    }

    func pause() {
        shouldBeRunning = false
        routeRestartGeneration &+= 1
        engine.pause()
    }

    func resume() throws {
        try start()
    }

    func stop() {
        shouldBeRunning = false
        routeRestartGeneration &+= 1
        engine.stop()
    }

    /// The system stops an `AVAudioEngine` and posts a configuration-change
    /// notification when the default output route or its sample rate changes.
    /// If playback was intended to be running, restart the engine on the new
    /// route; output-node rate conversion handles a hardware rate change while
    /// the source graph keeps its configured PCM format.
    private func handleConfigurationChange() {
        refreshOutputLatency(force: true)
        guard shouldBeRunning, sourceNode != nil, !engine.isRunning else { return }
        routeRestartGeneration &+= 1
        attemptRouteRestart(generation: routeRestartGeneration, attempt: 0)
    }

    private func attemptRouteRestart(generation: UInt64, attempt: Int) {
        let delay: TimeInterval = attempt == 0
            ? min(0.05, routeRestartRetryDelay)
            : routeRestartRetryDelay
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self,
                  self.shouldBeRunning,
                  !self.engine.isRunning,
                  self.routeRestartGeneration == generation,
                  self.sourceNode != nil
            else {
                return
            }
            self.engine.prepare()
            do {
                try self.startHardwareEngine()
            } catch {
                if attempt < self.routeRestartMaxRetries {
                    self.attemptRouteRestart(generation: generation, attempt: attempt + 1)
                } else {
                    self.reportOutputFailure(
                        "Failed to restart audio output after route change: \(error)"
                    )
                }
            }
        }
    }

    func setVolume(_ value: Float) {
        volumeStorage = min(max(value, 0), 1)
        engine.mainMixerNode.outputVolume = volumeStorage
    }

    func setRate(_ value: Float) {
        let clamped = min(max(value.isFinite ? value : 1.0, 0.25), 4.0)
        guard clamped != rateStorage else { return }
        let previous = rateStorage
        rateStorage = clamped
        updateClockPlaybackRate(Double(clamped))
        if sourceNode != nil, previous != 1.0, clamped != 1.0, timePitchConnected {
            // Non-structural rate change: update the time-pitch unit in place.
            timePitch.rate = clamped
            return
        }
        rewireGraphPreservingState()
    }

    /// Sets parametric equalizer bands; an empty array disables the EQ node
    /// and restores the direct signal path.
    func setEqualizerBands(_ bands: [EqualizerBand]) {
        let clamped = Array(bands.prefix(PlayerEffectLimits.maxEqualizerBands))
        guard clamped != equalizerBands else { return }
        equalizerBands = clamped
        if sourceNode != nil, equalizerConnected, !clamped.isEmpty {
            // Non-structural EQ change: update the existing bands in place.
            applyEqualizerBands()
            return
        }
        rewireGraphPreservingState()
    }

    /// Sets the overall equalizer gain in decibels, clamped to
    /// `-24...24`; non-finite input becomes zero. It applies whenever the
    /// equalizer bands are non-empty and the equalizer node is connected.
    func setEqualizerPreampGain(_ value: Float) {
        let clamped = Self.clampEqualizerGain(value)
        guard clamped != equalizerPreampGain else { return }
        equalizerPreampGain = clamped
        if equalizerConnected {
            equalizer.globalGain = clamped
        }
    }

    static func clampEqualizerGain(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        let limit = PlayerEffectLimits.maxEqualizerGain
        return min(max(value, -limit), limit)
    }

    /// Replaces host-provided effect units in the chain after the built-in
    /// time-pitch/equalizer nodes and before the main mixer. Units are attached
    /// to this engine while installed; removing them detaches them.
    func setCustomAudioUnits(_ units: [AVAudioUnit]) {
        let oldIDs = customUnits.map { ObjectIdentifier($0) }
        let newIDs = units.map { ObjectIdentifier($0) }
        guard oldIDs != newIDs else { return }

        let oldSet = Set(oldIDs)
        let newSet = Set(newIDs)
        if sourceNode == nil {
            for old in customUnits where !newSet.contains(ObjectIdentifier(old)) {
                engine.detach(old)
            }
            for unit in units where !oldSet.contains(ObjectIdentifier(unit)) {
                engine.attach(unit)
            }
            customUnits = units
            return
        }

        routeRestartGeneration &+= 1
        let wasRunning = engine.isRunning || shouldBeRunning
        if wasRunning {
            engine.stop()
        }
        disconnectGraphConnections()
        for old in customUnits where !newSet.contains(ObjectIdentifier(old)) {
            engine.detach(old)
        }
        for unit in units where !oldSet.contains(ObjectIdentifier(unit)) {
            engine.attach(unit)
        }
        customUnits = units
        configureGraphConnections()
        engine.mainMixerNode.outputVolume = volumeStorage
        engine.prepare()
        if wasRunning {
            do {
                try startHardwareEngine()
                shouldBeRunning = true
            } catch {
                reportOutputFailure(
                    "Failed to restart audio output after custom effect change: \(error)"
                )
            }
        } else {
            shouldBeRunning = false
        }
    }

    /// Installs or removes the mixed-output frame tap. The handler is called on
    /// the tap queue with pointers valid only for the callback duration.
    func setAudioTap(_ handler: AudioFrameTap?) {
        audioTapHandler = handler
        guard sourceNode != nil else { return }
        if handler == nil {
            removeTapIfInstalled()
        } else {
            if audioTapInstalled {
                removeTapIfInstalled()
            }
            installTapIfNeeded()
        }
    }

    private func installTapIfNeeded() {
        guard !audioTapInstalled, let handler = audioTapHandler else { return }
        let tapSampleRate = format.sampleRate
        engine.mainMixerNode.installTap(
            onBus: 0,
            bufferSize: 2_048,
            format: format
        ) { buffer, _ in
            guard let channels = buffer.floatChannelData else { return }
            let frameCount = Int(buffer.frameLength)
            guard frameCount > 0 else { return }
            let left = UnsafePointer(channels[0])
            let right = UnsafePointer(channels[1])
            handler(left, right, frameCount, tapSampleRate)
        }
        audioTapInstalled = true
    }

    private func removeTapIfInstalled() {
        guard audioTapInstalled else { return }
        engine.mainMixerNode.removeTap(onBus: 0)
        audioTapInstalled = false
    }

    /// Sets the preloaded next ring for gapless handoff; nil clears it.
    func setNextRing(_ ring: PCMRingBuffer?) {
        router.setNext(ring)
    }

    /// Clears ring references after the engine has been stopped so retired
    /// rings can be released safely.
    func clearRingsForStop() {
        router.setNext(nil)
        router.setCurrent(nil)
    }

    /// Handle of the ring currently read by the render callback, for main-actor
    /// reconciliation of audible entry switches.
    var routerCurrentHandle: OpaquePointer? {
        router.currentHandle
    }

    func promoteNextIfReady() -> Bool {
        router.promoteNextIfReady()
    }

    var framesRead: UInt64 {
        router.framesRead
    }

    var framesWritten: UInt64 {
        router.framesWritten
    }

    var lastRenderUnderrun: Bool {
        router.lastRenderUnderrun
    }

    func renderOffline(maxFrames: Int) throws -> StereoSamples {
        guard isManualRendering else {
            throw PlaybackEngineError.manualRenderingFailed("offline rendering requires manual mode")
        }
        guard maxFrames > 0 else {
            return StereoSamples(left: [], right: [])
        }
        onManualRender?()
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: engine.manualRenderingFormat,
            frameCapacity: AVAudioFrameCount(maxFrames)
        ) else {
            throw PlaybackEngineError.bufferCreationFailed
        }
        var attempts = 0
        while true {
            let status: AVAudioEngineManualRenderingStatus
            do {
                status = try engine.renderOffline(AVAudioFrameCount(maxFrames), to: buffer)
            } catch {
                throw PlaybackEngineError.manualRenderingFailed(String(describing: error))
            }
            switch status {
            case .success:
                let count = Int(buffer.frameLength)
                guard count > 0, let channels = buffer.floatChannelData else {
                    return StereoSamples(left: [], right: [])
                }
                let left = Array(UnsafeBufferPointer(start: channels[0], count: count))
                let right = Array(UnsafeBufferPointer(start: channels[1], count: count))
                return StereoSamples(left: left, right: right)
            case .cannotDoInCurrentContext:
                attempts += 1
                if attempts > 100 {
                    throw PlaybackEngineError.manualRenderingFailed(
                        "renderOffline kept returning cannotDoInCurrentContext"
                    )
                }
                usleep(100)
            case .insufficientDataFromInputNode:
                return StereoSamples(left: [], right: [])
            case .error:
                throw PlaybackEngineError.manualRenderingFailed("renderOffline returned .error")
            @unknown default:
                throw PlaybackEngineError.manualRenderingFailed("unknown render status \(status.rawValue)")
            }
        }
    }

    // MARK: - Playback clock

    func currentHostTime() -> TimeInterval {
        Double(mach_absolute_time()) * hostTimeScale
    }

    func currentClockSnapshot() -> PlaybackEngineClockSnapshot {
        var snapshot = DRPlayerClockSnapshot()
        DRPlayerClockRead(clockHandle, &snapshot)
        return PlaybackEngineClockSnapshot(
            renderedTime: snapshot.renderedTime,
            referenceHostTime: snapshot.referenceHostTime,
            duration: snapshot.duration,
            playbackRate: snapshot.playbackRate,
            isAdvancing: snapshot.isAdvancing != 0,
            outputLatency: max(0, DRPlayerClockOutputLatency(clockHandle))
        )
    }

    /// Resets the clock to an explicit timeline position with a frozen anchor.
    /// Used on ring activation, seek, stop, and entry transitions.
    func resetClockTimeline(renderedTime: TimeInterval, duration: TimeInterval) {
        DRPlayerClockSetAdvancingAllowed(clockHandle, 0)
        let sanitizedTime = renderedTime.isFinite ? max(0, renderedTime) : 0
        let sanitizedDuration = duration.isFinite ? max(0, duration) : 0
        publishClockControl(
            renderedTime: sanitizedTime,
            hostTime: currentHostTime(),
            duration: sanitizedDuration,
            playbackRate: 0,
            isAdvancing: false
        )
    }

    /// Publishes a transport/state transition. When `renderedTime` is omitted,
    /// the current effective position is extrapolated to the current host time.
    func publishClockTransition(
        renderedTime: TimeInterval? = nil,
        duration: TimeInterval? = nil,
        isAdvancing: Bool,
        playbackRate: Double
    ) {
        let now = currentHostTime()
        let current = currentClockSnapshot()
        let targetDuration = duration.map { $0.isFinite ? max(0, $0) : 0 } ?? current.duration
        let position: TimeInterval
        if let renderedTime {
            position = renderedTime
        } else {
            position = extrapolatedRenderedTime(
                from: current,
                atHostTime: now,
                duration: targetDuration
            )
        }
        let sanitizedRate = playbackRate.isFinite ? max(0, playbackRate) : 0
        if isAdvancing {
            DRPlayerClockSetPlaybackRate(clockHandle, sanitizedRate)
            DRPlayerClockSetAdvancingAllowed(clockHandle, 1)
        } else {
            DRPlayerClockSetAdvancingAllowed(clockHandle, 0)
        }
        publishClockControl(
            renderedTime: clockClamped(position, duration: targetDuration),
            hostTime: now,
            duration: targetDuration,
            playbackRate: isAdvancing ? sanitizedRate : 0,
            isAdvancing: isAdvancing
        )
    }

    private func updateClockPlaybackRate(_ rate: Double) {
        let sanitizedRate = rate.isFinite ? max(0, rate) : 0
        guard DRPlayerClockAdvancingAllowed(clockHandle) != 0 else {
            DRPlayerClockSetPlaybackRate(clockHandle, sanitizedRate)
            return
        }
        let now = currentHostTime()
        let current = currentClockSnapshot()
        let position: TimeInterval
        if isManualRendering {
            position = clockClamped(current.renderedTime, duration: current.duration)
        } else {
            position = extrapolatedRenderedTime(
                from: current,
                atHostTime: now,
                duration: current.duration
            )
        }
        DRPlayerClockSetPlaybackRate(clockHandle, sanitizedRate)
        publishClockControl(
            renderedTime: position,
            hostTime: now,
            duration: current.duration,
            playbackRate: sanitizedRate,
            isAdvancing: true
        )
    }

    private func publishClockControl(
        renderedTime: TimeInterval,
        hostTime: TimeInterval,
        duration: TimeInterval,
        playbackRate: Double,
        isAdvancing: Bool
    ) {
        DRPlayerClockPublishControl(
            clockHandle,
            renderedTime,
            hostTime,
            duration,
            playbackRate,
            isAdvancing ? 1 : 0
        )
    }

    private func extrapolatedRenderedTime(
        from snapshot: PlaybackEngineClockSnapshot,
        atHostTime hostTime: TimeInterval,
        duration: TimeInterval
    ) -> TimeInterval {
        let rate = snapshot.isAdvancing ? snapshot.playbackRate : 0
        let value = snapshot.renderedTime + (hostTime - snapshot.referenceHostTime) * rate
        return clockClamped(value, duration: duration)
    }

    private func clockClamped(_ value: TimeInterval, duration: TimeInterval) -> TimeInterval {
        guard value.isFinite else { return 0 }
        let lower = max(0, value)
        if duration > 0 {
            return min(lower, duration)
        }
        return lower
    }

    func refreshOutputLatency(force: Bool = false) {
        let now = currentHostTime()
        if !force, now - lastOutputLatencyRefreshHostTime < 1.0 {
            return
        }
        lastOutputLatencyRefreshHostTime = now
        let latency = computeOutputLatency()
        DRPlayerClockSetOutputLatency(clockHandle, latency)
    }

    private func computeOutputLatency() -> TimeInterval {
        if isManualRendering {
            return 0
        }
        let presentation = engine.outputNode.presentationLatency
        if presentation.isFinite, presentation > 0 {
            return presentation
        }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance().outputLatency
        if session.isFinite, session > 0 {
            return session
        }
        return 0
        #elseif os(macOS)
        return Self.macOSDefaultOutputLatency()
        #else
        return 0
        #endif
    }

    #if os(macOS)
    private static func audioPropertyUInt32(
        _ objectID: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(
            objectID,
            &address,
            0,
            nil,
            &size,
            &value
        )
        return status == noErr ? value : nil
    }

    private static func macOSDefaultOutputLatency() -> TimeInterval {
        var deviceAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var deviceSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &deviceAddress,
            0,
            nil,
            &deviceSize,
            &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else {
            return 0
        }

        var rateAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var nominalRate: Float64 = 0
        var rateSize = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(
            deviceID,
            &rateAddress,
            0,
            nil,
            &rateSize,
            &nominalRate
        ) == noErr, nominalRate > 0 else {
            return 0
        }

        let deviceLatency = audioPropertyUInt32(
            deviceID,
            kAudioDevicePropertyLatency,
            kAudioObjectPropertyScopeOutput
        ) ?? 0
        let safetyOffset = audioPropertyUInt32(
            deviceID,
            kAudioDevicePropertySafetyOffset,
            kAudioObjectPropertyScopeOutput
        ) ?? 0
        let streamLatency = maxOutputStreamLatency(deviceID)
        let totalFrames = Double(deviceLatency) + Double(safetyOffset) + Double(streamLatency)
        let seconds = totalFrames / Double(nominalRate)
        return seconds.isFinite && seconds > 0 ? seconds : 0
    }

    private static func maxOutputStreamLatency(_ deviceID: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size > 0 else {
            return 0
        }
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        guard count > 0 else { return 0 }
        var streams = [AudioStreamID](repeating: 0, count: count)
        let status = streams.withUnsafeMutableBytes { raw -> OSStatus in
            AudioObjectGetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                &size,
                raw.baseAddress!
            )
        }
        guard status == noErr else { return 0 }
        var maximum: UInt32 = 0
        for stream in streams {
            if let latency = audioPropertyUInt32(
                stream,
                kAudioStreamPropertyLatency,
                kAudioObjectPropertyScopeGlobal
            ) {
                maximum = max(maximum, latency)
            }
        }
        return maximum
    }
    #endif
}
