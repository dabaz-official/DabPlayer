#ifndef CDabPlayerMix_h
#define CDabPlayerMix_h

#include <stddef.h>
#include <stdint.h>

#include "CDabPlayerRing.h"

#ifdef __cplusplus
extern "C" {
#endif

/// Multi-deck mixer state. One render callback mixes every registered deck
/// into a single stereo bus with per-frame, per-deck gain evaluation. All
/// functions called from the render thread are lock-free and allocation-free.
typedef struct DRMixBus DRMixBus;
typedef struct DRMixDeck DRMixDeck;
typedef struct DRMixTimeline DRMixTimeline;
typedef struct DRGainSchedule DRGainSchedule;
typedef struct DRRateSchedule DRRateSchedule;
typedef struct DRRateRamp DRRateRamp;
typedef struct DRFilterSchedule DRFilterSchedule;

typedef struct {
    int64_t frame;
    float gain;
} DRGainPoint;

DRMixBus *DRMixBusCreate(int maximumDecks);
void DRMixBusDestroy(DRMixBus *bus);
void DRMixBusSetDeck(DRMixBus *bus, int slot, DRMixDeck *deck);

/// Mixes all active decks into planar stereo output buffers owned by the
/// caller. The buffers are overwritten (cleared first). `hostTime` is in the
/// same monotonic seconds domain as mach_absolute_time/CACurrentMediaTime.
void DRMixBusRender(
    DRMixBus *bus,
    float *left,
    float *right,
    size_t frameCount,
    double hostTime,
    double sampleRate
);

void DRMixBusSetMasterGain(DRMixBus *bus, float gain);
void DRMixBusSetDeclickFrames(DRMixBus *bus, uint32_t frames);

uint64_t DRMixBusFramesRendered(const DRMixBus *bus);
/// Incremented at the start of every render callback. Used by the owner to
/// safely retire replaced timeline and gain-schedule allocations.
uint64_t DRMixBusRenderGeneration(const DRMixBus *bus);
int DRMixBusLastRenderUnderrun(const DRMixBus *bus);

DRMixTimeline *DRMixTimelineCreate(DRPCMRingBuffer *ring, int64_t baseFrame);
void DRMixTimelineDestroy(DRMixTimeline *timeline);

DRGainSchedule *DRGainScheduleCreate(size_t pointCount);
void DRGainScheduleSetPoint(
    DRGainSchedule *schedule,
    size_t index,
    int64_t frame,
    float gain
);
void DRGainScheduleDestroy(DRGainSchedule *schedule);

/// Sorted immutable playback-rate steps keyed by absolute mixed-bus output
/// frame. The render callback applies the latest step whose bus frame is at or
/// before the output frame being rendered.
DRRateSchedule *DRRateScheduleCreate(size_t pointCount);
void DRRateScheduleSetPoint(
    DRRateSchedule *schedule,
    size_t index,
    int64_t busFrame,
    float rate
);
void DRRateScheduleDestroy(DRRateSchedule *schedule);

/// Immutable per-deck continuous linear playback-rate ramp over the absolute
/// mixed-bus frame interval startBusFrame...endBusFrame. At startBusFrame the
/// effective rate is startRate, between endpoints it interpolates linearly per
/// output frame, and at/after endBusFrame endRate holds. Rates are clamped to
/// 0.25...4.0 with non-finite values mapped to 1.0. A degenerate ramp with
/// endBusFrame <= startBusFrame applies endRate as a step at startBusFrame.
DRRateRamp *DRRateRampCreate(
    int64_t startBusFrame,
    int64_t endBusFrame,
    float startRate,
    float endRate
);
void DRRateRampDestroy(DRRateRamp *ramp);

/// Sorted immutable per-deck low-pass filter automation schedule keyed by
/// absolute mixed-bus output frame. Each point is either an explicit bypass
/// with a short internal wet/dry smoothing window or a finite cutoff in Hz.
/// Set points in ascending busFrame order, then call Finalize once before
/// publishing the schedule to a render callback.
DRFilterSchedule *DRFilterScheduleCreate(size_t pointCount);
void DRFilterScheduleSetPoint(
    DRFilterSchedule *schedule,
    size_t index,
    int64_t busFrame,
    int isBypassed,
    float cutoffHz
);
void DRFilterScheduleFinalize(DRFilterSchedule *schedule);
void DRFilterScheduleDestroy(DRFilterSchedule *schedule);

DRMixDeck *DRMixDeckCreate(double sampleRate);
void DRMixDeckDestroy(DRMixDeck *deck);
DRPlayerClock *DRMixDeckClock(const DRMixDeck *deck);

/// Swaps the active timeline and hard-resets render-side transport state
/// (immediate silence; use for load/seek/release). Returns the previous
/// timeline pointer so the owner can retire it safely.
DRMixTimeline *DRMixDeckReplaceTimelineAndReset(
    DRMixDeck *deck,
    DRMixTimeline *timeline
);

/// Requests playback. `startBusFrame` is the absolute mixed-bus output frame
/// at which the deck starts consuming from its ring (use the current bus frame
/// for immediate start).
void DRMixDeckSetPlayingRequest(
    DRMixDeck *deck,
    int playing,
    int64_t startBusFrame
);

void DRMixDeckSetScalarGain(DRMixDeck *deck, float gain);
/// Publishes an immutable gain schedule (or NULL for scalar gain). Returns the
/// previous schedule pointer for safe retirement by the owner.
DRGainSchedule *DRMixDeckSetSchedule(DRMixDeck *deck, DRGainSchedule *schedule);
/// Sets the scalar per-deck playback rate (clamped 0.25...4.0).
void DRMixDeckSetPlaybackRate(DRMixDeck *deck, float rate);
/// Publishes an immutable bus-frame-scheduled rate schedule (or NULL).
/// Returns the previous schedule pointer for safe retirement by the owner.
DRRateSchedule *DRMixDeckSetRateSchedule(
    DRMixDeck *deck,
    DRRateSchedule *schedule
);
/// Publishes an immutable continuous playback-rate ramp (or NULL to clear).
/// Returns the previous ramp pointer for safe retirement by the owner.
DRRateRamp *DRMixDeckSetRateRamp(
    DRMixDeck *deck,
    DRRateRamp *ramp
);
/// Publishes an immutable bus-frame filter schedule (or NULL for exact
/// bypass). Returns the previous schedule pointer for safe retirement.
DRFilterSchedule *DRMixDeckSetFilterSchedule(
    DRMixDeck *deck,
    DRFilterSchedule *schedule
);
/// Media/source timeline position in frames relative to the current ring
/// anchor, updated lock-free by the render callback.
double DRMixDeckMediaPositionFrames(const DRMixDeck *deck);
void DRMixDeckSetDeclickFrames(DRMixDeck *deck, uint32_t frames);

int DRMixDeckNaturalEnded(const DRMixDeck *deck);
int DRMixDeckConsuming(const DRMixDeck *deck);
int DRMixDeckLastRenderUnderrun(const DRMixDeck *deck);
uint64_t DRMixDeckResetGeneration(const DRMixDeck *deck);

#ifdef __cplusplus
}
#endif

#endif /* CDabPlayerMix_h */
