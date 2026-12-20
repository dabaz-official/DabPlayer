# Changelog

All notable changes to the DabPlayer public API and behavior are documented in
this file. Versions follow the semantic-versioning policy in
[`docs/interface.md`](docs/interface.md); a package release is identified by
its git tag.

## Unreleased

### Added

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
