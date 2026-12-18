# 0001 — Standalone native streaming core with host-owned product state

- **Status:** accepted
- **Date:** 2026-12-18

## Context

DabMusic currently plays audio through a single `AVPlayer` created per track.
There is no preloading, gapless playback, overlap, or reusable streaming core.
It needs a foundation that also supports iOS and macOS, expiring NetEase stream
URLs, and a future crossfade/AutoMix layer without baking music-service or app
state into a reusable library.

AudioStreaming (MIT) was reviewed as a reference. It demonstrates the value of
a self-contained `AVAudioEngine` streaming player with gapless support, but its
architecture and feature set are not a drop-in fit and it does not provide
crossfade or AutoMix.

## Decision

- Build **DabPlayer** as a standalone Swift package with an iOS 15+/macOS 13+
  deployment target and no UI or music-service dependency.
- Implement the streaming path with system frameworks (`AVAudioEngine`,
  `AudioToolbox`, CoreAudio, Foundation). No third-party media dependencies in
  the core at the start. Do not copy source from AudioStreaming; reference its
  behavior and document attribution.
- Separate internal layers: source/network, demux/decode, deck/PCM buffer,
  `AVAudioEngine` output, and a `@MainActor` public facade.
- Introduce a **Deck** abstraction from the start, while shipping one active
  deck through the core milestones. A second deck and transition policy belong
  to a future separate `DabMix` package.
- Keep the package service-agnostic: hosts resolve expiring URLs through an
  async resolver and own high-level queue policy, History, persistence, lyrics,
  Now Playing, and audio-session configuration. DabPlayer owns a primitive
  linear queue, preloading, and gapless auto-advance.
- Sequence support deliberately: MP3 and AAC/M4A first, then FLAC; Ogg Vorbis
  and AirPlay 2 renderer output are evaluated after the core is stable.
- Public state and callbacks are main-actor isolated; internal work is
  off-main; real-time render callbacks take no locks and perform no allocation
  or actor hops.
- Make sample-accurate behavior testable offline with AVAudioEngine manual
  rendering and injected byte sources/local test servers; automated tests must
  not depend on live network audio.

## Consequences

- Easier: reuse across DabMusic and other hosts; testable gapless and timing;
  future dual-deck mixing; clear ownership of product behavior.
- Harder: we own demux/decode edge cases, encoder-delay trimming, buffering,
  retry, and real-time buffer correctness instead of delegating to `AVPlayer`.
- Phase 0 must settle the PCM scheduling graph and streaming container strategy
  before the public API is considered stable.
- Revisit if system frameworks cannot meet gapless/seek/buffering requirements
  without an unacceptable amount of custom demuxing, or if AirPlay renderer
  parity requires a different output architecture.
