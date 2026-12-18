# Phase 0 Findings — Streaming and Gapless Spike

- **Status:** complete for Phase 0
- **Date:** 2026-12-18
- **Audience:** the agent or engineer implementing Phase 1
- **Inputs:** [`phase-0-spike.md`](phase-0-spike.md),
  [`interface.md`](interface.md), [`adr/0001-foundation.md`](adr/0001-foundation.md)
- **Raw measurements and scripts:** [`../Spike/RESULTS.md`](../Spike/RESULTS.md),
  [`../Spike/README.md`](../Spike/README.md)

## Summary

System AudioToolbox frameworks (`AudioFileOpenWithCallbacks` +
`ExtAudioFile`) are sufficient for the tested MP3 and AAC/M4A paths:
container parsing, LAME/M4A trim metadata, frame-exact decoding, gapless
joins, and seek accuracy all worked without custom demuxing. The primary graph
should be a pull-based `AVAudioSourceNode` reading the C SPSC PCM ring
(`CSpscRing`); `AVAudioPlayerNode` with scheduled decoded buffers is a
validated fallback. Trailing-`moov` M4A is handled with Range block reads and
a bounded cache.

The two significant caveats are:

1. **MP3 HTTP seek through system callbacks scans forward** through compressed
   bytes instead of jumping by byte range (114,688 bytes / 14 requests /
   1.85–1.91 s at 64 KiB/s for a 7.25 s seek in a 15 s file). Accuracy is
   frame-exact, but low-latency MP3 HTTP seek needs a byte-level strategy such
   as CBR bitrate estimation or LAME `Info` TOC seeking with frame resync and
   discard.
2. **Real-time device behavior was not exercised.** Phase 0 used offline manual
   rendering, generic iOS Simulator compilation, and a ThreadSanitizer ring
   test. Live-device pacing, underrun policy, audible-boundary event timing,
   and a device render-callback allocation audit remain Phase 1 tasks.

No production package or public API was created; all work lives in the
throwaway `Spike/` package.

## Acceptance evidence

| # | Brief criterion | Evidence | Result |
|---|---|---|---|
| 1 | Minimal package builds macOS and compiles generic iOS Simulator | `Spike/Package.swift`; `swift build`; `xcodebuild -scheme DabPlayerSpike -destination 'generic/platform=iOS Simulator' ...` | Passed: Swift build/test on macOS; iOS Simulator arm64 + x86_64 `BUILD SUCCEEDED` |
| 2 | Local MP3 and AAC/M4A streams start playing through `AVAudioEngine` with measured startup buffering and bounded memory | `StreamingPlaybackTests` / `StreamingPlaybackProbe`; local HTTP server | Passed; startup bytes/time and bounded ring/cache recorded below |
| 3 | Offline manual-rendering gapless join for at least one MP3 pair and one AAC/M4A pair | `GaplessJoinTests` through `AVAudioSourceNode` manual rendering | Passed: both joins exactly 44,100 frames, max diff `0.0`, no gap/drop/dup; untagged MP3 gap documented |
| 4 | Mid-file seek works for MP3 and M4A/AAC with reported accuracy and latency; limitations recorded | `SeekProbeTests` / `SeekProbe` over throttled local HTTP server | Passed: position error 0 frames, aligned max diff `0.0`; latency/format costs recorded below |
| 5 | Render callback path audited | `SourceNodeRenderer`, `CSpscRing`; `PCMRingBufferTests`; TSAN run | Audited; ring reads are lock-free/allocation-free; device audit remains Phase 1 |
| 6 | Findings report covering APIs, numbers, trailing `moov`, trimming, graph, risks, interface/ADR changes | This document; `Spike/RESULTS.md` | Complete |
| 7 | Fixture-generation and local-server scripts listed for reuse | `Spike/Scripts/generate_fixtures.py`, `Spike/Scripts/local_http_server.py`, `Spike/Fixtures/manifest.json` | Listed below |

Test commands used in `Spike/` (19 tests currently pass):

```sh
swift test
swift test --sanitize=thread --filter PCMRingBufferTests
xcodebuild -scheme DabPlayerSpike \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath .build/ios-derived build
```

Environment for the recorded measurements: macOS 27.2, Swift 6.4.2, Xcode
27.2, Python 3.15.2, LAME 4.0/4.1, ffmpeg 9.1 (some long fixtures were
regenerated with system `afconvert` where noted in fixture history).

## Chosen parsing, decoding, and HTTP APIs

- **Container parsing and decoding:** `AudioFileOpenWithCallbacks` with
  `ExtAudioFileWrapAudioFileID` and a Float32 PCM client format. AudioToolbox
  parses MP3 frames/LAME headers and M4A `moov`/sample tables/edit lists, and
  decodes to PCM. This avoided writing a custom MP3 or MP4 demuxer for the
  Phase 0 scope. A custom `AudioFileStream` path was rejected during probing: it
  does not parse the M4A container, while callback `AudioFile` does.
- **Read-only callback caveat:** `AudioFileOpenWithCallbacks` requires `NULL`
  write and set-size callbacks for read-only sources; callbacks returning `-1`
  fail with `kAudioFilePermissionsError` (`'prm?'`).
- **HTTP byte source:** synchronous GET/HEAD/single-Range helper for the spike;
  `BlockCachedHTTPSource` fetches 8 KiB blocks lazily with optional LRU bounds
  (`maxCachedBlocks`). It issues a `HEAD` for size first. It is a spike source,
  not a production prefetch/scheduling policy.
- **Trimming:** `ExtAudioFileRead` automatically honored LAME `Info` delay/
  padding metadata on tagged MP3 and M4A edit-list/trim metadata; no custom PCM
  trim pass was needed for metadata-bearing files.
- **Seek:** `ExtAudioFileSeek` was used as the spike baseline. It is frame-exact
  but, on callback HTTP MP3, scans forward through compressed bytes; see the
  seek section.

## Measured numbers

Detailed logs are in [`../Spike/RESULTS.md`](../Spike/RESULTS.md).

### Trailing-`moov` M4A startup

Fixture `long_15s_end_moov.m4a`: 242,525 bytes, `mdat` at byte 40, `moov` at
byte 239,223 (3,302-byte `moov`), 661,500 decoded frames. Throttled server:
128,000 B/s.

| Strategy | Bytes before first PCM | Requests before first PCM | Time to first PCM | Total frames |
|---|---:|---:|---:|---:|
| Whole file download, then parse/decode | 242,525 | 1 GET | 1.855 s | 661,500 |
| Block-cached Range, 8 KiB blocks | 13,149 | 2 GET + 1 HEAD | 0.125 s | 661,500 |

Fetched ranges: `[0...8191]` (8,192 B) and `[237568...242524]` (4,957 B,
covering the trailing `moov`). After first PCM, decoding the rest fetches the
remaining blocks; total payload equals the file size.

Unthrottled block-size tradeoff on the same fixture:

| Block size | Bytes before first PCM | Requests before first PCM | Total Range GETs for full file |
|---:|---:|---:|---:|
| 4,096 | 13,149 | 4 | 60 |
| 8,192 | 13,149 | 2 | 30 |
| 16,384 | 29,533 | 2 | 15 |
| 32,768 | 45,917 | 2 | 8 |

Faststart control with 8 KiB blocks starts with 8,192 bytes (one block) and
also decodes 661,500 frames. A file smaller than one block (for example
`markers_3s_end_moov.m4a`, 5,956 bytes) degenerates to fetching the whole file
with an 8 KiB block; Phase 1 should use an explicit tail probe or separate
startup/tail block sizes.

### Streaming playback through `AVAudioEngine`

`StreamingPlaybackProbe`: background decoder writes into `CSpscRing`,
`AVAudioSourceNode` renders in manual-rendering mode; local server 64,000 B/s
for the first two rows; bounded LRU cache.

| Fixture | File bytes | Startup threshold / observed | Time to startup | Bytes / requests at startup | Ring / cache bounds | Decoded = rendered | Max diff vs offline decode |
|---|---:|---:|---:|---:|---|---:|---:|
| `pair_a_lame.mp3` | 9,194 | 4,096 / 8,192 frames | 0.134–0.136 s | 9,194 B; 2 GET + 1 HEAD | 32 KiB ring / 128 KiB cache | 22,050 | 0.0 |
| `markers_3s_end_moov.m4a` | 5,956 | 4,096 / 8,192 frames | 0.063 s | 5,956 B; 1 GET + 1 HEAD | 32 KiB ring / 128 KiB cache | 132,300 | 0.0 |
| `long_15s_end_moov.m4a` (unthrottled) | 242,525 | 4,096 / 4,096 frames | 0.020–0.032 s | 13,149 B; 2 GET + 1 HEAD | 16 KiB ring / 32 KiB cache (4 blocks) | 661,500 | 0.0 |

Rendering was progressive offline manual rendering (consumer waits for ring
data rather than sleeping in real time), so frame counts and sample equality
are deterministic; startup times are wall-clock from producer start. The
15 s bounded-cache run proves full decode/playback with a 4-block LRU cache and
a 16 KiB ring without PCM mismatch.

### Trimming and gapless

| Fixture | Decoded frames | Source frames | Notes |
|---|---:|---:|---|
| `pair_a_lame.mp3` / `pair_b_lame.mp3` | 22,050 | 22,050 | LAME `Info` delay 576 / padding 1,566 honored |
| `markers_3s_lame.mp3` | 132,300 | 132,300 | LAME `Info` delay 576 / padding 756 honored |
| `pair_a_no_lame_header.mp3` / `pair_b_no_lame_header.mp3` | 24,192 | 22,050 | 21 MP3 frames × 1,152; no trim metadata, +2,142 frames |
| `pair_a.m4a` / `pair_b.m4a` | 22,050 | 22,050 | AAC/M4A trim honored |
| `markers_3s_end_moov.m4a` | 132,300 | 132,300 | trailing-`moov` container, same trim result |
| `markers_15s_lame.mp3` / `markers_15s_end_moov.m4a` | 661,500 | 661,500 | seek fixtures, exact decoded frame counts |

Offline two-track joins through `AVAudioSourceNode` manual rendering:

| Pair | Total rendered | Max diff vs decoded concat | 440 Hz / 880 Hz energy before boundary | 440 Hz / 880 Hz energy after boundary |
|---|---:|---:|---|---|
| LAME MP3 (`pair_a_lame.mp3` → `pair_b_lame.mp3`) | 44,100 | 0.0 | 242.7 / 5.0 | 6.8 / 243.9 |
| AAC/M4A (`pair_a.m4a` → `pair_b.m4a`) | 44,100 | 0.0 | 255.3 / 5.2 | 7.2 / 256.5 |

Every 256-frame window within +/- 2,048 frames of the boundary stays at tone
level, the 440 Hz → 880 Hz marker switches at frame 22,050, and there are no
dropped or duplicated frames.

Untagged MP3 caveat: naively joining two 24,192-frame decodes renders 48,384
frames with a measured 2,142-frame (~48.6 ms) gap (`gapRMS = 0.000302` vs
`toneRMS = 0.3359`, about -61 dB). Applying the explicit opt-in assumption
(576 leading + 1,566 trailing frames per clip, matching the fixture encoder's
LAME defaults) yields 44,100 frames and restores the marker at frame 22,050.
This assumption is only safe when the host opts in and encoder defaults are
known to match.

### HTTP seek latency and accuracy

Fixtures: `markers_15s_lame.mp3` (241,161 B) and `markers_15s_end_moov.m4a`
(30,519 B; `mdat` at byte 4,646, trailing `moov` at byte 26,981). Server
`--rate 64000` B/s; 8 KiB blocks with LRU cap 16. The probe decodes 4,096
frames from the start, seeks to frame 319,725 (7.25 s, silence before the 7.5 s
burst), then collects 16,384 frames in 4,096-frame reads.

| Fixture | Open | Decode 4,096 frames before seek | Seek call | First 4,096-frame chunk after seek | Total seek read (16,384 frames) | Position error | Aligned max diff |
|---|---|---|---|---|---|---|---|
| `markers_15s_lame.mp3` | 0.203 s; 11,785 B; 2 GET | 77,321 B cumulative; 10 GET; parser read-ahead to block 9 | < 0.001 s | 114,688 B; 14 GET; **1.85–1.91 s** | 114,688 B; 14 GET; 1.85–1.91 s | 0 frames | 0.0 |
| `markers_15s_end_moov.m4a` | 0.207 s; 14,135 B; 2 GET (head block + 5,943 B tail covering `moov`) | 14,135 B cumulative; no extra fetch (first chunk in head block) | < 0.001 s | 8,192 B; 1 GET; **0.134–0.156 s** | 8,192 B; 1 GET; 0.135–0.147 s | 0 frames | 0.0 |

- Both formats are frame-exact: the marker onset offset matches the offline
  decode (`11,026` frames after the target), position error is 0, and post-seek
  PCM matches the reference decode bit-for-bit.
- **MP3 over callback `AudioFile` seeks by scanning.** The seek call is ~0 ms;
  the post-seek read fetched contiguous blocks from byte 73,728 to 188,416 (14
  Range requests) as the parser advanced. The initial 4,096-frame read also
  pre-fetched 77,321 bytes cumulatively: AudioFile's MP3 parser reads ahead in
  large chunks (~64 KiB). Latency scales with target position and request
  count. Phase 1 should either implement byte-level MP3 HTTP seek (CBR bitrate
  estimate or LAME `Info` TOC, frame sync + decode/discard with bit-reservoir
  handling) or document the linear-scan cost.
- **M4A/AAC uses the `moov` sample table for direct Range access.** After the
  trailing-`moov` open cost, seeking fetched exactly one 8 KiB block at the
  target. Requires Range support; VBR MP3 without a TOC, trailing-`moov`
  without seekable Range, multiple/backward seeks, and long-seek flush
  artifacts were not tested.

## Recommended graph and Phase 1 buffer design

**Primary graph: `AVAudioSourceNode` pull + own SPSC PCM ring (`CSpscRing`).**

- Both graph candidates joined predecoded MP3 pairs bit-exactly (44,100 frames,
  `maxAbsDiff = 0.0`); `AVAudioPlayerNode` also joined 1,024-frame scheduled
  chunks exactly. The pull graph gives explicit frame-level control of gapless
  boundaries, underrun policy, seek/flush, and pause/resume, and already has a
  bounded, lock-free, TSAN-tested ring. A future second deck maps cleanly to a
  second source node/ring mixed into the engine.
- `AVAudioPlayerNode` scheduled buffers remains a viable fallback, but dynamic
  streaming starvation/seek behavior is less explicit than reading our own
  ring.
- Integration trap: routing mono through `mainMixerNode` up-mixes to stereo and
  returns `0.70710678` gain after down-mix to the mono manual rendering format.
  Connecting directly to `outputNode` gave bit-exact mono output. Production
  stereo graphs must calibrate mixer layout/gain rather than comparing
  post-mixer output naively against pre-mix PCM.
- Phase 1 starting point from measurements: 8 KiB Range blocks with bounded LRU
  cache (for example 4–16 blocks), 44.1 kHz Float32 mono ring of 4,096–16,384
  frames (16–64 KiB; scale by channels), startup threshold around 4,096 frames
  (~92.9 ms audio at 44.1 kHz) to be tuned on device, and an explicit small-file
  tail-probe policy to avoid fetching a whole small file as one block.

### Render callback audit

- Producer boundary: decoding and HTTP byte-source work run off-main on a
  background thread that calls `DRPCMRingBufferWrite`.
- Consumer boundary: `AVAudioSourceNode`'s render block calls
  `DRPCMRingBufferRead` into its output buffer and zero-fills any shortfall for
  underrun silence. The ring write/read paths use only C atomics and `memcpy`;
  no locks, allocations, or actor hops run in the render callback.
- Ownership: `writeIndex` is producer-owned, `readIndex` is consumer-owned;
  both are free-running `uint64_t` frame counters over a power-of-two
  interleaved Float32 buffer. Producer does relaxed load `writeIndex`, acquire
  load `readIndex`, copies, release store `writeIndex`; consumer is symmetric.
  Create/destroy happen on the owner thread, never in the callback.
- Verification: wrap-around tests, a 300,000-frame concurrent producer/consumer
  test, and `swift test --sanitize=thread --filter PCMRingBufferTests` pass.
  Underrun renders silence and resumes sample-exact with no lost frames.
- Remaining spike debt for Phase 1: run a real-device allocation/retain audit
  (Swift closure capture and class method call in the render block must not
  allocate or retain per callback), validate real-time pacing/underrun on
  device, and complete stereo format/gain calibration.

## Risks and interface/ADR changes

### Applied in this repository

- [`adr/0001-foundation.md`](adr/0001-foundation.md): added the Phase 0 outcome
  (source-node pull primary graph, Range block handling for trailing `moov`,
  refined revisit trigger including MP3 HTTP seek and untested-format risk).
- [`interface.md`](interface.md): recorded resolved Phase 0 outcomes and the
  remaining Phase 1 questions; the public API draft was not otherwise changed.
- [`design-review-risks.md`](design-review-risks.md): triaged all eight Phase 0
  risk items; closed or narrowed the evidence-backed ones and left contract
  questions open with proposals.
- [`README.md`](../README.md): updated pre-implementation status, added this
  findings link, and aligned the Phase 3 interruption wording with host-owned
  audio-session policy.
- [`phase-0-spike.md`](phase-0-spike.md): replaced the machine-specific path
  with a repository-root reference.

### Proposed contract clarifications for Phase 1 API freeze

These remain open decisions recorded in `design-review-risks.md`; the smallest
proposed resolutions are:

1. **Audible-boundary events:** timestamp `currentEntryChanged` and queue-index
   updates from render `sampleTime`/host time, define the acceptable scheduling
   tolerance window, and test in manual rendering with a preloaded join before
   freezing event semantics.
2. **`skipToPrevious`:** host owns the played-for-N-seconds threshold and
   chooses between `seek(to: 0)` and `skipToPrevious()`; define
   `skipToPrevious()` as moving to the previous queue entry, or restarting the
   current entry when at the queue start.
3. **`seek(to:)` when `isSeekable == false`:** make it a no-op that leaves state
   and events unchanged (hosts gate on `isSeekable`); do not emit
   `.failed(.seekUnavailable)` for a gated-off call. Document the measured
   format costs (MP3 callback seek scans forward; M4A uses Range).
4. **`AudioEntry` identity and headers:** treat queue identity as `id`-only
   (resolver closures prevent value equality); state that remote source headers
   may contain authorization tokens and must never be logged or included in
   public descriptions.
5. **`bufferedTime` and `duration`:** define `bufferedTime` as the absolute
   buffered-audio position on the `currentTime` timeline, or `nil` when not
   applicable (for example live/unknown-duration streams).
6. **Cancellation:** supersession by skip/stop/queue replacement/newer seek is
   silent; emit `.failed(.cancelled)` only if an explicit host cancellation API
   is added.
7. **`loopMode == .one`:** re-apply trim delay/padding at each repeat boundary.
8. **Final progress on seek settle:** emit one final progress value when the
   seek-settled state transition occurs; do not emit intermediate progress
   values during the seek.

## Fixture and tool reuse for Phase 1

- [`../Spike/Scripts/generate_fixtures.py`](../Spike/Scripts/generate_fixtures.py)
  — synthesizes all source audio, generates WAV/MP3/M4A fixtures using LAME,
  ffmpeg, and/or system `afconvert` as available, asserts expected metadata
  properties, and writes `Fixtures/manifest.json`.
- [`../Spike/Scripts/local_http_server.py`](../Spike/Scripts/local_http_server.py)
  — local GET/HEAD/single-Range server with `--root`, `--bind`, `--port`
  (`0` picks a free port), `--rate` throttling, `--quiet`, path traversal
  protection, and 206/416 handling.
- [`../Spike/Fixtures/manifest.json`](../Spike/Fixtures/manifest.json) — frame
  counts, parsed LAME delay/padding, and MP4 atom offsets for committed
  fixtures (including `markers_15s_lame.mp3` / `markers_15s_end_moov.m4a`).
- [`../Spike/Tests/DabPlayerSpikeTests/LocalFixtureServer.swift`](../Spike/Tests/DabPlayerSpikeTests/LocalFixtureServer.swift)
  — starts the local server on an ephemeral port for tests.
- [`../Spike/README.md`](../Spike/README.md) — commands, fixture table, and
  reuse notes.

## Conclusion

Phase 0 answered the six spike questions with reproducible fixtures, scripts,
and tests. The project is ready to move to Phase 1 with the source-node pull
graph, the C SPSC ring, block-cached Range streaming, and system AudioToolbox
parsing/decoding as the starting architecture. Keep the MP3 HTTP seek cost,
real-time device validation, and the open contract clarifications above on the
Phase 1 work list before declaring the public API stable.
