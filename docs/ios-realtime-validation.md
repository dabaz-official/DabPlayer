# iOS Real-Time Validation

- **Status:** initial physical-device validation recorded on iPhone 16 Pro
- **Date:** 2026-12-19
- **Scope:** hardware-backed `AVAudioEngine` real-time playback, AVAudioSession
  route/interruption coordinator, AirPods Bluetooth behavior, background/lock
  screen playback, gapless/effects/tap smoke, and initial Instruments captures
  on iOS. The validation host is a local standalone app project outside the
  DabPlayer library repository; no host UI or validation fixtures were added to
  the library target.

## Device and host setup

- Device: **DabPhone 16 Pro** (iPhone 16 Pro, product type `iPhone17,1`),
  iOS **27.3** (build `24C5049f`), USB connected, Developer Mode enabled
- Host machine: MacBook Pro (Apple Silicon `arm64`), macOS 27.2.1 (build
  `26B131`), Xcode 27.2 (build `27B52`)
- Validation host: standalone SwiftUI app importing the local DabPlayer package,
  using `DabPlayerConfiguration(startupBufferDuration: 0.05,
  targetBufferDuration: 1.0, outputSampleRate: nil)` in real-time mode,
  bundling synthetic fixtures plus a local 92.05 s 320 kbps stereo MP3 for
  manual Bluetooth listening.
- Host audio-session setup: `AVAudioSession` category `.playback`, mode
  `.default`, `setActive(true)`; `DabAudioSessionCoordinator(player:
  autoPauseOnInterruption: true, autoResumeAfterInterruption: true,
  pauseOnOldDeviceUnavailable: false)` observing interruptions/route changes.
  `Info.plist` includes `UIBackgroundModes: [audio]` for background playback.

## Automated/in-host smoke results

| Check | Result |
|---|---|
| Local MP3 `pair_a_lame.mp3` | `playing`, duration 0.5 s, `queueEnded` once, 0 failures; start-to-playing ~148 ms on device speaker launch |
| Local M4A `pair_a.m4a` | `playing`, duration 0.5 s, `queueEnded` once, 0 failures; startup ~46 ms |
| Local FLAC `pair_a.flac` | `playing`, duration 0.5 s, `queueEnded` once, 0 failures; startup ~43 ms |
| `markers_3s.flac` transport | pause/resume/seek: paused progress drift 0.0 s, resumed progress delta 0.277 s after 350 ms, seek to 1.5 s landed at 1.5 s, completed with 0 failures |
| Gapless queue (`pair_a.flac` → `pair_b.flac`) | `playedA=true`, `switchedToB=true`, `stopped=true`, entry events `["ext-a", "ext-b", nil]`, elapsed ~1.458 s, 0 failures — PASS |
| Live EQ + custom `AVAudioUnit` + audio tap (`markers_3s.flac`) | live EQ gain change -3 → -9 dB stayed `playing`; custom `AVAudioUnitEQ` gain -3 → -6 dB stayed `playing`; tap 30 callbacks / 144,000 frames / peak 0.399; 0 failures — PASS |

First smoke run was `SMOKE_RESULT PASS failures=[]`; extended smoke was
`EXTENDED_RESULT PASS failures=[]` (both run with AirPods Pro A2DP 48 kHz as
the active route when applicable).

## Interactive Bluetooth and AVAudioSession results (AirPods Pro)

The manual session played the local 92.05 s stereo MP3 (`Lu.mp3`) loop on the
iPhone. Log input came from the validation host console plus the
`DabAudioSessionCoordinator` callbacks; no failure events were emitted across
the session.

| Action | Coordinator / route observation | Playback outcome |
|---|---|---|
| Launch on iPhone, AirPods connected | `ROUTE_CHANGE newDeviceAvailable`, route `Speaker@48000 → BluetoothA2DPOutput:DabPods Pro@48000` | `playing`, 0 failures |
| Remove both AirPods from ears | `ROUTE_CHANGE oldDeviceUnavailable`, route → `Speaker:Speaker@48000` | remained `playing` and routed to speaker (`pauseOnOldDeviceUnavailable = false`) |
| Wear AirPods again | `ROUTE_CHANGE newDeviceAvailable`, route → `BluetoothA2DPOutput:DabPods Pro@48000` | remained `playing`, music continued |
| Put both AirPods back in charging case, close lid | `ROUTE_CHANGE oldDeviceUnavailable`, route → `Speaker:Speaker@48000` | remained `playing`, no failure |
| Reopen case and wear AirPods | `ROUTE_CHANGE newDeviceAvailable`, route → `BluetoothA2DPOutput:DabPods Pro@48000` | remained `playing`, music continued |
| Siri invocation (ask a quick question, dismiss) | No interruption notification and no `paused` state; only normal loop-entry logs | remained `playing`; system ducking lowered volume while Siri spoke and restored it (no app-level pause/volume change) |
| Incoming/answered FaceTime audio call | `STATE paused` then `INTERRUPTION began`; route showed `BluetoothHFP:DabPods Pro@48000` during call; after hang-up `ROUTE_CHANGE categoryChange` returned to `BluetoothA2DPOutput:DabPods Pro@48000`, then `STATE playing` / `INTERRUPTION ended(shouldResume: true)` | auto-paused during interruption, auto-resumed after call; 0 failures |
| Lock screen / background 5–10 s | No interruption or failure events; host stdout stopped while backgrounded | audio continued on AirPods per listener; unlock returned to `playing` with route/state intact |
| Locked-phone launch retry | `devicectl` returned `Locked` when phone screen was off; launch succeeded after unlock | expected device security behavior, not an app error |

## Instruments captures (device)

- **Time Profiler:** 6.8 s capture launched directly on the iPhone with
  `--auto-play` succeeded. `ProcessCPUUsage` for `DabPlayerValidation` had 603
  10 ms buckets with mean ~11.8% and median 0% (steady 1 s bins ~8–9% mean,
  max bucket ~90%; launch bin mean ~26%, max ~260%); no `potential-hangs` rows
  were exported.
- **Audio System Trace:** 6.83 s capture succeeded and exported raw HAL I/O
  cycle data (428 KB), but per-client `audio-hal-client-io-cycle` tables were
  empty for this Bluetooth capture, so per-callback client audio load could not
  be derived from the trace.
- **Allocations / Leaks:** both templates ended with Instruments
  `Timeline modification failed -- dylibs overlap by 0x164000` for
  `/usr/lib/dyld` on both Debug and Release builds (Xcode 27.2 host with iOS
  27.3 device). No allocation/leak timeline data was produced; rerun with
  matching Xcode/device support or a later toolchain is required. Render-callback
  allocation freedom therefore remains verified by code inspection and
  ThreadSanitizer ring tests, not by an on-device Instruments allocation trace.

## What is validated on iOS

- Real-time local playback of MP3, AAC/M4A, and FLAC on physical iPhone
  hardware with exact expected durations and normal completion.
- Pause/resume, seek, gapless queue preload/handoff, live EQ updates, custom
  `AVAudioUnit` insertion/parameter updates, and audio-tap delivery on device.
- AirPods Pro A2DP 48 kHz route acquisition, ear-removal/wear route changes,
  case-lid disconnect/reconnect, and automatic return to A2DP after HFP call
  interruption; coordinator route/interruption callbacks fired as expected and
  playback state/progress survived.
- Coordinator automatic pause on real interruption and auto-resume when the
  system provided `shouldResume: true`; Siri ducking leaves state `playing`.
- Background/lock-screen playback with `UIBackgroundModes: audio` and active
  `.playback` session.
- Basic Time Profiler capture on device confirms normal app CPU behavior and no
  exported hang rows during auto-playback.

## Remaining / not validated on iOS

- On-device Instruments **Allocations/Leaks** and per-client Audio System Trace
  callback load need a matching Xcode/device OS toolchain; first attempt on
  Xcode 27.2 + iOS 27.3 hit the dyld-overlap timeline limitation.
- Only iOS 27.3 on iPhone 16 Pro was tested; deployment target iOS 15 runtime
  behavior, other iPhone/iPad hardware, and iOS Simulator runtime audio were
  not tested.
- Only AirPods Pro was tested; other Bluetooth devices/codecs, route switching
  with multiple simultaneous routes, physical volume/output quality, and
  spatial-audio/Personalized Spatial Audio behavior remain unvalidated.
- Long-duration background/foreground soak, battery/thermal/memory growth,
  real network streaming/ICY on device, and interruption combinations
  (FaceTime video, Siri + route changes, media-services reset) remain open.
- The local 92 s listening track and validation-host bundle are local-only and
  are not committed to the DabPlayer repository.
