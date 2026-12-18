# DabPlayer Phase 0 Spike

Throwaway package used to answer the unknowns in
[`docs/phase-0-spike.md`](../docs/phase-0-spike.md). It is not the production
library and exports no production API.

## Layout

- `Package.swift` — Swift tools 6.0, iOS 15+ / macOS 13+, system frameworks only
- `Sources/DabPlayerSpike/` — spike code
- `Tests/DabPlayerSpikeTests/` — spike tests
- `Fixtures/` — generated synthetic audio fixtures and `manifest.json`
- `Scripts/generate_fixtures.py` — regenerates `Fixtures/`
- `Scripts/local_http_server.py` — local Range-capable HTTP server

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
