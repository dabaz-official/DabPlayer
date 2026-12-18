# Phase 2 Notes — Preloaded Gapless Queue Transitions

- **Status:** Phase 2 core implemented in progress
- **Date:** 2026-12-18
- **Scope:** preloading the next entry into a second bounded ring, atomic
  current/next handoff in the render callback, gapless loop modes, and queue
  edits without interrupting the current entry

## Implemented behavior

- **Ring router:** `CDabPlayerRing` adds `DRRingRouter`, an atomic current/next
  ring pointer pair. The `AVAudioSourceNode` render callback reads the current
  ring; when current is source-ended and drained, it atomically promotes the
  next ring and continues filling the same callback. There is no silence,
  dropped frame, or duplicated frame at the boundary.
- **Preload producer:** `DabPlayer` starts a second background
  `PlaybackProducer` for the planned next entry once the current entry reaches
  startup readiness. The next entry is resolved/decoded into its own bounded
  ring, and its ring is staged as the renderer's `next` only after it reaches
  the startup threshold (or ends). Each managed entry tracks its own duration,
  seekability, token, producer task, and decoded-frame counts.
- **Queue planning:** `plannedNextIndex()` drives preload for normal queue
  advance, `loopMode == .one` (repeat the same entry), and `loopMode == .all`
  (wrap to queue index 0). Changing `loopMode` while playing refreshes the
  staged preload.
- **Queue edits:** `appendToQueue` and `replaceUpcoming` reconcile any already
  audible switch first, update the linear queue, cancel/replace the staged
  preload, and keep the current entry and engine running uninterrupted.
- **Audible boundary reconciliation:** the main actor detects audible switches
  from the router's atomic current handle, emits the old entry's final progress
  and the new entry's `currentEntryChanged`, updates `currentTime`, `duration`,
  `isSeekable`, `bufferedTime`, and queue index, then refreshes the next
  preload. In manual rendering, an already-drained current and ready next ring
  are promoted from the main actor when no render callback is auto-running.
- **Fallback behavior:** if a preloaded entry fails before becoming ready (or
  its producer terminates), the failure is kept off the current playback; at
  the current entry's end the normal loading path retries/advances. Terminal
  failure of the audible entry still follows `.failed` semantics.

## MP3 byte-range HTTP seek follow-up

`MP3SeekPlanner` adds a bounded-range fast path for LAME CBR (`Info` tag)
streams when the output sample rate matches the MP3 source rate:

- Reads only the head `Info`/LAME frame metadata, locates a frame chain near
  8 frames before the target using the rational average CBR frame length, and
  verifies consecutive MPEG Layer III headers.
- Opens a `WindowedByteSource` starting at that anchor frame, prepending a
  patched copy of the Info frame with the window's frame count and zeroed
  encoder delay/padding so AudioToolbox does not scan the window to determine
  its length or trim the window.
- Caps callback reads at 8 KiB so AudioToolbox's large read-ahead request does
  not fetch an entire compressed block window; the decoder discards frames to
  the exact target frame, using the original LAME delay.
- Falls back to the existing full-stream `ExtAudioFileSeek` for Xing/VBR
  streams, MP3s without LAME info, mismatched output sample rate, targets too
  close to the start, or if header verification fails.

Measured on `markers_15s_lame.mp3` (241,161 bytes, 661,500 frames) seeking to
7.25 s (frame 319,725) over local HTTP with 8 KiB blocks:

| Path | Bytes before first target PCM | Range GETs | Result |
|---|---:|---:|---|
| Phase 0 system callback seek | 114,688 | 14 | exact position, 1.85–1.91 s at 64 KiB/s |
| Phase 2 planner + windowed decode | 36,361 (24,576 planner + tail/head reads) | 5 | exact reference PCM for 8,192+ frames after target |

The planner and facade tests verify bit-exact decoded PCM against the offline
reference at the target frame, and assert the fast path is actually selected
for the remote seek.

## Verification

The Phase 2 gapless suite added these cases to the production tests (22 tests
at that step; the current suite also includes later MP3 seek and Phase 3 effect
tests). They pass on macOS; ThreadSanitizer ring test passes; generic iOS
Simulator build succeeds:

- `testGaplessJoinAcrossQueueEntriesIsSampleAccurate` renders five 4,096-frame
  chunks of entry A, then one 4,096-frame chunk crossing the 22,050-frame
  boundary. The crossing chunk is exactly the final 1,570 frames of A followed
  by the first 2,526 frames of B (both channels bit-exact), with no zero gap;
  after reconciliation `currentEntry` is B and final A progress was emitted.
- `testLoopModeOneAndAllRepeatGaplessly` verifies `.one` repeats A across the
  boundary sample-exactly, and `.all` wraps A → B → A across a two-entry queue.
- `testAppendAndReplaceUpcomingUpdatePreloadWithoutInterruptingCurrent` appends
  B, observes B staged, replaces upcoming with C, observes C staged while A
  keeps playing, then crosses A → C bit-exactly with only `a`, `c`, `nil` entry
  change events recorded.
- All prior single-entry, remote, pause/resume/seek, queue advance, scoring,
  cancel/retry, engine, decoder, and ring tests remain green.

## Remaining limits and follow-ups

- **Event timing on device:** entry-change events and final progress for the
  outgoing entry are emitted when the main actor reconciles the atomic switch
  (timer tick on device), not from a render-thread timestamp. Output audio is
  sample-exact at the boundary, but audible-boundary event timing tolerance
  still needs device validation and likely a Phase 3 refinement.
- **Preload failure edge:** failure of a staged preload before it is promoted
  falls back to the non-gapless loading path at the boundary; there is a small
  crossing race window if a queue edit/failure lands at the exact render switch
  instant (router next pointer is atomic, retired rings are retained for the
  session where replacement raced).
- **Startup threshold for preload:** the staged ring becomes eligible at the
  configured startup threshold; if the next stream stalls after the switch, the
  existing underrun/retry states handle it rather than waiting for the entire
  next entry.
- **MP3 fast-seek scope:** the byte-range planner requires LAME `Info` CBR,
  equal output/source sample rate, and a target at least a warmup window into
  the stream; other cases fall back to the scanning system seek. VBR Xing
  without a usable planner and 48 kHz output over 44.1 kHz MP3 remain slower.
- **Real device validation, MP3 seek for VBR/resampled streams,
  `assumeEncoderDelay`, ICY metadata, and FLAC/Ogg** remain follow-ups from
  Phase 1/Phase 0.
