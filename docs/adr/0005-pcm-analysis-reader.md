# 0005 — Optional decoded PCM reader for host analysis

- **Status:** accepted
- **Date:** 2026-12-26

## Context

DabMusic decided not to implement a second decoder for automatic track
analysis: the decoded PCM must match what DabPlayer actually plays for local,
remote Range, sequential/ICY streaming, playing, prefetched, and standalone
entries, including resolver/retry policy, encoder-delay/padding trim, seek
base, and unknown-duration stream behavior. A host-side decoder would duplicate
network/decode work and could observe different PCM.

DabMix's `TrackAnalyzer` currently accepts a complete mono PCM buffer supplied
by the host. This package must provide the additive, service-agnostic decoded
PCM seam without adding analysis/AutoMix/crossfade policy, without touching
the audio render callback's lock-free/allocation-free/no-hop contract, and
without letting a slow or cancelled consumer affect playback.

## Decision

### Public surface

- `DabPCMReaderOptions` (`channelLayout: .stereo | .mono`, clamped
  `maximumChunkFrames` `1...65_536`, clamped `maximumBufferedFrames` at least
  `maximumChunkFrames`; defaults stereo/4,096/262,144 frames), `DabPCMChunk`
  (planar Float32 `left` and optional `right`, `sampleRate`, derived
  `channelCount`/`frameCount`/`startTime`/`duration`, absolute media
  `startFrame`, optional `entryDuration`), and structured
  `DabPCMReaderError` (mapped source/resolver/network/format/decode codes plus
  `.bufferOverflow`, `.sourceInterrupted`, `.unavailable`).
- `DabPCMReader`: a Sendable `AsyncSequence` of `DabPCMChunk` with
  `nextChunk() async throws -> DabPCMChunk?`, `cancel()`, `close()`,
  `sampleRate`, `channelCount`, and `duration`. `nil` is explicit
  end-of-stream; failures throw `DabPCMReaderError`; consumer/task cancellation
  unregisters promptly and returns `nil`.
- Factories:
  - `@MainActor DabPlayer.makePCMReader(for:options:)`
  - `@MainActor DabMixer.makePCMReader(for:options:)`
  - `DabPCMReader.open(entry:configuration:options:)` standalone decode with
    no audio engine.
- Everything is additive; existing `DabPlayer`, `DabMixer`/`DabDeck`, resolver,
  trim, preload, seek, metadata, and rendering contracts are unchanged.

### Active and prefetched entries: tee without duplicate decode/network

- Each `PlaybackProducer` owns a `PCMSourceHub`. The producer tees the exact
  post-trim/post-seek frames it writes into the playback ring, stamped with
  absolute media frame `effectiveStartFrame + framesWritten` and the opened
  media duration (`nil` when duration is unknown, e.g. sequential streams).
  This includes retries/reconnects and encoder-delay trimming without changing
  the existing ring/router consumer ownership.
- `DabPlayer.makePCMReader`/`DabMixer.makePCMReader` match the entry ID to the
  active or prefetched producer's hub and attach a new independent reader
  channel. No second resolver, byte source, HTTP request, or decoder is
  created. If no active/prefetched producer matches, the factory falls back to
  standalone `open` and documents the independent decode.
- A hub keeps a bounded replay history of the most recent media chunks (up to
  two seconds, capped at 131,072 frames) so a reader created shortly after
  playback started still receives the retained beginning. A late reader starts
  at the earliest retained chunk; its first `startFrame` exposes any offset.
  Creating the reader before/near start gives the full stream from frame zero
  for entries that have not been evicted. For long prefetched entries,
  decode-ahead is bounded by the existing playback ring (the producer pauses
  when the ring is full), so a reader can receive the buffered prefix
  immediately and then continues as the ring drains; it never consumes or
  drops prefetched ring frames. Read after producer natural completion returns
  retained history followed by end-of-stream.
- Multiple readers on the same entry each attach independent bounded channels
  to the same hub. One reader's slowness/overflow/cancellation does not affect
  outro readers or playback.

### Standalone decode

- `DabPCMReader.open(entry:configuration:options:)` uses the production
  `PlaybackProducer` with a private bounded ring and a background drain task
  that turns ring PCM into chunks for a single reader. It therefore applies
  the same resolver/retry/cancellation, trimming, `assumeEncoderDelay`/
  `expectedDuration`, container opening, and decode rules as playback, without
  creating an `AVAudioEngine` or producing audio.
- Standalone resolution uses existing `ResolveReason.prefetch` for the initial
  attempt and `.retry(attempt:)` for retries (no new public enum case, no
  playback/queue ownership). Output rate is
  `configuration.outputSampleRate ?? 44_100`.
- Standalone slow consumers apply backpressure by pausing the ring drain and
  letting the producer block on its bounded ring; they do not overflow or use
  unbounded memory. Cancellation/close stops the drain, producer task, and hub
  promptly. Multiple standalone calls are independent decodes (documented).

### Backpressure, ordering, and terminal behavior

- Each attached reader channel has a bounded frame queue. Active playback
  publishing is non-blocking on the producer background thread: when a slow
  attached reader's queue would exceed `maximumBufferedFrames`, that reader is
  closed with `.bufferOverflow` and its unread queued chunks are discarded;
  other readers and playback continue unaffected. Already delivered chunks
  remain ordered.
- Chunks are monotonically ordered by `startFrame`; chunk boundaries follow
  decode/write/drain chunks and `maximumChunkFrames` splitting; mono layout
  downmixes by averaging left/right. `entryDuration`/reader `duration` are nil
  for unknown-duration streams. Natural producer completion sets a finished
  terminal: queued chunks drain first, then `nextChunk()` returns `nil`.
  Terminal producer failure preserves already-produced queued chunks, then
  throws `DabPCMReaderError`. Playback owner stop/seek/replace/unload/release,
  or hub interruption, delivers queued chunks then throws `.sourceInterrupted`
  unless the hub had already reached natural finished/failed state. New
  reader factories after a seek/prepare attach the new producer/hub; old
  readers do not auto-follow.
- Cancelling/closing a reader only detaches/cancels that reader channel (and
  standalone decode tasks for standalone readers); it never cancels playback
  or removes the producer/ring.
- PCM is decoded media/source PCM at the playback output sample rate before
  per-deck gain/declick/playback-rate WSOLA/master-volume/effects and
  independent of deck playback state. Thus an active deck at rate `0.5` still
  supplies native-rate source PCM with media timeline frames; gain envelopes
  and rate do not alter reader chunks.
- Hub/channel synchronization uses locks and task continuations only on
  producer/reader threads off the render path. No `PlaybackEngine`/
  `MixPlaybackEngine` render callback calls the hub or reader code; rings stay
  lock-free SPSC; retirement/ownership rules remain unchanged.

## Consequences

- Easier: hosts/DabMix can decode analyze local/remote/streaming/active/
  prefetched entries through one public API using the same decoder/trim/
  retry/network semantics as playback, with bounded memory and safe off-main
  consumption; active/prefetched reuse avoids duplicate HTTP/decode work.
- Harder: producers now copy written PCM into a bounded hub history and fan
  out to reader channels on the background decode thread, adding bounded
  per-producer history memory (~up to 2 s stereo Float32) and per-reader queue
  memory. Standalone readers use a private ring and drain task. Late attach
  semantics and prefetch decode-ahead are explicitly bounded rather than
  unbounded replay.

## Revisit if

- Hosts need complete analysis of long prefetched entries before playback
  drains the ring: that would require a configurable larger prefetch/analysis
  buffer or a deliberate duplicate-decode/spool policy decision.
- Full-track late attach to an already-playing long entry is required rather
  than the bounded replay window; revisit history budget or decode-from-source
  semantics.
- A streaming analysis input replaces whole-track accumulation in DabMix;
  chunk shape/options can be extended additively without changing playback.
