# MP3 Compatibility Follow-ups

- **Status:** implemented for the documented scope (fixture/local-HTTP
  verification; live network and device limits below)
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

### Contract

- Remote HTTP(S) entries add `Icy-MetaData: 1` to requests unless the host
  already supplied an `Icy-MetaData` header (matched case-insensitively). Host
  headers continue to be sent on every request.
- A HEAD response with status 200 and either `icy-metaint` or no
  `Content-Length` opens a non-seekable sequential HTTP streaming source. Fixed
  responses with a valid `Content-Length` and no `icy-metaint` keep the
  existing range-addressable block source and seek behavior.
- When `icy-metaint: N` is present, after every `N` audio bytes the stream
  carries one length byte in 16-byte units followed by that many metadata
  bytes. A zero length byte means no metadata change. Framing bytes are
  removed before AudioToolbox; logical audio bytes are preserved exactly.
- Response headers whose lowercase name starts with `icy-` or `ice-` are
  exposed as an initial metadata snapshot, with lowercase keys and trimmed
  values. `icy-metaint` is framing and is excluded.
- Nonzero in-stream metadata blocks contain semicolon-separated
  `Key='value'` pairs (single or double quotes, backslash escapes, UTF-8 with
  ISO-8859-1 fallback, trailing NUL padding). Field keys keep their protocol
  spelling, for example `StreamTitle` and `StreamUrl`. Each parsed block merges
  its fields into the snapshot; absent fields retain their previous values,
  and duplicate snapshots are not emitted.
- `PlayerEvent.metadata(snapshot)` is delivered on the main actor in source
  order. Metadata parsed while a newly started entry opens/decodes is buffered
  and emitted after `currentEntryChanged`/state change when the entry becomes
  active. Metadata for a preloaded next entry is buffered until that entry is
  audible, so the host never receives next-entry metadata while the previous
  entry is still current.
- Sequential streams report unknown length: `duration == 0`, `isSeekable ==
  false`, `bufferedTime == nil`, and `seek(to:)` is a no-op. On a recoverable
  network failure after decoding has written frames, the retry policy reopens a
  fresh HTTP GET from stream offset zero (skipping the HEAD selection probe on
  sequential retries), reuses the existing ring/timeline, and lets already-
  buffered frames drain while reconnecting; fresh connection frames append
  after them. The entry identity, `currentTime`, and ring frame counters never
  reset across reconnect, and successful frames reset the outage retry count so
  each new outage gets the configured retry budget. If reconnect completes
  within the buffered-audio lead, output can remain continuous with a forward
  content jump equal to reconnect latency; if it takes longer, the ring
  underruns, the facade reports buffering, and playback resumes when new frames
  arrive. ICY has no resume offset: the missed broadcast interval cannot be
  fetched, and a server that replays the same finite stream from the beginning
  on reconnect will produce content repeats (server-dependent).
- Live/non-seekable sequential entries do not preload the next queue entry or a
  `loopMode == .one` repeat while active, avoiding an extra HTTP connection for
  an infinite stream. If a finite sequential stream ends, the next queue entry
  still starts via normal auto-advance (not a preloaded gapless handoff).
- The streaming source bounds buffered HTTP body plus decoded logical bytes at
  512 KiB, suspends the URL session data task when exceeded, and resumes it
  after the decoder drains below half the cap. Recent logical bytes are
  retained for a 256 KiB lookback window; a decoder request behind that window
  fails as a network error.

### Implementation

- `ICYMetadataParser` normalizes response ICY fields and parses metadata blocks;
  `ICYStreamDemuxer` is an incremental state machine that separates logical
  audio bytes from interleaved metadata blocks across arbitrary chunk splits.
- `ICYStreamingByteSource` uses a `URLSessionDataDelegate` streaming GET,
  exposes the demuxed logical bytes through an append-only window, and reports
  a synthetic huge length to AudioToolbox while answering its tail-size probe
  immediately with an empty result. It is marked non-seekable and belongs to
  the `ByteSource` protocol, which now reports `isSeekable` and provides
  `drainMetadataEvents()`.
- `HTTPRemoteByteSourceFactory` performs the HEAD selection once and reuses the
  response as the preflight for `HTTPRangeByteSource` on the fixed-length path,
  avoiding an extra HEAD for ordinary remote files.
- `PCMDecoder` starts with the source's seekability and reports duration `0`
  for non-seekable streaming sources rather than deriving a bogus length from
  the synthetic size. Fixed files still use the native-frame-to-output-rate
  duration scaling.
- `PlaybackProducer` drains metadata snapshots from the source after opening
  and after each decode read, forwarding them as `PipelineEvent.metadata` for
  the producer generation. `DabPlayer` buffers per-token pending snapshots (up
  to 128) and flushes them at startup or audible preload switch. The producer
  skips the MP3 byte-range seek planner for non-seekable sources, remembers a
  sequential source across retries so reconnects call
  `HTTPRemoteByteSourceFactory` with `preferSequential: true` (direct streaming
  GET, no HEAD round-trip), and resets the decoder seek target to zero so the
  fresh connection starts at stream offset zero; the optional
  `assumeEncoderDelay` leading trim is applied again to the fresh connection
  when that policy is enabled.
- `DabPlayer.startPreloadIfNeeded` skips preloading when the current entry's
  opened source is non-seekable/sequential, and clears any staged preload.
- `Tests/DabPlayerTests/Support/local_http_server.py` adds test-only
  `?icy=1&metaint=N` stream controls: static ICY headers and metadata blocks
  every `N` audio bytes, optional `delay_ms` throttling, and optional
  `drop_after_bytes`/`drop_once`/`drop_count`/`drop_delay_ms` truncated
  responses that make URLSession report mid-stream transport errors; multiple
  drops and a delay before close exercise ring-buffered continuity and retry
  budget reset.

### Verification

`ICYMetadataTests` (9 tests) cover:

- header normalization/filtering and metadata-block parsing with unescaped
  apostrophes, UTF-8, Latin-1 fallback, escaped quotes, and NUL padding;
- incremental demuxing across uneven chunks, including a zero-length metadata
  block, reconstructing exact audio bytes and metadata blocks;
- factory selection over local HTTP to `ICYStreamingByteSource` (non-seekable,
  tail probe empty), sequential reads reproducing the fixture byte-for-byte,
  and snapshots containing the static headers plus four stream titles/URLs;
- facade manual rendering of a local ICY stream: `isSeekable == false`,
  `duration == 0`, `seek(to:)` no-op, metadata snapshots emitted in order after
  `currentEntryChanged`, exact PCM equality with the full 44.1 kHz reference,
  normal completion, and no failures;
- fault injection: a first connection truncated mid-stream forces
  `.retry(attempt: 1)` with a fresh request, appends the fresh stream's frames,
  completes playback once, and emits no failure;
- repeated-drop continuity: two delayed truncated connections force reconnect
  twice while buffered frames drain; resolver reasons are
  `initialLoad, retry(1), retry(1)` (retry count reset after successful
  frames), playback completes once with no failures, and emitted progress
  timestamps are non-decreasing;
- `HTTPRemoteByteSourceFactory.make(preferSequential: true)` connects an
  otherwise fixed-length-looking URL directly as `ICYStreamingByteSource` and
  reproduces the fixture bytes, verifying the reconnect HEAD-bypass path;
- live/preload suppression: an active sequential queue entry does not resolve
  or stage the next entry with `.prefetch`, and `loopMode == .one` does not
  resolve a preloaded repeat while the live stream plays; and
- cancellation: stopping a throttled streaming connection while playing
  cancels cleanly with no late failure, queue-ended event, or state change.

The existing remote resolver/streaming and decoder Range tests still pass
through the fixed-length factory path. The default suite has 63
hardware-independent tests (including `ConcurrencyTests`, `RouteFailureTests`,
and FLAC fixtures) plus 8 opt-in macOS real-time tests skipped unless the
hardware-validation environment variable is set.

### Limits

- No live network Icecast/Shoutcast station test was possible; verification
  uses the local streaming server (standard HTTP/1.x 200 with ICY headers, no
  `Content-Length`, connection-close body). Legacy `ICY 200 OK` status lines,
  redirect/auth edge cases, chunked transfer quirks, TLS/network stalls, and
  long-running live playback are unverified.
- Detection relies on the HEAD response. A server that hides `icy-metaint` from
  HEAD, or reports a `Content-Length` without `icy-metaint` there while
  interleaving metadata on GET, falls into the fixed-length path and is not
  supported. Servers rejecting HEAD keep the existing range-probe fallback,
  which is not live-stream aware.
- ICY metadata is the de facto `Key='value'` text form; richer metadata
  containers, artwork, multiple same-name fields, and non-HTTP transports are
  out of scope. Block parsing is bounded by the protocol's 255 × 16-byte block
  size.
- Snapshot merging retains fields absent from later blocks; a stream that omits
  `StreamUrl` after previously sending it will keep the old URL in the
  snapshot even if the title changes.
- Live/sequential streams are non-seekable with unknown duration. Retry cannot
  resume after decoding frames; gapless preload and `loopMode == .one` still
  open the next stream ahead of time and may hold an extra live HTTP connection
  while the current entry plays. Pause applies backpressure only once buffering
  reaches the 512 KiB cap, and a suspended streaming connection remains open
  until the entry is replaced/stopped or the source is released.
- ICY provides no stream offset/timeline resume protocol. Reconnect reuses the
  output ring and skips the HEAD probe on retries, but the missed broadcast
  interval during the outage cannot be recovered; a server replaying the same
  finite content from its start can still yield duplicate content. If the
  reconnect gap exceeds ring-buffered audio, output underruns until fresh frames
  arrive. Consecutive failed connections within one outage consume the retry
  budget; exhausted retry budget still fails terminally.
- Non-seekable sequential entries deliberately skip next/loop preloading while
  active, so finite sequential entries lose preloaded gapless handoff even
  though the library supports gapless preload for seekable files.
- Fault injection covers truncated-body transport errors and stop during a
  throttled stream locally; it does not cover stalled sockets without data,
  TLS/network timeouts, or cancellation promptness while a synchronous HEAD or
  Range fetch is blocked.
