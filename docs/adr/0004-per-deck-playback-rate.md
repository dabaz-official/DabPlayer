# 0004 — Per-deck pitch-preserving playback rate with bus-frame scheduling

- **Status:** accepted
- **Date:** 2026-12-26

## Context

DabMix Milestone 4A needs beat-matched crossfades: the outgoing deck stays at
native rate `1.0`, the incoming deck starts at a tempo ratio (roughly
`1 ± 0.08`, with a wider supported seam of at least `0.5...2.0`), and returns
to `1.0` at the exact shared mixed-bus transition-end frame. Pitch must be
preserved, just as the single-deck `DabPlayer.rate` uses
`AVAudioUnitTimePitch` instead of raw sample-rate pitch shifting.

ADR 0003 established one shared `AVAudioEngine` and one C lock-free mix bus
whose render callback sums per-deck PCM rings and evaluates gain envelopes
per frame. Per-deck engines are disallowed. The render callback must remain
lock-free, allocation-free, and free of Swift concurrency hops. Existing
`DabPlayer` and rate-`1.0` mixer behavior must stay unchanged.

## Decision

- **Public additive API:**
  - `DeckPlaybackRateRange` (`minimum == 0.25`, `maximum == 4.0`,
    `clamp(_:)`; non-finite input maps to `1.0`) matching the single-deck
    `DabPlayer.rate` clamp and default semantics.
  - `DeckPlaybackRatePoint` (`busFrame`, clamped `rate`).
  - `DabDeck.playbackRate` scalar (`0.25...4.0`, non-finite `1.0`, default
    `1.0`), `DabDeck.playbackRateSteps` read-only sorted schedule,
    `setPlaybackRate(_:atBusFrame:)`, `setPlaybackRate(_:atBusTime:)`, and
    `clearPlaybackRateSchedule()`.
  - Setting scalar `playbackRate` clears scheduled steps. Scheduling a step
    at the same bus frame replaces that step; multiple different frames form
    an ascending schedule where the latest step whose `busFrame <=` the
    rendered output frame wins. A step whose frame is already past applies
    from the next rendered output frame. Pause/resume retains scheduled steps;
    scalar `playbackRate` persists across `prepare`/`stop`/failure/natural end;
    scheduled steps clear on `playbackRate` assignment, `prepare`/`load`,
    `seek`, `stop`, `unload`, failure, natural end, and `release`.
- **Architecture:** time stretching is implemented inside
  `CDabPlayerMix.c` per deck using streaming WSOLA (waveform-similarity
  overlap-add):
  - 512-frame Hann window, 256-frame synthesis hop (50% overlap, exact COLA
    weights), ±128-frame normalized waveform-similarity search over the
    previous grain tail, fixed stack scratch (no malloc in the callback).
  - Each deck has a fixed 4096-frame lock-free PCM input FIFO fed from its
    SPSC ring inside the render callback. The FIFO provides the lookahead
    needed by WSOLA (including final-grain zero padding after the producer
    marks source end) without adding locks or allocations.
  - Rate steps are published as immutable `DRRateSchedule` blocks via atomic
    release/acquire pointer swap, exactly like timelines and gain schedules,
    and retired after the mixer render-generation grace period.
  - The per-output-frame effective rate is evaluated inside the render
    callback from atomics at the absolute shared-bus frame (no main-thread
    timer). The media timeline integral advances by the effective rate for
    every rendered output frame; the WSOLA block generator uses that media
    ruler for its next grain nominal source position.
  - Rate `1.0` from deck start with no non-unit rate ever engaged uses the
    pre-existing direct PCM path, preserving bit-exact legacy behavior. On a
    deck whose rate is already `1.0` at a scheduled frame, the first non-unit
    frame engages WSOLA seamlessly at the current source frame. Once engaged,
    WSOLA remains active for that timeline (including after restoring to
    `1.0`) so there is no algorithm handoff discontinuity.
- **Timeline semantics:** `currentTime`, `renderedTime`, `renderedFrame`,
  `duration`, `bufferedTime`, `DeckProgress`, and each deck clock's
  `renderedTime` remain **media/source timeline** values:
  - `currentTime`/`clock.renderedTime` = seek base time + integrated media
    frames / sample rate (clamped to duration).
  - `renderedFrame` = seek start frame + floor(media frames), clamped to
    duration's media frame bound.
  - Under rate `R`, the media ruler advances `R` media frames per output
    frame. Natural end occurs when the integrated media ruler reaches the
    source end frame; for a constant rate the output frame count is
    `ceil(remainingMediaFrames / R)` (subject to one WSOLA synthesis window
    of documented audio smoothing). `DeckProgress`/events stay main-actor
    ordered and throttled; natural end emits the same final progress,
    `.stateChanged(.ended)`, and `.ended` events.
  - Clock anchors publish the effective rate as `playbackRate` so
    `PlayerClock.renderedTime(atHostTime:)` extrapolates media time at the
    deck's rate. `DabMixer.clock()` remains the mixed-bus **output** frame
    clock.
  - Gain envelopes remain evaluated against the media timeline (as before);
    at rate `R` an envelope spanning `F` media frames lasts `F / R` output
    frames. Declick ramps remain measured in output frames.
- **Bounds and limits:**
  - Rate changes evaluated mid-buffer update the media ruler and clock at the
    exact shared-bus output frame. Audio grain selection transitions at the
    next WSOLA synthesis block boundary, at most 256 output frames
    (~5.8 ms at 44.1 kHz), with Hann overlap and similarity alignment so there
    is no silence gap or click; the rendered timeline/clock is exact at the
    scheduled frame. This is the documented short internal time-stretch
    window.
  - WSOLA quality is intended for modest beat-match ratios around `1.0`;
    `0.25...4.0` is supported for seam completeness with expected grain
    artifacts at extremes. Streaming under non-unit rate needs enough input
    lookahead in the ring/FIFO; insufficient data marks the usual deck
    underrun/buffering state and resumes from the frozen media ruler.
  - No key shifting, outgoing-deck tempo changes, gradual rate ramps, beat
    matching, crossfade curve computation, or AutoMix are added.

## Consequences

- Easier: DabMix can schedule incoming rate before `start(atBusFrame:)`,
  restore to `1.0` at an exact bus frame, run deterministic offline PCM tests
  through `DabMixer.renderingMode == .manualRendering`, and keep all decks on
  one shared engine.
- Harder: DabPlayer now owns a small real-time WSOLA implementation and a
  per-deck input FIFO/allocation (~36 KB per deck) in addition to the rings;
  quality/edge behavior at extreme ratios is implementation-defined but
  documented; time-stretch boundaries have a bounded synthesis-block window
  in the audio path even though timeline/clock scheduling is exact.

## Revisit if

- Realtime device validation shows WSOLA artifacts unacceptable for music
  beat matching, or a system-framework per-deck time-stretch can be wired into
  the shared graph without breaking sample-accurate starts/clocks.
- Hosts need gradual rate automation, key shifting, or per-deck effects; those
  require separate additive APIs/ADRs.
- Larger synthesis windows or a phase vocoder are needed for extreme rates;
  memory/latency tradeoffs and boundary semantics must be documented again.
