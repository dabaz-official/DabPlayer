# Phase 3 Notes — Effects and System Integration (in progress)

- **Status:** Phase 3 effects/system-integration slice implemented
- **Date:** 2026-12-19
- **Scope:** built-in parametric equalizer, custom host `AVAudioUnit` effect
  chain, mixed-output audio frame tap, graph insertion points ahead of the main
  mixer, iOS audio-session interruption/route-change coordinator, and AirPlay 2
  architecture evaluation notes

## Implemented behavior

- **Public equalizer API:** `EqualizerBand` (frequency, bandwidth, gain,
  enabled) with documented clamped ranges (`20...20_000` Hz, `0.05...5.0`
  octaves, `-24...24` dB) and `DabPlayer.equalizerBands`. At most 16 bands are
  retained; an empty array disables the EQ node and restores the direct graph
  path bit-exactly.
- **Custom effect units:** `DabPlayer.customAudioUnits` and
  `setCustomAudioUnits(_:)` accept host-created `AVAudioUnit` effect nodes
  (for example `AVAudioUnitEQ`, `AVAudioUnitDelay`, or `AVAudioUnitReverb`).
  Units are deduplicated by instance, attached to the engine while installed,
  ordered after the built-in time-pitch/equalizer nodes and before the main
  mixer, and detached when removed. Passing an empty array restores the direct
  chain. Hosts must provide units compatible with the player's stereo output
  format and must not attach the same unit to another engine while installed.
- **Graph chain:** `AVAudioSourceNode` → optional `AVAudioUnitTimePitch`
  (rate != 1.0) → optional `AVAudioUnitEQ` (non-empty bands) → optional
  host custom `AVAudioUnit`s in order → `mainMixerNode` → output. Changing
  rate, EQ bands, or custom units rewires the graph while preserving the
  engine's running state.
- **Public frame tap API:** `AudioFrameTap` typealias and
  `DabPlayer.audioTap`. The engine installs a tap on the main mixer (post-EQ,
  stereo Float32, buffer size 2048) and calls the handler on the system tap
  queue with pointers valid only for the callback duration; handlers must be
  fast and non-blocking. Setting `nil` removes the tap; replacing a handler
  reinstalls it.
- **Smooth live parameter updates:** changing between non-empty EQ band sets
  updates the existing `AVAudioUnitEQ` bands in place; changing rate between
  values both different from 1.0 updates `AVAudioUnitTimePitch.rate` in place.
  Structural changes (turning EQ on/off, crossing rate 1.0, replacing custom
  units) still rewire the graph while preserving the engine running state.
- **iOS audio-session coordinator:**
  `DabAudioSessionCoordinator` (iOS-only, in
  `AudioSessionCoordinator.swift`) observes
  `AVAudioSession.interruptionNotification` and
  `routeChangeNotification` for the shared session and optionally pauses,
  resumes when the system sets `shouldResume` and the player was active,
  pauses on `oldDeviceUnavailable`, and reports interruption phases/route
  kinds to host callbacks. The host still owns category/mode/policy; the
  coordinator does not configure `AVAudioSession`. Its transport decision
  logic lives in platform-neutral `AudioSessionInterruptionPolicy` and is
  unit-tested on macOS; the iOS notification wiring is compile-checked via
  the generic iOS Simulator build and still needs runtime/device validation.
- **No changes to the render callback contract:** the C SPSC ring render block
  still reads PCM directly with no locks, allocations, or actor hops. The tap
  and EQ process downstream of the source node.

## Verification

Phase 3 adds four tests (full suite currently 30 tests):

- `testEqualizerBandClampsValues` and `testEqualizerBandCountClampsToMaximum`
  cover public value clamping and the 16-band limit.
- `testEqualizerAttenuatesTargetBandInManualRendering` drives a 440 Hz tone
  through a -24 dB parametric band in manual rendering and verifies the
  steady-state RMS attenuation.
- `testFacadeEqualizerAndAudioTapManualRendering` verifies the public facade's
  EQ cut, that the installed tap receives mixed PCM at 44.1 kHz with matching
  channel counts and low post-EQ level, and that clearing `equalizerBands`
  while playing reconnects the direct path so subsequent output is bit-exact
  against the offline reference.
- `testCustomAudioUnitsInsertionAndLiveClear` verifies duplicate host units are
  collapsed, a host `AVAudioUnitEQ` inserted via `setCustomAudioUnits` cuts the
  target band in manual rendering, and clearing custom units while playing
  keeps the state playing and restores bit-exact reference PCM for the rest of
  the entry.
- `testLiveEQAndRateUpdatesStayRunningWithoutGraphRebuild` verifies non-empty
  EQ band changes and non-1.0→non-1.0 rate changes update in place while the
  engine remains running, with rendered output reflecting the new band gain,
  and that structural EQ disable and rate 1.0 transitions still rewire
  successfully.
- `AudioSessionPolicyTests` cover the platform-neutral interruption decision
  policy: active-state classification, auto-pause only on active playback,
  auto-resume requiring both the system `shouldResume` hint and prior
  activity, and state reset after interruption endings.

Full suite currently has 34 tests.

## Known limits and follow-ups

- Structural graph changes (turning EQ on/off, crossing rate 1.0, replacing
  custom effect units) still stop/rewire/restart the engine and cause a brief
  interruption/glitch. Non-structural EQ band and non-1.0 rate changes are now
  updated in place.
- EQ exposes only the built-in parametric bands (no named presets or global
  gain). Custom host effect nodes are inserted at a fixed position after the
  built-in time-pitch/EQ chain and before the main mixer; per-node bypass,
  automation, host-node format adapters, and validation of incompatible custom
  node formats are host responsibilities.
- Custom `AVAudioUnit` ownership is host-managed: the player attaches/detaches
  units while installed, and the host must not attach the same unit to another
  engine or release the player while expecting automatic reattachment.
- The frame tap uses `AVAudioNode.installTap`; the callback runs on the tap
  queue and manual-rendering tests observe tap buffers asynchronously. Realtime
  tap timing/load needs device validation.
- The iOS interruption coordinator's notification wiring is only
  compile-checked for the iOS Simulator SDK and its transport policy is unit
  tested on macOS; actual AVAudioSession interruption/route notifications on
  device/simulator runtime are not yet integration-tested. No macOS route
  helper is provided; the host still configures audio-session policy.
- AirPlay 2 evaluation is architecture-level only (see below); no AirPlay 2
  hardware/device route validation, latency measurement, or multi-route test was
  possible in this environment.
- Built-in macOS speaker and AirPods Pro real-time validation is recorded in
  [`macos-realtime-validation.md`](macos-realtime-validation.md); iPhone 16 Pro
  and AirPods Pro iOS validation is recorded in
  [`ios-realtime-validation.md`](ios-realtime-validation.md). On-device
  Instruments Allocations/Leaks (blocked by Xcode 27.2/iOS 27.3 dyld-overlap
  timeline error), other external routes, and AirPlay hardware validation
  remain open.
- FLAC support is implemented through the system AudioToolbox decoder; see
  [`flac-support.md`](flac-support.md). Ogg Vorbis is deferred per
  [`adr/0002-defer-ogg-vorbis.md`](adr/0002-defer-ogg-vorbis.md).
  The MP3 compatibility follow-ups (`assumeEncoderDelay`, VBR/resampled
  byte-range seek, and sequential ICY streaming/metadata events) are
  implemented for their documented fixture and local-HTTP scope; see
  [`mp3-compatibility-notes.md`](mp3-compatibility-notes.md).

## AirPlay 2 renderer evaluation (architecture-level)

No AirPlay 2 output device was available in this environment, so this is a
paper evaluation rather than a measured verdict:

- The host owns `AVAudioSession` category/mode/route selection and any route
  picker UI; `DabAudioSessionCoordinator` can report route-change kinds and
  optionally pause on `oldDeviceUnavailable`, but does not choose a route or
  configure session policy.
- The `AVAudioSourceNode` pull graph + C SPSC ring is output-route agnostic:
  the sample-accurate current/next ring handoff happens before the engine's
  output path, so AirPlay transport latency does not change the local rendered
  boundary samples.
- AirPlay routes add transport buffering/latency and can change the active
  hardware route format/sample rate. On macOS the engine now observes
  `AVAudioEngineConfigurationChange` and automatically restarts after a
  default-output route/sample-rate change while keeping its configured source
  PCM format (output-node rate conversion handles the hardware rate). The iOS
  `AVAudioSession` route-change path remains host-coordinated, and larger
  startup/target buffer tuning for AirPlay is still untested.
- Before claiming AirPlay 2 renderer parity, validate on real AirPlay hardware:
  latency/underrun behavior, route switching, sample-rate/format changes,
  interruption/route combinations, and whether system output buffering requires
  a different startup threshold or output architecture. The ADR revisit
  trigger remains open until then.
