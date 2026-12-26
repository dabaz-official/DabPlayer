import Foundation

/// Stable identity of a deck inside a `DabMixer`.
public struct DeckID: Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    /// Caller-defined identifier, unique within its mixer while active.
    public let rawValue: String

    /// Creates a deck identifier.
    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    /// Creates a deck identifier from a string literal.
    public init(stringLiteral value: String) {
        self.rawValue = value
    }

    public var description: String { rawValue }
}

/// Public playback state of one deck.
public enum DeckState: Sendable, Equatable {
    /// No entry is loaded.
    case idle
    /// Resolving or opening the entry before it is buffered.
    case loading(entryID: String)
    /// Buffered, decoded, and silent at the prepared position. Call `start()`
    /// to make the deck audible.
    case ready(entryID: String)
    /// Waiting for or retrying audio data after playback has started, or
    /// refilling the ring after a seek request.
    case buffering(entryID: String)
    /// This deck is rendering into the shared mix bus.
    case playing(entryID: String)
    /// Playback is paused on an entry. Any short declick fade tail may still
    /// consume a bounded number of frames before the position freezes.
    case paused(entryID: String)
    /// Playback was stopped by the host and no entry is active.
    case stopped
    /// The entry reached its natural end. The entry remains loaded for info
    /// until `stop()`/`unload()` or a new `prepare(_:)`.
    case ended(entryID: String)
    /// A terminal failure for this deck only. Other decks keep rendering.
    case failed(entryID: String?, error: PlayerError)
}

/// Snapshot of a deck's rendered timeline position.
public struct DeckProgress: Sendable, Equatable {
    /// Current position in seconds on the deck's entry timeline.
    public var currentTime: TimeInterval
    /// Entry duration in seconds; zero means unknown.
    public var duration: TimeInterval
    /// Absolute buffered position on the `currentTime` timeline, or nil.
    public var bufferedTime: TimeInterval?
    /// Output-rate PCM frame rendered (or prepared) on the entry timeline.
    public var renderedFrame: Int64

    /// Creates a deck progress snapshot.
    public init(
        currentTime: TimeInterval,
        duration: TimeInterval,
        bufferedTime: TimeInterval? = nil,
        renderedFrame: Int64 = 0
    ) {
        self.currentTime = currentTime
        self.duration = duration
        self.bufferedTime = bufferedTime
        self.renderedFrame = renderedFrame
    }
}


/// Supported per-deck pitch-preserving playback-rate range and clamping.
public enum DeckPlaybackRateRange {
    /// Minimum supported rate (4x slower, longer output).
    public static let minimum: Float = 0.25
    /// Maximum supported rate (4x faster, shorter output).
    public static let maximum: Float = 4.0

    /// Clamps out-of-range values to `minimum...maximum`; non-finite values
    /// map to the default `1.0`.
    public static func clamp(_ rate: Float) -> Float {
        guard rate.isFinite else { return 1.0 }
        return min(max(rate, minimum), maximum)
    }
}

/// One scheduled playback-rate step for a deck at an absolute mixed-bus
/// output frame.
public struct DeckPlaybackRatePoint: Sendable, Equatable {
    /// Absolute mixed-bus output frame at which `rate` becomes effective.
    /// Negative frames are clamped to zero.
    public var busFrame: Int64
    /// Deck playback rate, clamped to `DeckPlaybackRateRange.minimum...maximum`;
    /// non-finite values become `1.0`.
    public var rate: Float

    /// Creates a scheduled rate step. The latest step at or before a rendered
    /// bus frame wins.
    public init(busFrame: Int64, rate: Float) {
        self.busFrame = max(0, busFrame)
        self.rate = DeckPlaybackRateRange.clamp(rate)
    }
}

/// One continuous linear playback-rate ramp on a deck's absolute mixed-bus
/// frame timeline.
///
/// At `startBusFrame` the effective rate is `startRate`; between endpoints it
/// interpolates linearly per output frame and reaches `endRate` exactly at
/// `endBusFrame`; at and after `endBusFrame` `endRate` is held until the ramp
/// is cleared or replaced. Negative frames clamp to zero. Rates clamp to
/// `DeckPlaybackRateRange.minimum...maximum` (`0.25...4.0`); non-finite values
/// map to `1.0`. A degenerate ramp with `endBusFrame <= startBusFrame` applies
/// `endRate` as a step at `startBusFrame`.
public struct DeckPlaybackRateRamp: Sendable, Equatable {
    /// Absolute mixed-bus output frame at which the ramp starts. Negative
    /// values clamp to zero.
    public var startBusFrame: Int64
    /// Absolute mixed-bus output frame at which `endRate` is reached exactly.
    /// Negative values clamp to zero.
    public var endBusFrame: Int64
    /// Effective rate at `startBusFrame`, clamped to `0.25...4.0`.
    public var startRate: Float
    /// Effective rate reached at `endBusFrame` and held afterward, clamped to
    /// `0.25...4.0`.
    public var endRate: Float

    /// Creates a continuous playback-rate ramp.
    public init(
        startBusFrame: Int64,
        endBusFrame: Int64,
        startRate: Float,
        endRate: Float
    ) {
        self.startBusFrame = max(0, startBusFrame)
        self.endBusFrame = max(0, endBusFrame)
        self.startRate = DeckPlaybackRateRange.clamp(startRate)
        self.endRate = DeckPlaybackRateRange.clamp(endRate)
    }

    func sanitized() -> DeckPlaybackRateRamp {
        DeckPlaybackRateRamp(
            startBusFrame: startBusFrame,
            endBusFrame: endBusFrame,
            startRate: startRate,
            endRate: endRate
        )
    }
}

/// One low-pass filter automation point on a deck's absolute mixed-bus frame
/// timeline.
///
/// A finite point sets the low-pass cutoff in Hz, clamped to `20...20_000`
/// (the render callback additionally limits cutoff to `min(20_000,
/// sampleRate * 0.45)`). Non-finite cutoff input maps the point to an explicit
/// bypass with cutoff stored at `20_000`. Bypass points keep the output
/// sample-exact dry and use a bounded smooth handoff around schedule
/// boundaries.
public struct DeckFilterPoint: Sendable, Equatable {
    /// Absolute mixed-bus output frame at which this point applies. Negative
    /// values are clamped to zero.
    public var busFrame: Int64
    /// Whether the filter is explicitly bypassed from this point.
    public var isBypassed: Bool
    /// Low-pass cutoff in Hz, clamped to `20...20_000`; non-finite input maps
    /// to bypass and stores `20_000`.
    public var cutoffHz: Float

    /// Creates a filter automation point.
    public init(
        busFrame: Int64,
        isBypassed: Bool = false,
        cutoffHz: Float
    ) {
        self.busFrame = max(0, busFrame)
        if cutoffHz.isFinite {
            self.isBypassed = isBypassed
            self.cutoffHz = min(max(cutoffHz, 20), 20_000)
        } else {
            self.isBypassed = true
            self.cutoffHz = 20_000
        }
    }

    func sanitized() -> DeckFilterPoint {
        DeckFilterPoint(
            busFrame: busFrame,
            isBypassed: isBypassed,
            cutoffHz: cutoffHz
        )
    }
}

/// Ordered per-deck events emitted on the main actor through
/// `DabMixerDelegate`. The delegate callback carries the `DeckID`.
public enum DeckEvent: Sendable {
    /// The deck state changed.
    case stateChanged(DeckState)
    /// The loaded entry changed. `nil` when no entry is loaded.
    case currentEntryChanged(entryID: String?)
    /// Throttled progress snapshot; also emitted on load/prepare settle,
    /// pause, stop, seek settle, end, and failure.
    case progress(DeckProgress)
    /// The deck reached the natural end of its entry.
    case ended(entryID: String)
    /// The deck failed terminally. Other decks are not affected.
    case failed(entryID: String?, error: PlayerError)
    /// Stream metadata snapshot for this deck, such as ICY fields.
    case metadata([String: String])
}

/// One gain breakpoint for a deck's per-frame gain envelope.
///
/// `frame` is an absolute frame on that deck's entry timeline: frame zero is
/// the first frame of the entry, and frames include a seek offset (a deck
/// sought to 0.25 s at 44.1 kHz reports `renderedFrame == 11025`). Frame
/// coordinates are output-rate PCM frames, the same coordinate reported by
/// `DabDeck.renderedFrame` and `DeckProgress.renderedFrame`.
public struct DeckGainPoint: Sendable, Equatable {
    /// Absolute deck timeline frame at which `gain` applies.
    public var frame: Int64
    /// Linear gain, clamped to `0...1`. Non-finite values become zero.
    public var gain: Float

    /// Creates a gain point. Negative frames are clamped to zero.
    public init(frame: Int64, gain: Float) {
        self.frame = max(0, frame)
        if gain.isFinite {
            self.gain = min(max(gain, 0), 1)
        } else {
            self.gain = 0
        }
    }
}

/// A piecewise-linear, sample-level per-deck gain envelope.
///
/// Between adjacent points the render callback linearly interpolates gain for
/// every frame; before the first point the deck's scalar `gain` applies, and
/// after the last point the last gain is held. A host can express arbitrary
/// power curves by supplying sufficiently dense points (for example one
/// breakpoint every few frames, or one per frame) computed with `cos`/`sin`.
/// Points are normalized to ascending frame order; duplicate frames keep the
/// last supplied gain. An empty envelope is equivalent to `nil`.
public struct DeckGainEnvelope: Sendable, Equatable {
    /// Normalized breakpoints in ascending frame order.
    public let points: [DeckGainPoint]

    /// Creates an envelope from gain points.
    public init(points: [DeckGainPoint]) {
        let ordered = points.enumerated().sorted { lhs, rhs in
            if lhs.element.frame != rhs.element.frame {
                return lhs.element.frame < rhs.element.frame
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
        var normalized: [DeckGainPoint] = []
        normalized.reserveCapacity(ordered.count)
        for point in ordered {
            if let last = normalized.last, last.frame == point.frame {
                normalized[normalized.count - 1] = point
            } else {
                normalized.append(point)
            }
        }
        self.points = normalized
    }
}

/// Receives ordered events for every deck hosted by a `DabMixer`.
@MainActor
public protocol DabMixerDelegate: AnyObject {
    /// Called on the main actor in event order, with the emitting deck's id.
    func dabMixer(_ mixer: DabMixer, deckID: DeckID, didEmit event: DeckEvent)
}
