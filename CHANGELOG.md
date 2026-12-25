# Changelog

All notable changes to the DabPlayer public API and behavior are documented in
this file. Versions follow the semantic-versioning policy in
[`docs/interface.md`](docs/interface.md); a package release is identified by
its git tag.

## 1.3.0 - 2026-12-25

### Added

- Public offline manual rendering for the multi-deck mixer:
  `DabMixerRenderingMode` (`.realtime` / `.manualRendering`), the defaulted
  `renderingMode:` parameter on `DabMixer.init`, `renderOffline(frames:)`,
  `DabMixerRenderedFrames` (planar Float32 left/right samples and `frameCount`),
  and diagnostic `DabMixerRenderingError`. A manual-rendering mixer uses an
  offline `AVAudioEngine` with no audio device; `renderOffline(frames:)` starts
  it on demand and synchronously advances the shared bus frame count, deck
  clocks/positions, scheduled starts, gain envelopes, declick ramps, master
  volume, pause/stop, and natural-end events. Non-positive frame counts return
  an empty block; calling it on a realtime mixer throws without starting
  hardware.
- `DeckMixerTests` now drives real `DabMixer` instances through the public
  manual-rendering API for all existing sample-accuracy mixer tests, plus
  coverage that realtime mixers reject offline rendering and manual mixers
  render silence deterministically. `docs/interface.md` and `README.md`
  document the v1.3 additive contract.

### Verification baseline

- `swift test --filter DeckMixerTests`: 12 tests pass, driving the real
  `DabMixer` through the public offline rendering API.
- `swift test`: 118 tests executed (9 opt-in hardware tests skipped), 0 failures.
- Generic iOS Simulator build (`xcodebuild -scheme DabPlayer ... build`):
  passed.

## 1.2.0 - 2026-12-25

### Added

- Additive multi-deck output-mix API (`DabMixer`, `DabDeck`,
  `DabMixerDelegate`, `DeckID`, `DeckState`, `DeckProgress`, `DeckEvent`,
  `DeckGainPoint`, `DeckGainEnvelope`). Decks created from one mixer share a
  single `AVAudioEngine`/`AVAudioSourceNode` stereo mix bus; each deck owns its
  entry resolver/producer, PCM ring, live state/position (`renderedFrame`,
  `currentTime`, `bufferedTime`, `duration`, `isSeekable`), independent
  `PlayerClock` timeline, gain, and error isolation. Existing `DabPlayer`
  single-deck APIs and behavior are unchanged.
- Silent prewarm and frame-aligned starts: `prepare`/`load` (including
  `from:` time or `fromFrame:`) decode into the deck ring without consuming or
  emitting audio and settle at `.ready`; `start(atBusFrame:)` / `start(atBusTime:)`
  begin consuming from the deck's first entry frame at an exact mixed-bus
  output frame (multiple decks can start on the same sample frame). Pause,
  resume, seek, stop, unload, release, and slot reuse are independent per deck;
  a per-deck failure does not stop other audible decks.
- Per-deck sample-level gain envelopes (`DeckGainEnvelope` breakpoints in
  absolute deck timeline frames, linearly interpolated per output frame in the
  render callback) plus scalar deck `gain` and master `DabMixer.volume`.
  Automatic configurable `declickFrameCount` ramps (default 64 frames) make
  scalar deck gain, master volume, and deck start/pause/stop changes click-free
  without main-thread timers; explicit envelopes active at start are applied
  sample-exactly.
  `setGainEnvelope(nil)` and scalar `gain` clear automation.
- Per-deck ordered main-actor events carry the emitting `DeckID` and include
  state changes, entry changes, progress snapshots, explicit `ended` and
  `failed` events, and metadata. Mixed-bus `clock()`, `renderedFrames`,
  `lastRenderUnderrun`, and `audioTap` expose the shared output bus.
- `PlayerClock` and `DabPlayer.clock()`, `renderedTime(atHostTime:)`, and
  `audibleTime(atHostTime:)`: a lock-free, allocation-free pull API for
  sampling the playback timeline at host display refresh rate. Render
  callbacks publish atomic anchors from the rendered PCM timeline and
  `AudioTimeStamp`/`mach_absolute_time` host time; `audibleTime` compensates
  output-device latency once. `outputLatency` prefers
  `AVAudioEngine.outputNode.presentationLatency`, falls back to
  `AVAudioSession.outputLatency` (iOS) or CoreAudio default-device latency +
  safety offset + stream latency (macOS), and is zero in manual rendering.
  Existing `currentTime`, `PlayerProgress`, and 125 ms progress events are
  unchanged.
- Manual-rendering sample-level deck-mixer tests covering silent prewarm,
  same-frame dual-deck start and exact mixing, per-frame power-curve envelope
  and breakpoint interpolation, fade/stop isolation, scalar gain declick ramps,
  pause/seek/stop isolation, failure isolation/events, natural-end events, bus
  clock/tap, master volume, offset prewarm, and release/slot reuse. The C mix
  callback is lock-free and allocation-free; replaced timelines/schedules are
  published atomically and retired after a render-generation grace period.
- Architecture decision [`docs/adr/0003-multi-deck-mixer.md`](docs/adr/0003-multi-deck-mixer.md)
  records the shared-engine mixer and gain-envelope design; `docs/interface.md`
  and `README.md` document the public surface, lifecycle, and thread-safety
  rules.

### Verification baseline

- Local suite: 117 tests (108 hardware-independent tests plus 9 opt-in macOS
  hardware real-time tests skipped by default); new `DeckMixerTests` also pass
  under ThreadSanitizer; `./Scripts/verify.sh` covers build, test, TSan, and
  generic iOS Simulator compile.

## 1.1.0 - 2026-12-19

### Added

- `DabPlayer.play(_:from:)` starts a single entry at a requested time. The
  player opens the source, clamps the position to the opened duration, and
  restarts at the resolved frame before audible startup when the source is
  seekable; non-seekable or zero-duration sources start from zero.
- `PlayerError.underlyingLocalizedDescription` carries the localized message
  from an underlying failure when available, including a resolver's
  `LocalizedError.errorDescription`, so hosts can preserve their existing
  user-facing error copy.
- Seeks and untagged CBR MP3 opening avoid full-stream scans: untagged CBR
  duration is estimated from the first frame's bitrate and file length, and
  its seek uses a bounded frame-anchor window plan instead of scanning the
  compressed stream; invalid or ambiguous untagged streams still fall back to
  the system seek path. Info/Xing frames written by FFmpeg (`Lavc`/`Lavf`
  encoder names) are recognized as using the LAME delay/padding extension
  layout, and header-frame channel mode differences from the following audio
  frames no longer reject valid anchors.
- Seeking reuses the active entry's resolved source and byte-range source
  (including its block cache), and retargets the current PCM ring on the
  running audio graph instead of stopping and rebuilding `AVAudioEngine`. A
  stale cached source or byte source falls back to fresh resolution/opening
  before any retry budget is consumed.
- Remote HTTP Range sources use the production factory's four-block coalesced
  reads (32 KiB per request with an 8 KiB block size) while keeping the bounded
  LRU block cache, reducing round trips for streaming and seeking.

## 1.0.0 - 2026-12-19

Initial v1.0 public API contract for the standalone Swift package (iOS 15+,
macOS 13+).

### Added and stabilized

- `DabPlayer` main-actor facade with `AudioEntry`/`AudioSource`/resolver
  loading, linear queue management, preloaded gapless transitions, loop modes,
  volume/rate control, seek, and ordered state/progress/error/metadata events.
- Local, HTTP Range, and sequential ICY playback with retry/cancellation and
  structured `PlayerError` reporting.
- System-framework decoding for MP3 (MPEG Layer III), AAC/M4A, and native FLAC
  through AudioToolbox, including trimming, duration scaling, and mono-to-stereo
  output.
- Bounded byte-range windowed seek for LAME `Info`/`Xing` MP3 and fixed-block
  FLAC at matching and resampled integer output sample rates, with documented
  system-seek fallbacks; metadata-less MP3 opt-in `assumeEncoderDelay` policy
  with optional `expectedDuration`.
- Sequential ICY metadata snapshots and reconnect continuity behavior.
- Parametric `EqualizerBand` support, host-provided `AVAudioUnit` effect chain,
  and `AudioFrameTap` mixed-output tap.
- iOS-only `DabAudioSessionCoordinator` for interruption and route-change
  observation with host-owned session policy.
- Public API doc comments, host integration guide, v1.0 versioning policy,
  Producer retry/cancellation boundary coverage, fixed-length HTTP Range fault
  integration coverage, MIT license and author/contributor metadata, and
  offline local verification via `./Scripts/verify.sh build test tsan ios`.

### Verification baseline

- Local suite: 91 tests (83 hardware-independent tests plus 8 opt-in macOS
  hardware real-time tests skipped by default); ThreadSanitizer ring/router/
  facade suite; generic iOS Simulator build.
- Recorded hardware validation reports: macOS built-in speakers and AirPods Pro
  Bluetooth routes; iPhone 16 Pro iOS 27.3 local/AirPods/interruption/
  background flows. See `docs/macos-realtime-validation.md` and
  `docs/ios-realtime-validation.md`.

### Known limits outside the v1.0 contract

- Ogg Vorbis is deferred per `docs/adr/0002-defer-ogg-vorbis.md`.
- AirPlay 2 protocol/route adaptation, multichannel/spatial rendering, embedded
  tag/artwork/lyrics parsing, Now Playing/audio-session policy, crossfade/
  AutoMix/second deck, and persistence/history remain host-owned or deferred.
- Fixture and validation limits in `docs/flac-support.md`,
  `docs/mp3-compatibility-notes.md`, and the hardware validation reports apply.
