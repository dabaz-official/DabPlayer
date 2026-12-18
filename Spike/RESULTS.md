# Phase 0 Spike Results

Final Phase 0 state (2026-12-18). The consolidated report is
[`../docs/phase-0-findings.md`](../docs/phase-0-findings.md).

Environment: macOS 27.2, Swift 6.4.2, Xcode 27.2, Python 3.15.2,
ffmpeg 9.1, LAME 4.0. `swift test` needs
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` on this machine
because `xcode-select` points at CommandLineTools.

## Lock-free PCM ring buffer (risk item 2)

- `CSpscRing` C target with `<stdatomic.h>` builds for macOS and compiles for
  generic iOS Simulator (`xcodebuild ... BUILD SUCCEEDED`, arm64 + x86_64).
- Producer/consumer wrap-around and 300,000-frame concurrent transfer tests pass.
- `swift test --sanitize=thread --filter PCMRingBufferTests` passes.
- Follow-up for Phase 1: confirm the same C target compiles under the project's
  minimum deployment target and add a render-callback audit once the graph is
  chosen.

## Trailing-`moov` M4A startup (risk item 1, part 1)

Fixture: `long_15s_end_moov.m4a`, 242,525 bytes, `mdat` at byte 40 and `moov` at
byte 239,223 (3,302-byte `moov`). `long_15s_faststart.m4a` is the same audio with
`moov` at byte 32. Both decode to exactly 661,500 Float32 PCM frames (15 s at
44.1 kHz) through `AudioFileOpenWithCallbacks` + `ExtAudioFile`.

Throttled local server: `--rate 128000` bytes/s (roughly 1 Mbit/s):

| Strategy | Bytes before first PCM | Requests before first PCM | Time to first PCM | Total frames |
|---|---:|---:|---:|---:|
| Whole file (download all, then parse/decode) | 242,525 | 1 GET | 1.855 s | 661,500 |
| Block-cached Range, 8 KiB blocks | 13,149 | 2 GET + 1 HEAD | 0.125 s | 661,500 |

Range fetches before first PCM (8 KiB blocks): `[0...8191]` (8,192 bytes) and
`[237568...242524]` (4,957 bytes; covers the trailing `moov`). After first PCM,
decoding the rest of the file fetches the remaining blocks; total traffic equals
the file size (30 GET requests for the whole file).

Unthrottled block-size tradeoff on the trailing-`moov` fixture:

| Block size | Bytes before first PCM | Requests before first PCM | Total Range GETs for full file |
|---:|---:|---:|---:|
| 4,096 | 13,149 | 4 | 60 |
| 8,192 | 13,149 | 2 | 30 |
| 16,384 | 29,533 | 2 | 15 |
| 32,768 | 45,917 | 2 | 8 |

Notes:

- 4 KiB blocks needed 4 initial requests because `AudioFile`'s first callback
  request is 8,192 bytes at offset 0, crossing two blocks.
- Faststart control with 8 KiB blocks starts with 8,192 bytes (one block, no
  HEAD payload) and also decodes 661,500 frames.
- `AudioFileOpenWithCallbacks` only works read-only when the write/set-size
  callbacks are `NULL`; callbacks returning `-1` cause
  `kAudioFilePermissionsError` (`'prm?'`).
- The parser issues many tiny reads; the block cache coalesces them into Range
  requests. `BlockCachedHTTPSource` optionally bounds the cache with LRU
  eviction (`maxCachedBlocks`); the measurements above used the unbounded
  default, while streaming playback below uses the bounded mode.
- A file smaller than one block (e.g. `markers_3s_end_moov.m4a`, 5,956 bytes)
  degenerates to fetching the whole file with an 8 KiB block; a production
  strategy needs an explicit tail-probe or separable startup/tail block size.

## Encoder-delay/padding trimming (question 3)

`ExtAudioFileRead` trimmed metadata-bearing fixtures automatically through
`AudioFileOpenWithCallbacks`; no custom PCM trimming was needed for these files:

| Fixture | Decoded frames | Source frames | Notes |
|---|---:|---:|---|
| `pair_a_lame.mp3` / `pair_b_lame.mp3` | 22,050 | 22,050 | LAME `Info` delay 576 / padding 1,566 honored |
| `markers_3s_lame.mp3` | 132,300 | 132,300 | LAME `Info` delay 576 / padding 756 honored |
| `pair_a_no_lame_header.mp3` / `pair_b_no_lame_header.mp3` | 24,192 | 22,050 | 21 MP3 frames × 1,152 = 24,192; no trim metadata, +2,142 frames |
| `pair_a.m4a` / `pair_b.m4a` | 22,050 | 22,050 | AAC/M4A edit list/trim honored |
| `markers_3s_end_moov.m4a` | 132,300 | 132,300 | trailing-`moov` container, same trim result |

Caveat: untagged MP3 has no reliable trim metadata and decodes all 24,192
frames; that matches the interface draft's opt-in assumption policy.

## Gapless offline joins (question 3 / acceptance 3)

Two-track queues rendered offline through `AVAudioSourceNode` manual rendering
(`GaplessJoinTests`). Both pairs decode each clip to exactly 22,050 frames
(trim metadata honored), so the expected join is 44,100 frames:

| Pair | Total rendered | Max diff vs decoded concat | 440 Hz / 880 Hz energy before boundary | 440 Hz / 880 Hz energy after boundary |
|---|---:|---:|---|---|
| LAME MP3 (`pair_a_lame.mp3` → `pair_b_lame.mp3`) | 44,100 | 0.0 | 242.7 / 5.0 | 6.8 / 243.9 |
| AAC/M4A (`pair_a.m4a` → `pair_b.m4a`) | 44,100 | 0.0 | 255.3 / 5.2 | 7.2 / 256.5 |

- No silence, dropped frames, or duplicated frames at frame 22,049 → 22,050;
  every 256-frame window within +/- 2,048 frames stays at tone level, and the
  440 Hz → 880 Hz marker switches exactly at the boundary.
- No-LAME-header MP3s decode to 24,192 frames each. Naively joining them
  renders 48,384 frames with a measured 2,142-frame (~48.6 ms) gap
  (`gapRMS = 0.000302` vs `toneRMS = 0.3359`, about -61 dB). Applying the
  explicit opt-in assumption (576 leading + 1,566 trailing frames per clip,
  matching the fixture encoder's LAME defaults) yields 44,100 frames and
  restores the frequency marker at 22,050. This assumption is only safe when
  the host opts in and the encoder defaults are known to match.

## Graph comparison (question 4)

Compared `AVAudioSourceNode` pulling from `CSpscRing` (graph A) against
`AVAudioPlayerNode` scheduling decoded `AVAudioPCMBuffer`s (graph B), in
`AVAudioEngine` offline manual rendering mode, mono 44.1 kHz Float32.

- Gapless join A (`pair_a_lame.mp3` 440 Hz) → B (`pair_b_lame.mp3` 880 Hz):
  both graphs rendered exactly 44,100 frames with `maxAbsDiff = 0.0` against the
  concatenated decoded PCM, including at the boundary (frame 22,049 → 22,050).
- Graph B also joined 1,024-frame scheduled chunks bit-exactly.
- Graph A underrun check: empty ring renders silence; writing later resumes
  sample-exact with no lost frames.
- Integration trap found: routing mono through `mainMixerNode` up-mixes to
  stereo and returns `0.70710678` gain after down-mix to the mono manual
  rendering format. Connecting the node directly to `outputNode` for the mono
  test gives bit-exact output; production stereo graphs must account for mixer
  channel layout/gain and not compare against pre-mix PCM naively.

**Recommendation:** choose **graph A (`AVAudioSourceNode` pull + own SPSC PCM
ring)** as the primary graph for Phase 1.

- It gives explicit frame-level control of gapless boundaries, underrun policy,
  seek/flush, and pause/resume; the ring is bounded and lock-free and already
  passes TSAN.
- A future second deck maps cleanly to a second source node/ring mixed into the
  engine, with deck-local state and testable sample-accurate boundaries.
- `AVAudioPlayerNode` also joins predecoded buffers exactly and is a viable
  fallback, but its scheduling is buffer-granular, and dynamic streaming
  starvation/seek behavior is less explicit than reading our own ring.
- Remaining work if graph A is adopted: perform a device render-callback audit
  (no allocations/retains), decide real-time underrun behavior, and measure
  mixer/stereo format gain.

## Streaming playback through `AVAudioEngine` (question 1)

`StreamingPlaybackProbe` starts a background decode producer from a local HTTP
server (64,000 B/s throttle in the first two rows), writes decoded PCM into
`CSpscRing`, and renders through graph A (`AVAudioSourceNode`) in manual
rendering mode. `BlockCachedHTTPSource` runs with a bounded LRU cache.

| Fixture | File bytes | Startup threshold / observed | Time to startup | Bytes / requests at startup | Ring / cache bounds | Decoded = rendered | Max diff vs offline decode |
|---|---:|---:|---:|---:|---|---:|---:|
| `pair_a_lame.mp3` | 9,194 | 4,096 / 8,192 frames | 0.136 s | 9,194 B; 2 GET + 1 HEAD | 32 KiB ring / 128 KiB cache | 22,050 | 0.0 |
| `markers_3s_end_moov.m4a` | 5,956 | 4,096 / 8,192 frames | 0.063 s | 5,956 B; 1 GET + 1 HEAD | 32 KiB ring / 128 KiB cache | 132,300 | 0.0 |
| `long_15s_end_moov.m4a` (unthrottled) | 242,525 | 4,096 / 4,096 frames | 0.032 s | 13,149 B; 2 GET + 1 HEAD | 16 KiB ring / 32 KiB cache (4 blocks) | 661,500 | 0.0 |

Notes:

- Rendering is progressive offline manual rendering (consumer waits for ring
  data instead of real-time sleeping), so frame counts and byte-exactness are
  deterministic; startup time is wall-clock from producer start.
- The bounded-cache 15 s run proves full decode/playback with a 4-block LRU
  cache and a 16 KiB ring without PCM mismatch.
- Real-time device pacing, startup-threshold tuning vs. latency, and seek are
  not covered by this test.

## HTTP seek latency and accuracy (question 6 / acceptance 4)

Fixtures: `markers_15s_lame.mp3` (241,161 bytes) and
`markers_15s_end_moov.m4a` (30,519 bytes; `mdat` at byte 4,646, trailing `moov`
at byte 26,981). Both decode to 661,500 frames and have 20 ms 1 kHz bursts
every 0.5 s. Server `--rate 64000` bytes/s; block source 8 KiB blocks, LRU cap
16 blocks. The probe decodes 4,096 frames from the start, seeks to frame
319,725 (7.25 s, in silence before the 7.5 s burst), then collects 16,384
frames in 4,096-frame reads.

| Fixture | Open | Decode 4,096 frames before seek | Seek call | First 4,096-frame chunk after seek | Total seek read (16,384 frames) | Position error | Aligned max diff |
|---|---|---|---|---|---|---|---|
| `markers_15s_lame.mp3` | 0.203 s; 11,785 B; 2 GET | 77,321 B cumulative; 10 GET; parser read-ahead to block 9 | < 0.001 s | 114,688 B; 14 GET; **1.85–1.91 s** | 114,688 B; 14 GET; 1.85–1.91 s | 0 frames | 0.0 |
| `markers_15s_end_moov.m4a` | 0.207 s; 14,135 B; 2 GET (head block + 5,943 B tail covering `moov`) | 14,135 B cumulative; no extra fetch (first chunk in head block) | < 0.001 s | 8,192 B; 1 GET; **0.134–0.156 s** | 8,192 B; 1 GET; 0.135–0.147 s | 0 frames | 0.0 |

- **Accuracy is exact for both formats**: the detected marker onset offset
  matches the offline decode (`11,026` frames after the 7.25 s target), position
  error is 0 frames, and the post-seek PCM matches the reference decode
  bit-for-bit (`alignedMaxDiff = 0.0`).
- **MP3 over callback AudioFile seeks by scanning, not by a byte-range jump.**
  The seek call itself takes ~0 ms; the post-seek read fetched contiguous
  blocks from byte 73,728 to 188,416 (14 Range requests) as the parser advanced
  through the stream. The initial 4,096-frame read also pre-fetched 77,321
  bytes cumulatively: AudioFile's MP3 parser reads ahead in large chunks
  (~64 KiB). Latency therefore scales with target position and request count;
  at 64 KiB/s this mid-file seek took ~1.9 s. A production MP3 HTTP seek needs a
  byte-level strategy (CBR bitrate byte estimate or LAME `Info` TOC, then frame
  sync/decode-and-discard with bit-reservoir handling), or must document the
  linear-scan cost.
- **M4A/AAC uses the `moov` sample table for direct Range access.** After the
  trailing-`moov` open cost (tail fetch), seeking to 7.25 s fetched exactly one
  8 KiB block at the target (8,192 bytes, one request, ~0.14 s). Format
  limitation: Range support is required, and VBR MP3 without a TOC / trailing
  moov without seekable Range will behave differently.
- Not yet covered: VBR MP3, no-LAME-header MP3 seek, multiple/backward seek
  points, decoder flush artifacts on long seeks, and iOS device validation.

## Deferred to Phase 1

- Real-time playback pacing and underrun/seek policy on a live audio device.
- Audible-boundary event timing against the render clock.
- VBR/no-LAME-header MP3 seek and custom byte-level MP3 HTTP seek validation.
- Device render-callback allocation/retain audit.
