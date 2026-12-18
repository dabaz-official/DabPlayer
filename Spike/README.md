# DabPlayer Phase 0 Spike

Throwaway package used to answer the unknowns in
[`docs/phase-0-spike.md`](../docs/phase-0-spike.md). It is not the production
library and exports no production API.

## Layout

- `Package.swift` — Swift tools 6.0, iOS 15+ / macOS 13+, system frameworks only
- `Sources/CSpscRing/` — tiny C target: lock-free SPSC Float32 PCM ring buffer using `<stdatomic.h>`
- `Sources/DabPlayerSpike/` — Swift spike code (ring wrapper, HTTP Range byte sources, AudioFile/ExtAudioFile decoding probes; `Playback/` holds the `AVAudioSourceNode` and `AVAudioPlayerNode` graphs plus the streaming playback probe)
- `Tests/DabPlayerSpikeTests/` — spike tests
- `Fixtures/` — generated synthetic audio fixtures and `manifest.json`
- `Scripts/generate_fixtures.py` — regenerates `Fixtures/`
- `Scripts/local_http_server.py` — local Range-capable HTTP server
- `RESULTS.md` — measured Phase 0 evidence so far

## Commands

Run from `Spike/`. If `xcode-select` points at CommandLineTools, set
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` so SwiftPM can use
the full Xcode toolchain.

```sh
swift build
swift test

# iOS Simulator compile check
xcodebuild -scheme DabPlayerSpike \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath .build/ios-derived build
```

## Fixtures

Requires `python3`, `lame`, and `ffmpeg` (with `libmp3lame` and the native AAC
encoder). Regenerate at any time:

```sh
python3 Scripts/generate_fixtures.py
```

All source audio is synthesized: no external or copyrighted audio is used.

| Fixture | Purpose |
|---|---|
| `pair_a.wav`, `pair_b.wav` | 0.5 s (22,050-frame) source tones, 440 Hz and 880 Hz; expected trimmed join is 44,100 frames with the frequency change exactly at frame 22,050 |
| `markers_3s.wav` | 3 s silence with 20 ms 1 kHz bursts starting at 0.5 s, 1.0 s, ..., 2.5 s; used to measure seek accuracy |
| `pair_a_lame.mp3`, `pair_b_lame.mp3` | LAME CBR MP3s carrying `Info`/`LAME` trim metadata |
| `markers_3s_lame.mp3` | Same marker track as a LAME-tagged MP3 |
| `pair_a_no_lame_header.mp3`, `pair_b_no_lame_header.mp3` | MP3s without `Xing`/`Info` trim metadata |
| `pair_a.m4a`, `pair_b.m4a` | AAC/M4A pairs with `moov` before `mdat` (faststart) |
| `markers_3s_faststart.m4a` | Marker track with `moov` before `mdat` |
| `markers_3s_end_moov.m4a` | Marker track with `mdat` before `moov` (trailing `moov`) |
| `long_15s_faststart.m4a` | 15 s (661,500-frame) tone with `moov` before `mdat`; faststart control |
| `long_15s_end_moov.m4a` | 15 s tone with trailing `moov`; used to measure startup bytes and latency |
| `markers_15s_lame.mp3` | 15 s (661,500-frame) marker track as LAME-tagged MP3; HTTP seek tests |
| `markers_15s_end_moov.m4a` | 15 s marker track as trailing-`moov` AAC/M4A; HTTP seek tests |

`Fixtures/manifest.json` records frame counts, parsed LAME delay/padding values,
and MP4 atom offsets for each generated file.

## Local HTTP server

```sh
python3 Scripts/local_http_server.py
# serving /.../Spike/Fixtures at http://127.0.0.1:8765

curl -i http://127.0.0.1:8765/pair_a_lame.mp3
curl -i -H 'Range: bytes=100-199' http://127.0.0.1:8765/pair_a_lame.mp3
```

Options: `--root DIR`, `--bind ADDR`, `--port PORT` (`0` picks a free port),
`--rate BYTES_PER_SECOND` to throttle bodies for buffering measurements, and
`--quiet`. It supports `GET`, `HEAD`, and a single byte range per request.

## Lock-free PCM ring

`CSpscRing` is a small C target because Swift 6's `Synchronization` types
(`Atomic`, `Mutex`) require iOS 18 / macOS 15, while the project targets iOS 15+
with system frameworks only (and `os_unfair_lock` is still a lock).

Ownership and memory ordering:

- One producer thread calls `DRPCMRingBufferWrite`; one consumer thread (the
  render callback) calls `DRPCMRingBufferRead`. Create/destroy happen on the
  owner thread, never in the render callback.
- `writeIndex` is producer-owned; `readIndex` is consumer-owned. Both are
  free-running `uint64_t` frame counters; the buffer position is `counter & mask`
  with a power-of-two capacity.
- Producer: relaxed load of `writeIndex`, acquire load of `readIndex`, copy
  samples, release store of `writeIndex`.
- Consumer: relaxed load of `readIndex`, acquire load of `writeIndex`, copy
  samples, release store of `readIndex`.
- Write/read perform no allocation and take no locks. The Swift pointer-based
  `write`/`read` wrappers are the real-time-safe surface; array helpers allocate
  and are for tests only.
- Verified with a concurrent producer/consumer test and a ThreadSanitizer run
  (`swift test --sanitize=thread --filter PCMRingBufferTests`).

## M4A streaming probe

`Sources/DabPlayerSpike/Streaming/` measures how M4A files with a trailing `moov`
can start decoding through system frameworks:

- `HTTPRangeClient` — synchronous GET/HEAD/single-Range helper (spike only)
- `MemoryByteSource` / `BlockCachedHTTPSource` — random-access byte sources for
  `AudioFileOpenWithCallbacks`; the block source does a `HEAD` for size and lazy
  fixed-size Range GETs with an in-memory cache
- `CallbackAudioFile` — wraps `AudioFileOpenWithCallbacks` +
  `ExtAudioFileWrapAudioFileID` + Float32 PCM client format
- `StreamingProbe` — measures bytes fetched and time to first non-zero PCM for
  whole-file download vs block-cached Range reads, and decodes the full file to
  verify frame counts

`StreamingProbeTests` starts `Scripts/local_http_server.py` on an ephemeral port
automatically (requires `python3` on `PATH`). Limitations are spike debt: the
default block cache is unbounded (streaming playback uses a bounded LRU mode),
it always issues a `HEAD`, fixed block size trades startup bytes against request
count, and it is not a production prefetch or buffering policy. See
`RESULTS.md` for measured numbers.

`SeekProbe` (`Playback/SeekProbe.swift`) measures HTTP Range seek behavior
through `ExtAudioFileSeek`: open cost, bytes/requests and wall-clock latency to
the first post-seek 4,096-frame chunk, and decoded position accuracy against
the offline decode using the marker-track fixtures. `SeekProbeTests` runs both
MP3 and trailing-`moov` M4A cases against the throttled local server.
