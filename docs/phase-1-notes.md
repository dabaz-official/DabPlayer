# Phase 1 Implementation Notes

- **Status:** Phase 1 core complete; queue gapless transitions superseded by
  [Phase 2 notes](phase-2-notes.md)
- **Date:** 2026-12-18
- **Scope:** production package scaffold and single-entry streaming core with
  basic linear queue facade

> Statements below about queue transitions restarting the decoder describe
> Phase 1 only. Phase 2 adds preloaded second-ring joins and atomic render
> handoff; see [`phase-2-notes.md`](phase-2-notes.md).

## What is implemented

- **Production Swift package:** root `Package.swift` (Swift tools 6.0,
  Swift 6 language mode, iOS 15+/macOS 13+) with product `DabPlayer`.
  Internal C target `CDabPlayerRing` provides the lock-free stereo planar SPSC
  PCM ring. The throwaway Phase 0 package remains under `Spike/` and is not a
  product target.
- **Public API:** `AudioSource`, `ResolveReason`, `AudioEntry`, `LoopMode`,
  `PlayerState`, `PlayerProgress`, `PlayerEvent`, `DabPlayerDelegate`,
  `PlayerError`, `RetryPolicy`, `DabPlayerConfiguration`, and the `@MainActor`
  `DabPlayer` facade from [`interface.md`](interface.md). All public
  declarations have doc comments.
- **Source pipeline:** `PlaybackProducer` runs in a detached background task.
  It resolves an entry through the caller-supplied async resolver when present
  (`.initialLoad`, `.retry(attempt:)`), builds a `ByteSource`, opens the
  AudioToolbox callback decoder, and writes decoded PCM into the bounded ring.
  Local files use a `pread`-backed source; remote URLs use HEAD + lazy Range
  GETs with a bounded 8 KiB block LRU cache (16 blocks = 128 KiB maximum).
  Request headers from `AudioSource.remote` are sent on every request.
- **Decoding:** `PCMDecoder` uses `AudioFileOpenWithCallbacks` +
  `ExtAudioFileWrapAudioFileID` and converts to stereo non-interleaved Float32
  PCM at the configured output rate. Phase 1 covers MP3 and AAC/M4A that
  AudioToolbox can open (including trailing-`moov` M4A); no third-party media
  dependency was added. Container trim metadata is applied by AudioToolbox.
- **Graph:** `PlaybackEngine` owns `AVAudioEngine` and an `AVAudioSourceNode`
  pull graph connected to the main mixer. The render callback reads planar
  stereo PCM directly from the C ring with no locks, allocations, or actor
  hops; shortfalls render silence and set an atomic underrun flag for the main
  actor. `volume` maps to `mainMixerNode.outputVolume` (0...1). `rate` is
  clamped to `0.25...4.0`; 1.0 uses the direct graph for bit-exact output, and
  other rates connect through `AVAudioUnitTimePitch` (rewiring on change).
  Manual-rendering mode is available internally for deterministic tests.
- **Facade behavior:** state transitions and events are delivered on the main
  actor in order; `currentEntry`/`currentEntryChanged` are set at audible
  engine startup (not at decode time); progress ticks at roughly 8 Hz while
  playing and emits final values on pause, stop, seek settle, and entry
  completion. `bufferedTime` is the absolute buffered position on the
  `currentTime` timeline.
- **Transport:** `play`, `setQueue`, `appendToQueue`, `replaceUpcoming`,
  `pause`, `resume`, `stop(clearQueue:)`, `seek(to:)`, `skipToNext`,
  `skipToPrevious`, `volume`, `rate`, and `loopMode`. Seek when paused settles
  in `.paused`; seek while playing transitions through `.buffering` back to
  `.playing`; seek while unavailable/no active entry is a no-op. Stale
  producer/resolver work is cancelled and ignored by generation token.
- **Retries:** recoverable resolver/network/decode failures retry up to
  `RetryPolicy.maxRetries` with exponential delay clamped by `maxDelay`; the
  producer reopens the decoder and seeks to the last written frame on resume.
  Terminal failures emit `.failed(entryID:error:)` and stop the engine.
- **Basic linear queue:** queue methods and auto-advance work for a linear
  queue, including `.one` repeat and `.all` wrap. **Transitions currently
  restart the decoder between entries and are not yet preloaded or
  sample-gap-free;** Phase 2 owns the gapless preload contract.

## Verification

Run from the repository root (on this machine the full Xcode developer
directory is needed, e.g. `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`):

```sh
swift build
swift test
swift test --sanitize=thread --filter RingBufferTests
xcodebuild -scheme DabPlayer \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath .build/ios-derived build
```

Current evidence:

- Phase 1 added 19 production tests (22 with Phase 2 gapless tests): ring
  wrap/concurrency; engine bit-exact stereo
  manual rendering, underrun silence/resume, volume-zero silence and rate
  rewiring; local MP3/M4A decode counts/duration; remote local-HTTP decoding
  with bounded cache; decoder seek matches reference PCM; facade local/remote
  MP3/M4A playback through manual rendering; resolver/initial-load and retry
  reasons; stale resolver cancellation; pause/resume/seek (playing and paused);
  stop/clear; invalid entry failure; queue auto-advance; volume/rate clamping.
- Ring concurrency test passes under ThreadSanitizer.
- Production package compiles for generic iOS Simulator (arm64 + x86_64) with
  `xcodebuild ... BUILD SUCCEEDED`.
- Automated tests use local fixtures and a local Python HTTP server; no live
  network dependency.

## Known limits and follow-ups

- **Phase 2 gapless queue:** superseded by
  [`phase-2-notes.md`](phase-2-notes.md) (preloaded next ring + atomic render
  handoff). Upcoming-entry preload now resolves with
  `ResolveReason.prefetch`; active entries use `.initialLoad` and retries use
  `.retry(attempt:)`.
- **Device real-time validation:** live-device pacing, underrun behavior, and
  the render-callback allocation/retain audit from the Phase 0 findings are
  still pending.
- **Audible-boundary events:** Phase 1 emits entry changes when the engine
  starts after the startup buffer, not from a render-clock boundary timestamp;
  needs device validation and likely Phase 2 refinement.
- **MP3 HTTP seek cost:** Phase 2 adds a bounded byte-range planner/windowed
  decode for LAME `Info` CBR at matching sample rates (see
  [`phase-2-notes.md`](phase-2-notes.md)); other MP3 cases still fall back to
  the scanning system seek.
- **`assumeEncoderDelay`:** reserved and not applied in Phase 1; untagged MP3
  still decodes with encoder delay/padding frames.
- **`metadata` events:** not emitted yet.
- **Decode/seek allocation:** `PCMDecoder.readPlanar` allocates a small
  `AudioBufferList` per producer read off the render thread; ring activation
  rebuilds the source node per play/seek. These are acceptable Phase 1 spike
  simplifications but can be tightened later.
- **Formats:** FLAC/Ogg Vorbis and AirPlay 2 renderer output remain out of
  scope per the roadmap.
