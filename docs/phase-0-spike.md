# Phase 0 — Streaming and Gapless Spike

**Audience:** the agent implementing Phase 0.
**Status:** ready to run.
**Read first:** [`../README.md`](../README.md), [`interface.md`](interface.md),
and [`adr/0001-foundation.md`](adr/0001-foundation.md).

## Purpose

Reduce the biggest technical unknowns before committing to the package
structure or final public API. Phase 0 is a research spike, not the production
library. Use throwaway or minimal spike code; prefer experiment results over
polish.

## Questions to answer

1. **Streaming path:** with only system frameworks, can we stream a local HTTP
   server's MP3 and AAC/M4A audio progressively, decode it, and play it through
   `AVAudioEngine` on macOS? Compile the same code for generic iOS Simulator.
2. **Container handling:** how do we parse streamed MP3 and AAC/M4A, including
   M4A files whose `moov` atom is at the end? What latency/buffering penalty
   does each strategy have? What is the minimum first-play buffer?
3. **Gapless at sample accuracy:** can we join two synthetic tracks with exact
   encoder-delay and padding trimming using system frameworks? Which
   metadata/formats can be trimmed reliably, and where does it fail?
4. **Graph choice:** does a pull-based `AVAudioSourceNode` with our own PCM
   ring buffer, or `AVAudioPlayerNode` with scheduled decoded buffers, give
   better control for sample-accurate joins and a future second deck/time-pitch?
   Capture evidence and a recommendation.
5. **Offline verification:** can we verify joins without audio hardware using
   `AVAudioEngine` manual rendering mode (and a local HTTP server or injected
   bytes)? Confirm exact rendered frame counts and boundary placement.
6. **Seek and long-stream behavior:** what does seek cost in latency and
   correctness for MP3 vs M4A/AAC over HTTP (Range support, decoder flush,
   position accuracy)? Document format limitations.

## Suggested setup

- Work in a branch or scratch target under `/Users/dabaz/Dev/Xcode/DabPlayer`;
  do not add production public API exports yet.
- Use a local HTTP server serving fixtures you generate yourself (synthetic
  tones/clicks or tiny fixtures created with system/available tools). Do not
  depend on external music URLs or copyrighted audio.
- Test fixtures should include:
  - a LAME-tagged MP3 with encoder delay/padding metadata
  - an AAC/M4A fixture (Apple encoder or ffmpeg)
  - an M4A fixture with `moov` at the end
  - a no-LAME-header MP3 if feasible
  - paired clips designed so a correct gapless join has a known expected frame
    count and boundary marker
- Run `xcodebuild` / `swift test` as applicable. This machine may lack an iOS
  simulator runtime; a generic iOS Simulator compile check is sufficient for
  Phase 0 unless a runtime is available.
- Follow platform boundaries: core work must not depend on SwiftUI or AppKit.

## Out of scope

- Full public API implementation or final naming bikeshedding
- Production-grade retry/backoff, full HTTP cache, AirPlay 2 renderer mode
- FLAC, Ogg Vorbis, ALAC parity, or DRM
- Crossfade, AutoMix, beat detection, or a second deck implementation
- Now Playing, audio-session policy, lyrics, UI, or NetEase networking

## Required evidence and acceptance criteria

1. A minimal package/spike builds for macOS and compiles for generic iOS
   Simulator.
2. A locally served MP3 and a locally served AAC/M4A stream start playing
   through `AVAudioEngine` with measured startup buffering and bounded memory.
3. For at least one MP3 pair and one AAC/M4A pair, offline manual rendering of
   the two-track queue proves a gapless join: no unintended silence, no dropped
   or duplicated frames at the boundary after trimming, with expected frame
   count or an explained codec exception.
4. Seek to a mid-file position works for MP3 and M4A/AAC with reported
   accuracy and latency; any format limitation is recorded.
5. The render callback path is audited: how PCM is passed to the render thread,
   how buffer ownership/threading is handled, and where locks/allocations are
   avoided (or noted as spike debt).
6. A short findings report lands in `docs/phase-0-findings.md` (or is returned
   to the coordinator with the same content) covering:
   - chosen parsing/decoding APIs and why
   - measured startup, buffer, latency, and seek numbers
   - M4A trailing-`moov` handling and its cost
   - exact trimming results and format caveats
   - recommended graph and buffer design for Phase 1
   - risks and any changes needed to the interface or ADR
7. List any fixture-generation or local-server scripts in the repo so the
   Phase 1 tests can reuse them.

## Interface feedback

`docs/interface.md` is a draft. If the spike contradicts it — for example,
`rate` cannot live cleanly on the deck, or an entry needs different resolve
semantics — report the conflict and propose the smallest correction instead of
silently diverging.
