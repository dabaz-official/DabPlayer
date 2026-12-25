# 0003 — Additive multi-deck mixer with per-frame gain envelopes

- **Status:** accepted
- **Date:** 2026-12-25

## Context

ADR 0001 introduced a single active deck in the first milestones and kept the
deck boundary for a future second deck. `DabMix` now needs to schedule
crossfades: two or more entries must be prepared silently, started at exact
output frames, read position at frame granularity, and have independent
per-frame gain curves applied without main-thread timers.

The existing single-deck `DabPlayer` facade also owns a linear queue, preload,
gapless handoff, and one ring/router. Extending that queue facade with
crossfade policy would mix transition decisions into DabPlayer and risk
changing existing v1.1 playback behavior.

## Decision

- Add a separate additive public surface, `DabMixer` and `DabDeck`, while
  leaving `DabPlayer` and all existing public behavior unchanged.
- One `DabMixer` owns one `AVAudioEngine`, one `AVAudioSourceNode` pull graph,
  and one C mix bus (`CDabPlayerMix`). Every deck has its own PCM ring and
  producer, but all registered decks mix into the same stereo bus in a single
  render callback. The engine is not duplicated per deck.
- Each deck in the mix bus has an immutable timeline pointer (ring + entry
  base frame), an independent lock-free `DRPlayerClock`, atomic scalar gain,
  and an atomic pointer to an immutable gain schedule. The render callback
  evaluates breakpoint interpolation per output frame; it takes no locks,
  allocates nothing, and never hops to an actor/task.
- A `DeckGainEnvelope` is a piecewise-linear sample-level breakpoint list in
  absolute deck timeline frames. DabMix computes power curves (`cos`/`sin`) and
  publishes dense breakpoints; DabPlayer only evaluates the generic envelope
  and does not own crossfade curves or policy.
- Declick behavior is a mixer mechanism, not transition policy: scalar gain
  changes, start, pause, and stop use a configurable linear declick ramp
  (default 64 frames). An explicit envelope active at deck start is applied
  exactly from frame zero so hosts own fade curves; hosts start those curves at
  zero to avoid clicks.
- Startup scheduling uses absolute mixed-bus output frames
  (`start(atBusFrame:)`) so multiple prepared decks can begin at the same
  sample frame, including mid-buffer. A prepared deck consumes no ring frames
  until its scheduled boundary.
- Replaced timelines and gain schedules are published with release/acquire
  pointer swaps and retained until the render callback's generation counter
  advances past the publication point; retired allocations are purged on the
  main actor. Deck control blocks live for the mixer lifetime and an active
  slot is cleared atomically on release so a render callback never follows a
  freed pointer.
- Deck failures cancel/fail only that deck; other decks keep rendering. An
  output-route failure remains a global engine failure.

## Consequences

- Easier: DabMix can build dual-deck crossfade, equal-power curves, and
  scheduling on a stable mechanism with sample-accurate manual-rendering tests;
  hosts keep the existing single-deck facade.
- Harder: there are now two output engine implementations (single-deck graph
  and mix-bus graph) sharing the PCM ring/producer/decoder layers; the mixer
  intentionally does not expose per-deck rate/EQ/custom-unit chains in this
  additive step. Realtime route validation for the mix graph still needs
  hardware coverage comparable to the single-deck engine.
- No crossfade, beat analysis, AutoMix, queue policy, or cap/curve generation
  is added to DabPlayer.

## Revisit if

- Hosts need per-deck time-pitch/effects or a shared multichannel bus beyond
  stereo; those require extending the mix graph surface.
- Realtime validation shows the shared mix callback or retirement scheme needs
  a different graph structure (for example per-deck `AVAudioSourceNode` into a
  mixer node) to satisfy device latency/route constraints.
- A future DabMix requirement needs host-supplied gain callbacks rather than
  breakpoint envelopes; that must be designed for real-time safety and
  documented before replacing the immutable schedule mechanism.
