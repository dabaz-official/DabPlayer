import Foundation

/// Contract for the opt-in `assumeEncoderDelay` policy on MP3 streams that
/// carry no Xing/Info trim metadata.
enum MP3TrimAssumptionPolicy {
    /// Standard LAME encoder delay assumed by the opt-in policy, expressed in
    /// source sample frames.
    static let assumedLAMEEncoderDelaySourceFrames: Int64 = 576

    static func leadingOutputFrames(
        sourceSampleRate: Int,
        outputSampleRate: Double
    ) -> Int64 {
        guard sourceSampleRate > 0, outputSampleRate > 0 else { return 0 }
        if Double(sourceSampleRate) == outputSampleRate {
            return assumedLAMEEncoderDelaySourceFrames
        }
        let converted = Double(assumedLAMEEncoderDelaySourceFrames)
            * outputSampleRate / Double(sourceSampleRate)
        return max(0, Int64(converted.rounded()))
    }

    static func expectedOutputFrames(
        duration: TimeInterval?,
        outputSampleRate: Double
    ) -> Int64? {
        guard let duration, duration.isFinite, duration > 0, outputSampleRate > 0 else {
            return nil
        }
        let frames = (duration * outputSampleRate).rounded()
        guard frames.isFinite, frames > 0, frames < Double(Int64.max) else {
            return nil
        }
        return Int64(frames)
    }
}
