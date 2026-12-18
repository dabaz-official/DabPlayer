# Design Review — Risks and Clarifications

- **Status:** open for Phase 0
- **Date:** 2026-12-18
- **Reviewed documents:** [`README.md`](../README.md),
  [`interface.md`](interface.md), [`phase-0-spike.md`](phase-0-spike.md),
  [`adr/0001-foundation.md`](adr/0001-foundation.md), [`../AGENTS.md`](../AGENTS.md)

Items here are not rejections of the current design. Each one is either a
technical unknown that Phase 0 must answer with evidence, or an ambiguity in the
draft contract that should be settled before the public API is declared stable.

## 1. Phase 0 risk is concentrated in container parsing and exact trimming

Using system frameworks to decode MP3 and AAC is low-risk. The harder problems
are progressive HTTP playback of M4A files with a trailing `moov` atom,
sample-accurate encoder-delay/padding trimming (including MP3 without LAME
headers), and seek accuracy over Range requests. The ADR's `Revisit if...`
condition ("unacceptable amount of custom demuxing") is currently subjective.

**To settle:**

- Turn the revisit condition into measurable thresholds in
  [`adr/0001-foundation.md`](adr/0001-foundation.md) — for example, maximum
  bytes downloaded before first play for a trailing-`moov` M4A, and the minimum
  gapless boundary accuracy (frames / samples) that system APIs must reach.
- Report measured numbers against those thresholds in
  `docs/phase-0-findings.md`.

## 2. Lock-free PCM handoff on iOS 15 with Swift 6

The real-time rule forbids locks and allocation in render callbacks, while the
deployment target is iOS 15+ and the core should use system frameworks only.
Swift 6's `Synchronization` types (`Atomic`, `Mutex`) require newer OS versions
(iOS 18 / macOS 15), and `os_unfair_lock` is still a lock.

**To settle as an explicit Phase 0 sub-question:**

- Confirm the primitive used for the render-thread PCM ring buffer (for example,
  a minimal C target in the package using `<stdatomic.h>`).
- Document ownership and memory ordering of the producer/consumer sides in the
  Phase 0 findings so Phase 1 can reuse the pattern.

## 3. Audible-boundary events versus render-thread timing

The contract says `currentEntryChanged` and queue index updates fire at the
audible boundary, while events are delivered on the main actor. In a preloaded
gapless join, main-actor scheduling can fire the event early or late relative
to what the render thread plays.

**To settle:**

- Define how the boundary is timestamped against render `sampleTime` / host
  time and what timing error window is acceptable.
- State whether a small scheduling delay is allowed as long as events remain in
  order, or whether the host needs an explicit "scheduled boundary" signal.

## 4. `skipToPrevious` semantics are ambiguous

The facade exposes `skipToPrevious()`, but the queue section says previous-track
rules (including "played for N seconds" thresholds) are host responsibilities.
It is unclear whether the library restarts the current entry or moves to the
previous queue entry, and who decides.

**To settle:**

- Pick one owner and document the exact behavior in
  [`interface.md`](interface.md). If the host decides, the facade likely needs a
  separate `restartCurrent()` primitive or an explicit argument.

## 5. Interruption and route-change ownership is contradictory

[`interface.md`](interface.md) assigns iOS audio-session configuration,
interruptions, and route changes to the host. The roadmap in
[`README.md`](../README.md) lists "interruption and route-change handling" as a
Phase 3 library item.

**To settle:**

- Clarify whether Phase 3 gives the library handling or only optional hooks and
  helpers that the host calls. Update the roadmap or the host-responsibilities
  list so they agree.

## 6. `seek(to:)` when unavailable

The interface says `seek(to:)` "is a no-op/error state when unavailable". These
are two different observable behaviors.

**To settle:**

- Choose no-op or `.failed(.seekUnavailable)`, and state whether
  `isSeekable == false` suppresses the call before it reaches the facade.

## 7. Contract details to tighten before API freeze

- **`AudioEntry` equality and sensitive headers.** The struct holds a resolver
  closure, so it cannot be `Equatable` by value; decide whether identity is by
  `id` only. Also state that `AudioSource.remote` headers may contain
  authorization tokens and must not appear in logs or public descriptions.
- **`bufferedTime` and `duration` semantics.** Specify whether `bufferedTime`
  is an absolute position or a lead relative to `currentTime`, and what both
  mean for live streams with unknown duration.
- **Cancellation of stale work.** `cancelled` is a public error code, but the
  generation-token rule discards stale completions. State that cancellation
  caused by supersession is silent and `.failed(.cancelled)` is only emitted
  when the host explicitly cancels an active operation (if at all).
- **`loopMode == .one` and trimming.** State whether each repeat re-applies
  encoder-delay and padding trimming at the loop boundary.
- **Progress "final value on seek settle".** Define how long after a seek the
  final progress value is emitted and whether intermediate values may arrive
  during the seek.

## 8. Portability nit

[`phase-0-spike.md`](phase-0-spike.md) contains a machine-specific path
(`/Users/dabaz/Dev/Xcode/DabPlayer`). Repository artifacts should stay portable;
refer to the repository root instead.
