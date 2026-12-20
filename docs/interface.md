# DabPlayer Interface Contract

> **Status:** v1.1 public API contract plus the additive `PlayerClock`
> timeline (see [`CHANGELOG.md`](../CHANGELOG.md)). The single-entry core,
> preloaded gapless linear queue transitions, bounded byte-range MP3 seek
> (CBR/VBR, matching-rate and resampled output), sequential ICY HTTP streaming
> with metadata events, FLAC decoding/playback and bounded fixed-block seek,
> built-in parametric equalizer, custom effect units, mixed-output audio tap,
> the audio-clock-driven `PlayerClock` timeline, and iOS
> interruption/route-change coordinator are implemented. Public Swift
> spelling and defaults are covered by the versioning policy below; host setup
> is illustrated in [`host-integration.md`](host-integration.md).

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
public private(set) var customAudioUnits: [AVAudioUnit]
public func setCustomAudioUnits(_ units: [AVAudioUnit])
public var audioTap: AudioFrameTap?        // mixed stereo output; nil removes
```

- EQ bands are applied to the mixed stereo output through an internal
  `AVAudioUnitEQ`; an empty array disables EQ and restores the direct output
  path. Adding the first band or clearing the last band while playing rewires
  the graph (brief interruption); changing bands while enabled updates
  parameters in place.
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
  `AudioFrameTap`, `RetryPolicy`, `DabPlayerConfiguration`, and the iOS-only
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
  route-picker UI, crossfade/beat-aware AutoMix/second deck, and
  persistence/history. Known validation and fixture limits in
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
