# 0006 — Full-entry prefetched PCM analysis reuse and source preflight

- **Status:** accepted
- **Date:** 2026-12-26

## Context

ADR 0005 added `DabPCMReader` with bounded producer hubs, but an attached
reader on a prefetched producer was limited by the playback ring
backpressure: the producer stops writing when the ring is full, so a long
prefetched track could not supply its full decoded PCM for analysis before
playback began. Hosts therefore fell back to independent standalone readers
(second resolver/HTTP/decode work; impossible for unbounded live streams), and
had no way to know whether an entry/source was finite with a known duration
before opening a reader.

## Decision

### Reader modes

- Add `DabPCMReaderMode` (`.playbackWindow` default, `.fullEntry`) to
  `DabPCMReaderOptions.mode` (new defaulted initializer parameter, source
  additive).
- `.playbackWindow` preserves ADR 0005 behavior and explicitly documents the
  prefetched ring limit: an attached reader only receives PCM decoded into the
  playback ring and retained hub history; for long prefetched entries it
  stalls when the ring is full until playback consumes.
- `.fullEntry` asks an attached producer (through a thread-safe hub flag polled
  on the producer background task) to keep decoding to EOF independently of
  playback-ring backpressure:
  - Producer-attached hub history is sized to the producer's **playback ring
    capacity** (frames) instead of a fixed two seconds. A prefetched producer
    cannot have decoded more than the ring capacity before stalling, so a
    full-entry reader attached to a ready/prefetched entry receives its PCM
    from frame 0 (after seek base/trim) through EOF.
  - Once requested, the producer switches its decode output to a disk-backed
    `PCMPlaybackSpool` when the playback ring cannot accept frames: decoded
    frames are published to the hub immediately (timeline contiguous) and
    appended to the spool; a pump in the same producer task writes spooled
    frames into the playback ring in order whenever ring space frees (during
    decoding and after decoder EOF). Playback ring contents already delivered
    are never removed or reordered; spool frames follow them exactly.
  - Playback startup/preload semantics are unchanged: startup-ready is still
    driven by actual ring writes (`ring.framesWritten`), ring promotion and
    producer `.finished(totalFrames:)` wait until all spooled frames have been
    accepted into the ring, and `markSourceEnded` is deferred until the spool
    is drained. The hub analysis terminal finishes at decoder EOF so readers
    reach EOF without waiting for playback; the producer continues pumping
    playback spool until the ring drains or playback owner cancels.
  - Analysis-ahead mode is monotonic for a producer once requested:
    cancelling or overflowing a full-entry reader only detaches/fails that
    reader; playback preload/start/ring and other readers are unaffected, and
    the producer continues decoding/spooling/pumping (temporary spool file
    cleaned when producer task finishes/cancels). Reusing a short entry that
    already fits the ring or finished needs no spool.
  - Chunk overflow policy is unchanged: slow attached reader fails with
    `.bufferOverflow` only; standalone readers still apply backpressure.
  - For an already-playing long entry whose consumed history is beyond the
    retained ring-capacity window, a late full-entry reader still begins at
    the earliest retained chunk and first `startFrame` exposes the offset; the
    full-entry guarantee targets prefetched/not-yet-consumed entries. A
    second full-entry reader created after a first one already advanced the
    producer beyond retained history likewise starts from retained history;
    create readers near start for multiple full-track consumers.
- Producer code keeps the exact existing normal path when no `.fullEntry`
  request arrives; chunk publish also carries opened `isSeekable` metadata to
  the hub. Hub lookup/fan-out, queue transformations, and locks remain on
  producer/reader threads only; render callbacks are untouched.

### Source preflight

- Add `DabPCMSourceInfo` (`isFinite`, `isSeekable`, `duration`) and:
  - `DabPCMReader.probe(entry:configuration:) async throws -> DabPCMSourceInfo`
  - `@MainActor DabPlayer.probePCMEntry(_:) async throws -> DabPCMSourceInfo`
  - `@MainActor DabMixer.probePCMEntry(_:) async throws -> DabPCMSourceInfo`
- `DabPCMSourceInfo.isFinite` is true only when the source is seekable and has
  a known finite positive duration (container duration from system decoder
  configuration, including existing MP3 duration estimation/trim rules).
  Unknown-duration/live/sequential responses return `isFinite == false`,
  `isSeekable == false`, `duration == nil`.
- `DabPCMReader.probe` resolves the entry with existing `.prefetch`
  (`.retry(attempt:)` on temporary failures would apply only in producer
  decoding; probe throws structured resolver/source/decode errors), inspects
  remote HEAD for `icy-metaint`/missing `Content-Length` and returns
  non-finite without opening a long-lived stream body; fixed remote Range
  sources/local files open only enough to configure AudioToolbox and query
  duration metadata (no full decode). It performs a fresh resolver/source
  check and is not cached/reused automatically. Player/mixer
  `probePCMEntry` reuses the already-opened hub metadata for an
  active/prefetched entry without another resolver/byte-source call; otherwise
  it delegates to `DabPCMReader.probe`.
- Probe errors are `DabPCMReaderError` (`invalidSource`, `resolverFailed`,
  `network`, `unsupportedFormat`, `decode`, etc.). Hosts can call probe first
  and skip standalone analysis of live/unbounded entries without relying on
  service metadata.

## Consequences

- Easier: prefetched long entries can be fully decoded once by the existing
  producer for analysis (no duplicate resolver/HTTP/decode) while playback
  later receives the exact PCM from the unchanged ring + spooled overflow;
  hosts can preflight finiteness/duration before choosing analysis.
- Harder: full-entry analysis-ahead writes temporary disk spool for decoded
  frames beyond ring capacity until playback consumes them or the producer is
  cancelled (bounded by entry length/disk space, cleaned on task completion or
  cancellation); producer-attached hubs retain up to playback ring capacity
  frames in memory (configured by `targetBufferDuration`) instead of a fixed
  two seconds; late full-entry attachment after history eviction starts at the
  retained window.

## Revisit if

- Disk spooling needs explicit size/quota controls or configurable temporary
  directory/location; add options/ADR.
- Hosts need multiple full-track readers attached after a producer already
  decoded ahead, requiring a persistent full-entry PCM spool/cache or
  re-decode policy.
- Probe needs to be reusable as the same session/source for the subsequent
  reader (avoiding resolver/HEAD duplication); that would require a preflight
  handle API and ownership rules.
