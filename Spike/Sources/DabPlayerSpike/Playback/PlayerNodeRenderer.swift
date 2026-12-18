import AVFoundation
import Foundation

/// Graph candidate B: engine renders an AVAudioPlayerNode fed with decoded
/// AVAudioPCMBuffers scheduled back-to-back.
public final class PlayerNodeRenderer {
    public let engine = AVAudioEngine()
    public let format: AVAudioFormat
    public let playerNode = AVAudioPlayerNode()
    private var started = false
    private var retainedBuffers: [AVAudioPCMBuffer] = []

    public init(sampleRate: Double = 44_100, maximumFrameCount: AVAudioFrameCount = 4096) throws {
        let format = try ManualRenderingSupport.makeMonoFormat(sampleRate: sampleRate)
        self.format = format
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.outputNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: maximumFrameCount)
        engine.prepare()
    }

    public func start() throws {
        guard !started else { return }
        do {
            try engine.start()
            started = true
        } catch {
            throw AudioGraphError.engineStartFailed(String(describing: error))
        }
    }

    public func schedule(_ frames: [Float]) throws {
        guard !frames.isEmpty else { return }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(frames.count)
        ), let channel = buffer.floatChannelData?.pointee else {
            throw AudioGraphError.bufferCreationFailed
        }
        frames.withUnsafeBufferPointer { source in
            channel.update(from: source.baseAddress!, count: frames.count)
        }
        buffer.frameLength = AVAudioFrameCount(frames.count)
        retainedBuffers.append(buffer)
        playerNode.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
    }

    public func play() {
        playerNode.play()
    }

    public func render(maxFrames: Int) throws -> [Float] {
        try ManualRenderingSupport.renderOffline(engine: engine, maxFrames: maxFrames)
    }

    public func stop() {
        playerNode.stop()
        engine.stop()
        retainedBuffers.removeAll()
        started = false
    }

    deinit {
        stop()
    }
}
