# DabPlayer Interface Contract

> **Status:** v1.8 additive public API contract (see
> [`CHANGELOG.md`](../CHANGELOG.md)). The single-entry core, preloaded gapless
> linear queue transitions, bounded byte-range MP3 seek (CBR/VBR,
> matching-rate and resampled output), sequential ICY HTTP streaming with
> metadata events, FLAC decoding/playback and bounded fixed-block seek,
> built-in parametric equalizer, custom effect units, mixed-output audio tap,
> the audio-clock-driven `PlayerClock` timeline, the additive multi-deck
> `DabMixer` / `DabDeck` output-mix API with per-frame gain envelopes,
> per-deck pitch-preserving playback rate with bus-frame scheduling and
> continuous linear rate-ramp automation, per-deck
> low-pass filter automation with bus-frame schedules, public
> offline manual rendering, the optional decoded PCM reader for host
> analysis (with full-entry prefetched reuse and source preflight), and the
> iOS interruption/route-change coordinator are implemented. Public Swift spelling and defaults are covered
> by the versioning policy below; host setup is illustrated in
> [`host-integration.md`](host-integration.md). The existing single-deck
> `DabPlayer` public API and behavior are unchanged.

## Design rules

- Service-agnostic: no NetEase types, song models, or host queue policy.
- UI-agnostic: no SwiftUI, design tokens, or app state.
- One public facade, `@MainActor`, with all callbacks on the main actor.
- Internal network, decode, and render work runs off the main actor.
- Real-time render callbacks allocate nothing, take no locks, and never hop to
  an actor.
- Stale async completions are discarded by generation token after skip, stop,
  queue replacement, or a newer seek.
- Multi-deck mixing uses one shared `AVAudioEngine` and one stereo mix bus.
  Each deck owns its PCM ring, background producer, gain state, and audio
  clock; the render callback mixes all active decks without locks,
  allocations, or actor/task hops. Crossfade curves and AutoMix policy are not
  part of the library.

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
    /// Optional host-provided audible duration, used only by the
    /// assumeEncoderDelay policy for metadata-less MP3 trimming.
    public let expectedDuration: TimeInterval?

    public init(
        id: String,
        source: AudioSource? = nil,
        resolver: (@Sendable (ResolveReason) async throws -> AudioSource)? = nil,
        expectedDuration: TimeInterval? = nil
    )
}
```

Rules:

- Either `source` or `resolver` must be present.
- `AudioSource.remote` headers are sent on every request; the player adds
  `Icy-MetaData: 1` unless the host supplied that header. A HEAD response with
  `icy-metaint` or no `Content-Length` opens a non-seekable sequential stream
  (stripping ICY metadata blocks and exposing `metadata` snapshots); fixed
  responses keep the range-addressable block cache.
- `expectedDuration` is ignored for streams that already carry container/LAME
  trim metadata; when finite and positive it lets the opt-in
  `assumeEncoderDelay` policy derive untagged MP3 trailing padding.
- If `resolver` is present it is authoritative for initial load, prefetch, and
  retries. Static `source` is for fixed URLs and local files. Starting an entry
  as the active entry resolves with `.initialLoad`; preloading an upcoming entry
  resolves with `.prefetch` and does not resolve again when promoted to current.
  Failures after the first resolve attempt retry with `.retry(attempt:)`
  starting at 1.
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
    public func play(_ entry: AudioEntry, from time: TimeInterval)
    public func setQueue(_ entries: [AudioEntry], startingAt index: Int)
    public func appendToQueue(_ entries: [AudioEntry])
    public func replaceUpcoming(_ entries: [AudioEntry])

    public func pause()
    public func resume()
    public func stop(clearQueue: Bool = true)
    public func seek(to time: TimeInterval)
    public func skipToNext()
    public func skipToPrevious()

    // Audio-clock timeline (lightweight pull API for host display links)
    public func clock() -> PlayerClock?
    public func renderedTime(atHostTime hostTime: TimeInterval) -> TimeInterval?
    public func audibleTime(atHostTime hostTime: TimeInterval) -> TimeInterval?
}
```

Transport methods are synchronous requests; loading and resolution happen
asynchronously and report through state and events. Calling `play` replaces the
queue with the given entry and starts it. `play(_:from:)` does the same at a
requested start time: after opening the source it clamps the value to the
opened duration and restarts at the resolved frame before audible startup when
the source is seekable; non-finite or negative values, non-seekable sources, and
unknown durations start from zero. `setQueue` replaces the queue and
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
- Timing semantics: `currentTime`, `PlayerProgress`, `currentEntryChanged`, and
  `queueEnded` follow the local rendered PCM timeline (ring frames consumed),
  not the physical output device's presentation clock. System/output-route
  latency (for example Bluetooth buffering) is not subtracted, so audible
  arrival can lag local state; events remain ordered on the main actor.
  `PlayerClock` exposes the same rendered timeline for pull-based host
  sampling and additionally reports output latency and a compensated
  `audibleTime`; the 125 ms progress event and `currentTime` behavior are
  unchanged.
- `queueEnded` fires once when the queue finishes with `loopMode == .off`; state
  then becomes `.stopped`.
- A recoverable stream failure stays in `.buffering` while retry policy runs.
  `.failed` is terminal until the host calls a transport command again.
- If the audio engine cannot restart after an output configuration change or a
  structural graph rewire (after its bounded retry budget), the facade cancels
  the active rings and becomes `.failed(entryID:error:)` with
  `PlayerError.Code.audioOutput` and message
  `Audio output route is unavailable`; the host must issue a new transport
  command to try playback again.
- `metadata` emits snapshots for the active entry on the main actor: static
  ICY response headers use lowercase keys (`icy-name`, `icy-genre`, `ice-url`,
  ...; `icy-metaint` is excluded) and in-stream fields keep protocol spelling
  (`StreamTitle`, `StreamUrl`). Snapshot changes are emitted in order after the
  entry becomes current; metadata for a preloaded next entry is buffered until
  that entry is audible. Sequential ICY streams report `duration == 0`,
  `isSeekable == false`, and `bufferedTime == nil`; `seek(to:)` is a no-op.
  On a recoverable sequential-stream failure, retry reopens a fresh streaming
  GET (skipping the HEAD selection probe), keeps the existing ring/entry
  timeline, and lets buffered frames drain while fresh connection frames append
  after them; `currentTime` and entry identity do not reset, and successful
  frames reset the per-outage retry count. ICY has no resume offset, so the
  missed broadcast interval cannot be fetched and a server replaying finite
  content from its start can duplicate content; if reconnecting outlasts the
  buffered audio, the facade shows `.buffering` until new frames arrive.
  Active non-seekable sequential entries do not preload the next queue entry
  or a `loopMode == .one` repeat, avoiding extra live HTTP connections.

## Audio-clock timeline

```swift
public struct PlayerClock: Sendable, Equatable {
    public let renderedTime: TimeInterval
    public let referenceHostTime: TimeInterval
    public let duration: TimeInterval
    public let playbackRate: Double
    public let outputLatency: TimeInterval
    public let isAdvancing: Bool

    public init(
        renderedTime: TimeInterval,
        referenceHostTime: TimeInterval,
        duration: TimeInterval,
        playbackRate: Double,
        outputLatency: TimeInterval,
        isAdvancing: Bool
    )
}

extension PlayerClock {
    public func renderedTime(atHostTime hostTime: TimeInterval) -> TimeInterval
    public func audibleTime(atHostTime hostTime: TimeInterval) -> TimeInterval
}

extension DabPlayer {
    public func clock() -> PlayerClock?
    public func renderedTime(atHostTime hostTime: TimeInterval) -> TimeInterval?
    public func audibleTime(atHostTime hostTime: TimeInterval) -> TimeInterval?
}
```

- **Pull, not push:** `clock()` is a lightweight, allocation-free main-actor
  read intended for a host display link (for example 60/120 Hz). DabPlayer
  installs no new high-frequency callback and emits no clock events; existing
  `currentTime` and 125 ms `PlayerProgress` updates are unchanged. It returns
  `nil` only when the audio engine is unavailable.
- **Anchors:** the `AVAudioSourceNode` render block publishes a lock-free
  anchor on every buffer:
  `renderedTime = seekBaseTime + framesRead / sampleRate`. The reference host
  time uses `AudioTimeStamp.mHostTime` when
  `kAudioTimeStampHostTimeValid` is set, otherwise `mach_absolute_time()`.
  Both are converted to monotonic seconds with `mach_timebase_info`
  (`ticks * numer / denom / 1e9`), the same domain as
  `CACurrentMediaTime()`. The render path only writes atomic/seqlock fields;
  it takes no locks, allocates nothing, and never hops to a task, queue, or
  actor.
- **Extrapolation:** `renderedTime(atHostTime:)` advances from the anchor by
  `(hostTime - referenceHostTime) * playbackRate` while `isAdvancing`, then
  clamps to `0...duration`. A `duration` of zero means unknown and applies no
  upper clamp (the lower bound remains zero). A frozen clock returns its
  anchor regardless of host time.
- **Audible time:** `audibleTime(atHostTime: hostTime)` evaluates the rendered
  timeline at `hostTime - outputLatency`, because sound heard now was rendered
  one output latency earlier. Latency is wall-clock seconds, so at non-unit
  rates the elapsed interval is scaled by `playbackRate`. `renderedTime` never
  subtracts latency; `outputLatency` is included once, from a single source
  (see below), so the two APIs do not double-count.
- **State rules:** while playing without an underrun, `isAdvancing` is true and
  `playbackRate` is the configured rate (normally 1.0, otherwise `rate`).
  Paused, stopped, buffering, loading, and failed states freeze the anchor
  with `isAdvancing == false` and `playbackRate == 0`. Seek, entry change, and
  queue handoff reset the anchor to the new timeline position immediately.
  Render underruns freeze at the last actually rendered position and are never
  extrapolated. Unknown duration leaves the anchor unbounded above as above.
- **Output latency:** in manual rendering mode `outputLatency` is always zero.
  In realtime mode it prefers `AVAudioEngine.outputNode.presentationLatency`
  and falls back only when that is unavailable/non-positive: on iOS to
  `AVAudioSession.sharedInstance().outputLatency`; on macOS to the default
  output device's CoreAudio `device latency + safety offset + stream latency`
  divided by its nominal sample rate. It refreshes when the engine starts, on
  `AVAudioEngineConfigurationChange`, on iOS route changes, and periodically
  (throttled to roughly once per second while active).

## Multi-deck mixer and output bus

The additive `DabMixer` / `DabDeck` surface provides the multi-deck mechanism
for a host or `DabMix` to schedule crossfades. It does not contain crossfade
curves, transition policy, beat analysis, or AutoMix, and it does not alter
`DabPlayer` or its linear queue. It also includes per-deck pitch-preserving
playback rate with shared-bus frame scheduling and a public offline
manual-rendering mode for deterministic sample-level tests and host offline
processing.

```swift
public enum DabMixerRenderingMode: Sendable, Equatable {
    case realtime
    case manualRendering
}

public struct DabMixerRenderedFrames: Sendable, Equatable {
    public let left: [Float]
    public let right: [Float]
    public init(left: [Float], right: [Float])
    public var frameCount: Int { get }
}

public struct DabMixerRenderingError: Error, Sendable, Equatable, LocalizedError {
    public let message: String
    public init(message: String)
    public var errorDescription: String? { get }
}

public struct DeckID: Hashable, Sendable, ExpressibleByStringLiteral,
                      CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String)
    public init(stringLiteral value: String)
}

public enum DeckState: Sendable, Equatable {
    case idle
    case loading(entryID: String)
    case ready(entryID: String)       // buffered, decoded, silent at prepared frame
    case buffering(entryID: String)
    case playing(entryID: String)
    case paused(entryID: String)
    case stopped
    case ended(entryID: String)       // natural end
    case failed(entryID: String?, error: PlayerError)
}

public struct DeckProgress: Sendable, Equatable {
    public var currentTime: TimeInterval
    public var duration: TimeInterval
    public var bufferedTime: TimeInterval?
    public var renderedFrame: Int64
}

public enum DeckEvent: Sendable {
    case stateChanged(DeckState)
    case currentEntryChanged(entryID: String?)
    case progress(DeckProgress)
    case ended(entryID: String)
    case failed(entryID: String?, error: PlayerError)
    case metadata([String: String])
}

public struct DeckGainPoint: Sendable, Equatable {
    public var frame: Int64             // absolute deck timeline frame
    public var gain: Float              // clamped 0...1; non-finite -> 0
    public init(frame: Int64, gain: Float)
}

public struct DeckGainEnvelope: Sendable, Equatable {
    public let points: [DeckGainPoint]  // normalized ascending frames
    public init(points: [DeckGainPoint])
}

public enum DeckPlaybackRateRange {
    public static let minimum: Float = 0.25
    public static let maximum: Float = 4.0
    public static func clamp(_ rate: Float) -> Float
}

public struct DeckPlaybackRatePoint: Sendable, Equatable {
    public var busFrame: Int64          // absolute mixed-bus output frame
    public var rate: Float              // clamped 0.25...4.0; non-finite -> 1
    public init(busFrame: Int64, rate: Float)
}

public struct DeckPlaybackRateRamp: Sendable, Equatable {
    public var startBusFrame: Int64     // absolute mixed-bus output frame
    public var endBusFrame: Int64       // absolute mixed-bus output frame
    public var startRate: Float         // clamped 0.25...4.0; non-finite -> 1
    public var endRate: Float           // clamped 0.25...4.0; non-finite -> 1
    public init(
        startBusFrame: Int64,
        endBusFrame: Int64,
        startRate: Float,
        endRate: Float
    )
}

public struct DeckFilterPoint: Sendable, Equatable {
    public var busFrame: Int64          // absolute mixed-bus output frame
    public var isBypassed: Bool         // explicit dry bypass from this frame
    public var cutoffHz: Float          // clamped 20...20_000; non-finite -> bypass
    public init(
        busFrame: Int64,
        isBypassed: Bool = false,
        cutoffHz: Float
    )
}

@MainActor
public protocol DabMixerDelegate: AnyObject {
    func dabMixer(_ mixer: DabMixer, deckID: DeckID, didEmit event: DeckEvent)
}

@MainActor
public final class DabMixer {
    public convenience init(
        configuration: DabPlayerConfiguration = .init(),
        renderingMode: DabMixerRenderingMode = .realtime,
        maximumDeckCount: Int = 4,
        declickFrameCount: Int = 64
    )
    public func renderOffline(frames: Int) throws -> DabMixerRenderedFrames

    public let configuration: DabPlayerConfiguration
    public let sampleRate: Double
    public let maximumDeckCount: Int
    public let declickFrameCount: Int
    public weak var delegate: (any DabMixerDelegate)?

    public var volume: Float             // master mixed-bus gain 0...1
    public var equalizerBands: [EqualizerBand] // max 16; empty = direct path
    public var equalizerPreampGain: Float // clamped -24...24 dB; applies while EQ connected
    public var audioTap: AudioFrameTap?  // mixed output tap
    public var renderedFrames: Int64     // mixed-bus frames rendered so far
    public var lastRenderUnderrun: Bool

    public func clock() -> PlayerClock?  // mixed-bus clock, duration == 0
    public func renderedTime(atHostTime hostTime: TimeInterval) -> TimeInterval?
    public func audibleTime(atHostTime hostTime: TimeInterval) -> TimeInterval?

    @discardableResult
    public func makeDeck(id: DeckID) -> DabDeck?
    public func deck(_ id: DeckID) -> DabDeck?
    public var decks: [DabDeck] { get }
    public func removeDeck(_ id: DeckID)
}

@MainActor
public final class DabDeck {
    public let id: DeckID
    public private(set) var state: DeckState
    public private(set) var currentEntry: AudioEntry?
    public var entry: AudioEntry? { get }
    public var entryID: String? { get }
    public private(set) var duration: TimeInterval
    public private(set) var isSeekable: Bool
    public var gain: Float               // scalar deck gain 0...1
    public private(set) var gainEnvelope: DeckGainEnvelope?
    public var playbackRate: Float       // scalar pitch-preserving rate 0.25...4
    public private(set) var playbackRateSteps: [DeckPlaybackRatePoint]
    public private(set) var playbackRateRamp: DeckPlaybackRateRamp?
    public private(set) var filterPoints: [DeckFilterPoint]
    public var lastRenderUnderrun: Bool { get }

    public var currentTime: TimeInterval { get }
    public var renderedTime: TimeInterval { get }  // alias of currentTime
    public var renderedFrame: Int64 { get }        // absolute entry frame
    public var bufferedTime: TimeInterval? { get }

    public func clock() -> PlayerClock?
    public func renderedTime(atHostTime hostTime: TimeInterval) -> TimeInterval?
    public func audibleTime(atHostTime hostTime: TimeInterval) -> TimeInterval?

    public func prepare(_ entry: AudioEntry, from time: TimeInterval = 0)
    public func prepare(_ entry: AudioEntry, fromFrame frame: Int64)
    public func load(_ entry: AudioEntry, from time: TimeInterval = 0)
    public func play(_ entry: AudioEntry, from time: TimeInterval = 0)

    public func start()
    public func start(atBusFrame frame: Int64)
    public func start(atBusTime time: TimeInterval)
    public func resume()
    public func pause()
    public func stop()
    public func unload()
    public func release()
    public func seek(to time: TimeInterval)
    public func setGainEnvelope(_ envelope: DeckGainEnvelope?)
    public func setPlaybackRate(_ rate: Float, atBusFrame frame: Int64)
    public func setPlaybackRate(_ rate: Float, atBusTime time: TimeInterval)
    public func clearPlaybackRateSchedule()
    public func setPlaybackRateRamp(_ ramp: DeckPlaybackRateRamp)
    public func clearPlaybackRateRamp()
    public func setFilterPoints(_ points: [DeckFilterPoint])
    public func clearFilterPoints()
}
```

### Mixing and deck lifecycle

- **Offline manual rendering:** `init(configuration:renderingMode:...)` with
  `.manualRendering` creates an offline `AVAudioEngine` with no audio device.
  `renderOffline(frames:)` is a synchronous main-actor call that renders the
  next `frames` stereo mixed-bus samples and returns them as
  `DabMixerRenderedFrames` (planar Float32 left/right arrays, both length
  `frames`; `frameCount` is the shorter channel length). The call starts the
  offline engine on demand, advances `DabMixer.renderedFrames`, deck frame
  positions/clocks, scheduled `start(atBusFrame:)` boundaries, gain envelopes,
  declick ramps, master volume, pause/stop transitions, and natural-end events
  exactly as real-time rendering does. Non-positive `frames` returns an empty
  block without touching the engine. Calling `renderOffline(frames:)` on a
  `.realtime` mixer throws `DabMixerRenderingError` without starting hardware.
  Offline render failures are also thrown as `DabMixerRenderingError` with a
  diagnostic `message`. Realtime behavior is unchanged when `renderingMode` is
  omitted; the mode is fixed for the mixer's lifetime.
- **One shared output graph:** every deck made from a `DabMixer` shares its
  single `AVAudioEngine`, source node, main mixer, and stereo output bus. All
  active decks are summed by the C mix callback; there is no per-deck engine.
  `maximumDeckCount` bounds simultaneous active decks (default 4; slots freed
  by `release()` or `removeDeck(_:)` can be reused). `makeDeck` returns nil on
  duplicate active id or when all slots are in use.
- **Independent decks:** each deck has its own `AudioEntry`, resolver/byte
  source, decode producer, PCM ring, clock, state, progress, gain, and errors.
  Starting, pausing, seeking, stopping, failing, or releasing one deck does not
  pause, stop, or reset other decks on the bus. A held deck reference whose
  `release()`/`removeDeck(_:)` was called becomes inert.
- **Silent prewarm:** `prepare(_:from:)` / `load(_:from:)` / `prepare(_:fromFrame:)`
  load, open, and decode into the deck's ring while the deck is not consuming.
  `DeckState.loading` settles at `.ready` once the startup threshold is
  buffered; the engine may already be running and emitting zeros, but the
  prepared deck consumes zero ring frames and contributes no audible output.
  There is no play-then-pause step. `renderedFrame` stays at the prepared
  offset (zero for `from: 0`) until `start()` consumes frames.
- **Frame/time starts:** `start(atBusFrame:)` schedules the deck to begin
  consuming its ring at that absolute mixed-bus output frame (read
  `DabMixer.renderedFrames` for the current bus coordinate); frames before the
  boundary stay silent and the deck's first consumed entry frame appears at
  exactly that bus frame, even inside a render buffer. Multiple decks starting
  at the same bus frame begin on that same sample. `start(atBusTime:)` converts
  seconds to a bus frame. `start()`/`resume()` start immediately at the next
  bus frame. `prepare(_:from:)`/`prepare(_:fromFrame:)` select the initial
  entry position while silent. Calling `start()`/`play(_:from:)` while still
  loading queues playback for readiness.
- **Stop, pause, unload, release:** `pause()` stops consuming and preserves the
  position; `resume()`/`start()` continue from that frame. `stop()` cancels the
  producer, fades out over the declick window when audible, clears the entry,
  and leaves `.stopped` reusable by `prepare`. `unload()` immediately detaches
  the current ring/entry and returns to `.idle`; `release()`/`removeDeck(_:)`
  immediately detach the deck and free its mixer slot. `unload` and `release`
  are hard teardown (no declick tail); fade/stop first when a click-free exit
  is required. `prepare` replaces any previous entry and clears the previous
  gain envelope (scalar `gain` persists); replacing an audible entry is also a
  hard transition.
- **Seek:** `seek(to:)` clamps to `0...duration`, is a no-op unless the active
  entry is seekable with known duration, and preserves `.playing`, `.paused`,
  or `.ready` intent through `.buffering`. The new ring is built at the seek
  frame while other decks keep rendering; stale producer events are ignored
  by generation token. A playing deck resumes at the new frame on readiness.
- **Failure isolation:** a deck's resolver/network/decode/invalid-source
  failure is terminal only for that deck (`.failed(entryID:error:)` plus a
  `.failed` event); other decks keep rendering and the shared engine keeps
  running. An output-route/engine failure is necessarily bus-wide and fails the
  active decks with `PlayerError.Code.audioOutput`.

### Per-deck gain and envelopes

- **Gain model:** `DabDeck.gain` is an independent scalar `0...1` (non-finite
  values become 1) for that deck. `DabMixer.volume` is the master gain `0...1`
  applied to every sample of the mixed bus after summing decks; it also
  preserves player-level volume control and is what the output tap observes.
  Master-volume changes ramp over the same `declickFrameCount` window inside
  the render callback (immediate when `declickFrameCount == 0`).
  `AVAudioEngine`'s main-mixer volume is left at unity because the mix
  callback owns master gain.
- **Scalar updates are declicked:** changing `gain`, starting a deck with a
  scalar gain, pausing, and stopping ramp over `declickFrameCount` frames
  (default 64; `0` disables automatic ramps for exact sample tests). A start
  ramp's first frame uses `1/N` of target so the very first frame is nonzero
  when target is nonzero. A stop/pause fade consumes at most `N` tail frames
  while falling to zero, then stops consuming. Deck start/stop/gain changes
  therefore do not step discontinuously or drop host frames: ramps are
  evaluated inside the render callback, never on a main-thread timer.
- **Arbitrary envelopes:** `setGainEnvelope(_:)` publishes an immutable
  `DeckGainEnvelope` breakpoint list. Point frames are absolute deck timeline
  frames on the entry coordinate (the same coordinate as `renderedFrame`;
  seek offsets are included). Between adjacent breakpoints the render callback
  linearly interpolates gain for every output frame; before the first point
  scalar `gain` applies, and after the last point the last gain is held.
  Duplicate frames keep the last supplied point; empty/nil clears automation.
  A host can express arbitrary power curves by computing `cos`/`sin` values
  with dense breakpoints (for example every few frames or one per frame); no
  crossfade curve is built into DabPlayer. Envelopes may be set while loading
  or ready and take effect on start; `prepare` clears a previous envelope and
  `gain = ...` clears automation to the new scalar.
- **Click-free composition:** an envelope already active at the deck's start
  frame (first point at or before that frame) is applied exactly from frame
  zero, with no extra hidden ramp, so hosts own fade-in curves; starting such
  an envelope at gain zero avoids pop. An envelope that begins later or
  replaces another schedule is applied at its frame; if its first value jumps
  from the current applied gain, the declick window smooths that discontinuity
  over `declickFrameCount` frames, while a continuous envelope remains
  sample-exact. `setGainEnvelope(nil)` similarly declicks back to scalar gain.
- The bus render callback loads scalar/schedule pointers atomically once per
  deck per callback and evaluates gain per frame; it performs no locks,
  allocation, or concurrency hops.

### Per-deck playback rate and bus-frame schedules

- **Range and pitch behavior:** `DabDeck.playbackRate` defaults to `1.0` and
  is clamped to `DeckPlaybackRateRange.minimum...maximum` (`0.25...4.0`) with
  non-finite values mapped to `1.0`, matching `DabPlayer.rate`. Non-unit rates
  are pitch-preserving tempo changes (source pitch is preserved), never raw
  resampling pitch shift. The rate of one deck never alters another deck on
  the shared bus. `DabPlayer.rate` on the single-deck facade is unchanged.
- **Scalar vs scheduled steps vs ramps:** `playbackRate = value` sets the
  scalar rate and clears all scheduled rate automation (discrete
  `playbackRateSteps` and any continuous `playbackRateRamp`).
  `setPlaybackRate(_:atBusFrame:)` (or `atBusTime:` converted with
  `sampleRate`) clears any active continuous ramp and schedules an additional
  step in an ascending, immutable `busFrame` schedule exposed as
  `playbackRateSteps`: the latest step whose `busFrame <=` the output frame
  being rendered wins. Calling at the same bus frame replaces that step;
  multiple distinct frames form a multi-step schedule. `setPlaybackRateRamp`
  replaces any active ramp and clears all scheduled steps; continuous ramps
  and discrete steps are mutually exclusive through the public API. Steps and
  ramps are evaluated by the render callback for every output frame at the
  exact absolute shared-bus frame, with no main-thread timer.
- **Preparation and scheduling:** scalar rate, steps, and ramps can be set
  while loading, ready, or paused before a scheduled `start(atBusFrame:)`;
  they apply starting with the deck's first consumed entry frame. A step or
  ramp whose start frame is already past at publication applies from the next
  rendered output frame without retroactively altering already-rendered audio
  or the media position. `clearPlaybackRateSchedule()` clears both scheduled
  steps and any continuous ramp without changing the scalar rate;
  `clearPlaybackRateRamp()` clears only the ramp. Scheduled steps and ramps
  are retained across pause/resume (bus frames passed while paused apply on
  the first frame after resume), but are cleared by scalar
  `playbackRate = ...`, another automation form, `prepare`/`load`, `seek(to:)`,
  `stop()`, `unload()`, terminal failure, natural end, and `release()`.
  Scalar `playbackRate` is retained across `prepare`/`stop`/failure/natural
  end until changed; pause/resume does not reset it.
- **Time-stretch and boundary behavior:** non-unit playback uses a streaming
  WSOLA (waveform-similarity overlap-add) time-stretch per deck inside the C
  mix callback: 512-frame Hann window, 256-frame synthesis hop, ±128-frame
  similarity search, fixed per-deck FIFO lookahead, no per-deck engine and no
  render-path allocation or locks. Decks that stay at `1.0` for their entire
  timeline use the existing direct PCM path and remain sample-exact. A rate
  step is exact in the media ruler, clock, natural-end integration, and
  scheduled bus boundary at the output frame: a 1.0 -> non-1.0 change engages
  the stretcher continuously from the next source frame. Because grain
  selection is block-based, an already-engaged stretcher's audio grain switches
  at the next 256-output-frame synthesis block boundary (at most about 5.8 ms
  at 44.1 kHz) with Hann overlap/similarity alignment and no silence gap or
  click; the timeline/clock/event boundary is exact at the scheduled frame.
  See ADR 0004 for the architecture and known quality limits.
- **Timing under rate:** `currentTime`, `renderedTime`, `renderedFrame`,
  `duration`, `bufferedTime`, `DeckProgress`, and deck clock `renderedTime`
  are **media/source timeline** values. Under a per-output-frame effective
  rate `R(n)` (constant scalar/steps or a continuous ramp), the media ruler
  advances `R(n)` media frames for each output frame `n`; the render callback
  integrates the exact per-frame values into `mediaOffset` in double
  precision. A constant-rate deck reaches natural end after
  `ceil(remainingMediaFrames / R)` output frames; a ramped deck reaches it at
  the first output frame whose exact integrated media position reaches the
  source end within the existing `1e-9`-frame tolerance (the final WSOLA
  window may smooth per ADR 0004). `renderedFrame` is
  `seekStartFrame + floor(mediaPosition)` clamped to the duration media-frame
  bound. `DeckProgress`/events stay ordered and throttled as before; natural
  end emits final progress, `.stateChanged(.ended)`, and `.ended` once.
  Clock anchors publish the integrated `renderedTime` and the effective deck
  rate at the last rendered output frame of each render callback as
  `playbackRate`, so `clock().renderedTime(atHostTime:)` extrapolates media
  time at that instantaneous rate while advancing; `DabMixer.clock()` remains
  the mixed-bus output-frame clock. Gain envelope breakpoints remain in media
  timeline frames (at effective rate `R` an envelope spanning `F` media frames
  lasts while the integrated media ruler covers `F`); declick ramps remain in
  output frames. Seek, pause/resume, stop, unload, failure isolation, manual
  offline rendering, and slot reuse retain the documented behavior above
  under non-unit rate; a streaming deck without enough FIFO/ring lookahead
  reports the normal buffering/underrun state and resumes from the frozen
  media ruler.

### Continuous playback-rate ramps

- **Public ramp:** `DeckPlaybackRateRamp` carries `startBusFrame` and
  `endBusFrame` (absolute mixed-bus output frames, negative values clamp to
  zero) plus `startRate` and `endRate` (clamped to
  `DeckPlaybackRateRange.minimum...maximum` `0.25...4.0`; non-finite values
  map to `1.0`). `DabDeck.setPlaybackRateRamp(_:)` sanitizes current stored
  properties, publishes one immutable C ramp schedule, and clears discrete
  `playbackRateSteps`; `playbackRateRamp` is the read-only normalized view and
  `clearPlaybackRateRamp()` clears only the ramp without changing scalar
  `playbackRate`.
- **Endpoint and interpolation semantics:** the ramp is evaluated per output
  frame on the absolute shared mixed-bus frame timeline. For
  `busFrame < startBusFrame`, existing scalar/step rate applies (set scalar
  `playbackRate == startRate` for a continuous handoff). At
  `busFrame == startBusFrame` the effective rate is exactly `startRate`;
  between endpoints it progresses linearly per output frame
  (`startRate + (endRate - startRate) * (busFrame - startBusFrame) /
  (endBusFrame - startBusFrame)`) and at `busFrame == endBusFrame` it is
  exactly `endRate`; `endRate` is held for all later frames until cleared or
  replaced. A degenerate ramp with `endBusFrame <= startBusFrame` applies
  `endRate` as a step at `startBusFrame`. A ramp start already in the past
  applies from the next rendered output frame using the formula at the current
  absolute bus frame (if the whole window is past, `endRate` applies
  immediately); a schedule published while a render callback is in flight
  takes effect on the following callback.
- **Integration and clocks:** the exact per-output-frame effective rate is
  accumulated into the media ruler in double precision (not a block
  approximation), so `currentTime`, `renderedTime`, `renderedFrame`,
  `duration`, `DeckProgress`, clock `renderedTime`, and natural-end timing
  follow the ramp integral. `DabDeck.clock().playbackRate` reports the
  instantaneous effective rate at the last rendered output frame of the most
  recent render callback; `clock().isAdvancing` remains true while consuming
  and false when paused/ended/underrun. Manual one-frame rendering exposes
  the exact per-frame trajectory; larger buffers report the last frame's
  rate in the anchor and extrapolate between callbacks at that static rate.
  The audio grain switch remains the streaming WSOLA 256-output-frame
  synthesis block boundary (~5.8 ms at 44.1 kHz) with the ADR 0004
  lookahead/underrun limits and pitch preservation; within the ±8% beat-match
  window ramps are smooth/click-free with no silence gap or dropped frames.
- **Rate-1.0 and automation composition:** a ramp that never moves the rate
  outside the direct-path `1.0 ± 1e-6` band (for example `1.0 -> 1.0`) leaves
  the direct PCM path sample-exact. Any non-unit rate engages WSOLA for that
  timeline and remains engaged after returning to `1.0`, as in ADR 0004.
  Filtering remains after rate processing and before gain; gain envelopes stay
  in media-timeline frames while filter points and ramp endpoints use absolute
  mixed-bus frames. Per-deck ramps do not alter other decks, rings/readers,
  gain/filter schedules, events, or engine state.
- **Precedence and settlement:** continuous ramps and discrete steps are
  mutually exclusive through public API: `setPlaybackRateRamp` clears steps and
  replaces any prior ramp; `setPlaybackRate(_:atBusFrame:)` clears any ramp and
  publishes steps; scalar `playbackRate = ...` writes the scalar first, then
  clears both steps and ramp; `clearPlaybackRateSchedule()` clears both;
  `clearPlaybackRateRamp()` clears only the ramp and reverts to scalar on the
  next rendered frame. For a completed recovery ramp ending at `1.0`, the
  exact host sequence is to call `deck.playbackRate = 1.0` at or after
  `endBusFrame`: the ramp has already reached/held `endRate == 1.0`, so the
  scalar commit and ramp removal produce no rate discontinuity (the setter
  writes scalar before clearing the ramp). Do not call
  `clearPlaybackRateRamp()` alone at ramp end while scalar still holds the old
  matched rate; that reverts to scalar.
- **Lifecycle:** the ramp schedule is retained across pause/resume; the
  paused deck's media position/clock freeze, while shared bus frames may
  continue (for another deck or silence), so on resume the ramp is evaluated
  at the current absolute bus frame (matching discrete-step pause/resume
  behavior). The ramp is cleared by `clearPlaybackRateRamp()`,
  `clearPlaybackRateSchedule()`, scalar `playbackRate = ...`, discrete
  `setPlaybackRate(_:atBusFrame:)`/`setPlaybackRate(_:atBusTime:)`,
  `prepare`/`load`, `seek(to:)`, `stop()`, `unload()`, terminal failure,
  natural end, `release()`, and slot reuse. Scalar `playbackRate` persists as
  documented above. See
  [`adr/0008-continuous-playback-rate-ramp.md`](adr/0008-continuous-playback-rate-ramp.md).

### Per-deck low-pass filter automation

- **Low-pass response:** each deck can apply an independent stereo low-pass
  filter with exact bypass by default. The filter is a stable 2-pole
  Butterworth-like biquad (`Q = 1/sqrt(2)`, unity DC gain, no resonance or
  boost) with one shared per-frame cutoff and independent left/right state
  (transposed Direct Form II, double precision). There is no high-pass, shelf,
  boost, multiband EQ, or Q control. Cutoff is clamped to `20...20_000` Hz and
  additionally to `min(20_000, sampleRate * 0.45)` in the render callback.
- **Public points and schedule:** `DeckFilterPoint` carries an absolute
  mixed-bus output `busFrame` (negative clamps to zero), an explicit
  `isBypassed` flag (default `false`), and `cutoffHz` (finite values clamp to
  `20...20_000`; non-finite input maps the point to explicit bypass and stores
  `20_000`). `DabDeck.setFilterPoints(_:)` sanitizes points, normalizes them
  to ascending `busFrame` order (duplicate frames keep the last supplied
  point), and publishes an immutable C filter schedule; `filterPoints` is the
  read-only normalized view. Empty points clears the schedule. Setting a
  schedule replaces any previous one; a point whose frame is already in the
  past applies from the next rendered output frame, and a schedule published
  while a render callback is in flight takes effect on the following callback.
  Schedules can be set while loading, ready, or paused before
  `start(atBusFrame:)`, and while a deck is already playing.
- **Schedule evaluation:** the render callback evaluates the immutable
  schedule at every output frame from the absolute mixed-bus frame (no
  main-thread timer or per-frame host callback):
  - Before the first point: exact dry bypass.
  - Between consecutive finite points: cutoff interpolates exponentially
    (log-frequency), `f(t) = exp(ln f0 + (ln f1 - ln f0) * t)` with `t`
    clamped to `0...1`.
  - After the last finite point: cutoff is held. An explicit bypass point
    keeps the deck in exact dry bypass from its frame onward until a later
    finite point. A schedule containing only bypass points leaves output
    sample-exact dry.
  - Boundary smoothing uses a fixed 128-output-frame linear wet/dry mix
    window: a finite run starting after bypass ramps wet mix from `1/128` at
    its first frame to `1.0` at the 128th frame, and a finite run ending at a
    bypass point fades as `(bypassFrame - busFrame) / 128` to exact dry at the
    bypass frame (the smaller mix wins if runs are closer than 128 frames).
    Explicit bypass and all frames before the first finite point avoid filter
    state processing and preserve the exact dry path.
- **Signal path and timeline:** filtering applies per deck/channel after PCM
  read or WSOLA playback-rate processing and before that deck's gain
  envelope/scalar/declick gain and bus sum; `DabMixer.volume` remains a
  post-sum master gain. Filter schedules use absolute mixed-bus frames and are
  independent of deck playback rate; works at rate `1.0` and non-unit WSOLA
  rates without changing media timeline, `currentTime`/`renderedFrame`/
  `duration`/clocks/progress/events, natural end, gain envelopes, or rate
  schedules. Filtering one deck leaves other decks untouched.
- **Lifecycle and coexistence:** the schedule is retained across
  pause/resume (state freezes while not consuming and continues on resume; a
  declick pause tail keeps filtering). The schedule and filter state clear on
  `clearFilterPoints()`, empty `setFilterPoints([])`, `prepare`/`load`,
  `seek(to:)`, `stop()`, `unload()`, terminal failure, natural end, and
  `release()`; slot reuse starts bypassed. Filter state is reset whenever the
  deck timeline is replaced and whenever a segment is inactive/bypassed.
  `clearFilterPoints()` returns to sample-exact dry from the next rendered
  frame without a fade; schedule a bypass point for a click-free exit.
  Playback-rate updates/schedules and filter updates/schedules are independent
  (changing rate or clearing rate steps does not clear filter automation, and
  vice versa).
- **Realtime safety:** the main actor publishes the immutable schedule via
  atomic release/acquire swap with render-generation retirement like gain/rate
  schedules. The render callback takes no locks, allocates nothing, calls no
  Objective-C/actor code, and keeps fixed per-deck/channel filter state in the
  control block. Biquad coefficients are recomputed only when the scheduled
  cutoff changes (constant-cutoff segments recompute once); sweeps use
  deterministic `exp`/`cos`/`sin` math. The C implementation and
  exact boundaries are recorded in
  [`adr/0007-per-deck-low-pass-filter.md`](adr/0007-per-deck-low-pass-filter.md).

### Deck state, timing, clocks, and events

- **Live frame reads:** `DabDeck.currentTime`/`renderedTime`/`renderedFrame`
  derive from the render callback's lock-free media/source position plus the
  seek base, so a host can inspect frame position between renders without
  waiting for the 125 ms progress tick. Under playback rate `R` this media
  position advances at `R` source frames per output frame as documented above. `bufferedTime` is the absolute buffered position on the
  same timeline (nil when unknown/not applicable). `duration` and `isSeekable`
  update when the container opens. Terminal `.stopped`/`.idle` report zero;
  `.ended`/`.failed` retain their final position and entry info.
- **Per-deck clock:** each deck owns a lock-free `DRPlayerClock` published by
  the same render callback as the single-deck engine, using the same
  `PlayerClock` fields/`mach_absolute_time` host-time domain.
  `DabDeck.clock()` returns `renderedTime`, `referenceHostTime`, `duration`,
  `playbackRate` (the effective pitch-preserving deck rate while advancing),
  `outputLatency`, `isAdvancing`; `renderedTime(atHostTime:)` and
  `audibleTime(atHostTime:)` mirror `DabPlayer`'s methods. Manual rendering
  reports zero output latency; realtime refreshes the shared output latency
  and applies it to every deck clock. A deck clock freezes when not advancing,
  including ready/paused/stopped/ended/failed and render underruns; a deck
  scheduled with `start(atBusFrame:)` stays frozen at its base until the
  render callback reaches that bus frame and starts consuming.
- **Bus clock:** `DabMixer.clock()` is a `PlayerClock` for the mixed output
  bus. Its timeline starts at zero when the mixer is created, advances by the
  rendered output frame count (`DabMixer.renderedFrames / sampleRate`) at rate
  `1.0` while the shared engine is rendering (including silent buffers), has
  unknown duration `0`, and freezes with `isAdvancing == false` when the engine
  is stopped. It uses the same host-time domain and output-latency compensation
  as deck clocks. The master `audioTap` exposes the mixed stereo PCM output.
- **Events:** `DabMixerDelegate.dabMixer(_:deckID:didEmit:)` delivers ordered
  events on the main actor with the emitting `DeckID`:
  `stateChanged` for every `DeckState` transition (`loading` -> `ready` ->
  `playing`/`paused`/`buffering`, `ended`/`failed`, `stopped`/`idle` on
  control), `currentEntryChanged` when a deck loads/replaces or clears its
  entry, `progress` throttled near 8 Hz while playing plus final snapshots on
  prepare settle, pause, stop, seek settle, end, and failure, explicit `ended`
  once on natural end (after state becomes `.ended`), explicit `failed` once on
  terminal per-deck failure (after state becomes `.failed`), and `metadata`
  for ICY snapshots when the deck is ready/playing/paused/buffering. Status
  events and progress remain main-actor ordered per mixer.
- **Natural end:** when a deck's producer is finished and the media ruler has
  consumed the full entry (under rate `R`, integrated source frames reach the
  source end; for an underrunning/short deck the render callback marks source
  end), the deck emits a final progress snapshot, enters `.ended(entryID:)`,
  freezes its clock at the final media timeline position, emits
  `.stateChanged(.ended)` and `.ended(entryID:)`, and releases its
  ring/timeline. Other decks are unaffected.

### Lifecycle and thread-safety rules

- **Isolation:** `DabMixer`, `DabDeck`, and `DabMixerDelegate` are
  `@MainActor`. Transport/control calls are synchronous requests from the main
  actor; `DeckID`, `DeckState`, `DeckProgress`, `DeckEvent`, `DeckGainPoint`,
  `DeckGainEnvelope`, `DeckPlaybackRatePoint`, `DeckPlaybackRateRamp`, and
  `DeckFilterPoint` are `Sendable` value types. Producer resolution and
  decoding run on detached background tasks per deck; `PlaybackProducer`
  reports through main-actor events keyed by a per-deck generation token.
- **Render thread:** the `AVAudioSourceNode` pull block calls only the C mix
  function (`DRMixBusRender`) and the lock-free clock publish function. The C
  path takes no locks, allocates nothing, uses fixed stack scratch buffers,
  reads PCM only through SPSC rings with atomic release/acquire indices, reads
  immutable timeline/gain-schedule/rate-schedule/rate-ramp/filter-schedule
  pointers atomically, evaluates per-frame gain envelopes, playback-rate
  steps/ramps, and low-pass filter schedules with fixed FIFO/stack buffers and
  fixed deck filter state, updates render-local state only on the render
  thread, and writes atomic counters/media-position/clock anchors.
  It never hops to an actor, task, queue, or dispatch call.
- **Publication and retirement:** the main actor builds immutable C timelines
  (ring + base frame), gain schedules, rate schedules, rate ramps, and filter
  schedules, swaps them into the deck control with release/acquire atomics,
  and records the previous allocation with the current render generation. The render callback increments that generation at
  the start of every render call. Retired allocations are destroyed only after
  the generation advances past the retirement tag (plus mixer/engine stop for
  teardown), so a callback that already loaded an old pointer can finish
  safely. Deck control blocks and clocks are retained for the mixer lifetime;
  a released slot is cleared atomically before reuse so no pointer is freed
  under a render callback. Timeline handles retain their Swift PCM ring wrapper
  for the same grace period.
- **Engine ownership:** the mixer owns its engine and stops it before
  releasing retired timelines/schedules/controls on deinit. `DabPlayer` and
  `DabMixer` each own separate engines if both are instantiated; multiple
  decks share only within their own mixer. On iOS, configure the shared
  `AVAudioSession` before creating the mixer, as with `DabPlayer`.
- **Reserved controls:** `DabDeck.prepare`/`seek`/`unload`/`release` publish a
  hard transport reset; use `stop()` (or an envelope fade to zero) first when
  a click-free transition is required. `gain` updates and start/pause/stop
  transitions are declicked as documented above. ICY metadata for a loading
  deck is buffered (bounded) until it becomes ready.

Known limits of this additive surface: stereo output only; per-deck DSP is a
single fixed-slope 2-pole low-pass filter automation with shared cutoff and no
resonance/Q control (no arbitrary per-deck equalizer bands, shelves/boosts,
key-shift, or custom `AVAudioUnit` chains on `DabMixer`; use the single-deck
`DabPlayer` effects surface or add a future ADR); replacing an active finite
filter schedule with a different cutoff changes coefficients on the next
rendered callback with continuous filter state but no extra parameter ramp
beyond the documented engage/bypass window; the pitch-preserving rate uses the
documented WSOLA window/hop/similarity search with its bounded synthesis-block
audio boundary and quality limits at extreme ratios (see ADR 0004); gradual
rate automation is a single linear two-endpoint ramp (no curved/multi-segment
rate profiles or outgoing-deck tempo changes), and clock anchors report the
instantaneous effective rate at the last rendered frame of each callback
rather than a within-buffer ramp trajectory; output-route failure is bus-wide;
`.manualRendering` with `renderOffline(frames:)` gives deterministic offline
output and local-fixture tests remain the contract tests, while live-device
route validation for the mix graph remains a hardware validation item like the
single-deck engine.

## Decoded PCM reader for host analysis

The additive `DabPCMReader` surface exposes decoded PCM chunks off the audio
render path for host/analysis consumers such as DabMix. It is service-agnostic
and adds no beat/track analysis, AutoMix, crossfade curves, or queue policy.

```swift
public enum DabPCMChannelLayout: Sendable, Equatable {
    case mono
    case stereo
}

public enum DabPCMReaderMode: Sendable, Equatable {
    case playbackWindow   // default: follows playback ring/history window
    case fullEntry        // attached producer decodes ahead to EOF, spooling overflow for playback
}

public struct DabPCMReaderOptions: Sendable, Equatable {
    public var channelLayout: DabPCMChannelLayout // default .stereo
    public var maximumChunkFrames: Int            // clamped 1...65_536; default 4096
    public var maximumBufferedFrames: Int         // >= maxChunkFrames; default 262_144
    public var mode: DabPCMReaderMode             // default .playbackWindow
    public init(
        channelLayout: DabPCMChannelLayout = .stereo,
        maximumChunkFrames: Int = 4_096,
        maximumBufferedFrames: Int = 262_144,
        mode: DabPCMReaderMode = .playbackWindow
    )
}

public struct DabPCMSourceInfo: Sendable, Equatable {
    public let isFinite: Bool            // seekable + known positive duration
    public let isSeekable: Bool
    public let duration: TimeInterval?   // nil when unknown
    public init(isFinite: Bool, isSeekable: Bool, duration: TimeInterval?)
}

public struct DabPCMChunk: Sendable, Equatable {
    public let left: [Float]
    public let right: [Float]?          // nil for mono; planar stereo otherwise
    public let sampleRate: Double
    public let startFrame: Int64        // absolute entry media timeline frame
    public let entryDuration: TimeInterval? // nil when unknown (live stream)
    public init(
        left: [Float],
        right: [Float]? = nil,
        sampleRate: Double,
        startFrame: Int64,
        entryDuration: TimeInterval? = nil
    )
    public var frameCount: Int { get }
    public var channelCount: Int { get }
    public var startTime: TimeInterval { get }
    public var duration: TimeInterval { get }
}

public struct DabPCMReaderError: Error, Sendable, Equatable, LocalizedError {
    public enum Code: Sendable, Equatable {
        case invalidSource
        case resolverFailed
        case network
        case unsupportedFormat
        case decode
        case audioOutput
        case seekUnavailable
        case cancelled
        case bufferOverflow
        case sourceInterrupted
        case unavailable
    }
    public let code: Code
    public let message: String
    public let underlyingDescription: String?
    public let underlyingLocalizedDescription: String?
    public var errorDescription: String? { get }
}

public final class DabPCMReader: AsyncSequence, @unchecked Sendable {
    public typealias Element = DabPCMChunk
    public var sampleRate: Double { get }
    public var channelCount: Int { get }
    public var duration: TimeInterval? { get }
    public func nextChunk() async throws -> DabPCMChunk?
    public func cancel()
    public func close()
    public static func open(
        entry: AudioEntry,
        configuration: DabPlayerConfiguration = .init(),
        options: DabPCMReaderOptions = .init()
    ) -> DabPCMReader
    public static func probe(
        entry: AudioEntry,
        configuration: DabPlayerConfiguration = .init()
    ) async throws -> DabPCMSourceInfo
}

// On @MainActor DabPlayer:
public func makePCMReader(
    for entry: AudioEntry,
    options: DabPCMReaderOptions = .init()
) -> DabPCMReader
public func probePCMEntry(
    _ entry: AudioEntry
) async throws -> DabPCMSourceInfo

// On @MainActor DabMixer:
public func makePCMReader(
    for entry: AudioEntry,
    options: DabPCMReaderOptions = .init()
) -> DabPCMReader
public func probePCMEntry(
    _ entry: AudioEntry
) async throws -> DabPCMSourceInfo
```

### PCM contract and timeline

- **Layout:** chunks are planar Float32. `.stereo` delivers equal-length
  `left` and `right` arrays (`channelCount == 2`); `.mono` averages
  `(left + right) * 0.5` into `left` and sets `right == nil`
  (`channelCount == 1`). `frameCount` is the sample count per channel;
  `maximumChunkFrames` bounds each delivered chunk. Chunk split boundaries may
  follow decoder/write/drain chunks as well as the maximum.
- **Timeline:** `startFrame` is an absolute output-sample-rate frame on the
  entry's audible media timeline: encoder-delay/padding trimming and seek
  offsets are already applied exactly as for playback (frame 0 = first audible
  entry frame after trim). `startTime == Double(startFrame) / sampleRate`;
  `duration == Double(frameCount) / sampleRate`. Consecutive chunks have
  monotonically contiguous `startFrame` values and preserve order across
  buffering, resolver/decode retries, and sequential-stream reconnects.
- **Unknown duration:** `entryDuration` on chunks and `DabPCMReader.duration`
  are nil for unknown-duration streams (sequential/ICY/live) and finite media
  seconds when the container provides a known duration. Timestamps still
  advance monotonically from zero on the stream timeline.
- **Same PCM as playback:** for active/prefetched entries, chunks are the
  exact post-trim, post-seek-base decoded PCM written into the playback ring
  at the playback output sample rate. They are media/source PCM before deck
  gain envelopes, declick, non-unit playback-rate WSOLA, master volume, and
  effects. A deck playing at rate `0.5` still supplies native-rate decoded
  source PCM; timestamps follow media frames. For standalone readers the
  output sample rate is `configuration.outputSampleRate ?? 44_100`; hosts
  wanting sample-for-sample parity with a hardware-native player should pass
  the same explicit `outputSampleRate`.
- **Completion and failures:** `for try await chunk in reader` /
  `nextChunk()` returns chunks in order and returns `nil` explicitly after
  natural end-of-stream (or after `cancel()`/`close()` / task cancellation).
  Terminal source/decoder/resolver/network errors throw structured
  `DabPCMReaderError` after already-produced queued chunks drain. Reader
  errors never expose `NSError` in the public surface.

### Active/prefetched reuse, standalone decode, and resolver ownership

- **Reuse (no duplicate decode/network):** `DabPlayer.makePCMReader(for:)` and
  `DabMixer.makePCMReader(for:)` match `entry.id` against the active or
  prefetched producer owned by that player/mixer. On a match the reader
  attaches to that producer's decoded PCM hub: its resolver/retry, HTTP Range
  or sequential stream, decoder, trim, seek base, and metadata/reconnect path
  are reused; no second resolver call, byte-source factory call, HTTP
  connection, or decoder is opened. The producers used for `DabPlayer`
  preload and `DabMixer` deck prepare/seek are all wired to hubs.
- **Producer-attached history and prefetched ring limit:** each
  producer-attached hub retains a bounded history sized to that producer's
  playback ring capacity (frames); standalone hubs retain none. A prefetched
  producer cannot decode past the playback ring while its consumer is not
  draining, so a `.playbackWindow` (default) attached reader receives the
  retained beginning plus live chunks only while the producer advances, and
  **cannot be assumed to stream a whole long prefetched entry before playback
  starts**: once the ring is full the producer pauses and the reader stalls
  until playback consumes or the producer is cancelled. For an
  already-playing entry, history retains up to the latest ring-capacity
  window; a late reader starts at the earliest retained chunk and its first
  `startFrame` exposes the offset. Reading never consumes or alters the
  playback ring, so prefetched entries still hand off gaplessly.
- **Full-entry attached mode (`.fullEntry`):** setting
  `options.mode = .fullEntry` on an attached reader requests that producer to
  keep decoding to the entry's end independently of playback-ring
  backpressure. Decoded chunks are published to the hub in order and any
  playback PCM the ring cannot yet accept is written to a temporary
  disk-backed spool; the producer task pumps spooled frames into the
  unchanged playback ring in order as ring space frees, marks source end only
  after all spooled frames are accepted, and cleans the spool on completion or
  producer cancellation. A ready/prefetched entry's retained history starts at
  frame 0 when the reader attaches before playback has consumed past the ring
  window, so a long prefetched reader reaches EOF from frame 0 through the end
  with **no second resolver call, byte source, HTTP request, or decoder**.
  Playback preload/start/ring contents are not delayed or altered; analysis
  EOF is signalled at decoder EOF (the producer task remains alive pumping
  playback spool until the ring drains or is cancelled). Cancelling or
  overflowing a `.fullEntry` reader detaches/fails only that reader; the
  producer continues analysis-ahead/spool/pump and playback continues
  unaffected. Once requested, analysis-ahead mode is monotonic for that
  producer. Late `.fullEntry` attachment after retained history has been
  evicted (for example long active playback or a second reader created after
  another full-entry reader already advanced decoding) starts at the earliest
  retained chunk, not frame 0. `.fullEntry` has no effect on standalone
  readers (they already decode independently to EOF).
- **Standalone:** `DabPCMReader.open(entry:configuration:options:)` opens an
  independent decode-only session with no `AVAudioEngine` and no audio output.
  It uses the production `PlaybackProducer` plus a private bounded ring and
  background drain task, so it shares the same resolver/retry/cancellation,
  trimming, `assumeEncoderDelay`/`expectedDuration`, and decode semantics.
  Its initial resolver reason is the existing `.prefetch`; retries use
  `.retry(attempt:)`. No new `ResolveReason` case is added. Multiple
  standalone calls are independent decodes (document the duplicate-decode
  cost); active/prefetched reuse is the no-duplicate path.
- **Source preflight:** `DabPCMSourceInfo` reports `isFinite` (true only when
  seekable and media duration is known and positive), `isSeekable`, and
  `duration` (nil unknown). `DabPCMReader.probe(entry:configuration:)` is an
  asynchronous preflight check: it resolves the entry with the existing
  `.prefetch` reason, inspects remote HEAD for `icy-metaint`/missing
  `Content-Length` and returns non-finite without opening a long-lived stream
  body; local files and fixed Range responses are opened only enough to query
  container duration/seekability (no full decode). It performs a fresh
  resolver/source inspection and is not cached/reused with a later reader.
  `DabPlayer.probePCMEntry`/`DabMixer.probePCMEntry` reuse already-opened
  producer metadata for active/prefetched entries without another resolver or
  byte-source call, otherwise delegate to `DabPCMReader.probe`. Probe failures
  throw structured `DabPCMReaderError`; hosts can skip unbounded/live sources
  before opening a reader.
- **Multiple readers:** each reader gets its own bounded channel on the hub.
  Concurrent readers on the same entry receive independent copies of the same
  decoded stream; one reader's slowness, overflow, or cancellation does not
  affect other readers or playback. One `DabPCMReader` is a single logical
  consumer; create additional reader instances for additional consumers.

### Backpressure, cancellation, lifecycle, and thread safety

- **Attached playback readers:** publishing from the producer background
  thread never blocks on a reader and never touches the render callback. Each
  channel queues at most `maximumBufferedFrames`. If a slow reader would
  exceed that bound, only that reader is failed with `.bufferOverflow` and its
  unread queued chunks are discarded; already delivered chunks remain ordered.
  Playback/ring production, starts, clocks, and other readers are unaffected.
- **Standalone readers:** slow consumers apply backpressure by pausing the
  background drain and letting the producer block on its bounded ring; memory
  stays bounded and no overflow error is produced merely for slow reading.
  Cancellation/close stops the drain and producer tasks promptly.
- **Reader cancellation/close:** `cancel()`/`close()` and consuming-task
  cancellation detach the reader promptly and make pending/future
  `nextChunk()` return `nil`. They never cancel or disturb playback, queue
  state, ring consumption, rate, gain, or trimming.
- **Playback lifecycle effects on readers:** natural producer completion is
  terminal `.finished`: already-queued chunks drain, then EOF (`nil`). Terminal
  producer failure drains queued chunks then throws the mapped
  `DabPCMReaderError`. If the playback owner stops, seeks, replaces/unloads/
  releases the deck, or otherwise cancels a producer that has not already
  terminated naturally, its hub is interrupted: queued chunks drain, then
  readers throw `.sourceInterrupted`. Pause/resume does not cancel the
  producer; a reader may stall once buffered ring/history fills during paused
  playback and resumes when playback resumes. After seek/prepare the factory
  attaches the new producer/hub; old readers do not auto-follow.
- **Threading/real-time rule:** reader creation/factories are main-actor
  synchronous/incremental; chunk production, hub fan-out, and consumption run
  off the main/audio threads; chunks are `Sendable` value types. Hubs/channels
  use locks and continuations only on producer/reader threads; the audio
  render callback never calls reader/hub code and remains lock-free,
  allocation-free, and free of actor/task hops. Ring, router, and retirement
  ownership rules are unchanged.
- **Limits:** producer-attached hub history is bounded by the playback ring
  capacity frames per producer; per-reader queue memory is bounded by
  `maximumBufferedFrames`; standalone readers use a separate bounded ring and
  decode independently; `.fullEntry` analysis-ahead spools decoded overflow to
  temporary disk until playback consumes it or the producer is cancelled
  (bounded by entry length/disk, no user quota option yet); late full-entry
  attach after history eviction starts at the retained window. No analysis
  algorithm, beat/energy/key extraction, cache, or AutoMix planning is part of
  this package. See ADRs 0005 and 0006.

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
- Supported formats are MP3 (MPEG Layer III), AAC/M4A, and native `.flac`
  through system AudioToolbox. FLAC uses STREAMINFO valid-frame trimming and a
  bounded byte-range seek planner (with system `ExtAudioFileSeek` fallback;
  see [`flac-support.md`](flac-support.md)); Ogg Vorbis is not supported.
- Trim metadata is used when present. Streams without metadata use exact
  trimming only when the host opts into the documented assumption policy.
- Seeking is format-dependent; `isSeekable` reports the current entry's
  capability, and `seek(to:)` is a no-op leaving state/events unchanged when
  unavailable or no entry is active. Seeking during playback transitions
  through `.buffering` and back to `.playing`; seeking while paused settles in
  `.paused` at the new position. Seeking reuses the active entry's resolved
  source and byte-range cache and retargets the current PCM ring on the
  running audio graph; stale cached sources fall back to fresh resolution or
  opening before consuming retry budget. M4A's `moov` sample tables are read by the
  AudioToolbox callback parser through the range-addressable byte source to
  jump directly to byte offsets. The byte-range windowed-decode planner covers
  LAME `Info` CBR, `Xing` VBR, and untagged CBR MP3 at matching or resampled
  integer output sample rates; untagged CBR duration is estimated from the
  first frame's bitrate and file length instead of scanning the stream.
  Info/Xing frames using FFmpeg encoder names (`Lavc`/`Lavf`) carry the
  LAME-layout delay/padding bytes and are treated accordingly; the header
  frame's channel mode does not need to match the audio frames.
  Untagged streams that fail CBR frame validation, unlocatable VBR anchors,
  and non-integer output rates fall back to the system callback seek (which
  scans compressed bytes forward); when `assumeEncoderDelay` is enabled for an
  untagged stream, the full decoder path is used so the assumed trim stays
  authoritative. Native `.flac` files use the system AudioToolbox FLAC decoder,
  preserve STREAMINFO valid-frame trimming, and support local/remote Range
  playback. Fixed-blocksize FLAC uses a bounded byte-range seek planner over
  STREAMINFO, optional SEEKTABLE hints, and CRC-validated frame headers; a
  windowed decoder starts at a phase-aligned frame boundary with a synthetic
  STREAMINFO header and discards to the exact target frame at matching or
  resampled integer output rates. Variable-blocksize streams and unusual or
  unlocatable headers fall back to `ExtAudioFileSeek` (converted to native file
  frames when resampling); see [`flac-support.md`](flac-support.md).
- **Phase 2 status:** single-entry trimming/decoding and queue joins are
  frame-accurate through AudioToolbox. The next entry is preloaded into a
  second bounded ring and the render callback atomically switches from the
  ended/drained current ring to the next ring within the same callback, with
  no silence, dropped, or duplicated frames at the boundary. `loopMode == .one`
  and `.all` preload their next target; `appendToQueue`/`replaceUpcoming`
  restage the preload without interrupting the current entry. Boundary events
  are reconciled on the main actor from the router's atomic current handle
  (timer tick on device), so render-sample exactness is implemented while
  device-timed event tolerance remains open. A terminal failure of a staged
  next entry falls back to the normal loading path at the boundary.

## Configuration

```swift
public struct DabPlayerConfiguration: Sendable {
    public var startupBufferDuration: TimeInterval
    public var targetBufferDuration: TimeInterval
    public var assumeEncoderDelay: Bool
    public var outputSampleRate: Double?   // nil = hardware-native
    public var retryPolicy: RetryPolicy
}

public struct RetryPolicy: Sendable, Equatable {
    public var maxRetries: Int            // retries after first attempt; default 2
    public var initialDelay: TimeInterval // default 0.5
    public var maxDelay: TimeInterval     // default 4.0
}
```

Phase 1 defaults: `startupBufferDuration = 0.1`, `targetBufferDuration = 1.0`,
`assumeEncoderDelay = false`, `outputSampleRate = nil` (hardware-native, with
44.1 kHz fallback), and `RetryPolicy(maxRetries: 2, initialDelay: 0.5,
maxDelay: 4.0)`. Phase 1 outputs stereo Float32 PCM; ring capacity is the next
power of two at or above `targetBufferDuration * outputSampleRate` (minimum
1024 frames), and the startup threshold is `startupBufferDuration *
outputSampleRate` capped to the ring capacity. `rate` is clamped to
`0.25...4.0` (1.0 uses the direct graph; other rates use
`AVAudioUnitTimePitch`); `volume` is clamped to `0...1`. The configuration
remains value-typed and `Sendable`.

### `assumeEncoderDelay` contract (metadata-less MP3)

`assumeEncoderDelay` is an explicit opt-in for MP3 streams that have **no
Xing/Info trim metadata** (so AudioToolbox leaves encoder delay/padding in
decoded PCM):

- When true, DabPlayer assumes the standard LAME leading encoder delay of
  **576 source sample frames** and removes it from the start of playback. If
  output and source sample rates differ, the delay is converted to nearest
  output frames by duration; matching rates are exact.
- If the active `AudioEntry.expectedDuration` is finite and positive, the
  trimmed audible output is capped at `round(expectedDuration * outputRate)`
  frames, removing the unknown trailing padding as well. If it is absent,
  trailing padding cannot be inferred and remains in decoded output (only the
  leading delay is trimmed).
- The policy never changes streams that already carry Xing/Info/LAME or M4A
  trim metadata. Hosts opting in accept mis-trim risk when an untagged encoder
  does not use the assumed delay; expectedDuration is trusted as the audible
  length and clamped to the raw decoded length minus the assumed leading delay.
- The same policy applies to initial playback, seek/resume (raw decoder seek is
  offset by the assumed delay), retries, and preloaded queue entries.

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
    public let underlyingLocalizedDescription: String?
}
```

Errors are structured, never `NSError` in the public API.
`underlyingDescription` remains diagnostic detail; `underlyingLocalizedDescription`
carries a localized message from the underlying failure when available (for
example a resolver's `LocalizedError.errorDescription`), suitable for host
error copy. Recoverable retry attempts stay internal; only terminal failures
become `.failed`.

## Effects and audio tap (Phase 3)

```swift
public struct EqualizerBand: Sendable, Equatable {
    public var frequency: Float  // clamped 20...20_000 Hz
    public var bandwidth: Float  // clamped 0.05...5.0 octaves
    public var gain: Float       // clamped -24...24 dB
    public var isEnabled: Bool
}

public typealias AudioFrameTap = @Sendable (
    _ left: UnsafePointer<Float>,
    _ right: UnsafePointer<Float>,
    _ frameCount: Int,
    _ sampleRate: Double
) -> Void

// On DabPlayer:
public var equalizerBands: [EqualizerBand] // max 16; empty = direct path
public var equalizerPreampGain: Float      // clamped -24...24 dB; applies while bands are non-empty
public private(set) var customAudioUnits: [AVAudioUnit]
public func setCustomAudioUnits(_ units: [AVAudioUnit])
public var audioTap: AudioFrameTap?        // mixed stereo output; nil removes
```

- EQ bands are applied to the mixed stereo output through an internal
  `AVAudioUnitEQ`; an empty array disables EQ and restores the direct output
  path. Adding the first band or clearing the last band while playing rewires
  the graph (brief interruption); changing bands while enabled updates
  parameters in place. `equalizerPreampGain` sets the unit's `globalGain`
  (clamped `-24...24` dB, non-finite becomes `0`) and takes effect while the
  bands are non-empty; it updates in place without rebuilding the graph. The
  same EQ and preamp controls are exposed on `DabMixer` for the shared
  multi-deck mixed bus, positioned after the deck sum and before master
  `volume`/the audio tap.
- Custom host-created `AVAudioUnit` effect nodes are deduplicated by instance,
  attached while installed, ordered after the built-in time-pitch/EQ nodes and
  before the main mixer, and detached when removed. Hosts must provide
  stereo-format-compatible units and must not attach the same unit to another
  engine while installed.
- The audio tap is installed post-EQ on the main mixer. The callback runs on
  the audio tap queue with pointers valid only for the callback duration;
  handlers must keep work short and non-blocking.
- Non-structural EQ band changes and non-1.0 rate changes update in place;
  structural graph changes (EQ on/off, crossing rate 1.0, custom-unit
  replacement) rewire with a brief interruption. Custom-node per-node
  bypass/automation and host-node format adapters remain follow-ups.

## System integration helper (iOS)

```swift
#if os(iOS)
@MainActor
public final class DabAudioSessionCoordinator {
    public enum InterruptionPhase: Sendable, Equatable {
        case began
        case ended(shouldResume: Bool)
    }
    public enum RouteChangeKind: Sendable, Equatable {
        case newDeviceAvailable
        case oldDeviceUnavailable
        case categoryChange
        case routeConfigurationChange
        case override
        case unknown
    }

    public let player: DabPlayer
    public var autoPauseOnInterruption: Bool          // default true
    public var autoResumeAfterInterruption: Bool      // default false
    public var pauseOnOldDeviceUnavailable: Bool      // default false
    public var onInterruption: ((InterruptionPhase) -> Void)?
    public var onRouteChange: ((RouteChangeKind) -> Void)?

    public init(player: DabPlayer, autoPauseOnInterruption: Bool = true,
                autoResumeAfterInterruption: Bool = false,
                pauseOnOldDeviceUnavailable: Bool = false)
    public func startObserving()
    public func stopObserving()
}
#endif
```

- The coordinator observes the shared `AVAudioSession` interruption and route
  change notifications only. The host still owns category/mode/policy, route
  picker UI, and Now Playing integration.
- Auto-pause pauses only active playback; auto-resume requires both the system
  `shouldResume` option and prior activity. The host can instead handle
  transitions in `onInterruption`/`onRouteChange` callbacks.
- Available on iOS only. No macOS route-change helper is currently provided.
  On macOS, `AVAudioEngineConfigurationChange` for a default-output route or
  sample-rate change automatically restarts the hardware engine when playback
  was intended to be running, preserving the source graph, EQ, and audio tap;
  the configured source PCM format stays fixed while output-node rate
  conversion handles the hardware rate. AirPlay 2 renderer behavior remains
  architecture-level evaluation pending hardware validation.

## Host responsibilities

The integration sequence and a minimal Swift example are in
[`host-integration.md`](host-integration.md).

- **Audio session and interruptions (iOS):** configure category/mode/policy,
  handle interruptions, route changes, and media-services reset, then call
  `pause`/`resume` or restart as appropriate.
- **Now Playing and remote commands:** bridge `currentEntryChanged`, state,
  progress, and host metadata to MediaPlayer; remote commands call the facade.
- **Catalog and metadata:** map host models to `AudioEntry` ids and resolve
  audio URLs; library events contain entry ids and generic ICY metadata
  snapshots, not host song objects.
- **Queue policy:** Source queue, manual Queue, Continue Playing, History, and
  persistence remain in the host.
- **Effects:** Phase 3 provides built-in parametric EQ bands, host-provided
  `AVAudioUnit` effect nodes, and a mixed-output frame tap; smooth live
  parameter updates remain follow-ups. The internal graph leaves insertion
  points above the mixer.

## Versioning and public API contract

- **Stable surface:** `DabPlayer`, `DabPlayerDelegate`, `AudioEntry`,
  `AudioSource`, `ResolveReason`, `LoopMode`, `PlayerState`, `PlayerEvent`,
  `PlayerProgress`, `PlayerClock`, `PlayerError`, `EqualizerBand`,
  `AudioFrameTap`, `RetryPolicy`, `DabPlayerConfiguration`, the additive
  multi-deck surface `DabMixer`, `DabDeck`, `DabMixerDelegate`,
  `DabMixerRenderingMode`, `DabMixerRenderedFrames`,
  `DabMixerRenderingError`, `DeckID`, `DeckState`, `DeckProgress`,
  `DeckEvent`, `DeckGainPoint`, `DeckGainEnvelope`, `DeckPlaybackRateRange`,
  `DeckPlaybackRatePoint`, `DeckPlaybackRateRamp`, `DeckFilterPoint`,
  `DabPCMReader`, `DabPCMReaderOptions`,
  `DabPCMChannelLayout`, `DabPCMReaderMode`, `DabPCMSourceInfo`,
  `DabPCMChunk`, `DabPCMReaderError`, and the iOS-only
  `DabAudioSessionCoordinator`, including their public members. Internal
  targets, `Spike/`, tests, and validation notes are not public API.
- **Version policy:** semantic versioning for SwiftPM source compatibility.
  A major version is required to remove or rename public API or to change
  documented playback, timing, queue, seek, or trimming semantics. Additive
  API whose defaults preserve existing behavior is a minor change; fixes that
  do not alter the contract are patches. Prefer deprecating before removal and
  record public changes in [`CHANGELOG.md`](../CHANGELOG.md). The package
  version is delivered by the corresponding git tag/release.
- **v1.1 additive:** `DabPlayer.play(_:from:)` and
  `PlayerError.underlyingLocalizedDescription` keep the v1.0 surface and
  documented behavior intact.
- **Additive clock API:** `PlayerClock` and the `DabPlayer.clock()` /
  `renderedTime(atHostTime:)` / `audibleTime(atHostTime:)` methods add a
  pull-based audio-clock surface without changing existing `currentTime`,
  `PlayerProgress`, or timing semantics, so it is a minor additive change.
- **v1.2 additive multi-deck mixer:** `DabMixer`, `DabDeck`,
  `DabMixerDelegate`, `DeckID`, `DeckState`, `DeckProgress`, `DeckEvent`,
  `DeckGainPoint`, and `DeckGainEnvelope` add a shared-engine multi-deck
  mixing surface and per-frame gain envelopes without changing any existing
  `DabPlayer` public member or single-deck behavior. Because it is additive
  with existing defaults intact, it is a minor (1.2.0) release.
- **v1.3 additive offline mixer rendering:** `DabMixerRenderingMode`,
  `DabMixerRenderedFrames`, `DabMixerRenderingError`, the
  `renderingMode:` defaulted initializer parameter, and
  `DabMixer.renderOffline(frames:)` add deterministic offline manual rendering
  for the multi-deck mixer without changing realtime defaults or any existing
  public member. Because it is additive with existing defaults intact, it is a
  minor (1.3.0) release.
- **v1.4 additive per-deck playback rate:** `DeckPlaybackRateRange`,
  `DeckPlaybackRatePoint`, `DabDeck.playbackRate`, `playbackRateSteps`,
  `setPlaybackRate(_:atBusFrame:)`, `setPlaybackRate(_:atBusTime:)`, and
  `clearPlaybackRateSchedule()` add pitch-preserving per-deck tempo control with
  exact shared-bus scheduling without changing any existing public member or
  rate-`1.0` behavior. Because it is additive with existing defaults intact,
  it is a minor (1.4.0) release.
- **v1.5 additive decoded PCM reader:** `DabPCMReader`, `DabPCMReaderOptions`,
  `DabPCMChannelLayout`, `DabPCMChunk`, `DabPCMReaderError`,
  `DabPlayer.makePCMReader(for:options:)`,
  `DabMixer.makePCMReader(for:options:)`, and `DabPCMReader.open` add optional
  off-render decoded PCM delivery/reuse for host analysis without changing any
  existing playback, queue, resolver, trimming, timing, or rate behavior.
  Because it is additive with existing defaults intact, it is a minor (1.5.0)
  release.
- **v1.6 additive full-entry PCM reuse and preflight:**
  `DabPCMReaderMode`, `DabPCMReaderOptions.mode`,
  `DabPCMSourceInfo`, `DabPCMReader.probe`,
  `DabPlayer.probePCMEntry`/`DabMixer.probePCMEntry`, and full-entry
  analysis-ahead spooling for attached prefetched producers add whole-entry
  reuse without a second resolver/network/decoder pass and source finiteness
  preflight, without changing existing `.playbackWindow` defaults or any
  playback behavior. Because it is additive with existing defaults intact,
  it is a minor (1.6.0) release.
- **v1.7 additive per-deck low-pass filter automation:** `DeckFilterPoint`,
  `DabDeck.filterPoints`, `DabDeck.setFilterPoints(_:)`, and
  `DabDeck.clearFilterPoints()` add an opt-in per-deck stereo low-pass filter
  with immutable absolute mixed-bus-frame automation schedules, default exact
  bypass, and fixed 128-frame engage/bypass smoothing without changing any
  existing public member, default, playback, timing, gain, rate, or single-deck
  behavior. Because it is additive with existing defaults intact, it is a
  minor (1.7.0) release.
- **v1.8 additive continuous playback-rate ramp automation:**
  `DeckPlaybackRateRamp`, `DabDeck.playbackRateRamp`,
  `DabDeck.setPlaybackRateRamp(_:)`, and `DabDeck.clearPlaybackRateRamp()`
  add an immutable linear per-deck rate ramp evaluated per output frame on
  absolute mixed-bus frames, with exact endpoint/media-ruler integration,
  deterministic replacement/precedence with scalar rates and discrete steps,
  and `clearPlaybackRateSchedule()` extended to clear both steps and any ramp
  without changing any existing no-ramp public member, default, playback,
  timing, gain, filter, rate-step, or single-deck behavior. Because it is
  additive with existing defaults intact, it is a minor (1.8.0) release.
- **v1.0 scope:** MP3 (MPEG Layer III), AAC/M4A, and native FLAC through
  AudioToolbox; local files and fixed-length HTTP Range remote sources;
  sequential ICY streams with metadata snapshots; preloaded gapless linear
  queue and loop modes; seek with matching and resampled integer output rates
  and documented format-specific fallbacks; volume, rate, parametric EQ,
  host `AVAudioUnit` effects, and mixed-output audio tap; resolver, retry,
  cancellation, structured events/errors, and the iOS interruption/route
  coordinator. Release defaults are those documented in this file.
- **Non-goals / host-owned:** Ogg Vorbis (deferred per ADR 0002),
  AirPlay 2 protocol or route implementation, custom multichannel/spatial
  rendering, embedded tag/artwork/lyrics/Now Playing, audio-session policy and
  route-picker UI, decoded-PCM analysis algorithms (tempo/key/energy/beat
  analysis or analysis cache), crossfade curves/transition policy/beat matching
  policy, key shifting, beat-aware AutoMix, and persistence/history. The
  multi-deck mixing, per-deck pitch-preserving rate, and optional decoded PCM
  reader mechanisms are in DabPlayer; the analysis/beat-matching/crossfade/
  AutoMix policy layer belongs to `DabMix` on top of them. Known
  validation and fixture limits in
  [`flac-support.md`](flac-support.md),
  [`mp3-compatibility-notes.md`](mp3-compatibility-notes.md), and the hardware
  validation reports remain documented constraints rather than v1.0 API
  guarantees.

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
- **Seek accuracy:** frame-exact on the tested MP3 and M4A fixtures. M4A uses
  `moov` Range access; the bounded byte-range planner/windowed decoder covers
  LAME `Info` CBR, `Xing` VBR, and untagged CBR MP3, including resampled
  integer output rates (36,361 bytes / 5 GETs to target PCM in the 15 s CBR
  fixture versus 114,688 / 14 GETs scanning via system callbacks; VBR planning
  alone is 24,576 bytes / 3 GETs). Unsupported or ambiguous MP3 cases fall back
  to the scanned callback seek. Untagged CBR duration is estimated from the
  first frame's bitrate and file size so opening a remote stream does not
  scan the whole file. Resampled duration reporting scales `ExtAudioFile`'s
  native file-length frames onto the client output rate.

Implemented in Phase 1 (from the Phase 0 proposals):

- `AudioEntry` identity is by `id`; remote headers are documented as sensitive.
- `seek(to:)` is a no-op when `isSeekable == false` (hosts can gate on
  `isSeekable`).
- `bufferedTime` is the absolute buffered position on the `currentTime`
  timeline; nil when unknown.
- Supersession cancellation is silent; `.failed(.cancelled)` is not emitted
  for stale work.
- `loopMode == .one` decodes/trims the entry again for each repeat.
- Progress emits a final value on pause, stop, seek settle, and entry
  completion. Phase 1 also emits a final progress value and resets timing to
  zero when a queue ends or is stopped.
- Final progress on seek settle is emitted when the post-seek decoder reaches
  its startup threshold; periodic progress ticks target roughly 8 Hz.

Known limits and open verification beyond the v1.0 API contract:

- Startup/buffer defaults are fixed at 0.1 s / 1.0 s for v1.0; route-specific
  tuning and live-device underrun/seek policy remain documented limits.
- Audible-boundary event timing: the main actor reconciles the router's atomic
  current handle on its progress tick; output frames are sample-exact at the
  boundary, but event timestamp tolerance on a live device remains to validate.
- Live-network ICY streaming and broader device/route coverage remain
  validation gaps; ICY `metadata` events and sequential ICY HTTP streams are
  implemented as documented in
  [`mp3-compatibility-notes.md`](mp3-compatibility-notes.md), and recorded
  hardware validation is in
  [`macos-realtime-validation.md`](macos-realtime-validation.md) and
  [`ios-realtime-validation.md`](ios-realtime-validation.md).
- `assumeEncoderDelay` is implemented for metadata-less MP3 as documented
  above; the VBR/resampled byte-range seek planner is implemented for
  `Xing`/`Info` streams and untagged CBR, while ambiguous VBR anchors still
  fall back to the scanned callback seek.
- FLAC is implemented through AudioToolbox plus a bounded fixed-block seek
  planner (see [`flac-support.md`](flac-support.md)); Ogg Vorbis is deferred per
  [`adr/0002-defer-ogg-vorbis.md`](adr/0002-defer-ogg-vorbis.md). Adding it
  later requires either verified system support on all deployment targets or a
  new dependency decision.
- `rate` lives in the core facade (0.25...4.0, via `AVAudioUnitTimePitch` when
  not 1.0); device/effects validation remains.
