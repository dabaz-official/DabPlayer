import Foundation

/// Channel layout for chunks delivered by a `DabPCMReader`.
public enum DabPCMChannelLayout: Sendable, Equatable {
    /// One Float32 sample per frame in `DabPCMChunk.left`; `right` is nil.
    case mono
    /// Planar stereo Float32 samples in `left` and `right`.
    case stereo
}

/// Configuration for a decoded PCM reader.
public struct DabPCMReaderOptions: Sendable, Equatable {
    /// Output channel layout. Defaults to `.stereo`, matching playback PCM;
    /// `.mono` downmixes by averaging left and right.
    public var channelLayout: DabPCMChannelLayout
    /// Maximum frames per delivered chunk, clamped to `1...65_536`.
    public var maximumChunkFrames: Int
    /// Maximum frames queued for a slow reader before overflow policy applies.
    /// Clamped to at least `maximumChunkFrames`.
    ///
    /// Attached playback readers fail with `.bufferOverflow` on overflow so
    /// playback is never blocked; standalone readers wait instead.
    public var maximumBufferedFrames: Int

    /// Creates reader options with bounded defaults (4096-frame chunks and
    /// 262,144 buffered frames, about six seconds at 44.1 kHz).
    public init(
        channelLayout: DabPCMChannelLayout = .stereo,
        maximumChunkFrames: Int = 4_096,
        maximumBufferedFrames: Int = 262_144
    ) {
        self.channelLayout = channelLayout
        let chunk = min(max(1, maximumChunkFrames), 65_536)
        self.maximumChunkFrames = chunk
        self.maximumBufferedFrames = max(chunk, maximumBufferedFrames)
    }
}

/// One ordered decoded PCM chunk on an `AudioEntry`'s media timeline.
///
/// Samples are Float32 planar. `startFrame` is an absolute output-rate frame
/// on the entry's audible media timeline (trim and encoder-delay removal are
/// already applied; frame 0 is the first audible entry frame). A reader
/// attached to a producer started from a seek/start time reports that
/// producer's absolute starting frame. `entryDuration` is nil when unknown
/// (for example a live/sequential stream).
public struct DabPCMChunk: Sendable, Equatable {
    /// Mono samples when `right == nil`; left channel otherwise.
    public let left: [Float]
    /// Right channel samples for stereo chunks, or nil for mono.
    public let right: [Float]?
    /// PCM sample rate in Hz for this chunk.
    public let sampleRate: Double
    /// Absolute media-timeline frame of `left[0]` / `right?[0]`.
    public let startFrame: Int64
    /// Known entry media duration in seconds, or nil when unknown.
    public let entryDuration: TimeInterval?

    /// Creates a chunk. `right` should be nil (mono) or the same length as
    /// `left` (stereo).
    public init(
        left: [Float],
        right: [Float]? = nil,
        sampleRate: Double,
        startFrame: Int64,
        entryDuration: TimeInterval? = nil
    ) {
        self.left = left
        self.right = right
        self.sampleRate = sampleRate
        self.startFrame = startFrame
        self.entryDuration = entryDuration
    }

    /// Number of frames in this chunk.
    public var frameCount: Int {
        min(left.count, right?.count ?? left.count)
    }

    /// Channel count derived from `right` (1 mono, 2 stereo).
    public var channelCount: Int {
        right == nil ? 1 : 2
    }

    /// Chunk start time in seconds on the entry media timeline.
    public var startTime: TimeInterval {
        sampleRate > 0 ? Double(startFrame) / sampleRate : 0
    }

    /// Chunk duration in seconds.
    public var duration: TimeInterval {
        sampleRate > 0 ? Double(frameCount) / sampleRate : 0
    }
}

/// Structured error delivered by a `DabPCMReader`.
public struct DabPCMReaderError: Error, Sendable, Equatable, LocalizedError {
    /// Coarse failure category.
    public enum Code: Sendable, Equatable {
        case invalidSource
        case resolverFailed
        case network
        case unsupportedFormat
        case decode
        case audioOutput
        case seekUnavailable
        case cancelled
        /// The attached reader's bounded queue was slower than decoding, so
        /// that reader was closed with this error; playback was unaffected.
        case bufferOverflow
        /// The owning producer was interrupted (playback stop, seek, queue
        /// replacement, deck unload/release, or another cancellation) before
        /// natural end.
        case sourceInterrupted
        /// A chunk could not be delivered because the source was already
        /// invalid or unavailable for reading.
        case unavailable
    }

    /// Coarse failure category.
    public let code: Code
    /// Human-readable summary. Diagnostic descriptions are not necessary for
    /// primary UI copy.
    public let message: String
    /// Optional diagnostic detail from the underlying failure.
    public let underlyingDescription: String?
    /// Optional localized message from an underlying failure.
    public let underlyingLocalizedDescription: String?

    /// Creates a structured PCM reader error.
    public init(
        code: Code,
        message: String,
        underlyingDescription: String? = nil,
        underlyingLocalizedDescription: String? = nil
    ) {
        self.code = code
        self.message = message
        self.underlyingDescription = underlyingDescription
        self.underlyingLocalizedDescription = underlyingLocalizedDescription
    }

    init(playerError: PlayerError) {
        let mapped: Code
        switch playerError.code {
        case .invalidSource: mapped = .invalidSource
        case .resolverFailed: mapped = .resolverFailed
        case .network: mapped = .network
        case .unsupportedFormat: mapped = .unsupportedFormat
        case .decode: mapped = .decode
        case .audioOutput: mapped = .audioOutput
        case .seekUnavailable: mapped = .seekUnavailable
        case .cancelled: mapped = .cancelled
        }
        self.init(
            code: mapped,
            message: playerError.message,
            underlyingDescription: playerError.underlyingDescription,
            underlyingLocalizedDescription: playerError.underlyingLocalizedDescription
        )
    }

    public var errorDescription: String? { message }
}
