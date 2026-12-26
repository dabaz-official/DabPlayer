# AGENTS.md — Project Contract

## Project

- **Name:** DabPlayer
- **Purpose:** A native Swift streaming and playback engine for iOS and macOS, independent of any music service or host UI.
- **Repo:** `https://github.com/dabaz-official/DabPlayer` (planned; local repository only for now)
- **Canonical URL:** `https://github.com/dabaz-official/DabPlayer`
- **Primary locale:** `en` (repository artifacts; no user-facing UI)
- **Owner:** DabAZ

## Required reading (in order)

1. **DabAgents** @ `v1.1.0` — `https://github.com/dabaz-official/DabAgents`; start at `rules/01-operating.md`, which routes to the other rules
2. **DabDesign** @ `v1.2.0` — `https://github.com/dabaz-official/DabDesign`; start at `GUIDELINE.md`
3. **DabFonts** @ `v1.0.1` — `https://github.com/dabaz-official/DabFonts`; start at `GUIDELINE.md`

This repository has no UI. DabDesign and DabFonts are pinned for consistency
and apply only if a demo app or other UI is added.

## Stack

- **Language:** Swift 6 language mode, Swift tools 6.0
- **Package:** Swift Package Manager; product `DabPlayer` (library)
- **Platforms:** iOS 15+, macOS 13+
- **Frameworks:** AVFoundation, AudioToolbox, CoreAudio, Foundation; system frameworks only in the core
- **Host UI:** owned by host apps; DabMusic uses SwiftUI
- **Persistence / service logic:** none in this repository

## Commands

Run from the repository root:

```sh
swift build
swift test
```

The production package is scaffolded at the repository root. The throwaway
Phase 0 spike remains under `Spike/` as its own package and is not part of the
`DabPlayer` product.

## Definition of Done

- [ ] Acceptance criteria met and verified with the project commands
- [ ] `swift build` and `swift test` pass (or spike-specific checks while in Phase 0)
- [ ] iOS compile verified when platform code changes
- [ ] Audio-path changes include sample-accuracy tests using AVAudioEngine manual rendering where applicable
- [ ] No locks, allocation, or Swift concurrency hops inside real-time render callbacks
- [ ] No live network dependency in automated tests; use injected byte sources or a local test server
- [ ] Public API has doc comments; behavior and limits documented
- [ ] Docs, ADR, and interface draft updated when behavior or contracts change
- [ ] No host-specific types (NetEase, Song, SwiftUI, History) leaked into the library
- [ ] No secrets, debug logs, or commented-out code

## Structure

```
Sources/DabPlayer/          public facade, public types, internal playback layers
Sources/CDabPlayerRing/     internal C lock-free stereo PCM ring
Tests/DabPlayerTests/       unit, local-HTTP, and manual-rendering integration tests
Tests/DabPlayerTests/Fixtures  small synthetic audio fixtures used by tests
docs/adr/                   architecture decision records
docs/                       interface draft and phase notes
Spike/                      throwaway Phase 0 spike package (not a product target)
```

## Project-specific rules

- Never copy source code from AudioStreaming or another audio library; use it as a behavioral reference only and record attribution in `README.md`.
- Keep `DabPlayer` service-agnostic: hosts translate their own song/queue models into `AudioEntry` values and maintain high-level queue policy.
- Do not add `DabMix`, crossfade, beat analysis, or AutoMix to this package; they belong in a separate package built on DabPlayer.
- The single-deck `DabPlayer` facade remains supported and unchanged. Multi-deck playback, pitch-preserving per-deck playback rate, and the optional decoded PCM reader for host analysis (including full-entry prefetched reuse and source preflight) are provided through the additive `DabMixer`/`DabDeck`/`DabPCMReader` mechanisms; track analysis, crossfade curves, beat-matching planning, transition policy, and AutoMix stay in `DabMix`.
- Breaking change means removing or renaming public API, or changing documented playback, timing, or queue semantics; it requires a major version bump.
- Default to system frameworks. Adding a third-party dependency requires an ADR and recorded reason.

## Surface assets

None. This is a library with no UI surfaces.

## Exceptions

- DabDesign responsive/visual gates and DabFonts typography rules do not apply until a sample or demo UI exists. Review date: 2027-06-30.
