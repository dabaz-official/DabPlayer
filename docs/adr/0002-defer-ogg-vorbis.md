# 0002 — Defer Ogg Vorbis support

- **Status:** accepted
- **Date:** 2026-12-19

## Context

ADR 0001 sequences codec support deliberately: MP3 and AAC/M4A first, then
FLAC, with Ogg Vorbis evaluated after the core is stable. MP3, AAC/M4A, and
native FLAC are now implemented through system AudioToolbox callbacks;
FLAC is covered by fixture, local/remote, seek, and gapless tests (see
[`../flac-support.md`](../flac-support.md)).

Ogg Vorbis is different from the implemented formats:

- The current decoder path relies on `AudioFileOpenWithCallbacks` +
  `ExtAudioFileWrapAudioFileID` in system AudioToolbox. On the development
  host, `afconvert -hf` lists the Ogg container with a `vorb` data format, but
  an Ogg Vorbis encode probe failed (`ExtAudioFileSetProperty` `'fmt?'`), and
  system callback decode support across the deployment targets iOS 15+ and
  macOS 13+ has not been established. Availability on a newer local macOS
  version would not by itself be a valid contract for older targets.
- The project rule is to default to system frameworks. Adding a third-party
  codec (for example libogg/libvorbis or a Swift wrapper) requires an ADR with
  a recorded reason and introduces dependency, license, binary-size,
  maintenance, Swift 6 concurrency, and real-time decode considerations.
- If system AudioToolbox cannot decode Ogg Vorbis on all supported targets, a
  production solution would need a separate custom decode path (demuxing,
  trimming, seek, resampling, buffering, gapless, and remote range behavior)
  instead of extending the existing AudioToolbox PCM decoder with one more
  type hint. That is a larger architectural step than adding the FLAC hint.
- Real-device validation of existing playback, gapless handoff, interruption,
  and AirPlay behavior is still the main unverified risk area. Ogg Vorbis has
  no concrete host requirement recorded for the current milestone.

## Decision

- Defer Ogg Vorbis support for now. Do not add Ogg Vorbis demux/decode code or
  a third-party codec dependency in this phase.
- Keep the supported-format contract at MP3 (MPEG Layer III), AAC/M4A, and
  native `.flac` through system AudioToolbox. Do not advertise or test Ogg
  Vorbis as supported merely because a newer local OS may expose partial
  system codec support.
- Focus current work on stabilizing and validating the existing formats and
  real-time behavior rather than adding another codec path.
- Record a new decision before adding any Ogg Vorbis dependency or custom
  decoder implementation.

## Consequences

- Easier: the core stays system-framework-only with no new third-party
  licensing, packaging, or security surface; maintenance and real-time behavior
  remain concentrated on the existing AudioToolbox path.
- Harder: hosts that need Ogg Vorbis must transcode to a supported format or
  wait for a future decision; the feature gap versus a broad format matrix
  remains. If Ogg Vorbis is added later, the dependency or custom decode work
  starts from a clean decision point.

## Revisit if

- A concrete host product requirement for Ogg Vorbis playback or streaming is
  added to the roadmap.
- System AudioToolbox is verified to decode Ogg Vorbis through the callback
  `AudioFile` path on all supported deployment targets, with fixtures covering
  trimming, seek, resampling, and gapless behavior. In that case update this
  ADR and add tests before claiming or documenting support.
- A third-party codec is proposed: evaluate license, security, maintenance,
  binary size, Swift 6 integration, and real-time decode behavior in a bounded
  spike, then supersede this ADR with a dependency decision before introducing
  it into the production package.
