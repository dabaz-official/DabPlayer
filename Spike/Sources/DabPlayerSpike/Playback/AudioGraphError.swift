import AVFoundation
import Foundation

public enum AudioGraphError: Error, CustomStringConvertible, Sendable {
    case formatCreationFailed
    case bufferCreationFailed
    case engineStartFailed(String)
    case renderFailed(String)

    public var description: String {
        switch self {
        case .formatCreationFailed: return "failed to create AVAudioFormat"
        case .bufferCreationFailed: return "failed to create AVAudioPCMBuffer"
        case .engineStartFailed(let reason): return "AVAudioEngine failed to start: \(reason)"
        case .renderFailed(let reason): return "manual rendering failed: \(reason)"
        }
    }
}

enum ManualRenderingSupport {
    static func makeMonoFormat(sampleRate: Double = 44_100) throws -> AVAudioFormat {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            throw AudioGraphError.formatCreationFailed
        }
        return format
    }

    static func renderOffline(engine: AVAudioEngine, maxFrames: Int) throws -> [Float] {
        guard maxFrames > 0 else { return [] }
        let format = engine.manualRenderingFormat
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(maxFrames)
        ) else {
            throw AudioGraphError.bufferCreationFailed
        }
        var attempts = 0
        while true {
            let status: AVAudioEngineManualRenderingStatus
            do {
                status = try engine.renderOffline(AVAudioFrameCount(maxFrames), to: buffer)
            } catch {
                throw AudioGraphError.renderFailed(String(describing: error))
            }
            switch status {
            case .success:
                let frameCount = Int(buffer.frameLength)
                guard frameCount > 0, let channel = buffer.floatChannelData?.pointee else {
                    return []
                }
                return Array(UnsafeBufferPointer(start: channel, count: frameCount))
            case .cannotDoInCurrentContext:
                attempts += 1
                if attempts > 100 {
                    throw AudioGraphError.renderFailed("renderOffline kept returning cannotDoInCurrentContext")
                }
                usleep(100)
            case .insufficientDataFromInputNode:
                return []
            case .error:
                throw AudioGraphError.renderFailed("renderOffline returned .error")
            @unknown default:
                throw AudioGraphError.renderFailed("unknown render status \(status.rawValue)")
            }
        }
    }
}
