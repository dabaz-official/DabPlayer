# DabPlayer Interface Draft

> **Status:** draft for Phase 0 review. The semantics below are the contract to
> validate; exact Swift spelling and defaults may change after the spike.

## Design rules

- Service-agnostic: no NetEase types, song models, or host queue policy.
- UI-agnostic: no SwiftUI, design tokens, or app state.
- One public facade, `@MainActor`, with all callbacks on the main actor.
- Internal network, decode, and render work runs off the main actor.
- Real-time render callbacks allocate nothing, take no locks, and never hop to
  an actor.
- Stale async completions are discarded by generation token after skip, stop,
  queue replacement, or a newer seek.

## Core types

```swift
public enum AudioSource: Sendable, Hashable {
    case remote(url: URL, headers: [String: String])
    case file(url: URL)
}

public enum ResolveReason: Sendable {
    case initialLoad
    case prefetch
    case retry(attempt: Int)
}

public struct AudioEntry: Identifiable, Sendable {
    /// Caller-defined identity, unique within the active queue. Duplicate
    /// songs or URLs must use distinct entry ids.
    public let id: String
    public let source: AudioSource?
    public let resolver: (@Sendable (ResolveReason) async throws -> AudioSource)?

    public init(
        id: String,
        source: AudioSource? = nil,
        resolver: (@Sendable (ResolveReason) async throws -> AudioSource)? = nil
    )
}
```

Rules:

- Either `source` or `resolver` must be present.
- If `resolver` is present it is authoritative for initial load, prefetch, and
  retries. Static `source` is for fixed URLs and local files.
- Resolving is lazy and just-in-time. A host can return a fresh expiring CDN
  URL when preloading the next entry or retrying a failed stream.
- A resolver must be safe to call from a non-main task. DabPlayer cancels
  in-flight resolution when its result is no longer needed.

## Facade

```swift
@MainActor
public final class DabPlayer {
    public init(configuration: DabPlayerConfiguration = .init())

    public weak var delegate: (any DabPlayerDelegate)?

    public private(set) var state: PlayerState { get }
    public private(set) var currentEntry: AudioEntry? { get }
    public private(set) var currentTime: TimeInterval { get }
    public private(set) var duration: TimeInterval { get }
    public private(set) var bufferedTime: TimeInterval? { get }
    public private(set) var isSeekable: Bool { get }

    public var volume: Float { get set }      // 0...1, player-level gain
    public var rate: Float { get set }        // 1.0 is normal speed
    public var loopMode: LoopMode { get set }

    public func play(_ entry: AudioEntry)
    public func setQueue(_ entries: [AudioEntry], startingAt index: Int)
    public func appendToQueue(_ entries: [AudioEntry])
    public func replaceUpcoming(_ entries: [AudioEntry])

    public func pause()
    public func resume()
    public func stop(clearQueue: Bool = true)
    public func seek(to time: TimeInterval)
    public func skipToNext()
    public func skipToPrevious()
}
```

Transport methods are synchronous requests; loading and resolution happen
asynchronously and report through state and events. Calling `play` replaces the
queue with the given entry and starts it. `setQueue` replaces the queue and
starts the entry at `startingAt`. `appendToQueue` and `replaceUpcoming` never
interrupt the current entry.

## State and events

```swift
public enum LoopMode: Sendable, Equatable {
    case off
    case one
    case all
}

public enum PlayerState: Sendable, Equatable {
    case idle
    case loading(entryID: String)
    case buffering(entryID: String)
    case playing(entryID: String)
    case paused(entryID: String)
    case stopped
    case failed(entryID: String?, error: PlayerError)
}

public struct PlayerProgress: Sendable, Equatable {
    public var currentTime: TimeInterval
    public var duration: TimeInterval
    public var bufferedTime: TimeInterval?
}

public enum PlayerEvent: Sendable {
    case stateChanged(PlayerState)
    case currentEntryChanged(entryID: String?)
    case progress(PlayerProgress)
    case queueEnded
    case metadata([String: String])   // e.g. ICY stream metadata when present
}

@MainActor
public protocol DabPlayerDelegate: AnyObject {
    func dabPlayer(_ player: DabPlayer, didEmit event: PlayerEvent)
}
```

- State changes are delivered in order on the main actor.
- `currentEntryChanged` fires at the audible start of an entry, not when it is
  preloaded or decoded.
- Progress is throttled (target: 4–10 updates per second while playing) and
  emits a final value on pause, stop, seek settle, and entry completion.
- `queueEnded` fires once when the queue finishes with `loopMode == .off`; state
  then becomes `.stopped`.
- A recoverable stream failure stays in `.buffering` while retry policy runs.
  `.failed` is terminal until the host calls a transport command again.

## Queue and auto-advance

- The library owns a linear queue and automatic advance. The host owns all
  higher-level queue policy and rebuilds upcoming entries with
  `replaceUpcoming(_:)` when its product model changes.
- `loopMode == .one` repeats the current entry at its end; `.all` wraps to the
  queue start; `.off` ends the queue after the last entry.
- Duplicate audio resources are allowed as long as entry ids are unique.
- Removing or replacing the current entry is not part of the initial interface;
  the host starts another entry explicitly.
- History, "played for N seconds" thresholds, and previous-track rules are host
  responsibilities. The library reports entry changes and progress.

## Gapless contract

- The next entry is preloaded and decoded ahead of the current entry's end.
- At the boundary, the next entry starts at its first audible PCM frame,
  immediately after the current entry's last audible frame, with no encoder
  delay, padding, or scheduler gap.
- Seamless auto-advance applies to all queue transitions in the core; crossfade
  is not part of DabPlayer and belongs to `DabMix`.
- The current entry's `currentEntryChanged` and queue index update occur at the
  audible boundary, aligned with what the user hears.
- Trim metadata is used when present. Streams without metadata use exact
  trimming only when the host opts into the documented assumption policy.
- Seeking is format-dependent; `isSeekable` reports the current entry's
  capability, and `seek(to:)` is a no-op/error state when unavailable.

## Configuration

```swift
public struct DabPlayerConfiguration: Sendable {
    public var startupBufferDuration: TimeInterval
    public var targetBufferDuration: TimeInterval
    public var assumeEncoderDelay: Bool
    public var outputSampleRate: Double?   // nil = hardware-native
    public var retryPolicy: RetryPolicy
}
```

Exact defaults are intentionally left open until Phase 0 measurements. The
configuration must remain value-typed and `Sendable`.

## Error model

```swift
public struct PlayerError: Error, Sendable, Equatable {
    public enum Code: Sendable, Equatable {
        case invalidSource
        case resolverFailed
        case network
        case unsupportedFormat
        case decode
        case audioOutput
        case seekUnavailable
        case cancelled
    }

    public let code: Code
    public let message: String
    public let underlyingDescription: String?
}
```

Errors are structured, never `NSError` in the public API. Recoverable retry
attempts stay internal; only terminal failures become `.failed`.

## Host responsibilities

- **Audio session and interruptions (iOS):** configure category/mode/policy,
  handle interruptions, route changes, and media-services reset, then call
  `pause`/`resume` or restart as appropriate.
- **Now Playing and remote commands:** bridge `currentEntryChanged`, state,
  progress, and host metadata to MediaPlayer; remote commands call the facade.
- **Catalog and metadata:** map host models to `AudioEntry` ids and resolve
  audio URLs; library events contain entry ids, not host song objects.
- **Queue policy:** Source queue, manual Queue, Continue Playing, History, and
  persistence remain in the host.
- **Effects:** EQ/custom nodes and frame taps are deferred to Phase 3. The
  internal graph must leave insertion points above the mixer.

## Phase 0 outcomes and remaining questions

Phase 0 evidence and measurements are recorded in `phase-0-findings.md` and
`../Spike/RESULTS.md`.

Resolved by Phase 0:

- **Graph:** `AVAudioSourceNode` pull with the C SPSC PCM ring is the primary
  graph; `AVAudioPlayerNode` scheduled buffers is a validated fallback.
- **Trailing-`moov` M4A:** handled with Range block reads (head block plus a
  tail block covering `moov`); startup cost is measured and requires a bounded
  block cache.
- **Trimming and gapless:** system `ExtAudioFile` honors LAME `Info` and M4A
  trim metadata; untagged MP3 requires the documented opt-in assumption.
- **Seek accuracy:** frame-exact on the tested MP3 and M4A fixtures. Over
  callback HTTP, M4A uses direct Range access while system MP3 seek scans
  forward through compressed bytes, so a byte-level MP3 seek strategy or a
  documented cost remains a Phase 1 item.

Still open for Phase 1:

- Final startup/buffer defaults (`startupBufferDuration`, `targetBufferDuration`)
  and real-time underrun/seek policy on a live audio device.
- Which format needs its own demux path (FLAC, Ogg Vorbis) and whether it stays
  in the core or an optional product.
- Whether `rate` should stay in the core facade or wait for Phase 3's effects
  graph.
- Audible-boundary event timing and the contract clarifications listed in
  `design-review-risks.md` / `phase-0-findings.md`.
