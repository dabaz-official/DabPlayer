# Phase 3 Notes — Effects and System Integration (in progress)

- **Status:** Phase 3 first slice implemented
- **Date:** 2026-12-19
- **Scope:** built-in parametric equalizer, mixed-output audio frame tap, and
  graph insertion points ahead of the main mixer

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

## Known limits and follow-ups

- Changing EQ bands, rate, or custom effect units while playing stops,
  rewires, and restarts the engine graph; this is a brief interruption/glitch
  rather than a sample-continuous parameter update. Smooth live updates are a
  follow-up.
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
- Interruption/route-change helper APIs and AirPlay 2 renderer evaluation have
  not been implemented yet; the host still owns audio-session policy per
  `interface.md`.
- FLAC/Ogg support, `assumeEncoderDelay`, ICY metadata, and resampled/VBR MP3
  seek remain from earlier phases.
