# DabPlayer

A native Swift audio streaming and playback engine for iOS and macOS. It owns
the path from a remote or local audio resource to decoded PCM and speaker
output; catalog, metadata, queue policy, persistence, and UI stay in the host
app.

> **Status:** v1.8 additive public API contract (see
> [`CHANGELOG.md`](CHANGELOG.md) and the versioning policy in
> [`docs/interface.md`](docs/interface.md)). The production package at the
> repository root implements the single-entry core — local/remote MP3, AAC/M4A,
> and FLAC decoding, bounded Range streaming, buffering, pause/resume, seek,
> volume/rate, ordered state/progress events, resolver/retry/cancellation —
> preloaded gapless queue transitions with atomic ring handoff, loop modes,
> non-interrupting queue edits, bounded byte-range seek planners for tagged
> MP3 (matching-rate and resampled output) and fixed-block FLAC, an opt-in
> metadata-less MP3 `assumeEncoderDelay` trimming policy with optional
> `expectedDuration`, sequential ICY HTTP streaming with in-band metadata
> events, parametric equalizer bands, host-provided `AVAudioUnit` effect
> nodes, a mixed-output audio frame tap, an audio-clock-driven `PlayerClock`
> timeline for display-link sampling (rendered and output-latency-compensated
> audible time), the additive multi-deck `DabMixer`/`DabDeck` shared-engine mix
> bus with silent prewarm, frame-aligned starts, per-deck clocks/events,
> sample-level gain envelopes, per-deck pitch-preserving playback rate with
> shared-bus frame scheduling and continuous linear rate-ramp automation,
> per-deck low-pass filter automation with bus-frame schedules, public offline
> manual rendering for
> deterministic stereo output, an optional off-render decoded PCM reader for
> host analysis (with active/prefetched producer reuse, full-entry prefetched
> analysis-ahead spooling, and source finiteness/duration preflight), and an
> iOS `AVAudioSession`
> interruption/route-change coordinator. Known validation and fixture limits
> are recorded in `docs/phase-1-notes.md`, `docs/phase-2-notes.md`,
> `docs/phase-3-notes.md`, `docs/flac-support.md`, and the hardware validation
> reports. The throwaway Phase 0 spike remains under `Spike/`.

## Scope

DabPlayer owns:

- resolving or refreshing an audio resource through a host-provided resolver
- HTTP streaming, range requests, buffering, and reconnect policy
- demuxing and decoding to a single PCM format
- sample-accurate scheduling, seeking, rate, volume, and loop modes
- gapless playback, including encoder-delay and padding trimming
- a linear playback queue with just-in-time next-track preloading
- a shared-engine multi-deck mix bus with silent prewarm, frame-aligned starts,
  per-deck state/clocks/errors, sample-level per-deck gain envelopes,
  per-deck pitch-preserving playback rate with exact bus-frame scheduling and
  continuous linear rate-ramp automation, and per-deck low-pass filter
  automation with exact bypass and bus-frame schedules
- an optional decoded PCM reader (`DabPCMReader`) that reuses active/prefetched
  producer decode/network work or decodes standalone entries for off-render
  host analysis, with bounded buffers, mono/stereo Float32 chunks, media
  timeline timestamps, prompt cancellation/backpressure isolation, a full-entry
  attached mode that decodes prefetched entries ahead to EOF with disk-spooled
  playback overflow, and source finiteness/duration preflight
- a main-actor playback facade with state, progress, and error events
- a lock-free audio-clock timeline (`PlayerClock`) that hosts can sample at
  display refresh rate for rendered or latency-compensated audible time

DabPlayer deliberately does not own:

- History, Continue Playing, or a host's layered queue policy
- lyrics, artwork, SwiftUI views, or design tokens
- `MPNowPlayingInfoCenter`, remote commands, or audio-session policy
- track analysis algorithms/cache, crossfade curves, transition policy, beat
  matching, or AutoMix; those belong to the separate `DabMix` module built on
  the multi-deck and PCM-reader mechanisms

## Platform and stack

- Swift package, Swift 6 language mode, Swift Package Manager
- iOS 15+ and macOS 13+
- `AVAudioEngine`, `AudioToolbox`, CoreAudio, Foundation URL loading
- No third-party media dependencies in the core

## Architecture at a glance

```
DabPlayer (single-deck):
  AudioSource / resolver
          |
          v
  network buffer -> demuxer -> decoder -> PCM ring buffer -> AVAudioEngine

DabMixer (multi-deck, additive):
  Deck A: resolver -> decoder -> ring -> rate/filter/gain --\
  Deck B: resolver -> decoder -> ring -> rate/filter/gain ---+-> one mix bus
  Deck N: ...                                                |   (C RT mix)
                                                             v
                                                    AVAudioEngine + output

                      main-actor facades
             DabPlayer: transport | queue | state | events
             DabMixer:  decks | mix bus | clocks | rate | gain | filter | events
```

- **Deck** is the playback channel abstraction. `DabPlayer` remains the
  single-deck queue facade; `DabMixer` owns multiple independent `DabDeck`
  channels sharing one output graph for `DabMix` crossfade scheduling.
- **Host boundary:** a host app supplies catalog and product state and keeps
  its own queue policy, persistence, lyrics, and Now Playing integration.
- **Source boundary:** expiring CDN URLs are resolved through a caller-supplied
  async resolver, so the core never depends on a music service.

## Host integration

```swift
import DabPlayer

// Illustrative host snippet: controller is a @MainActor DabPlayerDelegate and
// api.freshURL returns a fresh URL for initial load, prefetch, and retries.
let player = DabPlayer()
player.delegate = controller
player.play(AudioEntry(id: trackID, resolver: { reason in
    .remote(url: try await api.freshURL(for: trackID, reason: reason), headers: [:])
}))
```

On iOS, configure and activate the host `AVAudioSession` (for example
`.playback`) before creating the player when using hardware-native output, and
optionally attach `DabAudioSessionCoordinator` for interruption/route
observation. The host keeps category/mode policy, route UI, Now Playing,
catalog/queue policy, metadata presentation, and media-services reset. See
[`docs/host-integration.md`](docs/host-integration.md) for the full integration
sequence, event/time semantics, error handling, and ownership rules.

### Timing at display refresh rate

Existing `currentTime` and 125 ms `PlayerProgress` events stay on the local
rendered PCM timeline. For smooth UI at 60/120 Hz, hosts can pull the
lock-free clock instead of adding a library callback:

```swift
// On the main actor, for example from a CADisplayLink/CVDisplayLink wrapper:
if let clock = player.clock() {
    let now = CACurrentMediaTime() // monotonic seconds, same domain as mach_absolute_time
    let rendered = clock.renderedTime(atHostTime: now)
    let audible = clock.audibleTime(atHostTime: now) // subtracts outputLatency
    // rendered/audible are clamped to 0...duration when duration > 0.
}
```

`clock()` is an allocation-free read; the render callback updates only atomic
anchors and adds no new timer or concurrency hop. `PlayerClock` exposes
`outputLatency` (zero in manual rendering), `isAdvancing`, and `playbackRate`;
paused/stopped/buffering/loading and underruns freeze the anchor. See
[`docs/interface.md`](docs/interface.md) for the full state and timing rules.

### Decoded PCM for host analysis

`DabPCMReader` is an optional `AsyncSequence` of decoded planar Float32 chunks
for analysis consumers such as DabMix. It never runs in the audio render path
and adds no analysis policy:

```swift
let reader = player.makePCMReader(for: entry)       // reuse active/prefetched producer
// or mixer.makePCMReader(for: entry)               // reuse any mixer deck producer
// or DabPCMReader.open(entry: entry, configuration: config) // standalone decode

// For a long prefetched entry, request full-entry decode reuse (no second
// resolver/HTTP/decode pass; overflow is spooled for playback):
let fullReader = mixer.makePCMReader(
    for: entry,
    options: DabPCMReaderOptions(mode: .fullEntry)
)
// Preflight finiteness/known duration before choosing analysis:
let info = try await DabPCMReader.probe(entry: entry, configuration: config)
// info.isFinite / info.isSeekable / info.duration

for try await chunk in reader {
    // chunk.left / chunk.right (nil for .mono), chunk.sampleRate,
    // chunk.frameCount, chunk.startFrame (media timeline), chunk.entryDuration
}
```

Chunks use the same trim/seek-base/retry/decoder behavior as playback;
unknown-duration streams report nil duration and monotonic positions. Attached
active/prefetched readers reuse the deck/player's resolved source and producer
with no duplicate HTTP request or decoder; standalone readers decode
independently without an audio engine. Each reader has a bounded queue:
attached playback never blocks on a slow reader (it closes only that reader
with `.bufferOverflow`), while standalone readers pause decode; `cancel()`/
`close()` is prompt and never disturbs playback. See
[`docs/interface.md`](docs/interface.md#decoded-pcm-reader-for-host-analysis)
and [`docs/adr/0005-pcm-analysis-reader.md`](docs/adr/0005-pcm-analysis-reader.md);
full-entry reuse and preflight are documented in
[`docs/adr/0006-full-entry-pcm-analysis-reuse.md`](docs/adr/0006-full-entry-pcm-analysis-reuse.md).

### Multi-deck mixing for DabMix

`DabMixer` and `DabDeck` provide only the playback/mixing mechanism; crossfade
curves and transition policy stay in the host/`DabMix`.

```swift
let mixer = DabMixer(maximumDeckCount: 4)
let incoming = mixer.makeDeck(id: "b")!
incoming.prepare(AudioEntry(id: "next", resolver: resolveNext)) // silent, buffered, ready
// after `.ready`, compute equal-power gains with cos()/sin() breakpoints and
// publish them before starting at the same mixed-bus frame:
let startFrame = mixer.renderedFrames + 256
incoming.setGainEnvelope(DeckGainEnvelope(points: [
    // These frames are deck timeline frames (from the deck's first entry
    // frame), not bus frames. Use one/several points from the host's curve.
    DeckGainPoint(frame: 0, gain: 0),
    DeckGainPoint(frame: 128, gain: 0.4)
]))
incoming.playbackRate = 0.92 // optional pitch-preserving tempo match
// Optional gradual post-fade recovery: linear pitch-preserving ramp from the
// matched rate to exact 1.0 over absolute mixed-bus frames. At/after the end,
// `playbackRate = 1.0` commits scalar unity and clears the ramp without a snap.
let recoveryEndBusFrame = endBusFrame + 512 // e.g. recovery window in frames
incoming.setPlaybackRateRamp(DeckPlaybackRateRamp(
    startBusFrame: endBusFrame,
    endBusFrame: recoveryEndBusFrame,
    startRate: 0.92,
    endRate: 1.0
))
// Optional per-deck low-pass sweep on absolute mixed-bus frames; cutoff
// interpolates log-frequency and bypass is exact. The trailing bypass point
// fades to dry over the fixed 128-frame boundary window after the transition.
incoming.setFilterPoints([
    DeckFilterPoint(busFrame: startFrame, cutoffHz: 300),
    DeckFilterPoint(busFrame: endBusFrame, cutoffHz: 18_000),
    DeckFilterPoint(busFrame: endBusFrame + 128, isBypassed: true, cutoffHz: 18_000)
])
incoming.start(atBusFrame: startFrame)
```

Each deck reports independent `state`, `currentTime`/`renderedFrame`,
`duration`, `bufferedTime`, `isSeekable`, `gain`, `clock()`, and ordered events
through `DabMixerDelegate` tagged with `DeckID`. Envelope frames are absolute
deck timeline frames (`DabDeck.renderedFrame`), while `start(atBusFrame:)`
uses the mixed-bus frame coordinate (`DabMixer.renderedFrames`). Scalar deck
gain changes and deck start/pause/stop use a click-free declick ramp (default
64 frames), and an explicit envelope active at start is applied sample-exactly
so the host owns the fade curve. All decks share one `AVAudioEngine`; gain and
envelope evaluation happen per frame in the render callback with no locks,
allocation, or actor hops. Per-deck `playbackRate` is pitch-preserving (WSOLA
time stretch inside the shared mix callback, `0.25...4.0`, default `1.0`);
timeline/clock/progress/natural-end remain media/source values, while
`start(atBusFrame:)` and scheduled rate steps use the shared mixed-bus output
frame coordinate. `setFilterPoints(_:)` adds an independent per-deck stereo
low-pass biquad with default exact bypass, exponential cutoff interpolation,
and a fixed 128-frame engage/bypass smoothing window; filter points also use
absolute mixed-bus frames and are cleared by prepare/seek/stop/unload/end/
failure/release (pause/resume retains them). `setPlaybackRateRamp(_:)` adds a
continuous linear pitch-preserving rate ramp evaluated per output frame on the
same absolute bus timeline (mutually exclusive with discrete
`playbackRateSteps`); its media ruler/clock integral is exact per frame and it
is retained across pause/resume while cleared by the same lifecycle events and
by scalar `playbackRate = ...`/discrete steps. See
[`docs/interface.md`](docs/interface.md#multi-deck-mixer-and-output-bus),
[`docs/adr/0003-multi-deck-mixer.md`](docs/adr/0003-multi-deck-mixer.md),
[`docs/adr/0004-per-deck-playback-rate.md`](docs/adr/0004-per-deck-playback-rate.md),
[`docs/adr/0007-per-deck-low-pass-filter.md`](docs/adr/0007-per-deck-low-pass-filter.md),
and
[`docs/adr/0008-continuous-playback-rate-ramp.md`](docs/adr/0008-continuous-playback-rate-ramp.md).

## Documents

- [`docs/interface.md`](docs/interface.md) — v1.8 public API contract,
  behavior, lifecycle/thread-safety rules, and version policy
- [`docs/host-integration.md`](docs/host-integration.md) — host setup,
  transport/event handling, and ownership boundaries
- [`CHANGELOG.md`](CHANGELOG.md) — public API and release history
- [`docs/phase-0-spike.md`](docs/phase-0-spike.md) — Phase 0 research brief
- [`docs/phase-0-findings.md`](docs/phase-0-findings.md) — Phase 0 findings
  and recommendation for Phase 1
- [`docs/phase-1-notes.md`](docs/phase-1-notes.md) — Phase 1 implementation
  notes, evidence, limits, and follow-ups
- [`docs/phase-2-notes.md`](docs/phase-2-notes.md) — Phase 2 preloaded gapless
  queue implementation notes and limits
- [`docs/phase-3-notes.md`](docs/phase-3-notes.md) — Phase 3 effects and audio
  tap implementation notes and limits
- [`docs/mp3-compatibility-notes.md`](docs/mp3-compatibility-notes.md) — MP3
  `assumeEncoderDelay` contract and compatibility follow-ups
- [`docs/flac-support.md`](docs/flac-support.md) — FLAC decoding, playback,
  seek, and verification notes
- [`docs/macos-realtime-validation.md`](docs/macos-realtime-validation.md) —
  recorded macOS hardware real-time validation results and remaining limits
- [`docs/ios-realtime-validation.md`](docs/ios-realtime-validation.md) —
  recorded iPhone/AirPods real-time validation results and remaining limits
- [`docs/adr/0001-foundation.md`](docs/adr/0001-foundation.md) — architecture
  decision: standalone native streaming core with host-owned product state
- [`docs/adr/0002-defer-ogg-vorbis.md`](docs/adr/0002-defer-ogg-vorbis.md) —
  architecture decision: defer Ogg Vorbis support pending a concrete
  requirement or verified codec path
- [`docs/adr/0003-multi-deck-mixer.md`](docs/adr/0003-multi-deck-mixer.md) —
  architecture decision: additive shared-engine multi-deck mixer and
  sample-level gain envelopes
- [`docs/adr/0004-per-deck-playback-rate.md`](docs/adr/0004-per-deck-playback-rate.md) —
  architecture decision: per-deck pitch-preserving WSOLA playback rate and
  exact bus-frame rate-step scheduling
- [`docs/adr/0005-pcm-analysis-reader.md`](docs/adr/0005-pcm-analysis-reader.md) —
  architecture decision: optional decoded PCM reader/hub for host analysis and
  producer reuse
- [`docs/adr/0006-full-entry-pcm-analysis-reuse.md`](docs/adr/0006-full-entry-pcm-analysis-reuse.md) —
  architecture decision: full-entry prefetched analysis-ahead spooling and
  source finiteness/duration preflight
- [`docs/adr/0007-per-deck-low-pass-filter.md`](docs/adr/0007-per-deck-low-pass-filter.md) —
  architecture decision: per-deck stereo low-pass filter automation with
  absolute mixed-bus-frame schedules and exact bypass
- [`docs/adr/0008-continuous-playback-rate-ramp.md`](docs/adr/0008-continuous-playback-rate-ramp.md) —
  architecture decision: continuous linear playback-rate ramp automation with
  exact bus-frame endpoints and media-ruler integration
- [`docs/design-review-risks.md`](docs/design-review-risks.md) — risks and
  clarifications to settle during Phase 0
- [`AGENTS.md`](AGENTS.md) — project contract, pins, commands, and gates

## Verification

Run the full local verification pipeline on this Mac (macOS build + tests,
lock-free ring/router, facade concurrency, and deck mixer/rate-ramp/filter
ThreadSanitizer, and generic iOS Simulator compile):

```sh
./Scripts/verify.sh
```

Pass individual steps (`build`, `test`, `tsan`, `ios`) to run a subset. The
GitHub Actions workflow targets a self-hosted macOS runner and invokes this
same script.

Optional hardware-backed macOS audio validation uses the real default output
device and is not part of the CI suite:

```sh
./Scripts/macos-realtime-validate.sh
```

## Roadmap

0. **Research spike** — prove remote streaming, gapless trimming at sample
   accuracy, offline manual-rendering tests, and seek behavior with system
   frameworks.
1. **Core streaming** — single-entry remote and local playback, buffering,
   pause/resume, seek, rate, volume, state and events; MP3 and AAC/M4A first.
2. **Queue and gapless** — preloading the next entry, sample-accurate joins,
   loop modes, and the linear queue facade.
3. **Effects and system integration** — EQ/custom audio nodes, frame taps,
   interruption and route-change helpers (host owns audio-session policy);
   AirPlay 2 renderer evaluation.
4. **Multi-deck mechanism & DabMix** — `DabPlayer` now provides the additive
   shared-engine `DabMixer`/`DabDeck` bus, silent prewarm, frame-aligned
   starts, per-deck clocks/events, sample-level gain envelopes,
   pitch-preserving per-deck playback rate with bus-frame scheduling and
   continuous linear rate-ramp automation, per-deck low-pass filter automation
   with bus-frame schedules, and the optional decoded PCM reader
   (`DabPCMReader`) for host analysis. The separate
   `DabMix` package builds track analysis, dual-deck crossfade curves,
   beat-matched transition policy, and later AutoMix research on top of it.

FLAC is decoded through the system AudioToolbox decoder with a bounded
byte-range seek planner for fixed-block streams. Ogg Vorbis is deferred per
[ADR 0002](docs/adr/0002-defer-ogg-vorbis.md). AirPlay renderer output needs
hardware validation.

## Reference

[AudioStreaming](https://github.com/dimitris-c/AudioStreaming) (MIT) was
reviewed as a reference for feature scope and behavior. DabPlayer is an
independent implementation and does not include AudioStreaming source code.

## License

MIT License. See [LICENSE](LICENSE).

## Author and contributors

Authored and maintained by [dabaz-official](https://github.com/dabaz-official), who is also the sole contributor.
