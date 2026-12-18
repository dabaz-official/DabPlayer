import AVFoundation
import Foundation

enum PlaybackEngineMode: Sendable {
    case realtime
    case manualRendering
}

enum PlaybackEngineError: Error, CustomStringConvertible, Sendable {
    case formatCreationFailed
    case bufferCreationFailed
    case routerCreationFailed
    case engineStartFailed(String)
    case manualRenderingFailed(String)

    var description: String {
        switch self {
        case .formatCreationFailed: return "failed to create stereo output format"
        case .bufferCreationFailed: return "failed to allocate audio buffer"
        case .routerCreationFailed: return "failed to allocate ring router"
        case .engineStartFailed(let reason): return "AVAudioEngine failed to start: \(reason)"
        case .manualRenderingFailed(let reason): return "manual rendering failed: \(reason)"
        }
    }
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
    private var timePitchAttached = false
    private var timePitchConnected = false
    private var manualModeEnabled = false
    private var rateStorage: Float = 1.0
    private var volumeStorage: Float = 1.0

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
        self.format = format
        self.sampleRate = resolvedSampleRate
        self.router = router
    }

    deinit {
        engine.stop()
    }

    func activate(ring: PCMRingBuffer) throws {
        engine.stop()
        if let oldNode = sourceNode {
            engine.disconnectNodeOutput(oldNode)
            engine.detach(oldNode)
            sourceNode = nil
        }
        if timePitchConnected {
            engine.disconnectNodeOutput(timePitch)
            timePitchConnected = false
        }
        if volumeStorage != 1.0 {
            engine.mainMixerNode.outputVolume = volumeStorage
        }
        let activeRouter = router
        activeRouter.setNext(nil)
        activeRouter.setCurrent(ring)

        let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let requested = Int(frameCount)
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard buffers.count >= 2,
                  let leftData = buffers[0].mData,
                  let rightData = buffers[1].mData
            else {
                activeRouter.setLastRenderUnderrun(true)
                return noErr
            }
            let left = leftData.assumingMemoryBound(to: Float.self)
            let right = rightData.assumingMemoryBound(to: Float.self)
            let read = activeRouter.read(left: left, right: right, frameCount: requested)
            if read < requested {
                let missing = (requested - read) * MemoryLayout<Float>.size
                memset(left + read, 0, missing)
                memset(right + read, 0, missing)
                activeRouter.setLastRenderUnderrun(true)
            } else {
                activeRouter.setLastRenderUnderrun(false)
            }
            return noErr
        }

        engine.attach(node)
        if rateStorage != 1.0 {
            if !timePitchAttached {
                engine.attach(timePitch)
                timePitchAttached = true
            }
            timePitch.rate = rateStorage
            engine.connect(node, to: timePitch, format: format)
            engine.connect(timePitch, to: engine.mainMixerNode, format: format)
            timePitchConnected = true
        } else {
            engine.connect(node, to: engine.mainMixerNode, format: format)
        }
        sourceNode = node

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
    }

    func start() throws {
        do {
            try engine.start()
        } catch {
            throw PlaybackEngineError.engineStartFailed(String(describing: error))
        }
    }

    func pause() {
        engine.pause()
    }

    func resume() throws {
        try start()
    }

    func stop() {
        engine.stop()
    }

    func setVolume(_ value: Float) {
        volumeStorage = min(max(value, 0), 1)
        engine.mainMixerNode.outputVolume = volumeStorage
    }

    func setRate(_ value: Float) {
        let clamped = min(max(value.isFinite ? value : 1.0, 0.25), 4.0)
        rateStorage = clamped
        guard let sourceNode else { return }
        let wasRunning = engine.isRunning
        if wasRunning {
            engine.stop()
        }
        engine.disconnectNodeOutput(sourceNode)
        if timePitchConnected {
            engine.disconnectNodeOutput(timePitch)
            timePitchConnected = false
        }
        if clamped == 1.0 {
            engine.connect(sourceNode, to: engine.mainMixerNode, format: format)
        } else {
            if !timePitchAttached {
                engine.attach(timePitch)
                timePitchAttached = true
            }
            timePitch.rate = clamped
            engine.connect(sourceNode, to: timePitch, format: format)
            engine.connect(timePitch, to: engine.mainMixerNode, format: format)
            timePitchConnected = true
        }
        engine.prepare()
        if wasRunning {
            try? engine.start()
        }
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
}
