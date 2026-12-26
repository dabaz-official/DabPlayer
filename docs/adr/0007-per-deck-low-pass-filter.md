# 0007 — Per-deck low-pass filter automation with bus-frame schedules

- **Status:** accepted
- **Date:** 2026-12-26

## Context

DabMix Milestone 4B plans deterministic low-pass filter sweeps on outgoing and
incoming decks during beat-matched/beat-aligned crossfades. Sweep progress must
follow the shared mixed-bus output timeline so it stays aligned with the
audible equal-power fade even when a deck uses a non-unit pitch-preserving
playback rate.

ADR 0003 established one shared `AVAudioEngine` and one lock-free C mix bus
(`CDabPlayerMix.c`) with per-deck PCM rings, gain envelopes, and clocks.
ADR 0004 added per-deck WSOLA playback rate with immutable bus-frame schedules.
The single-deck `DabPlayer` equalizer/`AVAudioUnit` path belongs to a separate
`AVAudioEngine` graph, is not per-deck inside the shared mix callback, and is
not schedulable on the mixed-bus timeline. The shared mix callback had no
per-deck filter or DSP automation seam.

The new surface must be additive, default to exact bypass, keep the render
callback lock-free/allocation-free, preserve all existing `DabPlayer` and
`DabMixer` behavior, and avoid adding filter planning or crossfade policy to
DabPlayer.

## Decision

### Public additive API

- `DeckFilterPoint` (`Sendable`, `Equatable`):
  - `busFrame: Int64` — absolute mixed-bus output frame; negative values
    clamp to zero.
  - `isBypassed: Bool` — default `false`.
  - `cutoffHz: Float` — clamped to `20...20_000`; non-finite input maps the
    point to an explicit bypass and stores `20_000`.
  - `init(busFrame:isBypassed:cutoffHz:)` applies those sanitizing rules.
- `@MainActor DabDeck`:
  - `public private(set) var filterPoints: [DeckFilterPoint]` — normalized
    read-only schedule view (ascending `busFrame`; duplicate frames keep the
    last supplied point).
  - `public func setFilterPoints(_ points: [DeckFilterPoint])` — publishes an
    immutable replacement schedule (re-sanitizing current stored properties).
    Empty input clears the schedule. A past frame applies from the next
    rendered output frame.
  - `public func clearFilterPoints()` — removes the schedule and returns the
    deck to exact bypass from the next rendered output frame.
- No filter planner, crossfade curve, AutoMix, or host state is added. Cutoff
  clamping for the current render sample rate happens only in the callback
  (`min(20_000, sampleRate * 0.45)`).

### Schedule publication and evaluation

- `DeckFilterPoint` values are normalized on the main actor (sanitize, stable
  sort by `busFrame`, keep last duplicate) and copied into an immutable C
  `DRFilterSchedule`. Finalization precomputes each finite point's natural-log
  cutoff, contiguous finite-run start frame, and next explicit-bypass frame so
  render-time evaluation is O(log pointCount) with no scans.
- Schedules are published through an atomic release/acquire pointer swap on
  the deck control block and retired with the mixer render-generation grace
  period, matching gain and rate schedules. The render callback loads the
  pointer once per deck per callback; there are no locks, allocations,
  Objective-C calls, or actor hops in the callback.
- Schedule semantics on the absolute mixed-bus output frame:
  - Before the first point, the deck is in exact dry bypass.
  - At/after a finite point, cutoff is held until the next point. Between two
    consecutive finite points cutoff interpolates **exponentially
    (log-frequency)** per output frame:
    `f(t) = exp(ln f0 + (ln f1 - ln f0) * t)`, `t` clamped to `0...1`.
  - After the last finite point, its cutoff is held.
  - An explicit bypass point leaves the deck in exact dry bypass from its
    frame onward (until a later finite point), and bypassed frames skip filter
    state processing entirely.
- Boundary smoothing uses a fixed `128` output-frame linear wet/dry mix window
  (`DR_FILTER_SMOOTHING_FRAMES`):
  - A finite run starting after bypass ramps its wet mix from `1/128` at the
    first finite frame to `1.0` at the 128th frame.
  - A finite run ending at a bypass point fades wet mix as
    `(bypassFrame - busFrame) / 128` and is exact dry at the bypass frame.
  - If finite runs are closer than 128 frames, the smaller wet mix wins.
- Points already in the past when a schedule is published apply immediately on
  the next rendered output frame. A schedule published while a render callback
  is in flight takes effect in the following callback.

### DSP and signal path

- Per deck, each stereo channel has independent state in the deck control block
  (transposed Direct Form II, double precision): one shared per-frame cutoff/
  coefficients, four state variables (`z1`, `z2` per channel).
- Low-pass is a stable 2-pole Butterworth-like biquad (`Q = 1/sqrt(2) ≈
  0.7071`, unity DC gain, no resonance/boost) using standard RBJ low-pass
  coefficients. Render-time cutoff is clamped to
  `20...min(20_000, sampleRate * 0.45)`. Tiny filter states are flushed to zero
  and non-finite intermediate/output values reset filter state and fall back to
  dry instead of propagating NaN/Inf.
- Filtering is applied per deck/channel inside `render_deck`, after PCM/WSOLA
  playback-rate processing and before that deck's gain envelope/scalar/
  declick gain and bus sum. `DabMixer.volume` remains a post-sum master gain.
- A deck with no schedule (or an inactive/bypass segment) uses the untouched
  dry sample path and remains sample-exact, including non-unit WSOLA rates
  after the rate path has engaged.
- Filtering does not alter media position, `currentTime`, `renderedFrame`,
  `duration`, clocks, progress/events, natural end, rate schedules, or gain
  schedules. Filter schedules use absolute mixed-bus frames independent of
  playback rate.

### Lifecycle

- The schedule is retained across `pause()`/`resume()`; filter state freezes
  when the deck stops consuming and continues on resumption. A declick pause
  tail keeps filtering during the tail.
- The schedule is cleared on explicit `clearFilterPoints()`, empty
  `setFilterPoints([])`, `prepare`/`load`, `seek(to:)`, `stop()`, `unload()`,
  terminal failure, natural end, and `release()`; slot reuse starts bypassed.
- Filter state is reset when a timeline is replaced (prepare/seek/unload/release
  slot reuse/start after replace), when the active segment is bypass/inactive,
  and by the safety reset paths above. `start()`/`start(atBusFrame:)` preserves
  a schedule scheduled beforehand (including prewarmed/future starts).
- Playback-rate updates/schedules and filter updates/schedules are independent:
  changing `playbackRate` or clearing rate steps does not clear filter
  automation, and changing/clearing filter points does not alter rate state.
- `clearFilterPoints()` returns exact dry from the next rendered output frame
  without a fade (matching the clear contract); hosts wanting a click-free
  exit schedule a finite/bypass point pair instead of hard clearing.

## Consequences

- Easier: DabMix can express filter-sweep crossfades with public API only,
  schedule outgoing/incoming sweeps on absolute mixed-bus frames, combine them
  with WSOLA beat-match rates, gain envelopes, and manual offline rendering,
  and keep exact legacy/bypass behavior when unused.
- Harder: the shared C mix callback now owns a per-deck biquad and schedule
  evaluation; sweep frames use `exp`/`sin`/`cos` per frame (constant-cutoff
  segments compute coefficients only on cutoff change). Replacing an active
  finite schedule with a different cutoff updates coefficients on the next
  rendered callback while keeping filter state continuous; there is no
  additional parameter ramp beyond the documented engage/bypass window.
- Known limits: one fixed-slope 2-pole low-pass per deck with shared cutoff,
  no resonance/Q control, high-pass/shelves, boosts, arbitrary EQ bands,
  key shifting, custom units, or crossfade planning. The 128-frame smoothing
  window is fixed and applies only to bypass/finite run boundaries.
- No single-deck `DabPlayer` API or behavior changes.

## Revisit if

- DabMix needs adjustable Q, filter types other than low-pass, or multiple
  bands; that requires extending the immutable schedule/point model.
- Musical sweeps reveal audible coefficient-stepping artifacts at very fast
  high-Q-like sweeps or when replacing active schedules mid-run; consider
  coefficient smoothing/oversampling inside the callback.
- Device realtime validation shows per-frame libm transcendental cost is
  significant on low-power targets; consider polynomial coefficient
  interpolation or precomputed table approximations.
