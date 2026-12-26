import Foundation

/// Where an entry's audio bytes come from.
public enum AudioSource: Sendable, Hashable {
    /// A remote HTTP(S) resource. `headers` are sent with every request,
    /// including range requests, and may contain authorization values that must
    /// not be logged or exposed in public descriptions. The player adds
    /// `Icy-MetaData: 1` when the host did not provide that header so ICY
    /// streams can expose metadata events; responses with `icy-metaint` or no
    /// fixed length are opened as non-seekable sequential streams.
    case remote(url: URL, headers: [String: String])
    /// A local file URL. Security-scoped resource access lifetime and sandbox
    /// permissions remain the host's responsibility.
    case file(url: URL)
}

/// Why DabPlayer is asking an entry's resolver for a source.
public enum ResolveReason: Sendable {
    /// First load of an entry started as the active entry.
    case initialLoad
    /// Upcoming-entry preload before the entry becomes audible. Resolver
    /// retries after a failed prefetch use `.retry(attempt:)`.
    case prefetch
    /// A retry after a recoverable failure; `attempt` starts at 1.
    case retry(attempt: Int)
}

/// A playable item in the player's linear queue.
public struct AudioEntry: Identifiable, Sendable {
    /// Caller-defined identity, unique within the active queue. Duplicate
    /// songs or URLs must use distinct entry ids. Queue identity is by `id`.
    public let id: String

    /// Static source for fixed URLs and local files. Either `source` or
    /// `resolver` must be present.
    public let source: AudioSource?

    /// Just-in-time source resolver. When present it is authoritative for
    /// initial load, prefetch, and retries. A resolver must be safe to call
    /// from a non-main task and should honor task cancellation when possible.
    public let resolver: (@Sendable (ResolveReason) async throws -> AudioSource)?

    /// Optional host-provided audible duration in seconds. When
    /// `DabPlayerConfiguration.assumeEncoderDelay` is enabled for an MP3
    /// stream without Xing/Info trim metadata, this value caps the trimmed
    /// audible output so the unknown trailing encoder padding can be removed.
    /// It is ignored for streams that carry container/LAME trim metadata.
    public let expectedDuration: TimeInterval?

    /// Creates a queue entry. Either `source` or `resolver` must be present;
    /// passing neither produces a terminal `.invalidSource` failure if played.
    public init(
        id: String,
        source: AudioSource? = nil,
        resolver: (@Sendable (ResolveReason) async throws -> AudioSource)? = nil,
        expectedDuration: TimeInterval? = nil
    ) {
        self.id = id
        self.source = source
        self.resolver = resolver
        self.expectedDuration = expectedDuration
    }
}

/// Repeat behavior for the linear queue.
public enum LoopMode: Sendable, Equatable {
    /// Play through the queue once and stop.
    case off
    /// Repeat the current entry when it ends.
    case one
    /// Wrap to the queue start after the last entry.
    case all
}

/// Public playback state.
public enum PlayerState: Sendable, Equatable {
    /// Nothing has been started.
    case idle
    /// Resolving or opening the entry before audible startup.
    case loading(entryID: String)
    /// Playback is stalled waiting for or retrying audio data.
    case buffering(entryID: String)
    /// Audio is being rendered.
    case playing(entryID: String)
    /// Playback is paused on an entry.
    case paused(entryID: String)
    /// Playback was stopped and no entry is active.
    case stopped
    /// A terminal failure. The host must call a transport command again.
    case failed(entryID: String?, error: PlayerError)
}

enum PlayerEffectLimits {
    static let maxEqualizerBands = 16
    static let maxEqualizerGain: Float = 24
}

/// One parametric equalizer band applied to the player's mixed stereo output.
///
/// Values are clamped to the supported ranges: frequency `20...20_000` Hz,
/// bandwidth `0.05...5.0` octaves, and gain `-24...24` dB.
public struct EqualizerBand: Sendable, Equatable {
    /// Center frequency in Hz, clamped to `20...20_000`.
    public var frequency: Float {
        didSet { frequency = Self.clampFrequency(frequency) }
    }

    /// Bandwidth in octaves, clamped to `0.05...5.0`.
    public var bandwidth: Float {
        didSet { bandwidth = Self.clampBandwidth(bandwidth) }
    }

    /// Gain in decibels, clamped to `-24...24`.
    public var gain: Float {
        didSet { gain = Self.clampGain(gain) }
    }

    /// Whether this band is active. Disabled bands are bypassed.
    public var isEnabled: Bool

    /// Creates a parametric band. Non-finite values fall back to defaults and
    /// finite values are clamped to the documented ranges.
    public init(
        frequency: Float = 1_000,
        bandwidth: Float = 1.0,
        gain: Float = 0,
        isEnabled: Bool = true
    ) {
        self.frequency = Self.clampFrequency(frequency)
        self.bandwidth = Self.clampBandwidth(bandwidth)
        self.gain = Self.clampGain(gain)
        self.isEnabled = isEnabled
    }

    private static func clampFrequency(_ value: Float) -> Float {
        guard value.isFinite else { return 1_000 }
        return min(max(value, 20), 20_000)
    }

    private static func clampBandwidth(_ value: Float) -> Float {
        guard value.isFinite else { return 1.0 }
        return min(max(value, 0.05), 5.0)
    }

    private static func clampGain(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return min(max(value, -PlayerEffectLimits.maxEqualizerGain), PlayerEffectLimits.maxEqualizerGain)
    }
}

/// Callback receiving mixed stereo Float32 PCM from the player output.
///
/// Invoked on the audio tap queue for each rendered buffer. The pointers are
/// valid only for the duration of the call; copy samples if they must be kept.
/// Keep the callback lightweight and do not block or perform long allocations.
public typealias AudioFrameTap = @Sendable (
    _ left: UnsafePointer<Float>,
    _ right: UnsafePointer<Float>,
    _ frameCount: Int,
    _ sampleRate: Double
) -> Void

/// Snapshot of playback timing.
public struct PlayerProgress: Sendable, Equatable {
    /// Current playback position in seconds on the active entry's timeline.
    public var currentTime: TimeInterval
    /// Active entry duration in seconds, or zero when unknown.
    public var duration: TimeInterval
    /// Absolute buffered-audio position on the `currentTime` timeline, or nil
    /// when unknown/not applicable.
    public var bufferedTime: TimeInterval?

    /// Creates a progress snapshot using the local rendered timeline.
    public init(currentTime: TimeInterval, duration: TimeInterval, bufferedTime: TimeInterval? = nil) {
        self.currentTime = currentTime
        self.duration = duration
        self.bufferedTime = bufferedTime
    }
}

/// Snapshot of the audio-clock-driven playback timeline.
///
/// Hosts can sample `clock()` from a display link (without creating a high
/// frequency library callback) and extrapolate the position to any monotonic
/// host time. Render-timeline anchors are published by the audio render
/// callback without locks or allocations.
public struct PlayerClock: Sendable, Equatable {
    /// Most recently observed rendered timeline position in seconds.
    public let renderedTime: TimeInterval
    /// Monotonic host time (seconds) corresponding to `renderedTime`.
    /// Uses the same domain as `CACurrentMediaTime()` and
    /// `mach_absolute_time()` converted with `mach_timebase_info`.
    public let referenceHostTime: TimeInterval
    /// Active entry duration in seconds; zero when unknown.
    public let duration: TimeInterval
    /// Playback timeline rate while advancing (normally the configured
    /// `rate`), or zero while paused, stopped, buffering, loading, or in an
    /// output underrun.
    public let playbackRate: Double
    /// Output device latency in seconds from rendering to audible output.
    /// Always zero in manual rendering mode.
    public let outputLatency: TimeInterval
    /// Whether the rendered timeline is currently advancing.
    public let isAdvancing: Bool

    /// Creates a clock snapshot. `renderedTime` and `audibleTime` clamp the
    /// result to `0...duration` when `duration > 0`; a zero duration means
    /// unknown and applies no upper bound.
    public init(
        renderedTime: TimeInterval,
        referenceHostTime: TimeInterval,
        duration: TimeInterval,
        playbackRate: Double,
        outputLatency: TimeInterval,
        isAdvancing: Bool
    ) {
        self.renderedTime = renderedTime
        self.referenceHostTime = referenceHostTime
        self.duration = duration
        self.playbackRate = playbackRate
        self.outputLatency = outputLatency
        self.isAdvancing = isAdvancing
    }
}

extension PlayerClock {
    /// Rendered timeline position at any monotonic host time in seconds. The
    /// position is clamped to `0...duration` when the duration is known; an
    /// unknown duration (`duration == 0`) has no upper clamp. A frozen clock
    /// (`isAdvancing == false` or `playbackRate == 0`) returns its anchor
    /// regardless of `hostTime`.
    public func renderedTime(atHostTime hostTime: TimeInterval) -> TimeInterval {
        let rate = isAdvancing && playbackRate.isFinite ? playbackRate : 0
        guard hostTime.isFinite, rate != 0 else {
            return Self.clamp(renderedTime, duration: duration)
        }
        let delta = hostTime - referenceHostTime
        let value = renderedTime + delta * rate
        return Self.clamp(value, duration: duration)
    }

    /// Audible timeline position at any monotonic host time in seconds,
    /// compensating for output-device latency. The sound heard at `hostTime`
    /// was rendered `outputLatency` seconds earlier, so this evaluates the
    /// rendered timeline at `hostTime - outputLatency` (with the timeline
    /// rate applied to that interval).
    public func audibleTime(atHostTime hostTime: TimeInterval) -> TimeInterval {
        let latency = outputLatency.isFinite ? max(0, outputLatency) : 0
        return renderedTime(atHostTime: hostTime - latency)
    }

    private static func clamp(_ value: TimeInterval, duration: TimeInterval) -> TimeInterval {
        guard value.isFinite else { return 0 }
        let lower = max(0, value)
        if duration.isFinite, duration > 0 {
            return min(lower, duration)
        }
        return lower
    }
}

/// Ordered events emitted on the main actor through `DabPlayerDelegate`.
public enum PlayerEvent: Sendable {
    /// The public `state` property changed.
    case stateChanged(PlayerState)
    /// Audible entry change; `nil` when no entry is active.
    case currentEntryChanged(entryID: String?)
    /// Playback position snapshot. Emitted throttled while playing and as a
    /// final value on pause, stop, seek settle, and entry completion.
    case progress(PlayerProgress)
    /// The queue finished with `loopMode == .off`; state then becomes stopped.
    case queueEnded
    /// Stream metadata snapshot for the active entry, such as ICY fields.
    ///
    /// Static response headers are lowercased (`icy-name`, `icy-genre`,
    /// `ice-url`, ...), excluding `icy-metaint` framing. In-stream fields keep
    /// their protocol spelling (for example `StreamTitle`, `StreamUrl`).
    /// Changes are merged into the snapshot and emitted in order on the main
    /// actor after the entry becomes current; metadata parsed for a preloaded
    /// next entry is buffered until that entry is audible.
    case metadata([String: String])
}

/// Receives `DabPlayer` events on the main actor.
@MainActor
public protocol DabPlayerDelegate: AnyObject {
    /// Called in event order on the main actor for every emitted player event.
    func dabPlayer(_ player: DabPlayer, didEmit event: PlayerEvent)
}

/// Structured public playback error (never exposes `NSError`).
public struct PlayerError: Error, Sendable, Equatable {
    /// Coarse failure category suitable for host UI and recovery decisions.
    public enum Code: Sendable, Equatable {
        /// The entry has no source or resolver, or the source URL is unusable.
        case invalidSource
        /// The entry's asynchronous resolver threw.
        case resolverFailed
        /// An HTTP request or byte-source read failed.
        case network
        /// The container format could not be opened.
        case unsupportedFormat
        /// Decoding or decoder configuration failed.
        case decode
        /// The audio engine or output could not be configured or started.
        case audioOutput
        /// Seeking is unavailable for the active stream.
        case seekUnavailable
        /// An operation was explicitly cancelled. Superseded stale work is
        /// discarded silently and does not emit `.failed(.cancelled)`.
        case cancelled
    }

    /// Coarse failure category.
    public let code: Code
    /// Human-readable summary of the failure.
    public let message: String
    /// Optional diagnostic detail from the underlying failure; may be
    /// implementation-specific and should not be shown as primary UI copy.
    public let underlyingDescription: String?
    /// Optional localized description reported by the underlying failure (for
    /// example a resolver's `LocalizedError.errorDescription`). Hosts may use
    /// it as their user-facing error copy when present.
    public let underlyingLocalizedDescription: String?

    /// Creates a structured playback error. `underlyingDescription` is
    /// diagnostic detail and should not be used as primary UI copy.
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
}

/// Retry policy for recoverable resolver/network/decode failures.
public struct RetryPolicy: Sendable, Equatable {
    /// Number of retries after the first attempt. Zero means fail immediately.
    public var maxRetries: Int
    /// Delay before the first retry, in seconds.
    public var initialDelay: TimeInterval
    /// Upper bound for exponential retry delay, in seconds.
    public var maxDelay: TimeInterval

    /// Creates a retry policy. `maxRetries` is clamped to zero or greater and
    /// delays are clamped to zero or greater.
    public init(maxRetries: Int = 2, initialDelay: TimeInterval = 0.5, maxDelay: TimeInterval = 4.0) {
        self.maxRetries = max(0, maxRetries)
        self.initialDelay = max(0, initialDelay)
        self.maxDelay = max(0, maxDelay)
    }
}

/// Value-typed player configuration.
public struct DabPlayerConfiguration: Sendable, Equatable {
    /// Audio buffered before playback starts, in seconds. Negative values are
    /// clamped to zero.
    public var startupBufferDuration: TimeInterval
    /// Target streaming buffer duration used to size the bounded ring, in
    /// seconds. Values below 0.01 are clamped to 0.01.
    public var targetBufferDuration: TimeInterval
    /// Opt-in speculative trimming for MP3 streams that contain no Xing/Info
    /// trim metadata (so AudioToolbox leaves encoder delay/padding in the
    /// decoded output). When true:
    ///
    /// - Assumes the standard LAME leading encoder delay of 576 source sample
    ///   frames and removes it (converted to nearest output frames if output
    ///   and source sample rates differ).
    /// - If the active `AudioEntry.expectedDuration` is a finite positive
    ///   value, caps the audible output at that duration's frame count so the
    ///   unknown trailing padding is removed too; otherwise trailing padding
    ///   cannot be inferred and remains in the decoded output.
    /// - Never alters streams that already carry container/LAME trim metadata.
    ///
    /// Hosts enabling this accept mis-trim risk when an untagged encoder does
    /// not use the assumed delay. Defaults to false.
    public var assumeEncoderDelay: Bool
    /// Output sample rate; `nil` uses hardware-native rate (or 44.1 kHz when
    /// unavailable). Non-positive values are treated as `nil`.
    public var outputSampleRate: Double?
    /// Retry policy for recoverable failures.
    public var retryPolicy: RetryPolicy

    /// Creates a player configuration with the documented release defaults.
    public init(
        startupBufferDuration: TimeInterval = 0.1,
        targetBufferDuration: TimeInterval = 1.0,
        assumeEncoderDelay: Bool = false,
        outputSampleRate: Double? = nil,
        retryPolicy: RetryPolicy = RetryPolicy()
    ) {
        self.startupBufferDuration = max(0, startupBufferDuration)
        self.targetBufferDuration = max(0.01, targetBufferDuration)
        self.assumeEncoderDelay = assumeEncoderDelay
        if let outputSampleRate, outputSampleRate > 0 {
            self.outputSampleRate = outputSampleRate
        } else {
            self.outputSampleRate = nil
        }
        self.retryPolicy = retryPolicy
    }
}
