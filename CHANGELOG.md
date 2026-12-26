# Changelog

All notable changes to the DabPlayer public API and behavior are documented in
this file. Versions follow the semantic-versioning policy in
[`docs/interface.md`](docs/interface.md); a package release is identified by
its git tag.

## 1.9.0 - 2026-12-26

### Added

- Shared-bus parametric equalizer on `DabMixer` / `MixPlaybackEngine`, matching
  the single-deck `DabPlayer` EQ surface:
  - `@MainActor DabMixer.equalizerBands: [EqualizerBand]` (max 16 bands; empty
    disables EQ and restores the direct path) applied after the deck sum and
    before `DabMixer.volume` and `DabMixer.audioTap`.
  - `@MainActor DabMixer.equalizerPreampGain: Float` mapped to
    `AVAudioUnitEQ.globalGain`, clamped `-24...24` dB (non-finite becomes `0`),
    effective while bands are non-empty; updates in place.
  - Live non-empty band and preamp changes update the existing EQ node without
    rebuilding the graph; adding the first band or clearing the last band
    rewires and restarts the engine when needed.
- `@MainActor DabPlayer.equalizerPreampGain: Float` on the single-deck facade,
  with the same clamping and in-place behavior.
- Manual-rendering tests covering shared-mixer EQ attenuation, live disable,
  preamp attenuation/clamping, and single-deck preamp clamping.

## 1.8.0 - 2026-12-26

### Added

- Additive continuous playback-rate ramp automation on the shared
  `DabMixer` / `DabDeck` surface (DabMix Milestone 4C capability prerequisite):
  - `DeckPlaybackRateRamp` (`startBusFrame`, `endBusFrame`, `startRate`,
    `endRate`; negative frames clamp to zero, rates clamp to
    `DeckPlaybackRateRange.minimum...maximum` `0.25...4.0`, non-finite rates
    map to `1.0`).
  - `@MainActor DabDeck.playbackRateRamp` read-only normalized ramp view,
    `setPlaybackRateRamp(_:)`, and `clearPlaybackRateRamp()`.
  - Immutable C `DRRateRamp` published through atomic release/acquire pointer
    swap on the deck control block with render-generation retirement, matching
    gain/rate-step/filter schedules.
- Ramp evaluation and integration:
  - Evaluated per output frame on the absolute mixed-bus frame timeline:
    scalar rate before `startBusFrame`; exactly `startRate` at
    `startBusFrame`; linear per-frame interpolation in between; exactly
    `endRate` at `endBusFrame`; `endRate` held afterward until cleared or
    replaced. Degenerate ramps (`endBusFrame <= startBusFrame`) apply
    `endRate` as a step at `startBusFrame`. Past-start ramps apply on the next
    rendered frame using the current absolute bus-frame formula.
  - The render callback computes the effective rate in double precision per
    output frame and accumulates the exact discrete integral into the media
    ruler (not a block approximation), keeping `currentTime`,
    `renderedTime`/`renderedFrame`, `duration`, `DeckProgress`, deck clock
    `renderedTime`, and natural-end timing coherent with the ramp. Clock
    anchors publish the integrated position and the effective rate at the last
    rendered output frame of each callback.
  - Existing streaming pitch-preserving WSOLA path remains in use with its
    documented 256-output-frame grain boundary (~5.8 ms at 44.1 kHz) and
    lookahead/underrun behavior; ±8% beat-match recovery ramps are smooth and
    click-free with no silence gaps or dropped frames. A constant `1.0 -> 1.0`
    ramp (and no-ramp timelines) remain sample-exact on the legacy direct PCM
    path; once non-unit WSOLA engages, it remains engaged for that timeline.
- Precedence, pacing, and lifecycle:
  - Continuous ramps and discrete `playbackRateSteps` are mutually exclusive
    through the public API: `setPlaybackRateRamp` replaces any prior ramp and
    clears steps; `setPlaybackRate(_:atBusFrame:)` clears any ramp and
    publishes steps; scalar `playbackRate = ...` writes the scalar and clears
    both steps and ramp; `clearPlaybackRateSchedule()` clears both automation
    forms; `clearPlaybackRateRamp()` clears only the ramp and reverts to
    scalar. Scalar `playbackRate` retention is unchanged.
  - Host settlement for a recovery ramp ending at `1.0`: call
    `deck.playbackRate = 1.0` at/after `endBusFrame`; because the ramp already
    holds `endRate == 1.0` and the setter writes scalar before clearing the
    ramp, there is no rate discontinuity.
  - Ramp retained across pause/resume (media/clock freeze while paused; shared
    bus frames may continue, so resume evaluates at the current absolute bus
    frame like discrete steps). Cleared by scalar assignment, discrete step
    scheduling, `clearPlaybackRateRamp()`, `clearPlaybackRateSchedule()`,
    prepare/load, seek, stop, unload, terminal failure, natural end, release,
    and slot reuse.
  - Render callback remains lock-free, allocation-free, and free of actor/
    Objective-C hops; ramp endpoints/immutable storage live in the published
    C block and no per-frame host work is added.
- New `DeckRateRampTests` suite (12 tests) covering sanitization/introspection,
  frame-by-frame linear ramp integral and clock/endpoints (`1.05 -> 1.0` and
  `0.95 -> 1.0`), legacy/no-ramp and `1.0 -> 1.0` direct-path exactness,
  degenerate/reversed ramps, past frames, replacement, clear mid-ramp,
  scheduled start/before-start and mid-playback scheduling, natural-end timing
  and clock freeze, ramp + filter + gain + second-deck isolation, pause/resume
  freeze and absolute-bus continuation, precedence/host commit sequence,
  seek/stop/unload/prepare/failure/natural-end/release/slot-reuse lifecycle,
  wide-range ramps, and click-free pitch preservation for `1.08 -> 1.0` and
  `0.92 -> 1.0` recovery windows. `Scripts/verify.sh` ThreadSanitizer filter
  now includes `DeckRateRampTests`.
- ADR
  [`docs/adr/0008-continuous-playback-rate-ramp.md`](docs/adr/0008-continuous-playback-rate-ramp.md)
  and v1.8 interface/README/host-integration documentation updates.
  Single-deck `DabPlayer` API and behavior are unchanged.

### Verification baseline

- Local suite: 160 tests executed (9 opt-in hardware tests skipped), 0 failures.
- `DeckRateRampTests` (12 tests) pass in normal and ThreadSanitizer runs.
- Generic iOS Simulator build passes.

## 1.7.0 - 2026-12-26

### Added

- Additive per-deck low-pass filter automation on the shared `DabMixer` /
  `DabDeck` surface (DabMix Milestone 4B capability prerequisite):
  - `DeckFilterPoint` (`busFrame`, `isBypassed`, `cutoffHz`; negative
    `busFrame` clamps to zero, finite cutoff clamps to `20...20_000` Hz,
    non-finite cutoff maps to explicit bypass with stored cutoff `20_000`).
  - `@MainActor DabDeck.filterPoints` read-only normalized schedule view,
    `setFilterPoints(_:)` replacement/clear operation, and
    `clearFilterPoints()`.
  - Immutable C `DRFilterSchedule` published via atomic release/acquire swap
    with render-generation retirement, matching gain/rate schedules. Points
    normalize to ascending absolute mixed-bus frames; duplicate frames keep
    the last supplied point; past frames apply from the next rendered output
    frame.
- DSP and schedule semantics:
  - Independent stereo 2-pole Butterworth-like low-pass biquad per deck
    (`Q = 1/sqrt(2)`, unity DC gain, no resonance/boost), shared per-frame
    cutoff, independent left/right transposed Direct Form II state in double
    precision. Render-time cutoff additionally clamps to
    `min(20_000, sampleRate * 0.45)`.
  - Exact dry bypass default before first point, on explicit bypass points,
    and whenever no schedule is set; bypassed frames skip filter state
    processing and preserve the existing direct/WSOLA output path
    sample-exactly.
  - Between consecutive finite points cutoff interpolates exponentially
    (log-frequency) per output frame; after the last finite point cutoff is
    held. Fixed 128-output-frame wet/dry boundary smoothing fades finite runs
    in after bypass (`1/128` -> `1.0`) and out into a bypass point
    (`(bypassFrame - busFrame) / 128` -> exact dry at the bypass frame).
  - Filtering runs per deck/channel after PCM/WSOLA playback-rate processing
    and before gain envelope/scalar/declick gain and bus sum; `DabMixer.volume`
    remains post-sum master gain. Filtering does not alter media timeline,
    `currentTime`/`renderedFrame`/`duration`/clocks/progress/events, natural
    end, gain envelopes, or rate schedules, and works at rate `1.0` and
    non-unit WSOLA rates.
  - Schedule retained across pause/resume; cleared on explicit clear, empty
    `setFilterPoints([])`, prepare/load, seek, stop, unload, terminal failure,
    natural end, release, and slot reuse; filter state resets on timeline
    replacement/inactive segments. Filter and rate schedules are independent.
  - Render callback remains lock-free, allocation-free, and free of actor/
    Objective-C hops; fixed filter state lives in the deck control block.
- New `DeckFilterTests` suite (11 tests) covering point sanitization/clamping,
  no-schedule and bypass sample-exactness at unit and non-unit rates, clear
  exactness, stereo independence and fixed-cutoff reference response,
  low-pass attenuation and monotonic click-free log sweep, schedule
  interpolation/bypass/mid-callback boundaries, duplicate/past replacement,
  scheduled future `start(atBusFrame:)` with gain-envelope ordering,
  rate/filter coexistence, other-deck/master-volume isolation, and full
  pause/resume/seek/stop/unload/prepare/failure/natural-end/release/slot-reuse
  lifecycle. `Scripts/verify.sh` ThreadSanitizer filter now includes
  `DeckFilterTests`.
- ADR [`docs/adr/0007-per-deck-low-pass-filter.md`](docs/adr/0007-per-deck-low-pass-filter.md)
  and v1.7 interface/README/host-integration documentation updates. Single-deck
  `DabPlayer` API and behavior are unchanged.

### Verification baseline

- Local suite: 148 tests executed (9 opt-in hardware tests skipped), 0 failures.
- `DeckFilterTests` (11 tests) pass in normal and ThreadSanitizer runs.
- Generic iOS Simulator build passes.

## 1.6.0 - 2026-12-26

### Added

- Full-entry analysis reuse for attached prefetched/ready producers:
  - `DabPCMReaderMode` (`.playbackWindow` default, `.fullEntry`) and
    `DabPCMReaderOptions.mode`.
  - `.fullEntry` requests an attached producer to keep decoding to EOF
    independently of playback-ring backpressure. Decoded PCM is published to
    the hub in order; playback overflow is written to a temporary disk spool
    and pumped into the unchanged playback ring as space frees, with source
    end deferred until the spool drains. Long prefetched entries are read from
    frame 0 through EOF with no second resolver call, HTTP request, or decoder;
    playback preload/start/ring contents are not delayed or altered.
  - Cancelling or overflowing a `.fullEntry` reader detaches/fails only that
    reader; producer analysis-ahead/spool/pump continues and playback remains
    unaffected. Spool cleaned on producer completion/cancellation.
  - Producer-attached hub replay history is now sized to the producer's
    playback ring capacity frames (instead of a fixed two seconds), so a
    prefetched producer's ring-capacity prefix is retained from frame 0 for
    full-entry attach; `.playbackWindow` default still exposes the explicit
    long-prefetched ring/stall limit.
- Source preflight:
  - `DabPCMSourceInfo` (`isFinite`, `isSeekable`, `duration`),
    `DabPCMReader.probe(entry:configuration:) async throws`,
    `DabPlayer.probePCMEntry(_:) async throws`, and
    `DabMixer.probePCMEntry(_:) async throws`.
  - Remote HEAD inspection detects `icy-metaint`/unknown `Content-Length` and
    reports non-finite/unknown without opening a long-lived stream body; local
    and fixed Range sources open only enough to configure AudioToolbox and
    query duration/seekability (no full decode). Active/prefetched
    player/mixer probes reuse already-opened producer metadata without another
    resolver or byte-source call. Resolver preflight uses existing `.prefetch`
    and structured `DabPCMReaderError` failures.
- `PlaybackProducer` analysis-ahead spool uses a disk-backed temporary FIFO
  (`PCMPlaybackSpool`) off the render path; normal `.playbackWindow` behavior
  and no-reader paths remain unchanged. iOS Simulator build compatibility
  preserved.
- `PCMReaderTests` expanded with full-entry prefetched 15 s FLAC EOF exact PCM
  + no duplicate byte-source/resolver + full playback sample exactness after
  spool pump, reader cancel/overflow isolation on prefetched 3 s FLAC, and
  local/fixed-HTTP/ICY/resolver-failure probe tests.
- ADR [`docs/adr/0006-full-entry-pcm-analysis-reuse.md`](docs/adr/0006-full-entry-pcm-analysis-reuse.md)
  and v1.6 documentation updates.

### Verification baseline

- Local suite: 137 tests executed (9 opt-in hardware tests skipped), 0 failures.
- `PCMReaderTests` (13 tests) pass in normal and ThreadSanitizer runs.
- Generic iOS Simulator build passes.

## 1.5.0 - 2026-12-26

### Added

- Optional additive decoded PCM reader for host analysis:
  - `DabPCMReader` (`AsyncSequence`, `nextChunk()`, `cancel()`, `close()`,
    `sampleRate`, `channelCount`, `duration`, `static open(entry:configuration:options:)`).
  - `DabPCMReaderOptions` (`channelLayout: .mono/.stereo`, clamped
    `maximumChunkFrames`, `maximumBufferedFrames`), `DabPCMChannelLayout`,
    `DabPCMChunk` (planar Float32 `left`/optional `right`, `sampleRate`,
    `frameCount`, `channelCount`, `startFrame`, `startTime`, `duration`,
    optional `entryDuration`), and structured `DabPCMReaderError`.
  - `DabPlayer.makePCMReader(for:options:)` and
    `DabMixer.makePCMReader(for:options:)`: attach to an active/prefetched
    producer's decoded PCM hub, reusing resolver/retry/network/decoder/trim/
    seek-base work with no duplicate connection or decoder, or fall back to a
    standalone independent decode.
  - Standalone `DabPCMReader.open` uses the production `PlaybackProducer` with
    a bounded private ring and background drain (no `AVAudioEngine`, no audio
    output), `.prefetch` initial resolver reason plus existing retry reasons,
    and `configuration.outputSampleRate ?? 44_100`; standalone slow consumers
    pause decode via bounded backpressure.
- PCM semantics: chunks follow playback output sample rate, encoder-delay/
  padding trim, `assumeEncoderDelay`/`expectedDuration`, and absolute media
  `startFrame` timeline (including seek-base offsets for attached producers);
  mono downmixes left/right; unknown-duration streams expose nil duration with
  monotonic timestamps. PCM is source/media PCM before per-deck gain/declick/
  playback-rate/effects and is unaffected by deck rate or gain.
- Active/prefetched fan-out hub with bounded ~2 s (max 131,072 frames) replay
  history for late attach; each reader has an independent bounded queue.
  Active publishing never blocks on slow readers: overflow closes only that
  reader with `.bufferOverflow`; reader cancellation/close is prompt and never
  affects playback. Natural decode completion drains queued chunks then EOF;
  failures throw mapped structured errors after queued chunks; playback
  stop/seek/replace/unload/release interrupts unfinished hubs with
  `.sourceInterrupted`.
- `PlaybackProducer` now has an optional decoded PCM hub hook and prefetched
  producers preserve the injected byte-source factory; all producer paths
  publish post-trim/post-seek PCM and terminal states. Render callbacks remain
  lock-free/allocation-free with no hops; hub locking stays on background/
  reader threads.
- New `PCMReaderTests` covering standalone local MP3/FLAC/M4A chunk/frame/trim
  accuracy, mono downmix and chunk caps, fixed HTTP Range, sequential ICY
  unknown-duration/standalone and late active attach, resolver retry reasons
  and structured failure, prompt close/cancel, standalone backpressure,
  active/prefetched no-duplicate decode with two concurrent readers and
  gapless prefetch promotion, mixer deck seek-base/rate reader isolation,
  active overflow without playback stall, and stop/seek/failure reader
  interruption.
- ADR [`docs/adr/0005-pcm-analysis-reader.md`](docs/adr/0005-pcm-analysis-reader.md)
  and v1.5 documentation updates.

### Verification baseline

- Local suite: 134 tests executed (9 opt-in hardware tests skipped), 0 failures.
- `PCMReaderTests` (10 tests) pass in normal and ThreadSanitizer runs.
- Generic iOS Simulator build passes.

## 1.4.0 - 2026-12-26

### Added

- Additive per-deck pitch-preserving playback rate for `DabMixer`/`DabDeck`:
  - `DeckPlaybackRateRange` (`0.25...4.0`, `clamp(_:)`; non-finite -> `1.0`,
    matching `DabPlayer.rate`).
  - `DeckPlaybackRatePoint` (`busFrame`, clamped `rate`).
  - `DabDeck.playbackRate`, `DabDeck.playbackRateSteps`,
    `setPlaybackRate(_:atBusFrame:)`, `setPlaybackRate(_:atBusTime:)`, and
    `clearPlaybackRateSchedule()`.
- Rate can be set before `start(atBusFrame:)` so it applies from the deck's
  first consumed entry frame; multiple scheduled steps form an ascending
  immutable bus-frame schedule evaluated per output frame inside the render
  callback (latest due step wins; same frame replaces; past frames apply on
  the next rendered output frame). Scalar `playbackRate` clears scheduled
  steps; scheduled steps clear on prepare/load/seek/stop/unload/failure/natural
  end/release and are retained across pause/resume; scalar persists across
  prepare/stop/failure/natural end.
- Streaming per-deck WSOLA time stretch (512-frame Hann window, 256-frame
  synthesis hop, ±128-frame similarity search, fixed 4096-frame FIFO lookahead)
  inside the shared C mix callback with no locks, allocations, per-deck
  engines, or Swift concurrency hops. Rate `1.0` decks retain the exact direct
  PCM path. Timeline/clock/progress/duration/`renderedFrame` remain
  media/source values; the media ruler advances at the effective rate per
  output frame, natural end occurs when the ruler consumes the full entry,
  deck clock anchors report the effective rate, and the mixed-bus clock
  remains output-frame based. Audio grain switches for an already-engaged
  stretcher occur at the next 256-output-frame synthesis block boundary (at
  most ~5.8 ms at 44.1 kHz, documented internal window), while the media
  ruler, clock, and scheduled frame boundary are exact.
- `DabMixer.renderOffline(frames:)` now internally chunks at the engine's
  4096-frame manual-rendering limit so hosts can request larger offline blocks.
- Manual-rendering tests covering rate clamp/schedule management, constant
  rates `0.92`/`1.08`/`0.5`/`2.0` pitch preservation and natural-end timing,
  exact scheduled restore to `1.0` at a bus frame, past-frame and duplicate
  step behavior, multiple pre-start steps, deterministic two-deck mixed-rate
  summing, and pause/seek/stop/unload/release lifecycle under rate `2.0`.
- Architecture decision
  [`docs/adr/0004-per-deck-playback-rate.md`](docs/adr/0004-per-deck-playback-rate.md);
  updated `docs/interface.md`, `README.md`, and `docs/host-integration.md`
  (v1.4 additive contract).

### Verification baseline

- Local suite: 124 tests executed (9 opt-in hardware tests skipped), 0 failures.
- `DeckMixerTests` (18 tests) pass in normal and ThreadSanitizer runs.
- Generic iOS Simulator build (`xcodebuild -scheme DabPlayer ... build`) passes.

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
