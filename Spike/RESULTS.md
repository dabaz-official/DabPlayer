# Phase 0 Spike Results (in progress)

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
  requests. The cache is unbounded and the block source is spike-only.
- A file smaller than one block (e.g. `markers_3s_end_moov.m4a`, 5,956 bytes)
  degenerates to fetching the whole file with an 8 KiB block; a production
  strategy needs an explicit tail-probe or separable startup/tail block size.

## Remaining Phase 0 questions

- Streaming playback through `AVAudioEngine` with measured startup buffer and
  bounded memory (local HTTP MP3 + AAC/M4A).
- Graph choice: `AVAudioSourceNode` pull vs `AVAudioPlayerNode` scheduled
  buffers.
- Sample-accurate gapless joins and encoder-delay/padding trimming (MP3 + AAC).
- Seek latency/accuracy for MP3 vs M4A over HTTP.
