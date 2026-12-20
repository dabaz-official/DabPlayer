# DabPlayer

A native Swift audio streaming and playback engine for iOS and macOS. It owns
the path from a remote or local audio resource to decoded PCM and speaker
output; catalog, metadata, queue policy, persistence, and UI stay in the host
app.

> **Status:** v1.1 public API contract (see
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
> audible time), and an iOS `AVAudioSession`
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
- a main-actor playback facade with state, progress, and error events
- a lock-free audio-clock timeline (`PlayerClock`) that hosts can sample at
  display refresh rate for rendered or latency-compensated audible time

DabPlayer deliberately does not own:

- History, Continue Playing, or a host's layered queue policy
- lyrics, artwork, SwiftUI views, or design tokens
- `MPNowPlayingInfoCenter`, remote commands, or audio-session policy
- crossfade, beat matching, or AutoMix; those belong to a future `DabMix`
  module built on top of DabPlayer

## Platform and stack

- Swift package, Swift 6 language mode, Swift Package Manager
- iOS 15+ and macOS 13+
- `AVAudioEngine`, `AudioToolbox`, CoreAudio, Foundation URL loading
- No third-party media dependencies in the core

## Architecture at a glance

```
AudioSource / resolver
        |
        v
network buffer -> demuxer -> decoder -> PCM ring buffer -> Deck
                                                             |
                                                             v
                                                  AVAudioEngine + output

                      main-actor DabPlayer facade
                 transport | queue | state | events
```

- **Deck** is the playback channel abstraction. The first milestone ships one
  active deck; the same boundary later supports a second deck for `DabMix`.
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

## Documents

- [`docs/interface.md`](docs/interface.md) — v1.1 public API contract,
  behavior, and version policy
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
- [`docs/design-review-risks.md`](docs/design-review-risks.md) — risks and
  clarifications to settle during Phase 0
- [`AGENTS.md`](AGENTS.md) — project contract, pins, commands, and gates

## Verification

Run the full local verification pipeline on this Mac (macOS build + tests,
lock-free ring/router and facade concurrency ThreadSanitizer, and generic iOS
Simulator compile):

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
4. **DabMix** — separate package: dual-deck crossfade, transition policy, and
   later beat-aware AutoMix research.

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
