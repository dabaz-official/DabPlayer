import AVFoundation
import Foundation

/// Graph candidate A: engine pulls from an AVAudioSourceNode whose render
/// callback reads decoded PCM from the C SPSC ring buffer. Underruns render
/// silence; no locks or allocations on the render path.
public final class SourceNodeRenderer {
    public let engine = AVAudioEngine()
    public let format: AVAudioFormat
    public let ring: PCMRingBuffer
    private let sourceNode: AVAudioSourceNode
    private var started = false

    public init(ring: PCMRingBuffer, sampleRate: Double = 44_100, maximumFrameCount: AVAudioFrameCount = 4096) throws {
        guard ring.channels == 1 else {
            throw AudioGraphError.renderFailed("spike source node graph supports mono only")
        }
        let format = try ManualRenderingSupport.makeMonoFormat(sampleRate: sampleRate)
        self.format = format
        self.ring = ring
        self.sourceNode = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard let first = buffers.first, let rawData = first.mData else {
                return noErr
            }
            let destination = rawData.assumingMemoryBound(to: Float.self)
            let requested = Int(frameCount)
            let read = ring.read(into: destination, frameCount: requested)
            if read < requested {
                memset(destination + read, 0, (requested - read) * MemoryLayout<Float>.size)
            }
            return noErr
        }
        engine.attach(sourceNode)
        engine.connect(sourceNode, to: engine.outputNode, format: format)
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

    public func render(maxFrames: Int) throws -> [Float] {
        try ManualRenderingSupport.renderOffline(engine: engine, maxFrames: maxFrames)
    }

    public func stop() {
        if started {
            engine.stop()
            started = false
        }
    }

    deinit {
        stop()
    }
}
