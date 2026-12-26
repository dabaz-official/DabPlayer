# 0008 — Continuous playback-rate ramp automation with bus-frame timelines

- **Status:** accepted
- **Date:** 2026-12-26

## Context

DabMix Milestone 4C replaces the abrupt post-transition restore of an
incoming deck's beat-matched rate with a bounded continuous recovery ramp back
to `1.0`. ADR 0004 added per-deck pitch-preserving WSOLA rate with discrete
bus-frame rate steps only; approximating a smooth recovery with a main-actor
timer or thousands of discrete host step points is unacceptable and violates
render-path policy.

The additive mechanism must evaluate per output frame inside the shared C mix
callback, integrate the media/clock ruler exactly from the per-frame effective
rate, preserve pitch through the existing WSOLA path, interact deterministically
with scalar rates and discrete steps, and leave all existing behavior
sample-exact when no ramp is scheduled.

## Decision

### Public additive API

- `DeckPlaybackRateRamp` (`Sendable`, `Equatable`):
  - `startBusFrame: Int64`, `endBusFrame: Int64` — absolute mixed-bus output
    frames; negative values clamp to zero.
  - `startRate: Float`, `endRate: Float` — clamped to
    `DeckPlaybackRateRange.minimum...maximum` (`0.25...4.0`); non-finite values
    map to `1.0`.
  - `init(startBusFrame:endBusFrame:startRate:endRate:)`.
- `@MainActor DabDeck`:
  - `public private(set) var playbackRateRamp: DeckPlaybackRateRamp?`
  - `public func setPlaybackRateRamp(_ ramp: DeckPlaybackRateRamp)` — sanitizes
    current stored properties, publishes one immutable ramp, and clears any
    discrete `playbackRateSteps` schedule.
  - `public func clearPlaybackRateRamp()` — clears only the ramp schedule
    without changing scalar `playbackRate`.
- No recovery policy, curve planning, crossfade/AutoMix, host state, or
  single-deck `DabPlayer` changes are added.

### Endpoint convention and evaluation

- The ramp is evaluated on the absolute shared mixed-bus output-frame
  timeline:
  - `busFrame < startBusFrame`: existing scalar/discrete-step rate applies
    (public API keeps steps clear while a ramp is active; set scalar
    `playbackRate == startRate` for a continuous handoff).
  - `startBusFrame <= busFrame < endBusFrame`:
    `rate = startRate + (endRate - startRate) * ((busFrame - startBusFrame) /
    (endBusFrame - startBusFrame))`, with `t` clamped to `0...1`.
  - `busFrame == startBusFrame`: exactly `startRate`.
  - `busFrame == endBusFrame`: exactly `endRate`.
  - `busFrame > endBusFrame`: `endRate` is held until the ramp is cleared or
    replaced.
- A degenerate ramp with `endBusFrame <= startBusFrame` applies `endRate` as an
  immediate step at `startBusFrame` (before that frame, existing scalar/step
  rate applies).
- A ramp whose start frame is already past applies on the next rendered output
  frame using the formula at the current absolute bus frame (if the whole
  window is past, `endRate` applies immediately). A schedule published while a
  render callback is in flight takes effect on the following callback.
- The ramp is evaluated statelessly per output frame from immutable storage;
  render callbacks still take no locks, allocate nothing, call no
  Objective-C/actor code, and have no Swift concurrency hops. The immutable
  `DRRateRamp` is published through an atomic release/acquire pointer swap in
  the deck control block and retired with the mixer render-generation grace
  period, matching gain/rate/filter schedules.

### Media ruler, clocks, and WSOLA

- `eval_rate` returns a `double` effective rate per output frame. Scalar and
  discrete-step values are widened directly from their existing sanitized
  `float` values, preserving existing bit-exact behavior. During a ramp the
  double linear value is added to the double `mediaOffset` per output frame,
  so the media ruler is the exact discrete integral of per-frame effective
  rate (not a block approximation).
- `currentTime`, `renderedTime`, `renderedFrame`, `duration`, `DeckProgress`,
  deck/clip clocks' `renderedTime`, and natural-end timing all derive from that
  integrated media ruler. Natural end occurs at the first output frame whose
  integrated media position reaches the source end within the existing
  `1e-9`-frame tolerance; a completed recovery that reaches rate `1.0` then
  continues at unity as usual.
- Pitch preservation remains the existing streaming WSOLA path (512-frame Hann
  window, 256-frame synthesis hop, ±128 similarity search, 4096-frame input
  FIFO lookahead). The rate ruler changes every output frame exactly; grain
  selection uses the exact `mediaOffset` at each 256-output-frame synthesis
  block boundary, so audio retains the documented bounded synthesis-block
  boundary (~5.8 ms at 44.1 kHz) and lookahead/underrun behavior from ADR 0004.
  Within the ±8% beat-match range ramps are smooth/click-free between grain
  boundaries with no silence gaps or dropped frames.
- A ramp that stays exactly `1.0` (and any timeline with no ramp ever engaging
  a non-unit rate) keeps the existing direct PCM path sample-exact. Once a
  non-unit rate engages WSOLA, it remains on WSOLA for that timeline including
  after returning to `1.0`, as in ADR 0004.
- Clock snapshots are published at the end of each render callback: the
  anchor's `renderedTime` is the exact integrated media position and
  `playbackRate` is the effective rate at the last rendered output frame of
  that callback. Per-frame/manual one-frame rendering exposes the exact
  per-frame trajectory; larger real-time buffers or offline chunks report the
  last frame's instantaneous rate in the anchor. Between callbacks,
  `PlayerClock.renderedTime(atHostTime:)` keeps its existing linear
  extrapolation using that anchor rate, so it is an instantaneous-rate
  approximation rather than a host-time quadratic within a buffer. Gain
  envelopes remain evaluated on the media timeline; filter points remain
  evaluated on the absolute mixed-bus timeline, after rate processing and
  before deck gain.

### Precedence with scalar rate and discrete steps

Public API treats continuous ramps and discrete steps as mutually exclusive
rate automation, with deterministic replacement:

- `playbackRate = value` clamps/stores the scalar rate, writes the scalar
  control first, then clears discrete steps and any active ramp. Writing scalar
  first preserves continuity for the recovery settlement sequence at/after a
  ramp end: `playbackRate = 1.0` commits scalar `1.0` and removes a ramp whose
  effective rate is already held at `endRate == 1.0`, with no rate step.
- `setPlaybackRate(_:atBusFrame:)` / `setPlaybackRate(_:atBusTime:)` clears any
  active ramp first and then publishes/replaces discrete steps.
- `setPlaybackRateRamp(_:)` publishes/replaces the ramp first and then clears
  any discrete steps (the public surface therefore exposes `playbackRateRamp`
  non-nil with `playbackRateSteps` empty).
- `clearPlaybackRateSchedule()` clears both discrete steps and any continuous
  ramp without changing scalar `playbackRate` (extending its previous
  steps-only behavior for the new automation form).
- `clearPlaybackRateRamp()` clears only the ramp without changing scalar
  `playbackRate`; effective rate returns to scalar on the next rendered frame.
- Exact host sequence for completed recovery: keep scalar `playbackRate` equal
  to the matched rate through the fade; at or after `recoveryEndBusFrame`, call
  `deck.playbackRate = 1.0` once. The ramp has already reached/held `endRate ==
  1.0` at `endBusFrame`, so the option becomes nil and the scalar is `1.0` with
  no rate discontinuity. Do not call `clearPlaybackRateRamp()` alone at ramp
  end while scalar still holds the old matched rate, because that reverts
  effective rate to scalar.

### Lifecycle

- The ramp schedule is retained across pause/resume. While paused, the deck
  consumes no frames and its media position/clock freeze as before; because
  the ramp is keyed to the absolute shared-bus timeline, shared bus frames may
  continue while the deck is paused (e.g. another deck or manual silence
  frames). On resume the ramp is evaluated at the current absolute bus frame,
  matching existing discrete-step behavior (steps whose bus frames passed while
  paused apply on the first resumed frame).
- The ramp schedule and state are cleared on `clearPlaybackRateRamp()`,
  `clearPlaybackRateSchedule()`, scalar `playbackRate = ...`, discrete
  `setPlaybackRate(_:atBusFrame:)`/`setPlaybackRate(_:atBusTime:)`,
  `prepare`/`load`, `seek(to:)`, `stop()`, `unload()`, terminal failure,
  natural end, `release()`, and slot reuse. Scalar `playbackRate` retention is
  unchanged (it persists across prepare/stop/failure/natural end until
  changed).
- Sharing the bus is unchanged: one deck's ramp never changes another deck's
  rate, media ruler, clocks, gain/filter schedules, ring/readers, events, or
  engine state. Fixed ramp data lives in the immutable deck control schedule;
  retired ramp blocks are freed only after the render generation advances.

## Consequences

- Easier: DabMix can schedule continuous post-fade rate recovery on the
  incoming deck from the matched rate to exact `1.0`, with exact endpoint/clock
  semantics, combine it with gain envelopes/filter sweeps and manual offline
  rendering, and settle it without an audible snap via `playbackRate = 1.0`.
- Harder: the C mix callback now evaluates an additional atomic ramp pointer
  and double rate formula per frame; clock anchors report the instantaneous
  effective rate at the last rendered frame of each callback rather than a
  continuous within-buffer trajectory.
- Known limits: only linear ramps between two rate endpoints (no curved/
  multi-segment recovery profiles); rates remain clamped to `0.25...4.0`;
  WSOLA grain selection remains block-based with its documented 256-frame
  boundary/lookahead limits and quality degradation at extreme ratios; no
  outgoing-deck tempo change, key shifting, or recovery planning is added.

## Revisit if

- DabMix needs non-linear/multi-segment rate recovery profiles, per-frame host
  curves, or outgoing-deck gradual tempo changes; that requires extending the
  immutable ramp representation.
- Device validation shows clock extrapolation within large render buffers
  needs a quadratic ramp-aware anchor or smaller control update interval.
- Very long or extreme-rate ramps expose WSOLA grain-boundary artifacts that
  require additional smoothing/phase-vocoder work.
