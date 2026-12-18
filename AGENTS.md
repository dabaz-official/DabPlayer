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

Run from the repository root once `Package.swift` exists:

```sh
swift build
swift test
```

Phase 0 is docs-and-spike only; the package has not been scaffolded yet.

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

## Structure (planned)

```
Sources/DabPlayer/     public facade and internal playback layers
Tests/DabPlayerTests/  unit and manual-rendering integration tests
docs/adr/              architecture decision records
docs/                  interface draft and phase notes
```

## Project-specific rules

- Never copy source code from AudioStreaming or another audio library; use it as a behavioral reference only and record attribution in `README.md`.
- Keep `DabPlayer` service-agnostic: hosts translate their own song/queue models into `AudioEntry` values and maintain high-level queue policy.
- Do not add `DabMix`, crossfade, beat analysis, or AutoMix to this package; they belong in a separate package built on DabPlayer.
- Keep one active deck in milestones 1–3; preserve the `Deck` boundary for a future second deck.
- Breaking change means removing or renaming public API, or changing documented playback, timing, or queue semantics; it requires a major version bump.
- Default to system frameworks. Adding a third-party dependency requires an ADR and recorded reason.

## Surface assets

None. This is a library with no UI surfaces.

## Exceptions

- DabDesign responsive/visual gates and DabFonts typography rules do not apply until a sample or demo UI exists. Review date: 2027-06-30.
