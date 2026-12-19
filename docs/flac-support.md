# FLAC Support

- **Status:** implemented for the documented fixture scope
- **Date:** 2026-12-19
- **Scope:** native `.flac` decoding through the existing AudioToolbox
  callback decoder path, local/remote playback, seek, resampling duration, and
  sample-accurate queue joins

## Contract

- Native FLAC (`.flac`) files are decoded with AudioToolbox
  `AudioFileOpenWithCallbacks` + `ExtAudioFileWrapAudioFileID`; no custom FLAC
  demuxer or third-party codec dependency is added.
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
  cache, resolver/retry, and `HTTPRemoteByteSourceFactory` selection. Seeking
  uses `ExtAudioFileSeek` through the callback source; there is no FLAC-specific
  byte-range seek planner.
- Queue preloading, gapless handoff, effects, tap, progress, and event behavior
  are shared with the existing format-agnostic pipeline.

## Implementation

- `Sources/DabPlayer/Internal/PCMDecoder.swift`: adds `kAudioFileFLACType` to
  the generic-open fallback hint list. The rest of the decoder, producer,
  facade, and queue path already operated on decoded PCM and needed no
  format-specific changes.
- Production fixtures, generated from synthetic mono 44.1 kHz 16-bit WAV
  sources via macOS `afconvert -f flac -d flac`:
  - `pair_a.flac` (0.5 s, 22,050 valid frames, 9,361 bytes)
  - `pair_b.flac` (0.5 s, 22,050 valid frames, 10,107 bytes)
  - `markers_3s.flac` (3.0 s, 132,300 valid frames, 7,013 bytes)

## Verification

- `DecoderTests` local cases cover `pair_a.flac` and `markers_3s.flac`:
  seekable info, duration 0.5 s / 3.0 s, exact frame counts, stereo equality,
  and non-zero peak.
- `DecoderTests` remote Range cases decode both FLAC fixtures over the local
  HTTP server with the bounded block cache.
- `DecoderTests` seek cases seek `pair_a.flac` to frame 11,025 and
  `markers_3s.flac` to frame 33,075 and compare 4,096 frames exactly with
  slices of the full-decode reference.
- `DabPlayerTests` local manual-rendering cases play `pair_a.flac` to completion
  and compare PCM exactly with the decoder reference; the resolver-driven
  remote cases include both FLAC fixtures.
- `testFLACGaplessQueueJoinIsSampleAccurate` joins `pair_a.flac` and
  `pair_b.flac` inside a render callback and compares 44,100 combined frames
  exactly with the references, with ordered entry-change and queue-end events.
- `testFacadeFLACSeekMatchesReferencePCM` seeks a playing FLAC entry to 0.25 s
  and compares the rendered remainder exactly with reference frames 11,025 to
  the end.
- The default local suite has 58 hardware-independent tests plus 6 opt-in
  macOS real-time tests that are skipped unless
  `DABPLAYER_MAC_REALTIME_VALIDATION=1` is set (`Executed 64 tests, with 6
  skipped`); `ThreadSanitizer` and the generic iOS Simulator build pass.

## Limits

- Tested FLAC fixtures are 16-bit mono 44.1 kHz files produced by macOS
  `afconvert`; multichannel, 24-bit/32-bit, high-resolution sample rates,
  Ogg-encapsulated FLAC, ID3-tagged FLAC, unusual channel layouts, and
  corrupted streams are unverified.
- The fixtures contain only STREAMINFO (no SEEKTABLE), so remote seek cost is
  the system decoder's behavior and is not measured as a bounded byte budget.
  Range block caching bounds memory, not the number of requests a far seek may
  make.
- FLAC metadata/artwork/lyrics are not exposed; only ICY metadata events exist
  for sequential streams. Embedded tag parsing and Now Playing are host/core
  follow-ups outside this slice.
- Ogg Vorbis is deferred per
  [`adr/0002-defer-ogg-vorbis.md`](adr/0002-defer-ogg-vorbis.md); it requires
  either verified system support on all deployment targets or a new dependency
  decision.
- No physical-device or live-network FLAC validation was performed.
