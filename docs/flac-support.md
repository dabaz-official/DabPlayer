# FLAC Support

- **Status:** implemented with bounded byte-range seek planning for fixed-block
  native FLAC
- **Date:** 2026-12-19
- **Scope:** native `.flac` decoding through the existing AudioToolbox
  callback decoder path, bounded Range seek for matching/resampled output,
  local/remote playback, STREAMINFO trimming, 16/24-bit and 44.1/96 kHz fixture
  coverage, and sample-accurate queue joins

## Contract

- Native FLAC (`.flac`) files are decoded with AudioToolbox
  `AudioFileOpenWithCallbacks` + `ExtAudioFileWrapAudioFileID`; no custom FLAC
  demuxer, encoder, or third-party codec dependency is added.
- `PCMDecoder` keeps generic content detection first and adds
  `kAudioFileFLACType` as a fallback file-type hint when the generic hint and
  the existing MP4/MP3 hints do not open the stream.
- FLAC trimming follows the container's STREAMINFO valid-frame count through
  AudioToolbox: the decoder emits exactly the valid sample frames and drops the
  final block's trailing remainder.
- Mono FLAC is upmixed to stereo by the existing fixed stereo non-interleaved
  Float32 output path. Resampling to the configured output rate follows the
  existing pipeline, and reported duration scales the native file frame count
  onto the output timeline.
- Remote FLAC uses the existing fixed-length HTTP range source, bounded block
  cache, resolver/retry, and `HTTPRemoteByteSourceFactory` selection.
- **Seek planning:** `FLACSeekPlanner` handles fixed-blocksize streams at
  matching and resampled integer output rates. It reads only metadata headers
  (STREAMINFO, optional SEEKTABLE; other metadata blocks such as comments or
  pictures are skipped without fetching their bodies), then locates a frame
  boundary with bounded frame-header probe windows using SEEKTABLE/global
  interpolation and header validation (sync, CRC-8, fixed frame numbering,
  sample rate, channels, bit depth, and block size). The probe window is at most
  `maxFrameSize + 32` bytes per attempt and at most 10 attempts are made.
- The plan opens a `WindowedByteSource` at the chosen frame boundary with a
  synthetic single-STREAMINFO header declaring the remaining source sample
  count, then discards leading decoded output frames to land on the exact target
  output frame. This preserves STREAMINFO end trimming and
  avoids the system FLAC callback seek's forward scan from the start of the
  file on non-trivial streams.
- **Resampled alignment:** a windowed decoder resamples from its first sample,
  so the anchor must lie on the full-stream output grid
  (`anchorSample * outputRate % sourceRate == 0`). At a resampled output rate,
  at least 512 decoded output frames must precede the target for resampler
  history to match a full decode, unless the anchor is stream sample 0 (which
  is the same resampler start as full playback). The planner steps back to the
  previous phase-aligned frame period when needed; at matching rates lossless
  frame decoding is exact with zero discard.
- Variable-blocksize streams, missing/overlarge STREAMINFO maximum frame size
  (above 262,144 bytes), corrupt or ambiguous probe results, non-integer output
  rates, and invalid targets return no plan and fall back to the existing
  callback decoder's `ExtAudioFileSeek`. `PCMDecoder.seek` converts its
  output-timeline target to native file frames when the client rate differs,
  matching `ExtAudioFileSeek`'s documented frame-domain contract.
- Queue preloading, gapless handoff, effects, tap, progress, and event behavior
  are shared with the existing format-agnostic pipeline.

## Implementation

- `Sources/DabPlayer/Internal/FLACSeekPlanner.swift`: STREAMINFO/SEEKTABLE probe,
  fixed-frame header parser/scanner, phase-aligned anchor selection, bounded
  byte-range probes, synthetic STREAMINFO window prefix, and deterministic total
  output frame count.
- `Sources/DabPlayer/Internal/PlaybackProducer.swift`: a shared windowed seek
  plan path handles FLAC first and then MP3. MP3 keeps the existing 8 KiB read
  cap for its window; FLAC uses an uncapped window read because AudioToolbox's
  FLAC callback parser requires complete reads up to its current request size
  (short reads can make it return zero decoded frames). The facade still
  reports `fastSeekUsed` through the existing open event without public API
  changes.
- `Sources/DabPlayer/Internal/PCMDecoder.swift`: stores the file and client
  sample rates during configure; system fallback seeks are converted to native
  file frames when resampling.
- Production fixtures, generated from synthetic WAV sources via macOS
  `afconvert -f flac -d flac`, plus one deterministically constructed SEEKTABLE
  metadata block:
  - `pair_a.flac` (0.5 s, 22,050 valid frames, 16-bit mono 44.1 kHz, 9,361 bytes)
  - `pair_b.flac` (0.5 s, 22,050 valid frames, 16-bit mono 44.1 kHz, 10,107 bytes)
  - `markers_3s.flac` (3.0 s, 132,300 valid frames, 16-bit mono 44.1 kHz, 7,013 bytes)
  - `markers_15s.flac` (15.0 s, 661,500 valid frames, 16-bit mono 44.1 kHz,
    39,932 bytes, SEEKTABLE at frames 0/30/60/90/120 plus a placeholder)
  - `stereo_pan.flac` (4.0 s, 176,400 valid frames, 16-bit stereo 44.1 kHz,
    107,922 bytes)
  - `tone_15s.flac` (15.0 s, 661,500 valid frames, 16-bit mono 44.1 kHz,
    two-tone 440/660 Hz, no SEEKTABLE, 291,978 bytes)
  - `hires_96k_24bit.flac` (2.0 s, 192,000 valid frames, 24-bit mono 96 kHz,
    segmented tones, no SEEKTABLE, 145,208 bytes)

## Verification

- `DecoderTests` local cases cover `pair_a.flac` and `markers_3s.flac` for
  seekable info, duration, exact frame counts, stereo equality, and non-zero
  peak. `testHighResolution24BitAndStereoFLACDecode` additionally verifies
  `hires_96k_24bit.flac` at native 96 kHz and resampled 48 kHz duration/frame
  counts and `stereo_pan.flac` stereo channel independence.
- `DecoderTests` remote Range cases decode both original FLAC fixtures over
  the local HTTP server with the bounded block cache. Seek cases compare
  `pair_a.flac` and `markers_3s.flac` PCM exactly against full-decode slices.
- `DecoderTests.testResampledSystemSeekUsesFileTimeline` verifies the
  `ExtAudioFileSeek` native-frame conversion on the 48 kHz `markers_3s.flac`
  fallback path.
- `FLACSeekTests.testPlannerFindsAnchorsAndMatchesReferencePCM` verifies plans
  and exact windowed decode at 44.1 kHz and 96 kHz for all fixture classes,
  including an exact frame-boundary target with zero discard and a target on
  the last partial block.
- `FLACSeekTests.testResampledPlansMatchReferencePCM` verifies exact 44.1→48,
  96→48, and 96→44.1 kHz windowed output against full-decode references,
  including the resampler warmup step-back case (`hires_96k_24bit.flac` target
  frame 46,080 at 48 kHz) and a last-partial-block anchor (`hires_96k_24bit`
  target frame 95,000 at 48 kHz).
- `FLACSeekTests.testPlannerOverLocalHTTPUsesBoundedSeekBytes` verifies plan
  byte/request bounds and exact target PCM over the local Range server:
  - `markers_15s.flac` 44.1 kHz: plan 24,576 bytes / 3 Range GETs; target PCM
    available within 24,576 bytes / 3 GETs.
  - `markers_15s.flac` 48 kHz: plan 16,384 bytes / 2 GETs; target PCM within
    32,768 bytes / 4 GETs.
  - `tone_15s.flac` 44.1 kHz (no SEEKTABLE): plan 16,384 bytes / 2 GETs;
    target PCM within 24,576 bytes / 3 GETs (system callback seek measured
    155,648 bytes / 19 GETs for configure + seek + 4,096 frames).
  - `tone_15s.flac` 48 kHz (no SEEKTABLE): plan 16,384 bytes / 2 GETs; target
    PCM within 65,536 bytes / 8 GETs (system callback seek measured 172,032
    bytes / 21 GETs for configure + seek + 4,096 frames).
  - `hires_96k_24bit.flac` 48 kHz: plan 40,960 bytes / 5 GETs; target PCM
    within 65,536 bytes / 8 GETs, with total fetched bytes below the file size.
- `FLACSeekTests.testFacadeRemoteFLACSeekUsesFastWindowAndMatchesReference`
  starts `markers_15s.flac` over local HTTP at 48 kHz, seeks to 7.25 s, asserts
  `lastCurrentOpenUsedFastSeek`, and compares 8,192 rendered manual-rendering
  frames exactly with the full-decode reference.
- `DabPlayerTests` local manual-rendering cases play FLAC to completion and
  compare PCM exactly with decoder references; gapless join and local facade
  seek tests remain sample-accurate through the shared pipeline.

## Limits

- Tested FLAC fixtures cover 16-bit mono/stereo 44.1 kHz and 24-bit mono 96 kHz
  fixed-block streams generated by macOS `afconvert` with 4,608-sample blocks;
  multichannel layouts, 32-bit, unusual sample rates, block sizes other than
  4,608, ID3-tagged FLAC, Ogg-encapsulated FLAC, and corrupted streams remain
  unverified. The header parser accepts fixed-block streams with STREAMINFO
  maximum frame size up to 262,144 bytes; larger or unknown maximum frame sizes
  fall back to the system seek.
- `FLACSeekPlanner` is a seek planner, not a FLAC demuxer or metadata reader.
  STREAMINFO and SEEKTABLE are used operationally; VORBIS_COMMENT, PICTURE,
  CUESHEET, and other metadata are skipped, not exposed. Tags/artwork/lyrics
  and Now Playing remain host concerns.
- Seek work is bounded by metadata reads, at most 10 probe windows of at most
  `maxFrameSize + 32` bytes, and decoding compressed frames from the anchor to
  the target (plus resampler warmup). It is not a fixed byte budget independent
  of `maxFrameSize` or compression; large 24-bit/high-rate frames cost
  proportionally more per probe, and resampled targets can step back to an
  earlier phase-aligned anchor (for 4,608-sample blocks at 44.1→48 kHz the
  alignment period is 49 frames, about 5.12 s). Seek near the start always
  anchors at frame zero and warms up from the stream start.
- System fallback seeks for non-plannable streams (for example
  variable-blocksize FLAC) depend on AudioToolbox behavior. `PCMDecoder.seek`
  converts resampled output positions to native file frames, but the system
  resampler restarted after a seek is not guaranteed to match a full-decode
  reference sample-for-sample at the very start of the seek; the planner path
  is the sample-exact one.
- FLAC metadata/artwork/lyrics are not exposed; only ICY metadata events exist
  for sequential streams.
- Ogg Vorbis is deferred per
  [`adr/0002-defer-ogg-vorbis.md`](adr/0002-defer-ogg-vorbis.md); it requires
  either verified system support on all deployment targets or a new dependency
  decision.
- No new physical-device or live-network FLAC validation was performed for the
  24-bit/96 kHz or SEEKTABLE fixtures; prior hardware validation used the
  existing 16-bit 44.1 kHz FLAC fixtures only.
