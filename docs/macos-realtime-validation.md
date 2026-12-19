# macOS Real-Time Validation

- **Status:** recorded for the built-in macOS speakers and a connected
  Bluetooth AirPods Pro output route on this host
- **Date:** 2026-12-19
- **Scope:** hardware-backed `AVAudioEngine` real-time playback, pause/resume,
  seek, gapless entry timing, effects/tap/rate smoke, local-HTTP remote
  playback, mid-playback output-route switching, and stereo/spatial-audio
  behavior on macOS. iOS device and AirPlay validation are separate future
  work.

## Host and command

- MacBook Pro (Apple Silicon `arm64`), macOS 27.2.1 (build `26B131`)
- Recorded output routes:
  - **MacBook Pro Speakers**, built-in, 2 channels, 44,100 Hz, default output
    at the first run
  - **AirPods Pro** over Bluetooth, 2 output channels, 48,000 Hz, default
    system output at the Bluetooth run (macOS reported the input side at
    24,000 Hz; the player is output-only and did not open the microphone)
- Output format used by the player in both runs: hardware-native stereo
  non-interleaved Float32 PCM selected automatically from the default output
  route (no explicit `outputSampleRate`)
- Command:

```sh
./Scripts/macos-realtime-validate.sh
```

The script prints `sw_vers`, architecture, `system_profiler SPAudioDataType`,
sets `DABPLAYER_MAC_REALTIME_VALIDATION=1`, and runs
`swift test --filter MacRealtimeValidationTests`. Without the environment
variable those eight tests are skipped by default so the normal automated
suite stays hardware-independent.

## Results — built-in speakers (44.1 kHz, baseline run)

The six baseline hardware-backed tests passed with 0 failures and no
`PlayerError` events. Payload output was audible on the built-in speakers
during the run (levels were not calibrated or recorded externally). The
route-switch and stereo-pan probes below were added after this baseline run.

| Check | Measured result |
|---|---|
| Local FLAC real-time playback (`markers_3s.flac`, 3.0 s) | start-to-playing 7.0 ms; 1 s sample pacing drift -6.9 ms; sampled underrun count 0; last progress lag -92.9 ms (within the ~125 ms progress timer cadence); playing-to-stopped 3.048 s; final progress 3.0 s; `queueEnded` once |
| Pause/resume (`markers_3s.flac`) | `pause()` call 19.4 ms; `resume()` call 13.0 ms; progress drift over 350 ms paused wait 0.0 ms; progress advanced 209 ms during a 300 ms post-resume wait (timer cadence) |
| Seek while playing (`markers_3s.flac`, seek to 1.5 s) | seek-to-playing 20.1 ms; `currentTime` at post-seek playing 1.5 s; post-seek wait to completion 1.596 s; no failures |
| Gapless two-entry FLAC queue (`pair_a.flac` → `pair_b.flac`, 0.5 s each) | entry-change event delta 0.625 s (0.5 s audio boundary + one ~125 ms main-actor reconciliation tick); first-entry event to stopped 1.148 s; launch to stopped 1.154 s; `queueEnded` once |
| Effects/tap/rate real-time smoke (`markers_3s.flac`) | live non-structural EQ band update remained playing; `rate` 1.25 → 1.0 structural graph rewire remained playing; tap delivered 10 callbacks / 44,100 frames / peak 0.399; no failures |
| Local-HTTP remote FLAC (`pair_a.flac`, server throttled to 32,000 B/s) | start-to-playing 282.4 ms; total wall 0.905 s; reported duration 0.5 s; `queueEnded` once; no failures |

## Results — Bluetooth AirPods Pro (48 kHz, baseline run)

The six baseline hardware-backed tests passed with 0 failures and no
`PlayerError` events on the Bluetooth route. The player automatically used
48,000 Hz output from the Bluetooth default device.

| Check | Measured result |
|---|---|
| Local FLAC real-time playback (`markers_3s.flac`, 3.0 s) | start-to-playing 11.1 ms; 1 s sample pacing drift -8.3 ms; sampled underrun count 0; last progress lag -21.3 ms; playing-to-stopped 3.083 s; final progress 3.0 s; `queueEnded` once |
| Pause/resume (`markers_3s.flac`) | `pause()` call 29.1 ms; `resume()` call 52.7 ms (Bluetooth route restart is slower than built-in; a second run showed resume ~12 ms, so call latency varies); progress drift over 350 ms paused wait 0.0 ms; progress advanced 384 ms during a 400 ms post-resume wait |
| Seek while playing (`markers_3s.flac`, seek to 1.5 s) | seek-to-playing 74.8 ms; `currentTime` at post-seek playing 1.5 s; post-seek wait to completion 1.466 s; no failures |
| Gapless two-entry FLAC queue (`pair_a.flac` → `pair_b.flac`, 0.5 s each) | entry-change event delta 0.604 s (0.5 s audio boundary + one ~125 ms reconciliation tick); first-entry event to stopped 1.046 s; launch to stopped 1.077 s; `queueEnded` once |
| Effects/tap/rate real-time smoke (`markers_3s.flac`) | live non-structural EQ band update remained playing; `rate` 1.25 → 1.0 structural graph rewire remained playing; tap delivered 10 callbacks / 48,000 frames / peak 0.399; no failures |
| Local-HTTP remote FLAC (`pair_a.flac`, server throttled to 32,000 B/s) | start-to-playing 297.9 ms; total wall 0.922 s; reported duration 0.5 s; `queueEnded` once; no failures |

## Route switching during playback (latest AirPods Pro run)

`testRealtimeRouteSwitchDuringPlayback` starts on built-in speakers with a
15 s marker MP3 entry, active EQ band, and audio tap, switches the macOS
default output to AirPods Pro while playing, waits for the engine to recover
and advance at least 0.1 s of source frames, switches back to built-in speakers
while still playing, and restores the original default output.

Before the fix discovered by this validation, the system stopped
`AVAudioEngine` and posted `AVAudioEngineConfigurationChange`; the player state
stayed `.playing` but `framesRead`, `currentTime`, and tap callbacks froze
silently with no failure event. `PlaybackEngine` now observes configuration
changes, tracks intended running state, and restarts the engine on the new
route (with bounded retries) only when playback was meant to be running; paused
or stopped sessions are not auto-resumed. The source graph keeps its configured
PCM format and the output node handles hardware sample-rate conversion.

Latest AirPods Pro run (all 8 hardware tests passed, 0 failures):

| Switch | Measured result |
|---|---|
| Built-in speakers (44.1 kHz) → AirPods Pro (48 kHz) while playing | route-switch call to 0.1 s of resumed source frames 652.6 ms; observed configuration-change notification to resumed frames 174.7 ms |
| AirPods Pro → built-in speakers while playing | route-switch call to resumed frames 679.6 ms; observed configuration-change notification to resumed frames 163.7 ms |
| Continuity/state | player stayed `.playing` throughout; EQ band and audio tap remained active; tap callbacks increased; `currentTime` reached 1.064 s before stop; 0 failures; 3 configuration-change notifications including restoring AirPods after stop |

The OS route transition introduces a real audible gap (hundreds of
milliseconds); route switching is recovery, not sample-continuous playback.

## AirPods stereo and spatial-audio behavior

- **Stereo probe:** `testRealtimeStereoSpatialProbe` plays
  `stereo_pan.flac` (4 s, 44.1 kHz stereo synthetic tones) on the current
  default output: 1 s left-only 440 Hz, 1 s right-only 660 Hz, 1 s dual
  440/660, 1 s swapped. On AirPods Pro at 48 kHz the output tap observed 41
  callbacks / 196,800 frames, 44,600 left-only frames, 44,560 right-only
  frames, 81,280 dual frames, and peak 0.35 on both channels, with 0 failures.
  This objectively verifies stereo channel separation and hardware-rate
  output through the player graph; the sequence is also an audible left/right
  probe for a listener.
- **Spatial/Personalized Spatial Audio boundary:** DabPlayer's graph is a
  stereo `AVAudioSourceNode` → optional effects → mixer path and does not use
  `AVAudioEnvironmentNode` or any spatial preference API. On macOS the
  `AVAudioSession` spatial-playback preference/property APIs are unavailable
  (`AVAudioSession` spatial APIs are iOS/visionOS-scoped), and CoreAudio
  exposes the AirPods route as a 2-channel output without an app-level
  Personalized Spatial Audio toggle or HRTF profile. Apple exposes Spatial
  Audio per supported app/content on Apple silicon Macs (menu bar AirPods icon
  or Control Center Sound); a generic stereo `AVAudioEngine` validation
  harness is not guaranteed to be treated as spatial-capable content, so this
  probe verifies ordinary stereo playback rather than macOS Spatial Audio.
- **Subjective listening:** automated tests cannot hear or judge
  spatialization, head tracking, personalized HRTF, timbre, or stereo
  centering. The stereo probe provides audible left-only/right-only/dual/swapped
  segments for a listener on AirPods Pro; subjective confirmation remains a
  manual listening check. Note that macOS reports an AirPods input side at
  24 kHz; DabPlayer is output-only and did not open the microphone.

## Interactive real-file Bluetooth session (AirPods Pro)

A manual listening session played a local 92.05 s, 320 kbps stereo MP3
(`Lu.mp3`) through the public real-time `DabPlayer` on AirPods Pro (Bluetooth,
48 kHz default output, volume 0.8, single-track loop). The temporary command
harness and logs were removed after the session; route/state observations and
listener confirmations were recorded. Playback stayed in `playing` (or the
explicitly requested `paused` state) with `failures=0` across every transition.

| Interactive check | Observed result |
|---|---|
| Pause / resume | paused at ~21.56 s and later ~42.19 s; resume continued from the same position; each pause call took effect within ~30 ms in the harness log |
| Seek while playing | seek to 60.0 s and back to 20.0 s produced `playing → buffering → playing` in ~57 ms and ~74 ms respectively, with progress at the target and no failure |
| Remove both AirPods (not placed in case) while playing | system route changed `AirPods@48000 → MacBook Pro Speakers@44100`; player stayed `playing`, progress continued, `failures=0` |
| Wear AirPods again | system route automatically returned to `DabPods Pro@48000`; music continued and progress advanced, no manual route operation |
| Bluetooth Off while playing | route changed to `MacBook Pro Speakers@44100`; playback continued normally, `failures=0` |
| Bluetooth On | AirPods reconnected; route returned to `DabPods Pro@48000`; music continued, `failures=0` |
| Pause, then remove / wear AirPods | paused at 12.877 s: removing AirPods switched route to built-in speakers while state remained `paused` and progress stayed exactly 12.877 s with no auto-resume; wearing them returned route to AirPods while still paused; explicit resume continued from 12.877 s |
| Live volume change | `0.8 → 0.3` was immediately audibly quieter per listener; restoring `0.8` restored level; no failure |
| Live rate change | `1.0 → 1.25` was audibly faster with natural pitch and no stutter/dropout per listener; restoring `1.0` returned to normal speed; no failure |
| Discord voice room (HFP switch) | joining a Discord voice room switched AirPods output from 48 kHz to 24 kHz (Bluetooth input/output both reported 24 kHz); music remained audible while playing with clearly lower quality and no pops, `failures=0`. Leaving the room automatically restored AirPods 48 kHz output with clear audio and continued progress |

The session ran for roughly 19 minutes of repeated playback and route/voice
operations without failure events, but it was not a dedicated memory/CPU/battery
soak and no Instruments capture was taken.

## What is validated

- The public real-time `DabPlayer` path starts the `AVAudioEngine` source-node
  graph on real macOS default output devices (built-in 44.1 kHz speakers and
  Bluetooth 48 kHz AirPods Pro), automatically selects the hardware-native
  output sample rate, and consumes ring frames at the hardware clock rate with
  no sampled render underruns during steady playback.
- Pause, resume, and seek requests complete through real hardware playback and
  lead to normal completion and final progress reporting.
- A two-entry FLAC queue preloads and switches through the real-time router;
  the entry-change event is delivered within one progress-tick window of the
  sample-accurate boundary already verified by manual-rendering tests.
- Gapless playback works on the tested 48 kHz Bluetooth route with event timing
  inside the same reconciliation-tick tolerance as the 44.1 kHz built-in route.
- Live EQ parameter updates, structural rate rewiring, the mixed-output audio
  tap, and local-HTTP remote streaming work against real hardware without
  failure events.
- Mid-playback default-output switching between built-in 44.1 kHz speakers and
  48 kHz Bluetooth AirPods Pro recovers automatically after
  `AVAudioEngineConfigurationChange`, retaining playing state, EQ, and audio
  tap; the engine restarts on the new route with a real acoustic gap.
- Stereo channel separation reaches the AirPods output path (left-only,
  right-only, dual, swapped probe frames verified at the mixer tap); system
  spatialization/personalization remains outside DabPlayer control.
- An interactive real-file AirPods session confirmed ear-removal/wear route
  switches, Bluetooth off/on, paused-state route changes without auto-resume,
  live volume and rate changes, and Discord HFP 48 kHz ↔ 24 kHz switching all
  preserve playback state/progress with no failure events.

## Not yet validated

- **Subjective listening / spatial audio:** no automated check can confirm
  perceived AirPods timbre, stereo centering, Spatial Audio spatialization,
  head tracking, or Personalized Spatial Audio; those depend on system/AirPods
  settings and require a listener. No external microphone recording or
  level calibration was performed; real-time event timing is not an
  audio-sample capture test (sample-accurate PCM is covered by offline
  manual-rendering tests).
- **iOS physical device and system integration:** `AVAudioSession` interruption
  and route notifications, iOS hardware real-time pacing, and iOS device
  render-callback behavior remain unvalidated.
- **Other hardware routes and failures:** USB/headphone routes, physical
  AirPods case-lid disconnection, a literal no-output-device macOS unplug
  scenario, incoming call/FaceTime HFP transitions beyond Discord voice chat,
  multi-route behavior, and AirPlay 2 remain unvalidated. Restart failure after
  the bounded retry budget or structural graph rewire is now covered by the
  default `RouteFailureTests` using an injected start-failure seam: facade
  transitions to `.failed(.audioOutput)` with message
  `Audio output route is unavailable` and cancels active rings. Bluetooth call
  latency varied between runs; no RF interference, codec, or battery/power
  measurements were taken.
- **Instruments allocation/retain audit:** the render callback remains
  lock-free and allocation-free by code inspection and the lock-free C ring is
  covered by ThreadSanitizer tests, but a dedicated Instruments Allocations /
  Leaks audit of the live render callback path was not completed in this run.
- **Rate and stress limits:** `rate != 1.0` audio accuracy/latency/gapless
  behavior was smoke-tested only for state/tap continuity; long-duration soak,
  CPU/energy/thermal measurements, memory growth, and network-starvation
  underrun recovery on real hardware remain follow-ups.
