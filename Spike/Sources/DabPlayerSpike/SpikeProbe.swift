import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

/// Minimal probe used to confirm that system audio frameworks are available to
/// the spike package on both macOS and the iOS Simulator SDK.
public enum SpikeProbe {
    public static func manualRenderingModeIsAvailable() -> Bool {
        let engine = AVAudioEngine()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2) else {
            return false
        }
        do {
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
            return engine.manualRenderingMode == .offline
        } catch {
            return false
        }
    }
}
