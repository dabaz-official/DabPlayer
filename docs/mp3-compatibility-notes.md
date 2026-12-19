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

### Contract

- The bounded byte-range fast seek covers LAME MP3 streams carrying `Info`
  (CBR) or `Xing` (VBR) metadata with LAME delay/padding fields, at both
  matching and resampled **integer** output sample rates.
- A `Xing` stream without usable TOC/chain metadata, a `CBR` stream whose
  anchor chain cannot be verified, a target below the warmup window, or a
  non-integer output rate falls back to the full decoder plus
  `ExtAudioFileSeek` (scanned callback seek). Fallback preserves exact
  positioning at the cost of higher latency.
- For resampled output the windowed decoder's resampler grid must coincide
  with the full-stream raw output grid: the anchor frame satisfies
  `anchor * frameSamples * outputRate % sourceRate == 0`. Encoder delay
  trimming is applied in the output timeline (`round(delay * outputRate /
  sourceRate)` output frames).
- The windowed decoder caps its output to the full stream's trimmed
  output-timeline length minus the playback start frame, so a seek near the
  end does not emit extra frames.
- `PCMDecoder.configure` reports duration by scaling `ExtAudioFile`'s native
  file-length frames from the file's sample rate onto the client output rate.

### Implementation

- `MP3SeekPlanner.makePlan` dispatches `Info` to the CBR planner and `Xing` to
  the VBR planner. Both compute a raw target frame, choose an aligned anchor
  frame near the target, derive the output discard window, and require the
  discard to stay between the decoder warmup bound and a bounded lead cap.
- CBR anchors use the existing balanced-padding inverse-average locator with a
  3-header verification chain.
- VBR anchors use the empirically verified LAME TOC formula
  `toc[i] = floor(256 * endOffsetOfFrame(floor(i * totalFrames / 100)) /
  audioBytes)` (relative to the end of the Xing frame). The locator brackets
  the aligned anchor with two TOC frame indices whose scaled byte values are
  distinct, scans the bounded byte range for a contiguous matching frame
  chain whose bracket endpoints fall in both inverse TOC ranges, and requires
  a unique anchor chain match. Up to 16 aligned candidates within the lead cap
  are tried before falling back.
- The synthetic windowed header zeroes the TOC, writes the window frame/byte
  counts, sets LAME delay to 0, preserves original trailing padding, and is
  prepended to the range-windowed audio bytes; callback reads remain capped at
  8 KiB.
- `PlaybackProducer` uses the plan's output-timeline discard and remaining
  output frames, reports the planner duration on `.opened`, and sets the
  fast-seek observation flag only when the windowed decoder path was used.

### Verification

`MP3SeekTests` (10 tests) cover:

- matching-rate CBR planner/window discard exact PCM against the 44.1 kHz
  reference (16,384 frames) and short-MP3/end-boundary slicing;
- matching-rate VBR (`markers_10s_vbr.mp3`, 4.75 s target) exact PCM against the
  full 44.1 kHz reference and 10 s duration;
- resampled CBR (44.1 kHz source to 48 kHz output, 7.25 s target) exact PCM
  against the full 48 kHz reference, duration 15 s, and 720,000 total output
  frames;
- resampled VBR (10 s `markers_10s_vbr.mp3` to 48 kHz, 2.0 s target) exact PCM
  against the full 48 kHz reference, duration 10 s, and 480,000 total output
  frames;
- local HTTP planning budgets: CBR 24,576 bytes / 3 requests for planning
  (36,361 bytes / 5 requests to target PCM) and VBR 24,576 bytes / 3 requests
  for planning, both with exact PCM slices;
- facade remote seeks over the local throttled HTTP server using the fast
  window path (`lastCurrentOpenUsedFastSeek`) for matching-rate CBR, matching-
  rate VBR, and resampled CBR, with exact rendered PCM and reported duration.

### Limits

- VBR fast seek depends on the Xing TOC's 1/256-byte quantization yielding a
  unique bracket-chain match. In larger or longer files one TOC bucket can span
  many frames, so ambiguity makes the planner return nil and the system
  scanned seek is used. The planner's read window is capped at 4 MB.
- Resampled VBR anchors are restricted to frames satisfying the resampler
  phase congruence within the bounded warmup/lead window; if none are located
  uniquely, fallback applies. Exactness was verified with AudioToolbox on the
  44.1 kHz-to-48 kHz fixture; other resampler configurations or OS versions
  could differ.
- Targets close to the start (below warmup) and streams without LAME `Info`/
  `Xing` metadata (including untagged MP3) still fall back to the scanning
  callback seek.

## 3. ICY metadata

Follow-up in progress (see `known-limitations.local.md` for current constraints).
