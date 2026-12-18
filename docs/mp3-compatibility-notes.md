# MP3 Compatibility Follow-ups

- **Status:** in progress
- **Date:** 2026-12-19
- **Scope:** opt-in `assumeEncoderDelay` policy, VBR/resampled MP3 seek, and
  ICY metadata follow-ups

## 1. `assumeEncoderDelay` contract and implementation

### Contract

`DabPlayerConfiguration.assumeEncoderDelay` is an explicit opt-in for MP3
streams that contain **no Xing/Info trim metadata** (AudioToolbox therefore
leaves encoder delay/padding frames in decoded PCM):

- **Leading delay:** assume the standard LAME encoder delay of **576 source
  sample frames** and discard it from playback start. At matching output/source
  sample rate exactly 576 output frames are discarded; when rates differ the
  delay is converted to nearest output frames by duration.
- **Trailing padding:** MP3 padding cannot be inferred from an untagged stream
  because it depends on the original source length.
  - If the active `AudioEntry.expectedDuration` is finite and positive, the
    audible output is capped at `round(expectedDuration * outputRate)` frames,
    removing the trailing padding as well. The expected length is trusted and
    clamped to raw decoded length minus the assumed leading delay.
  - Without `expectedDuration`, only the leading delay is trimmed; trailing
    padding remains in decoded output.
- **Never double-trim:** streams carrying Xing/Info/LAME or M4A container trim
  metadata ignore the assumption and keep AudioToolbox's metadata trimming.
  `expectedDuration` is also ignored for those streams.
- **Scope:** applies consistently to initial playback, seek/resume (raw decoder
  seek target is shifted by the assumed leading delay), retries, and preloaded
  queue entries.
- **Risk:** hosts opting in accept mis-trim error if an untagged encoder does
  not use the assumed 576-frame delay or if `expectedDuration` is inaccurate.

### Implementation

- `AudioEntry` adds optional `expectedDuration: TimeInterval?` (default nil).
- `MP3TrimAssumptionPolicy` holds the assumed leading delay (576 source
  frames) and output-frame conversion / expected-frame calculations.
- `MP3SeekPlanner.probe` now reports valid untagged MP3 streams (`tagKind ==
  nil`) in addition to Xing/Info streams, allowing the producer to distinguish
  metadata-less MP3 from M4A/non-MP3.
- `PlaybackProducer`: when the policy applies and starting from frame 0, leading
  output frames are discarded before writing to the ring; on seek/resume the
  full decoder seek target is offset by the assumed leading delay. When
  `expectedDuration` is supplied, the producer caps output frames at the
  expected total and finishes the ring at that exact boundary.

### Verification

New `MP3AssumptionTrimTests` (6 tests) cover:

- leading-only trim with no expected duration: raw 24,192-frame untagged fixture
  becomes 23,616 frames matching raw reference from frame 576 onward;
- holder expected duration 0.5 s on a 44.1 kHz source: exact 22,050-frame
  audible timeline equals raw reference trimmed by 576 leading and 1,566
  trailing frames, duration/progress report 0.5 s and queue completes normally;
- policy disabled: untagged MP3 remains raw 24,192 frames and duration reflects
  the untrimmed timeline; `expectedDuration` is ignored;
- policy enabled on LAME-tagged MP3: no double trim, exact 22,050 reference
  frames remain;
- seek to 0.25 s under the policy: post-seek output matches the trimmed
  timeline starting at frame 11,025 and completes;
- two untagged queue entries with `expectedDuration: 0.5`: gapless crossing
  renders 20,480 frames + 4,096-frame crossing as A's last 1,570 frames +
  B's first 2,526 frames bit-exactly, with no 48.6 ms padding gap.

## 2. VBR/resampled MP3 seek

Follow-up in progress (see `known-limitations.local.md` for current constraints).

## 3. ICY metadata

Follow-up in progress (see `known-limitations.local.md` for current constraints).
