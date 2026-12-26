# ADR 0009: Shared-bus equalizer for DabMixer

- Status: accepted
- Date: 2026-12-26

## Context

The single-deck `DabPlayer` already exposes parametric `equalizerBands` on its
mixed stereo output. `DabMixer` shares one `AVAudioEngine` and C mix bus across
decks, so hosts playing through `DabMixer`/`DabMix` had no way to apply EQ to
the combined output. The host UI also needs a preamp trim independent of the
individual band gains.

## Decision

- `MixPlaybackEngine` owns one `AVAudioUnitEQ` (16 bands) inserted between the
  source node and the main mixer. Empty `equalizerBands` keeps the direct
  source-to-main-mixer connection.
- `DabMixer.equalizerBands` mirrors `DabPlayer.equalizerBands`, with the same
  16-band limit and in-place update behavior. Adding the first band or
  clearing the last band is structural and rewires/restarts the engine,
  preserving deck state and bus frames.
- `DabMixer.equalizerPreampGain` maps to `AVAudioUnitEQ.globalGain`, clamped to
  `-24...24` dB (non-finite becomes 0), and updates in place while the EQ node
  is connected. It has no effect when bands are empty because the direct path
  is bypassed.
- The single-deck `DabPlayer` facade gains the matching
  `equalizerPreampGain` property so both public surfaces stay aligned.
- EQ sits after the deck mix and before `DabMixer.volume`/`audioTap`, keeping
  the tap and master gain behavior unchanged.

## Consequences

- Hosts can build a graphic equalizer over the DabPlayer `EqualizerBand` API
  and route it through DabMix without modifying mix scheduling or transitions.
- All parameters live on the main actor and use the existing `AVAudioUnitEQ`
  parameter-update path; the real-time C render path is unchanged.
