# macOS Real-Time Validation

- **Status:** recorded for the built-in macOS speakers and a connected
  Bluetooth AirPods Pro output route on this host
- **Date:** 2026-12-19
- **Scope:** hardware-backed `AVAudioEngine` real-time playback, pause/resume,
  seek, gapless entry timing, effects/tap/rate smoke, and local-HTTP remote
  playback on macOS. iOS device and AirPlay validation are separate future work.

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
variable those six tests are skipped by default so the normal automated suite
stays hardware-independent.

## Results — built-in speakers (44.1 kHz, representative run)

All six hardware-backed tests passed with 0 failures and no `PlayerError`
events. Payload output was audible on the built-in speakers during the run
(levels were not calibrated or recorded externally).

| Check | Measured result |
|---|---|
| Local FLAC real-time playback (`markers_3s.flac`, 3.0 s) | start-to-playing 7.0 ms; 1 s sample pacing drift -6.9 ms; sampled underrun count 0; last progress lag -92.9 ms (within the ~125 ms progress timer cadence); playing-to-stopped 3.048 s; final progress 3.0 s; `queueEnded` once |
| Pause/resume (`markers_3s.flac`) | `pause()` call 19.4 ms; `resume()` call 13.0 ms; progress drift over 350 ms paused wait 0.0 ms; progress advanced 209 ms during a 300 ms post-resume wait (timer cadence) |
| Seek while playing (`markers_3s.flac`, seek to 1.5 s) | seek-to-playing 20.1 ms; `currentTime` at post-seek playing 1.5 s; post-seek wait to completion 1.596 s; no failures |
| Gapless two-entry FLAC queue (`pair_a.flac` → `pair_b.flac`, 0.5 s each) | entry-change event delta 0.625 s (0.5 s audio boundary + one ~125 ms main-actor reconciliation tick); first-entry event to stopped 1.148 s; launch to stopped 1.154 s; `queueEnded` once |
| Effects/tap/rate real-time smoke (`markers_3s.flac`) | live non-structural EQ band update remained playing; `rate` 1.25 → 1.0 structural graph rewire remained playing; tap delivered 10 callbacks / 44,100 frames / peak 0.399; no failures |
| Local-HTTP remote FLAC (`pair_a.flac`, server throttled to 32,000 B/s) | start-to-playing 282.4 ms; total wall 0.905 s; reported duration 0.5 s; `queueEnded` once; no failures |

## Results — Bluetooth AirPods Pro (48 kHz, representative run)

All six hardware-backed tests passed with 0 failures and no `PlayerError`
events on the Bluetooth route. The player automatically used 48,000 Hz output
from the Bluetooth default device.

| Check | Measured result |
|---|---|
| Local FLAC real-time playback (`markers_3s.flac`, 3.0 s) | start-to-playing 11.1 ms; 1 s sample pacing drift -8.3 ms; sampled underrun count 0; last progress lag -21.3 ms; playing-to-stopped 3.083 s; final progress 3.0 s; `queueEnded` once |
| Pause/resume (`markers_3s.flac`) | `pause()` call 29.1 ms; `resume()` call 52.7 ms (Bluetooth route restart is slower than built-in; a second run showed resume ~12 ms, so call latency varies); progress drift over 350 ms paused wait 0.0 ms; progress advanced 384 ms during a 400 ms post-resume wait |
| Seek while playing (`markers_3s.flac`, seek to 1.5 s) | seek-to-playing 74.8 ms; `currentTime` at post-seek playing 1.5 s; post-seek wait to completion 1.466 s; no failures |
| Gapless two-entry FLAC queue (`pair_a.flac` → `pair_b.flac`, 0.5 s each) | entry-change event delta 0.604 s (0.5 s audio boundary + one ~125 ms reconciliation tick); first-entry event to stopped 1.046 s; launch to stopped 1.077 s; `queueEnded` once |
| Effects/tap/rate real-time smoke (`markers_3s.flac`) | live non-structural EQ band update remained playing; `rate` 1.25 → 1.0 structural graph rewire remained playing; tap delivered 10 callbacks / 48,000 frames / peak 0.399; no failures |
| Local-HTTP remote FLAC (`pair_a.flac`, server throttled to 32,000 B/s) | start-to-playing 297.9 ms; total wall 0.922 s; reported duration 0.5 s; `queueEnded` once; no failures |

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

## Not yet validated

- **Audible quality / device calibration:** no external microphone recording,
  speaker/headphone/Bluetooth comparative listening, or stereo gain/level
  calibration was performed; real-time event timing is not an audio-sample
  capture test (sample-accurate PCM is covered by offline manual-rendering
  tests).
- **iOS physical device and system integration:** `AVAudioSession` interruption
  and route notifications, iOS hardware real-time pacing, and iOS device
  render-callback behavior remain unvalidated.
- **Other hardware routes and route changes:** USB/headphone routes, switching
  between built-in and Bluetooth **while playback is active**, route
  sample-rate changes mid-stream, multi-route behavior, and AirPlay 2 remain
  unvalidated. Bluetooth call latency varied between runs; no RF interference,
  codec, or battery/power measurements were taken.
- **Instruments allocation/retain audit:** the render callback remains
  lock-free and allocation-free by code inspection and the lock-free C ring is
  covered by ThreadSanitizer tests, but a dedicated Instruments Allocations /
  Leaks audit of the live render callback path was not completed in this run.
- **Rate and stress limits:** `rate != 1.0` audio accuracy/latency/gapless
  behavior was smoke-tested only for state/tap continuity; long-duration soak,
  CPU/energy/thermal measurements, memory growth, and network-starvation
  underrun recovery on real hardware remain follow-ups.
