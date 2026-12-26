import AVFoundation
import CDabPlayerRing
import Foundation
#if os(macOS)
import CoreAudio
#endif

enum MixPlaybackEngineError: Error, CustomStringConvertible, Sendable {
    case formatCreationFailed
    case busCreationFailed
    case clockCreationFailed
    case bufferCreationFailed
    case engineStartFailed(String)
    case manualRenderingFailed(String)

    var description: String {
        switch self {
        case .formatCreationFailed: return "failed to create stereo output format"
        case .busCreationFailed: return "failed to allocate mix bus"
        case .clockCreationFailed: return "failed to allocate mix clock"
        case .bufferCreationFailed: return "failed to allocate audio buffer"
        case .engineStartFailed(let reason): return "AVAudioEngine failed to start: \(reason)"
        case .manualRenderingFailed(let reason): return "manual rendering failed: \(reason)"
        }
    }
}

/// Owns one `AVAudioEngine` and source node for the multi-deck mix bus. The
/// render closure calls the C mix function, which mixes registered deck rings
/// with per-frame gain evaluation without locks, allocation, or actor hops.
final class MixPlaybackEngine: @unchecked Sendable {
    let engine = AVAudioEngine()
    let format: AVAudioFormat
    let sampleRate: Double
    let isManualRendering: Bool
    let bus: OpaquePointer
    let busClock: OpaquePointer

    private let maximumFrameCount: AVAudioFrameCount = 4_096
    private var sourceNode: AVAudioSourceNode?
    private let equalizer = AVAudioUnitEQ(numberOfBands: PlayerEffectLimits.maxEqualizerBands)
    private var equalizerAttached = false
    private var equalizerConnected = false
    private var equalizerBands: [EqualizerBand] = []
    private var equalizerPreampGain: Float = 0
    private var audioTapHandler: AudioFrameTap?
    private var audioTapInstalled = false
    private var manualModeEnabled = false
    private var volumeStorage: Float = 1.0
    private var configurationObserver: NSObjectProtocol?
    #if os(iOS)
    private var routeChangeObserver: NSObjectProtocol?
    #endif
    private var shouldBeRunning = false
    private var routeRestartGeneration: UInt64 = 0
    private let hostTimeScale: Double
    private var lastOutputLatencyRefreshHostTime: TimeInterval = 0
    private(set) var outputLatency: TimeInterval = 0

    /// Invoked off the audio render callback before a manual-rendering step
    /// (used for deterministic playback spool top-up).
    var onManualRender: (@Sendable () -> Void)?
    /// Called off the render path when an intended engine restart fails.
    var onOutputFailure: (@Sendable (String) -> Void)?
    /// Called on the main thread when output latency changes.
    var onOutputLatencyChanged: ((TimeInterval) -> Void)?
    /// Internal test seams for simulating restart failures without hardware.
    var routeRestartMaxRetries = 20
    var routeRestartRetryDelay: TimeInterval = 0.1
    var testStartFailure: (@Sendable () -> String?)?

    init(
        sampleRate: Double?,
        mode: PlaybackEngineMode,
        maximumDecks: Int,
        declickFrames: Int
    ) throws {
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
            throw MixPlaybackEngineError.formatCreationFailed
        }
        guard let bus = DRMixBusCreate(Int32(maximumDecks)) else {
            throw MixPlaybackEngineError.busCreationFailed
        }
        guard let clock = DRPlayerClockCreate() else {
            DRMixBusDestroy(bus)
            throw MixPlaybackEngineError.clockCreationFailed
        }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let scale = Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000.0
        self.hostTimeScale = scale > 0 ? scale : 1.0 / 1_000_000_000.0
        self.format = format
        self.sampleRate = resolvedSampleRate
        self.bus = bus
        self.busClock = clock
        DRPlayerClockSetPlaybackRate(clock, 1.0)
        DRPlayerClockSetAdvancingAllowed(clock, 0)
        DRPlayerClockSetOutputLatency(clock, 0)
        publishBusClockControl(
            renderedTime: 0,
            hostTime: currentHostTime(),
            duration: 0,
            playbackRate: 0,
            isAdvancing: false
        )

        let activeBus = bus
        let activeClock = clock
        let tickScale = self.hostTimeScale
        let renderedSampleRate = resolvedSampleRate
        let node = AVAudioSourceNode(format: format) { _, timestamp, frameCount, audioBufferList -> OSStatus in
            let generation = DRPlayerClockControlGeneration(activeClock)
            let requested = Int(frameCount)
            var didUnderrun = false
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            if buffers.count >= 2,
               let leftData = buffers[0].mData,
               let rightData = buffers[1].mData {
                let left = leftData.assumingMemoryBound(to: Float.self)
                let right = rightData.assumingMemoryBound(to: Float.self)
                let hostTime: TimeInterval
                if timestamp.pointee.mFlags.contains(.hostTimeValid),
                   timestamp.pointee.mHostTime != 0 {
                    hostTime = Double(timestamp.pointee.mHostTime) * tickScale
                } else {
                    hostTime = Double(mach_absolute_time()) * tickScale
                }
                DRMixBusRender(
                    activeBus,
                    left,
                    right,
                    requested,
                    hostTime,
                    renderedSampleRate
                )
                didUnderrun = DRMixBusLastRenderUnderrun(activeBus) != 0
            } else {
                didUnderrun = true
            }

            let hostTime: TimeInterval
            if timestamp.pointee.mFlags.contains(.hostTimeValid),
               timestamp.pointee.mHostTime != 0 {
                hostTime = Double(timestamp.pointee.mHostTime) * tickScale
            } else {
                hostTime = Double(mach_absolute_time()) * tickScale
            }
            let bussedFrames = DRMixBusFramesRendered(activeBus)
            let renderedTime = Double(bussedFrames) / renderedSampleRate
            let allowed = DRPlayerClockAdvancingAllowed(activeClock) != 0
            let preferredRate = DRPlayerClockPlaybackRate(activeClock)
            let isAdvancing = allowed && !didUnderrun
            DRPlayerClockPublishRenderAnchor(
                activeClock,
                generation,
                renderedTime,
                hostTime,
                0,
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
        engine.mainMixerNode.outputVolume = 1.0
        DRMixBusSetDeclickFrames(bus, UInt32(max(0, declickFrames)))
        DRMixBusSetMasterGain(bus, volumeStorage)
        engine.prepare()
        refreshOutputLatency(force: true, notify: false)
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
        DRMixBusDestroy(bus)
        DRPlayerClockDestroy(busClock)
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
            let now = currentHostTime()
            DRPlayerClockSetPlaybackRate(busClock, 1.0)
            DRPlayerClockSetAdvancingAllowed(busClock, 1)
            publishBusClockControl(
                renderedTime: Double(DRMixBusFramesRendered(bus)) / sampleRate,
                hostTime: now,
                duration: 0,
                playbackRate: 1.0,
                isAdvancing: true
            )
        } catch {
            throw MixPlaybackEngineError.engineStartFailed(String(describing: error))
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

    func stop() {
        shouldBeRunning = false
        routeRestartGeneration &+= 1
        engine.stop()
        DRPlayerClockSetAdvancingAllowed(busClock, 0)
        publishBusClockControl(
            renderedTime: Double(DRMixBusFramesRendered(bus)) / sampleRate,
            hostTime: currentHostTime(),
            duration: 0,
            playbackRate: 0,
            isAdvancing: false
        )
    }

    func setVolume(_ value: Float) {
        volumeStorage = min(max(value.isFinite ? value : 1.0, 0), 1)
        DRMixBusSetMasterGain(bus, volumeStorage)
    }

    /// Sets parametric equalizer bands on the shared mixed output. An empty
    /// array disconnects the equalizer and restores the direct signal path.
    func setEqualizerBands(_ bands: [EqualizerBand]) {
        let clamped = Array(bands.prefix(PlayerEffectLimits.maxEqualizerBands))
        guard clamped != equalizerBands else { return }
        equalizerBands = clamped
        if sourceNode != nil, equalizerConnected, !clamped.isEmpty {
            applyEqualizerBands()
            return
        }
        rewireGraphPreservingState()
    }

    /// Sets the overall equalizer gain in decibels, clamped to `-24...24`;
    /// non-finite input becomes zero. It applies while the equalizer is
    /// connected.
    func setEqualizerPreampGain(_ value: Float) {
        let clamped = PlaybackEngine.clampEqualizerGain(value)
        guard clamped != equalizerPreampGain else { return }
        equalizerPreampGain = clamped
        if equalizerConnected {
            equalizer.globalGain = clamped
        }
    }

    private func disconnectGraphConnections() {
        if let sourceNode {
            engine.disconnectNodeOutput(sourceNode)
        }
        if equalizerConnected {
            engine.disconnectNodeOutput(equalizer)
            equalizerConnected = false
        }
    }

    private func configureGraphConnections() {
        guard let sourceNode else { return }
        var previous: AVAudioNode = sourceNode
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
        engine.mainMixerNode.outputVolume = 1.0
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

    func setAudioTap(_ handler: AudioFrameTap?) {
        audioTapHandler = handler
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

    var isRunning: Bool {
        engine.isRunning
    }

    var renderedFrames: UInt64 {
        DRMixBusFramesRendered(bus)
    }

    var renderGeneration: UInt64 {
        DRMixBusRenderGeneration(bus)
    }

    var lastRenderUnderrun: Bool {
        DRMixBusLastRenderUnderrun(bus) != 0
    }

    func renderOffline(maxFrames: Int) throws -> StereoSamples {
        guard isManualRendering else {
            throw MixPlaybackEngineError.manualRenderingFailed("offline rendering requires manual mode")
        }
        guard maxFrames > 0 else {
            return StereoSamples(left: [], right: [])
        }
        onManualRender?()
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: engine.manualRenderingFormat,
            frameCapacity: AVAudioFrameCount(maxFrames)
        ) else {
            throw MixPlaybackEngineError.bufferCreationFailed
        }
        var attempts = 0
        while true {
            let status: AVAudioEngineManualRenderingStatus
            do {
                status = try engine.renderOffline(AVAudioFrameCount(maxFrames), to: buffer)
            } catch {
                throw MixPlaybackEngineError.manualRenderingFailed(String(describing: error))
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
                    throw MixPlaybackEngineError.manualRenderingFailed(
                        "renderOffline kept returning cannotDoInCurrentContext"
                    )
                }
                usleep(100)
            case .insufficientDataFromInputNode:
                return StereoSamples(left: [], right: [])
            case .error:
                throw MixPlaybackEngineError.manualRenderingFailed("renderOffline returned .error")
            @unknown default:
                throw MixPlaybackEngineError.manualRenderingFailed(
                    "unknown render status \(status.rawValue)"
                )
            }
        }
    }

    // MARK: - Bus clock

    func currentHostTime() -> TimeInterval {
        Double(mach_absolute_time()) * hostTimeScale
    }

    func currentClockSnapshot() -> PlaybackEngineClockSnapshot {
        var snapshot = DRPlayerClockSnapshot()
        DRPlayerClockRead(busClock, &snapshot)
        return PlaybackEngineClockSnapshot(
            renderedTime: snapshot.renderedTime,
            referenceHostTime: snapshot.referenceHostTime,
            duration: snapshot.duration,
            playbackRate: snapshot.playbackRate,
            isAdvancing: snapshot.isAdvancing != 0,
            outputLatency: outputLatency
        )
    }

    private func publishBusClockControl(
        renderedTime: TimeInterval,
        hostTime: TimeInterval,
        duration: TimeInterval,
        playbackRate: Double,
        isAdvancing: Bool
    ) {
        DRPlayerClockPublishControl(
            busClock,
            renderedTime,
            hostTime,
            duration,
            playbackRate,
            isAdvancing ? 1 : 0
        )
    }

    func refreshOutputLatency(force: Bool = false, notify: Bool = true) {
        let now = currentHostTime()
        if !force, now - lastOutputLatencyRefreshHostTime < 1.0 {
            return
        }
        lastOutputLatencyRefreshHostTime = now
        let latency = computeOutputLatency()
        outputLatency = latency
        DRPlayerClockSetOutputLatency(busClock, latency)
        if notify {
            onOutputLatencyChanged?(latency)
        }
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

    // MARK: - Route and configuration changes

    private func reportOutputFailure(_ description: String) {
        shouldBeRunning = false
        routeRestartGeneration &+= 1
        onOutputFailure?(description)
    }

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

    func simulateConfigurationChangeForTesting() {
        handleConfigurationChange()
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
