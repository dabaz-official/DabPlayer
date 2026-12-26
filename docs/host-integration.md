# Host Integration Guide

- **Applies to:** DabPlayer v1.8 additive public API contract
  ([`interface.md`](interface.md), [`CHANGELOG.md`](../CHANGELOG.md))
- **Audience:** host apps such as DabMusic integrating the Swift package

## Minimal setup

`DabPlayer` and `DabPlayerDelegate` are main-actor isolated. Create the player,
attach a delegate, and issue transport calls from the main actor.

```swift
import DabPlayer

@MainActor
final class PlaybackController: DabPlayerDelegate {
    let player = DabPlayer(configuration: DabPlayerConfiguration(
        startupBufferDuration: 0.1,
        targetBufferDuration: 1.0,
        assumeEncoderDelay: false,
        outputSampleRate: nil
    ))

    init() {
        player.delegate = self
    }

    func play(
        entryID: String,
        resolveURL: @escaping @Sendable (ResolveReason) async throws -> URL
    ) {
        let entry = AudioEntry(id: entryID, resolver: { reason in
            .remote(url: try await resolveURL(reason), headers: [:])
        })
        player.play(entry)
    }

    func dabPlayer(_ player: DabPlayer, didEmit event: PlayerEvent) {
        switch event {
        case .stateChanged(let state):
            // Update transport UI and error presentation from PlayerState.
            _ = state
        case .currentEntryChanged(let entryID):
            // Bridge to Now Playing; nil means no active entry.
            _ = entryID
        case .progress(let progress):
            // progress.currentTime / duration / bufferedTime
            _ = progress
        case .queueEnded:
            break
        case .metadata(let fields):
            // ICY snapshots keyed by protocol/static header names.
            _ = fields
        }
    }
}
```

- `play(_:from:)` starts at a requested position without playing the start of
  the source. Use it for a restored session position and other initial seeks
  that must not emit audio from zero.
- For a local file, construct `AudioEntry(id: id, source: .file(url: url))`
  directly. Either `source` or `resolver` must be present; playing an entry with
  neither is a terminal `.invalidSource` failure.

## Sources and resolvers

- Use a `resolver` for expiring CDN URLs. It is called off the main actor for
  initial load, upcoming preload (`.prefetch`), and retries
  (`.retry(attempt:)`); return a fresh `AudioSource`, usually `.remote` with
  updated headers. Honor task cancellation where your URL refresh permits it.
- `AudioSource.remote` headers are sent on every request, including Range and
  retry requests, and may contain authorization values. Do not log or place
  them in user-facing error copy. The player adds `Icy-MetaData: 1` unless the
  host supplied that header case-insensitively.
- Fixed-length HTTP responses use bounded Range caching. Responses with
  `icy-metaint` or no fixed `Content-Length` open as non-seekable sequential
  streams with `duration == 0`, `isSeekable == false`, `bufferedTime == nil`,
  and `seek(to:)` as a no-op.
- `.file(url)` reads through `pread`; the host owns sandbox access and the
  lifetime of any security-scoped resource permission.

## Queue and transport

- Use unique `AudioEntry.id` values within the active queue. The player owns a
  linear queue, preloads the next entry just in time, and performs atomic
  gapless handoff.
- `play(_:)` replaces the queue with one entry. `setQueue(_:startingAt:)`
  replaces it with an array and starts the selected index; empty arrays and
  invalid indices are ignored without emitting events.
- `appendToQueue(_:)` adds entries without interrupting the current entry.
  `replaceUpcoming(_:)` rebuilds everything after the current index so the host
  can reflect its own queue policy. If no queue exists yet,
  `replaceUpcoming(_:)` installs the supplied entries.
- `loopMode` is `.off`, `.one`, or `.all`. Active non-seekable sequential
  entries skip next-entry/loop-repeat preloading to avoid extra live HTTP
  connections.
- `seek(to:)` is a fire-and-forget request clamped to `0...duration`. It is a
  no-op when no entry is active, `isSeekable == false`, or `time` is
  non-finite. Observe `.buffering`/`.playing` state and progress events for
  settle.
- `stop(clearQueue: false)` cancels the active entry and resets the timeline
  while retaining queue entries and the current index for a later transport
  command. `skipToNext()` wraps only for `.all` and ends the queue when no next
  entry exists; `skipToPrevious()` restarts the current entry at the start of
  index 0.
- The facade is stateful per entry ID: replacing, stopping, skipping, or
  seeking cancels stale work silently; hosts do not need to track stale async
  callbacks themselves.

## Timing, events, and failures

- `currentTime` and `PlayerProgress` follow the active entry's local rendered
  PCM timeline, not the output device's presentation clock. Output-route
  latency is not subtracted. `currentEntryChanged`, progress, and `queueEnded`
  are ordered on the main actor; `currentEntryChanged` fires at the audible
  entry boundary in the local render stream, while final progress and
  `queueEnded` fire at completion/stop/seek settle as documented in
  [`interface.md`](interface.md). For display-rate UI, sample `player.clock()`
  instead of adding callbacks: `PlayerClock` exposes `renderedTime`, a
  monotonic reference host time (`mach_absolute_time` seconds),
  `duration`, `playbackRate`, `isAdvancing`, and `outputLatency`.
  `renderedTime(atHostTime:)` extrapolates (clamped to `0...duration` when
  known) and `audibleTime(atHostTime:)` subtracts `outputLatency` once.
  Paused/stopped/buffering/loading and underrun anchors are frozen; manual
  rendering mode reports `outputLatency == 0`. See
  [`interface.md`](interface.md#audio-clock-timeline) for exact rules.
- Recoverable resolver/network/decode failures are handled internally by
  `RetryPolicy` while state stays `.buffering` where applicable. Terminal
  failures emit `.failed(entryID:error:)` and require a new transport command
  from the host. `PlayerError.code` is the coarse host-facing category;
  `underlyingDescription` is diagnostic detail, not primary UI copy;
  `underlyingLocalizedDescription` preserves a localized message from the
  underlying failure (for example a resolver's `LocalizedError`) when present.
- `queueEnded` fires once when a `.off` queue finishes; state becomes
  `.stopped` and `currentEntryChanged(nil)` follows if an entry was active.
- `metadata` currently carries ICY snapshots for sequential streams only.
  Embedded MP3/MP4/FLAC tags, artwork, lyrics, and host now-playing models are
  not parsed or exposed.

## Multi-deck mixing (for DabMix)

The additive `DabMixer` / `DabDeck` surface is for hosts or the separate
`DabMix` package that need overlapping decks. `DabMixer` owns one shared
`AVAudioEngine`/mix bus; `makeDeck(id:)` creates independent decks with their
own `AudioEntry`, producer, PCM ring, state, live `renderedFrame`/`currentTime`,
`PlayerClock`, gain, and events tagged by `DeckID`.

Typical crossfade scheduling uses the mechanism only, not policy:

1. `prepare(_:)` the incoming deck and wait for `.ready` (silent buffered
   prewarm at its prepared frame; it consumes no ring frames).
2. Read `deck.renderedFrame` and `mixer.renderedFrames`; choose a shared bus
   start frame and compute power-curve breakpoints for your fade as a
   `DeckGainEnvelope` in absolute deck timeline (media) frames.
3. For beat matching, set `incoming.playbackRate` before the scheduled start
   (pitch-preserving, default `1.0`, clamped `0.25...4.0`). For an abrupt
   restore schedule `incoming.setPlaybackRate(1.0, atBusFrame: endBusFrame)`;
   for Milestone 4C gradual recovery instead schedule
   `incoming.setPlaybackRateRamp(DeckPlaybackRateRamp(startBusFrame:
   endBusFrame, endBusFrame: recoveryEndBusFrame, startRate: matchedRate,
   endRate: 1.0))`. Do not schedule the discrete restore at `endBusFrame` when
   using a ramp (discrete steps and ramps are mutually exclusive and replace
   each other). Both use exact absolute bus frames: at/before the ramp start
   scalar `playbackRate` applies (keep it equal to `startRate` for a
   continuous handoff); the ramp reaches `endRate` exactly at `endBusFrame`
   and holds it. `playbackRate = ...` clears steps and any ramp; the other
   schedule/clear methods replace the automation form as documented;
   `prepare`/`seek`/`stop`/`unload`/end/failure/release clear both while
   scalar `playbackRate` persists (pause/resume retains steps and ramps and
   evaluates them at the current absolute bus frame on resume). At or after
   `recoveryEndBusFrame`, call `incoming.playbackRate = 1.0` to commit scalar
   unity and clear the ramp; the effective rate is already held at `1.0`, so
   there is no discontinuity.
4. `setGainEnvelope(_:)` and `start(atBusFrame:)` on both decks as needed;
   `start(atBusFrame:)` aligns the first consumed entry frame to the exact
   mixed-bus sample frame. Under non-unit rate, `currentTime`, `renderedFrame`,
   `duration`, progress, and deck clocks remain media/source timeline values
   (media advances at the effective rate per output frame); gain envelope
   breakpoints are media frames too, so an `F`-frame envelope lasts `F / rate`
   output frames. The audio grain boundary for a mid-play rate step is at the
   next 256-output-frame WSOLA block (documented short internal window); the
   timeline/clock boundary is exact.
5. For Milestone 4B-style filter sweeps, publish per-deck low-pass points on
   absolute mixed-bus frames with `setFilterPoints(_:)`: e.g. outgoing
   `DeckFilterPoint(busFrame: start, cutoffHz: 18_000)` down to `300` Hz at the
   fade end, incoming `300` Hz up to `18_000` Hz, then an explicit
   `isBypassed: true` point to return to exact dry. Cutoff interpolates
   log-frequency per output frame; a finite run starting after bypass ramps
   wet mix in over 128 output frames, and a run ending at bypass fades wet mix
   out over 128 frames and is exact dry at the bypass point. Before the first
   point is exact bypass. `filterPoints` exposes the normalized schedule;
   `clearFilterPoints()` (or empty `setFilterPoints([])`) returns exact dry
   from the next rendered frame. Schedules may be set before
   `start(atBusFrame:)` or while playing; they persist across pause/resume and
   clear on prepare/seek/stop/unload/failure/natural end/release. They are
   independent of `playbackRate` and gain envelopes.
6. Adjust/clear envelopes, filters, or scalar `gain` during playback; scalar
   updates and start/pause/stop use the configured declick ramp, while an
   explicit envelope active at start is applied sample-exactly so your curve
   owns the fade. `clearFilterPoints()` is a hard clear; schedule a bypass
   point for a click-free exit.
7. `stop()` a deck for a click-free declick exit (keeping the deck reusable),
   or `release()`/`removeDeck(_:)` for immediate teardown and slot reuse.

See [`interface.md`](interface.md#multi-deck-mixer-and-output-bus) for the full
public declarations, event ordering, gain/envelope semantics, lifecycle, and
real-time thread-safety rules, and
[`adr/0003-multi-deck-mixer.md`](adr/0003-multi-deck-mixer.md),
[`adr/0004-per-deck-playback-rate.md`](adr/0004-per-deck-playback-rate.md),
[`adr/0007-per-deck-low-pass-filter.md`](adr/0007-per-deck-low-pass-filter.md),
and
[`adr/0008-continuous-playback-rate-ramp.md`](adr/0008-continuous-playback-rate-ramp.md)
for the design decisions. Crossfade curves, beat-matching/recovery planning,
filter planning, transition policy, and AutoMix remain outside DabPlayer.

## Decoded PCM for host analysis

`DabPCMReader` exposes decoded PCM chunks off the audio render path without
adding analysis or policy to DabPlayer:

- Attach to an active or prefetched entry with
  `player.makePCMReader(for: entry)` or `mixer.makePCMReader(for: entry)` to
  reuse that producer's resolved source, decoder, network requests, trim,
  retry, and timeline; no second connection/decoder is opened. Otherwise use
  `DabPCMReader.open(entry:configuration:)` for an independent standalone
  decode (no audio engine; `.prefetch` initial resolver reason; output rate
  `configuration.outputSampleRate ?? 44_100`).
- Consume `for try await chunk in reader` off the main/audio threads. Chunks
  are planar Float32 stereo (or mono downmix with `.mono`), with sample rate,
  channel count, frame count, absolute media `startFrame`/`startTime`, and
  optional known `entryDuration` (nil for unknown-duration streams). Trim,
  encoder-delay/padding, seek-base offsets, and retries match playback.
- Each reader has a bounded queue. Active/prefetched publishing never blocks
  on a slow reader: overflow closes only that reader with `.bufferOverflow`.
  Standalone readers pause decode via bounded backpressure. `cancel()`/
  `close()` or task cancellation unblocks promptly and never stops or alters
  playback. Stop/seek/replace/unload/release interrupts unfinished readers
  with `.sourceInterrupted`; natural completion drains queued chunks then
  returns nil/EOF.
- Default `.playbackWindow` readers on a long prefetched entry are limited by
  the playback ring and stall when it fills. Pass
  `options.mode = .fullEntry` to request analysis-ahead: the same producer
  decodes to EOF, publishes PCM in order, and spools playback overflow to a
  temporary disk file that is pumped into the unchanged ring as playback
  drains it. This reaches full-entry EOF without a second resolver/network/
  decode pass; cancel/overflow only affects that reader and playback stays
  unaffected.
- Use `DabPCMReader.probe(entry:configuration:)` (or
  `player.probePCMEntry(_:)`/`mixer.probePCMEntry(_:)` to reuse opened
  producer metadata) to check `DabPCMSourceInfo.isFinite`/`duration` before
  choosing analysis: live/ICY/unknown-duration sources return
  `isFinite == false` without opening a long-lived stream body.
- Producer-attached hub history is bounded by playback ring capacity frames;
  late attached readers after eviction start at the earliest retained chunk
  (`startFrame` exposes the offset). Complete contract:
  [`interface.md`](interface.md#decoded-pcm-reader-for-host-analysis) and
  [`adr/0005-pcm-analysis-reader.md`](adr/0005-pcm-analysis-reader.md) /
  [`adr/0006-full-entry-pcm-analysis-reuse.md`](adr/0006-full-entry-pcm-analysis-reuse.md).

## Conditioning the output format

- `outputSampleRate` defaults to `nil`: the player uses the current output
  node's rate at initialization, falling back to 44.1 kHz. Pass an explicit
  rate only if the host intentionally wants a fixed PCM format; output-node
  rate conversion still adapts to the active hardware route.
- `startupBufferDuration` (default `0.1` s) is the PCM threshold required in
  the ring before playback starts; `targetBufferDuration` (default `1.0` s)
  sizes the bounded ring. Both are clamped as documented.
- Output is stereo non-interleaved Float32 PCM. Mono FLAC is upmixed to stereo;
  multichannel layouts are not exposed by the public API.
- `assumeEncoderDelay` is an explicit opt-in only for untagged MP3 streams
  without Xing/Info trim metadata. With `AudioEntry.expectedDuration` it can
  also trim unknown trailing padding; tagged/M4A streams ignore the policy. See
  [`mp3-compatibility-notes.md`](mp3-compatibility-notes.md).

## Effects and audio tap ownership

- `equalizerBands` applies up to 16 parametric bands; an empty array bypasses
  EQ. Adding the first band or clearing the last band rewires the graph with a
  brief interruption; parameter changes while enabled update in place.
- `customAudioUnits` are host-created `AVAudioUnit` instances inserted after
  built-in time-pitch/EQ and before the main mixer. Duplicate instances are
  collapsed to the first occurrence. Units must accept the player's stereo
  format and must not be attached to another engine while installed; the
  player attaches them while installed and detaches them when removed.
- `audioTap` receives the local mixed stereo output on the audio tap queue.
  Pointers are valid only during the callback; keep the handler short,
  allocation-light, and non-blocking. The tap is not the post-transport audio
  heard by a remote device.

## iOS audio session and route handling

The host still owns `AVAudioSession` category, mode, options, activation, route
selection UI, and interruptions policy. Configure and activate the session
before creating the player when relying on hardware-native output sampling:

```swift
#if os(iOS)
import AVFoundation

let session = AVAudioSession.sharedInstance()
try session.setCategory(.playback, mode: .default)
try session.setActive(true)

let coordinator = DabAudioSessionCoordinator(
    player: player,
    autoPauseOnInterruption: true,
    autoResumeAfterInterruption: false,
    pauseOnOldDeviceUnavailable: false
)
coordinator.startObserving()
#endif
```

`DabAudioSessionCoordinator` only observes the shared session, maps
interruption/route notifications to transport actions or callbacks, and can
optionally pause on `oldDeviceUnavailable`. It does not choose routes, present
the system route picker, observe media-services reset, or configure Now
Playing; those remain host integration work. On macOS there is no session
helper; the host asks the user/system for the default output route, and
`PlaybackEngine` restarts a running engine after output configuration changes
while preserving source format, EQ, and tap.

## Publishing checklist

- Run `./Scripts/verify.sh build test tsan ios` before shipping a host change
  that depends on new package behavior.
- Treat only the public surface listed under "Versioning and public API
  contract" in [`interface.md`](interface.md) as stable; internal headers and
  `Spike/` are not.
- Link hosts to the format and validation limits in
  [`flac-support.md`](flac-support.md),
  [`mp3-compatibility-notes.md`](mp3-compatibility-notes.md),
  [`macos-realtime-validation.md`](macos-realtime-validation.md), and
  [`ios-realtime-validation.md`](ios-realtime-validation.md). AirPlay 2 route
  behavior and Ogg Vorbis remain outside the v1.0 contract.
