#include "CDabPlayerMix.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define DR_DECK_FIFO_CAPACITY 4096u
#define DR_DECK_FIFO_MASK (DR_DECK_FIFO_CAPACITY - 1u)
#define DR_STRETCH_HOP 256u
#define DR_STRETCH_WINDOW (DR_STRETCH_HOP * 2u)
#define DR_STRETCH_SEARCH 128
#define DR_STRETCH_SCRATCH (DR_STRETCH_WINDOW + (2u * DR_STRETCH_SEARCH))
#define DR_PLAYBACK_RATE_MIN 0.25f
#define DR_PLAYBACK_RATE_MAX 4.0f
#define DR_FILTER_SMOOTHING_FRAMES 128u
#define DR_FILTER_CUTOFF_MIN 20.0f
#define DR_FILTER_CUTOFF_MAX 20000.0f
#define DR_PI 3.14159265358979323846

struct DRMixTimeline {
    DRPCMRingBuffer *ring;
    int64_t baseFrame;
};

struct DRGainSchedule {
    size_t pointCount;
    DRGainPoint points[];
};

typedef struct {
    int64_t busFrame;
    float rate;
} DRRatePoint;

struct DRRateSchedule {
    size_t pointCount;
    DRRatePoint points[];
};

struct DRRateRamp {
    int64_t startBusFrame;
    int64_t endBusFrame;
    double startRate;
    double endRate;
};

typedef struct {
    int64_t busFrame;
    uint32_t isBypassed;
    double cutoffHz;
    double logCutoff;
    int64_t runStartBusFrame;
    int64_t nextBypassBusFrame;
} DRFilterPoint;

struct DRFilterSchedule {
    size_t pointCount;
    DRFilterPoint points[];
};

struct DRMixDeck {
    double sampleRate;
    DRPlayerClock *clock;
    float *fifoLeft;
    float *fifoRight;
    float hann[DR_STRETCH_HOP];

    _Atomic(DRMixTimeline *) timeline;
    _Atomic(DRGainSchedule *) schedule;
    _Atomic(DRRateSchedule *) rateSchedule;
    _Atomic(DRRateRamp *) rateRamp;
    _Atomic(DRFilterSchedule *) filterSchedule;
    _Atomic(uint32_t) scalarGainBits;
    _Atomic(uint32_t) playbackRateBits;
    _Atomic(uint32_t) requestedPlaying;
    _Atomic(uint32_t) resetGeneration;
    _Atomic(int64_t) startBusFrame;
    _Atomic(uint32_t) declickFrames;

    _Atomic(uint32_t) naturalEnded;
    _Atomic(uint32_t) consuming;
    _Atomic(uint32_t) lastUnderrun;
    _Atomic(uint64_t) mediaPositionBits;

    // Render-thread-local transport and gain state.
    int initialized;
    uint64_t seenResetGeneration;
    int forceScheduleReload;
    int scalarNeedsInit;
    uint32_t seenScalarBits;
    DRGainSchedule *seenSchedule;
    size_t scheduleIndex;
    int scheduleActivated;
    int scheduleIndexValid;
    int wasRequested;
    int consumingLocal;
    int rampActive;
    int stoppingFade;
    float appliedGain;
    float rampFrom;
    uint32_t rampElapsed;
    uint32_t rampDuration;

    // Render-thread-local playback-rate schedule state.
    DRRateSchedule *seenRateSchedule;
    size_t rateScheduleIndex;
    int rateScheduleValid;
    int rateScheduleHasApplied;
    float rateScheduleRate;
    double lastEffectiveRate;

    // Render-thread-local input FIFO.
    uint32_t fifoCount;
    uint64_t fifoBase;

    // Render-thread-local WSOLA time-stretch state.
    int stretchEngaged;
    int stretchHasGrain;
    uint32_t outBlockPos;
    uint32_t outBlockCount;
    float outBlockLeft[DR_STRETCH_HOP];
    float outBlockRight[DR_STRETCH_HOP];
    float prevTailRawLeft[DR_STRETCH_HOP];
    float prevTailRawRight[DR_STRETCH_HOP];
    double mediaOffset;

    // Render-thread-local low-pass filter state (per channel). Bypassed paths
    // skip state processing entirely.
    int filterWasActive;
    int filterHasCoeffs;
    double filterLastCutoff;
    double filterB0;
    double filterB1;
    double filterB2;
    double filterA1;
    double filterA2;
    double filterZL1;
    double filterZL2;
    double filterZR1;
    double filterZR2;
};

struct DRMixBus {
    int maximumDecks;
    _Atomic(DRMixDeck *) *decks;
    _Atomic(uint64_t) framesRendered;
    _Atomic(uint64_t) renderGeneration;
    _Atomic(uint32_t) lastUnderrun;
    _Atomic(uint32_t) masterGainBits;
    _Atomic(uint32_t) declickFrames;

    // Render-thread-local master gain ramp state.
    int masterInitialized;
    float masterGainCurrent;
    float masterGainFrom;
    float masterGainTarget;
    uint32_t masterRampElapsed;
    uint32_t masterRampDuration;
};

static uint32_t float_to_bits(float value) {
    uint32_t bits = 0;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static float bits_to_float(uint32_t bits) {
    float value = 0;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static uint64_t double_to_bits(double value) {
    uint64_t bits = 0;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static double bits_to_double(uint64_t bits) {
    double value = 0;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static float sanitize_gain(float gain) {
    if (!isfinite(gain)) {
        return 1.0f;
    }
    if (gain < 0.0f) {
        return 0.0f;
    }
    if (gain > 1.0f) {
        return 1.0f;
    }
    return gain;
}

static float sanitize_rate(float rate) {
    if (!isfinite(rate)) {
        return 1.0f;
    }
    if (rate < DR_PLAYBACK_RATE_MIN) {
        return DR_PLAYBACK_RATE_MIN;
    }
    if (rate > DR_PLAYBACK_RATE_MAX) {
        return DR_PLAYBACK_RATE_MAX;
    }
    return rate;
}

static float eval_schedule(DRMixDeck *deck, DRGainSchedule *schedule, double frame) {
    size_t count = schedule->pointCount;
    if (count == 0) {
        return bits_to_float(atomic_load_explicit(&deck->scalarGainBits, memory_order_relaxed));
    }
    if (!deck->scheduleIndexValid) {
        deck->scheduleIndex = 0;
        deck->scheduleIndexValid = 1;
    }
    if (deck->scheduleIndex >= count) {
        deck->scheduleIndex = count - 1;
    }
    if (frame < (double)schedule->points[deck->scheduleIndex].frame) {
        deck->scheduleIndex = 0;
    }
    while (deck->scheduleIndex + 1 < count &&
           frame >= (double)schedule->points[deck->scheduleIndex + 1].frame) {
        deck->scheduleIndex += 1;
    }
    if (deck->scheduleIndex + 1 >= count) {
        return schedule->points[count - 1].gain;
    }
    DRGainPoint p0 = schedule->points[deck->scheduleIndex];
    DRGainPoint p1 = schedule->points[deck->scheduleIndex + 1];
    if (frame <= (double)p0.frame) {
        return p0.gain;
    }
    if (p1.frame <= p0.frame) {
        return p1.gain;
    }
    double t = (frame - (double)p0.frame) / (double)(p1.frame - p0.frame);
    if (t < 0.0) {
        t = 0.0;
    } else if (t > 1.0) {
        t = 1.0;
    }
    return (float)((double)p0.gain + ((double)p1.gain - (double)p0.gain) * t);
}

static double eval_rate(
    DRMixDeck *deck,
    float scalarRate,
    DRRateSchedule *schedule,
    DRRateRamp *ramp,
    int64_t busFrame
) {
    if (ramp != NULL && busFrame >= ramp->startBusFrame) {
        if (busFrame >= ramp->endBusFrame) {
            return ramp->endRate;
        }
        int64_t span = ramp->endBusFrame - ramp->startBusFrame;
        double t = span > 0
            ? (double)(busFrame - ramp->startBusFrame) / (double)span
            : 1.0;
        if (t < 0.0) {
            t = 0.0;
        } else if (t > 1.0) {
            t = 1.0;
        }
        double rate = ramp->startRate + (ramp->endRate - ramp->startRate) * t;
        if (!isfinite(rate)) {
            return ramp->endRate;
        }
        return rate;
    }
    if (!deck->rateScheduleValid || schedule != deck->seenRateSchedule) {
        deck->seenRateSchedule = schedule;
        deck->rateScheduleIndex = 0;
        deck->rateScheduleValid = 1;
        deck->rateScheduleHasApplied = 0;
        deck->rateScheduleRate = scalarRate;
    }
    if (schedule != NULL && schedule->pointCount > 0) {
        while (deck->rateScheduleIndex < schedule->pointCount &&
               busFrame >= schedule->points[deck->rateScheduleIndex].busFrame) {
            deck->rateScheduleRate = sanitize_rate(
                schedule->points[deck->rateScheduleIndex].rate
            );
            deck->rateScheduleHasApplied = 1;
            deck->rateScheduleIndex += 1;
        }
        if (deck->rateScheduleHasApplied) {
            return (double)deck->rateScheduleRate;
        }
    }
    return (double)scalarRate;
}

DRMixTimeline *DRMixTimelineCreate(DRPCMRingBuffer *ring, int64_t baseFrame) {
    DRMixTimeline *timeline = (DRMixTimeline *)calloc(1, sizeof(DRMixTimeline));
    if (timeline == NULL) {
        return NULL;
    }
    timeline->ring = ring;
    timeline->baseFrame = baseFrame;
    return timeline;
}

void DRMixTimelineDestroy(DRMixTimeline *timeline) {
    free(timeline);
}

DRGainSchedule *DRGainScheduleCreate(size_t pointCount) {
    if (pointCount > SIZE_MAX / sizeof(DRGainPoint) - sizeof(DRGainSchedule)) {
        return NULL;
    }
    size_t bytes = sizeof(DRGainSchedule) + pointCount * sizeof(DRGainPoint);
    DRGainSchedule *schedule = (DRGainSchedule *)calloc(1, bytes);
    if (schedule == NULL) {
        return NULL;
    }
    schedule->pointCount = pointCount;
    return schedule;
}

void DRGainScheduleSetPoint(
    DRGainSchedule *schedule,
    size_t index,
    int64_t frame,
    float gain
) {
    if (schedule == NULL || index >= schedule->pointCount) {
        return;
    }
    schedule->points[index].frame = frame;
    schedule->points[index].gain = sanitize_gain(gain);
}

void DRGainScheduleDestroy(DRGainSchedule *schedule) {
    free(schedule);
}

DRRateSchedule *DRRateScheduleCreate(size_t pointCount) {
    if (pointCount > SIZE_MAX / sizeof(DRRatePoint) - sizeof(DRRateSchedule)) {
        return NULL;
    }
    size_t bytes = sizeof(DRRateSchedule) + pointCount * sizeof(DRRatePoint);
    DRRateSchedule *schedule = (DRRateSchedule *)calloc(1, bytes);
    if (schedule == NULL) {
        return NULL;
    }
    schedule->pointCount = pointCount;
    return schedule;
}

void DRRateScheduleSetPoint(
    DRRateSchedule *schedule,
    size_t index,
    int64_t busFrame,
    float rate
) {
    if (schedule == NULL || index >= schedule->pointCount) {
        return;
    }
    schedule->points[index].busFrame = busFrame;
    schedule->points[index].rate = sanitize_rate(rate);
}

void DRRateScheduleDestroy(DRRateSchedule *schedule) {
    free(schedule);
}

DRRateRamp *DRRateRampCreate(
    int64_t startBusFrame,
    int64_t endBusFrame,
    float startRate,
    float endRate
) {
    DRRateRamp *ramp = (DRRateRamp *)calloc(1, sizeof(DRRateRamp));
    if (ramp == NULL) {
        return NULL;
    }
    ramp->startBusFrame = startBusFrame > 0 ? startBusFrame : 0;
    ramp->endBusFrame = endBusFrame > 0 ? endBusFrame : 0;
    ramp->startRate = (double)sanitize_rate(startRate);
    ramp->endRate = (double)sanitize_rate(endRate);
    return ramp;
}

void DRRateRampDestroy(DRRateRamp *ramp) {
    free(ramp);
}

DRFilterSchedule *DRFilterScheduleCreate(size_t pointCount) {
    if (pointCount > SIZE_MAX / sizeof(DRFilterPoint) - sizeof(DRFilterSchedule)) {
        return NULL;
    }
    size_t bytes = sizeof(DRFilterSchedule) + pointCount * sizeof(DRFilterPoint);
    DRFilterSchedule *schedule = (DRFilterSchedule *)calloc(1, bytes);
    if (schedule == NULL) {
        return NULL;
    }
    schedule->pointCount = pointCount;
    return schedule;
}

void DRFilterScheduleSetPoint(
    DRFilterSchedule *schedule,
    size_t index,
    int64_t busFrame,
    int isBypassed,
    float cutoffHz
) {
    if (schedule == NULL || index >= schedule->pointCount) {
        return;
    }
    float cutoff = cutoffHz;
    int bypassed = isBypassed != 0;
    if (!isfinite(cutoff)) {
        cutoff = DR_FILTER_CUTOFF_MAX;
        bypassed = 1;
    } else if (cutoff < DR_FILTER_CUTOFF_MIN) {
        cutoff = DR_FILTER_CUTOFF_MIN;
    } else if (cutoff > DR_FILTER_CUTOFF_MAX) {
        cutoff = DR_FILTER_CUTOFF_MAX;
    }
    DRFilterPoint *point = &schedule->points[index];
    point->busFrame = busFrame > 0 ? busFrame : 0;
    point->isBypassed = bypassed ? 1u : 0u;
    point->cutoffHz = (double)cutoff;
    point->logCutoff = bypassed ? 0.0 : log((double)cutoff);
    point->runStartBusFrame = point->busFrame;
    point->nextBypassBusFrame = -1;
}

void DRFilterScheduleFinalize(DRFilterSchedule *schedule) {
    if (schedule == NULL || schedule->pointCount == 0) {
        return;
    }
    int64_t runStart = schedule->points[0].busFrame;
    for (size_t index = 0; index < schedule->pointCount; ++index) {
        DRFilterPoint *point = &schedule->points[index];
        if (point->isBypassed) {
            continue;
        }
        if (index == 0 || schedule->points[index - 1].isBypassed) {
            runStart = point->busFrame;
        }
        point->runStartBusFrame = runStart;
    }
    int64_t nextBypass = -1;
    for (size_t index = schedule->pointCount; index-- > 0;) {
        DRFilterPoint *point = &schedule->points[index];
        if (point->isBypassed) {
            nextBypass = point->busFrame;
        } else {
            point->nextBypassBusFrame = nextBypass;
        }
    }
}

void DRFilterScheduleDestroy(DRFilterSchedule *schedule) {
    free(schedule);
}

DRMixDeck *DRMixDeckCreate(double sampleRate) {
    DRMixDeck *deck = (DRMixDeck *)calloc(1, sizeof(DRMixDeck));
    if (deck == NULL) {
        return NULL;
    }
    deck->sampleRate = sampleRate > 0.0 ? sampleRate : 44100.0;
    deck->clock = DRPlayerClockCreate();
    if (deck->clock == NULL) {
        free(deck);
        return NULL;
    }
    deck->fifoLeft = (float *)calloc(DR_DECK_FIFO_CAPACITY, sizeof(float));
    deck->fifoRight = (float *)calloc(DR_DECK_FIFO_CAPACITY, sizeof(float));
    if (deck->fifoLeft == NULL || deck->fifoRight == NULL) {
        free(deck->fifoLeft);
        free(deck->fifoRight);
        DRPlayerClockDestroy(deck->clock);
        free(deck);
        return NULL;
    }
    for (uint32_t index = 0; index < DR_STRETCH_HOP; ++index) {
        deck->hann[index] = (float)(0.5 * (
            1.0 - cos(DR_PI * (double)index / (double)DR_STRETCH_HOP)
        ));
    }
    deck->hann[0] = 0.0f;
    atomic_init(&deck->timeline, NULL);
    atomic_init(&deck->schedule, NULL);
    atomic_init(&deck->rateSchedule, NULL);
    atomic_init(&deck->rateRamp, NULL);
    atomic_init(&deck->filterSchedule, NULL);
    atomic_init(&deck->scalarGainBits, float_to_bits(1.0f));
    atomic_init(&deck->playbackRateBits, float_to_bits(1.0f));
    atomic_init(&deck->requestedPlaying, 0);
    atomic_init(&deck->resetGeneration, 0);
    atomic_init(&deck->startBusFrame, 0);
    atomic_init(&deck->declickFrames, 64);
    atomic_init(&deck->naturalEnded, 0);
    atomic_init(&deck->consuming, 0);
    atomic_init(&deck->lastUnderrun, 0);
    atomic_init(&deck->mediaPositionBits, double_to_bits(0.0));
    deck->seenScalarBits = float_to_bits(1.0f);
    deck->scalarNeedsInit = 0;
    deck->forceScheduleReload = 1;
    deck->scheduleIndexValid = 0;
    deck->rateScheduleValid = 0;
    deck->stretchEngaged = 0;
    deck->stretchHasGrain = 0;
    deck->outBlockCount = 0;
    deck->outBlockPos = 0;
    deck->mediaOffset = 0.0;
    deck->lastEffectiveRate = 1.0;
    deck->filterWasActive = 0;
    deck->filterHasCoeffs = 0;
    deck->filterLastCutoff = 0.0;
    deck->filterB0 = 1.0;
    deck->filterB1 = 0.0;
    deck->filterB2 = 0.0;
    deck->filterA1 = 0.0;
    deck->filterA2 = 0.0;
    deck->filterZL1 = 0.0;
    deck->filterZL2 = 0.0;
    deck->filterZR1 = 0.0;
    deck->filterZR2 = 0.0;
    return deck;
}

void DRMixDeckDestroy(DRMixDeck *deck) {
    if (deck == NULL) {
        return;
    }
    free(deck->fifoLeft);
    free(deck->fifoRight);
    if (deck->clock != NULL) {
        DRPlayerClockDestroy(deck->clock);
    }
    free(deck);
}

DRPlayerClock *DRMixDeckClock(const DRMixDeck *deck) {
    return deck == NULL ? NULL : deck->clock;
}

DRMixTimeline *DRMixDeckReplaceTimelineAndReset(
    DRMixDeck *deck,
    DRMixTimeline *timeline
) {
    if (deck == NULL) {
        return NULL;
    }
    DRMixTimeline *old = atomic_exchange_explicit(
        &deck->timeline,
        timeline,
        memory_order_acq_rel
    );
    atomic_store_explicit(&deck->requestedPlaying, 0, memory_order_release);
    atomic_store_explicit(&deck->naturalEnded, 0, memory_order_release);
    atomic_store_explicit(&deck->lastUnderrun, 0, memory_order_release);
    atomic_store_explicit(
        &deck->mediaPositionBits,
        double_to_bits(0.0),
        memory_order_release
    );
    atomic_fetch_add_explicit(&deck->resetGeneration, 1, memory_order_acq_rel);
    return old;
}

void DRMixDeckSetPlayingRequest(
    DRMixDeck *deck,
    int playing,
    int64_t startBusFrame
) {
    if (deck == NULL) {
        return;
    }
    if (playing) {
        atomic_store_explicit(&deck->startBusFrame, startBusFrame, memory_order_release);
        atomic_store_explicit(&deck->requestedPlaying, 1, memory_order_release);
    } else {
        atomic_store_explicit(&deck->requestedPlaying, 0, memory_order_release);
    }
}

void DRMixDeckSetScalarGain(DRMixDeck *deck, float gain) {
    if (deck == NULL) {
        return;
    }
    float sanitized = sanitize_gain(gain);
    atomic_store_explicit(
        &deck->scalarGainBits,
        float_to_bits(sanitized),
        memory_order_release
    );
}

DRGainSchedule *DRMixDeckSetSchedule(DRMixDeck *deck, DRGainSchedule *schedule) {
    if (deck == NULL) {
        return NULL;
    }
    return atomic_exchange_explicit(&deck->schedule, schedule, memory_order_acq_rel);
}

void DRMixDeckSetPlaybackRate(DRMixDeck *deck, float rate) {
    if (deck == NULL) {
        return;
    }
    float sanitized = sanitize_rate(rate);
    atomic_store_explicit(
        &deck->playbackRateBits,
        float_to_bits(sanitized),
        memory_order_release
    );
}

DRRateSchedule *DRMixDeckSetRateSchedule(
    DRMixDeck *deck,
    DRRateSchedule *schedule
) {
    if (deck == NULL) {
        return NULL;
    }
    return atomic_exchange_explicit(
        &deck->rateSchedule,
        schedule,
        memory_order_acq_rel
    );
}

DRRateRamp *DRMixDeckSetRateRamp(
    DRMixDeck *deck,
    DRRateRamp *ramp
) {
    if (deck == NULL) {
        return NULL;
    }
    return atomic_exchange_explicit(
        &deck->rateRamp,
        ramp,
        memory_order_acq_rel
    );
}

double DRMixDeckMediaPositionFrames(const DRMixDeck *deck) {
    if (deck == NULL) {
        return 0.0;
    }
    return bits_to_double(
        atomic_load_explicit(&deck->mediaPositionBits, memory_order_acquire)
    );
}

DRFilterSchedule *DRMixDeckSetFilterSchedule(
    DRMixDeck *deck,
    DRFilterSchedule *schedule
) {
    if (deck == NULL) {
        return NULL;
    }
    return atomic_exchange_explicit(
        &deck->filterSchedule,
        schedule,
        memory_order_acq_rel
    );
}

void DRMixDeckSetDeclickFrames(DRMixDeck *deck, uint32_t frames) {
    if (deck == NULL) {
        return;
    }
    atomic_store_explicit(&deck->declickFrames, frames, memory_order_release);
}

int DRMixDeckNaturalEnded(const DRMixDeck *deck) {
    if (deck == NULL) {
        return 0;
    }
    return atomic_load_explicit(&deck->naturalEnded, memory_order_acquire) != 0;
}

int DRMixDeckConsuming(const DRMixDeck *deck) {
    if (deck == NULL) {
        return 0;
    }
    return atomic_load_explicit(&deck->consuming, memory_order_acquire) != 0;
}

int DRMixDeckLastRenderUnderrun(const DRMixDeck *deck) {
    if (deck == NULL) {
        return 0;
    }
    return atomic_load_explicit(&deck->lastUnderrun, memory_order_relaxed) != 0;
}

uint64_t DRMixDeckResetGeneration(const DRMixDeck *deck) {
    if (deck == NULL) {
        return 0;
    }
    return atomic_load_explicit(&deck->resetGeneration, memory_order_acquire);
}

DRMixBus *DRMixBusCreate(int maximumDecks) {
    if (maximumDecks <= 0) {
        maximumDecks = 1;
    }
    DRMixBus *bus = (DRMixBus *)calloc(1, sizeof(DRMixBus));
    if (bus == NULL) {
        return NULL;
    }
    bus->maximumDecks = maximumDecks;
    bus->decks = calloc(
        (size_t)maximumDecks,
        sizeof(_Atomic(DRMixDeck *))
    );
    if (bus->decks == NULL) {
        free(bus);
        return NULL;
    }
    for (int index = 0; index < maximumDecks; ++index) {
        atomic_init(&bus->decks[index], NULL);
    }
    atomic_init(&bus->framesRendered, 0);
    atomic_init(&bus->renderGeneration, 0);
    atomic_init(&bus->lastUnderrun, 0);
    atomic_init(&bus->masterGainBits, float_to_bits(1.0f));
    atomic_init(&bus->declickFrames, 64);
    bus->masterGainCurrent = 1.0f;
    bus->masterGainFrom = 1.0f;
    bus->masterGainTarget = 1.0f;
    return bus;
}

void DRMixBusDestroy(DRMixBus *bus) {
    if (bus == NULL) {
        return;
    }
    free(bus->decks);
    free(bus);
}

void DRMixBusSetMasterGain(DRMixBus *bus, float gain) {
    if (bus == NULL) {
        return;
    }
    float sanitized = sanitize_gain(gain);
    atomic_store_explicit(
        &bus->masterGainBits,
        float_to_bits(sanitized),
        memory_order_release
    );
}

void DRMixBusSetDeclickFrames(DRMixBus *bus, uint32_t frames) {
    if (bus == NULL) {
        return;
    }
    atomic_store_explicit(&bus->declickFrames, frames, memory_order_release);
}

void DRMixBusSetDeck(DRMixBus *bus, int slot, DRMixDeck *deck) {
    if (bus == NULL || slot < 0 || slot >= bus->maximumDecks) {
        return;
    }
    atomic_store_explicit(&bus->decks[slot], deck, memory_order_release);
}

uint64_t DRMixBusFramesRendered(const DRMixBus *bus) {
    if (bus == NULL) {
        return 0;
    }
    return atomic_load_explicit(&bus->framesRendered, memory_order_acquire);
}

uint64_t DRMixBusRenderGeneration(const DRMixBus *bus) {
    if (bus == NULL) {
        return 0;
    }
    return atomic_load_explicit(&bus->renderGeneration, memory_order_acquire);
}

int DRMixBusLastRenderUnderrun(const DRMixBus *bus) {
    if (bus == NULL) {
        return 0;
    }
    return atomic_load_explicit(&bus->lastUnderrun, memory_order_relaxed) != 0;
}

// MARK: - Per-deck input FIFO

static void deck_fifo_reset(DRMixDeck *deck) {
    deck->fifoCount = 0;
    deck->fifoBase = 0;
}

static void deck_fifo_fill(DRMixDeck *deck, DRPCMRingBuffer *ring) {
    float tempLeft[512];
    float tempRight[512];
    while (deck->fifoCount < DR_DECK_FIFO_CAPACITY) {
        size_t available = DRPCMRingBufferAvailableRead(ring);
        if (available == 0) {
            break;
        }
        size_t space = (size_t)(DR_DECK_FIFO_CAPACITY - deck->fifoCount);
        size_t chunk = available < space ? available : space;
        if (chunk > 512u) {
            chunk = 512u;
        }
        size_t got = DRPCMRingBufferReadStereo(ring, tempLeft, tempRight, chunk);
        if (got == 0) {
            break;
        }
        uint32_t writeIndex = (uint32_t)(
            (deck->fifoBase + (uint64_t)deck->fifoCount) & DR_DECK_FIFO_MASK
        );
        uint32_t first = DR_DECK_FIFO_CAPACITY - writeIndex;
        if ((size_t)first > got) {
            first = (uint32_t)got;
        }
        memcpy(deck->fifoLeft + writeIndex, tempLeft, (size_t)first * sizeof(float));
        memcpy(deck->fifoRight + writeIndex, tempRight, (size_t)first * sizeof(float));
        if (got > (size_t)first) {
            size_t remaining = got - (size_t)first;
            memcpy(deck->fifoLeft, tempLeft + first, remaining * sizeof(float));
            memcpy(deck->fifoRight, tempRight + first, remaining * sizeof(float));
        }
        deck->fifoCount += (uint32_t)got;
    }
}

static void deck_fifo_discard_before(DRMixDeck *deck, uint64_t offset) {
    if (offset <= deck->fifoBase) {
        return;
    }
    uint64_t drop = offset - deck->fifoBase;
    if (drop > (uint64_t)deck->fifoCount) {
        drop = (uint64_t)deck->fifoCount;
    }
    deck->fifoBase += drop;
    deck->fifoCount -= (uint32_t)drop;
}

static int deck_fifo_contains(const DRMixDeck *deck, int64_t offset) {
    if (offset < 0) {
        return 0;
    }
    uint64_t value = (uint64_t)offset;
    return value >= deck->fifoBase &&
        value < deck->fifoBase + (uint64_t)deck->fifoCount;
}

static float deck_fifo_left_at(const DRMixDeck *deck, int64_t offset) {
    uint32_t index = (uint32_t)((uint64_t)offset & DR_DECK_FIFO_MASK);
    return deck->fifoLeft[index];
}

static float deck_fifo_right_at(const DRMixDeck *deck, int64_t offset) {
    uint32_t index = (uint32_t)((uint64_t)offset & DR_DECK_FIFO_MASK);
    return deck->fifoRight[index];
}

static int deck_total_if_source_ended(
    const DRMixDeck *deck,
    DRPCMRingBuffer *ring,
    uint64_t *totalOut
) {
    (void)deck;
    if (!DRPCMRingBufferSourceEnded(ring)) {
        return 0;
    }
    uint64_t total = DRPCMRingBufferFramesRead(ring) +
        (uint64_t)DRPCMRingBufferAvailableRead(ring);
    *totalOut = total;
    return 1;
}

// MARK: - WSOLA time stretch

typedef struct {
    int totalKnown;
    uint64_t total;
} DeckSourceBounds;

static int deck_read_source_sample(
    DRMixDeck *deck,
    const DeckSourceBounds *bounds,
    int64_t offset,
    float *leftOut,
    float *rightOut
) {
    if (offset < 0) {
        *leftOut = 0.0f;
        *rightOut = 0.0f;
        return 1;
    }
    if (deck_fifo_contains(deck, offset)) {
        *leftOut = deck_fifo_left_at(deck, offset);
        *rightOut = deck_fifo_right_at(deck, offset);
        return 1;
    }
    if (bounds->totalKnown && (uint64_t)offset >= bounds->total) {
        *leftOut = 0.0f;
        *rightOut = 0.0f;
        return 1;
    }
    return 0;
}

static int deck_generate_stretch_block(
    DRMixDeck *deck,
    DRPCMRingBuffer *ring
) {
    int first = !deck->stretchHasGrain;
    double nominal = deck->mediaOffset;
    int64_t center = (int64_t)floor(nominal + 0.5);
    if (center < 0) {
        center = 0;
    }

    int64_t keepFrom = first
        ? center
        : center - DR_STRETCH_SEARCH;
    if (keepFrom < 0) {
        keepFrom = 0;
    }
    deck_fifo_discard_before(deck, (uint64_t)keepFrom);
    deck_fifo_fill(deck, ring);

    DeckSourceBounds bounds;
    bounds.totalKnown = deck_total_if_source_ended(deck, ring, &bounds.total);

    if (first) {
        for (uint32_t index = 0; index < DR_STRETCH_HOP; ++index) {
            float left = 0.0f;
            float right = 0.0f;
            if (!deck_read_source_sample(
                    deck,
                    &bounds,
                    center + (int64_t)index,
                    &left,
                    &right
                )) {
                return 0;
            }
            deck->outBlockLeft[index] = left;
            deck->outBlockRight[index] = right;
            if (!deck_read_source_sample(
                    deck,
                    &bounds,
                    center + (int64_t)DR_STRETCH_HOP + (int64_t)index,
                    &left,
                    &right
                )) {
                return 0;
            }
            deck->prevTailRawLeft[index] = left;
            deck->prevTailRawRight[index] = right;
        }
        deck->stretchHasGrain = 1;
        deck->outBlockPos = 0;
        deck->outBlockCount = DR_STRETCH_HOP;
        return 1;
    }

    int64_t scratchStart = center - (int64_t)DR_STRETCH_SEARCH;
    float scratchLeft[DR_STRETCH_SCRATCH];
    float scratchRight[DR_STRETCH_SCRATCH];
    float scratchMono[DR_STRETCH_SCRATCH];
    float targetMono[DR_STRETCH_HOP];

    for (uint32_t index = 0; index < DR_STRETCH_SCRATCH; ++index) {
        int64_t offset = scratchStart + (int64_t)index;
        float left = 0.0f;
        float right = 0.0f;
        if (!deck_read_source_sample(deck, &bounds, offset, &left, &right)) {
            return 0;
        }
        scratchLeft[index] = left;
        scratchRight[index] = right;
        scratchMono[index] = 0.5f * (left + right);
    }

    double targetEnergy = 0.0;
    for (uint32_t index = 0; index < DR_STRETCH_HOP; ++index) {
        float mono = 0.5f * (
            deck->prevTailRawLeft[index] + deck->prevTailRawRight[index]
        );
        targetMono[index] = mono;
        targetEnergy += (double)mono * (double)mono;
    }

    int bestDelta = 0;
    if (targetEnergy > 1e-12) {
        double bestScore = -2.0;
        for (int delta = -DR_STRETCH_SEARCH;
             delta <= DR_STRETCH_SEARCH;
             delta += 2) {
            if (center + (int64_t)delta < 0) {
                continue;
            }
            uint32_t startIndex = (uint32_t)(
                (int64_t)DR_STRETCH_SEARCH + delta
            );
            double dot = 0.0;
            double candidateEnergy = 0.0;
            for (uint32_t index = 0; index < DR_STRETCH_HOP; ++index) {
                double value = (double)scratchMono[startIndex + index];
                dot += value * (double)targetMono[index];
                candidateEnergy += value * value;
            }
            double score = candidateEnergy > 1e-12
                ? dot / sqrt(candidateEnergy * targetEnergy)
                : 0.0;
            if (score > bestScore + 1e-9) {
                bestScore = score;
                bestDelta = delta;
            }
        }
        int coarseBest = bestDelta;
        for (int delta = coarseBest - 2; delta <= coarseBest + 2; ++delta) {
            if (delta < -DR_STRETCH_SEARCH || delta > DR_STRETCH_SEARCH) {
                continue;
            }
            if (center + (int64_t)delta < 0) {
                continue;
            }
            uint32_t startIndex = (uint32_t)(
                (int64_t)DR_STRETCH_SEARCH + delta
            );
            double dot = 0.0;
            double candidateEnergy = 0.0;
            for (uint32_t index = 0; index < DR_STRETCH_HOP; ++index) {
                double value = (double)scratchMono[startIndex + index];
                dot += value * (double)targetMono[index];
                candidateEnergy += value * value;
            }
            double score = candidateEnergy > 1e-12
                ? dot / sqrt(candidateEnergy * targetEnergy)
                : 0.0;
            if (score > bestScore + 1e-9) {
                bestScore = score;
                bestDelta = delta;
            }
        }
    }

    uint32_t startIndex = (uint32_t)((int64_t)DR_STRETCH_SEARCH + bestDelta);
    for (uint32_t index = 0; index < DR_STRETCH_HOP; ++index) {
        float headWeight = deck->hann[index];
        float tailWeight = 1.0f - headWeight;
        deck->outBlockLeft[index] =
            tailWeight * deck->prevTailRawLeft[index] +
            headWeight * scratchLeft[startIndex + index];
        deck->outBlockRight[index] =
            tailWeight * deck->prevTailRawRight[index] +
            headWeight * scratchRight[startIndex + index];
        deck->prevTailRawLeft[index] = scratchLeft[startIndex + DR_STRETCH_HOP + index];
        deck->prevTailRawRight[index] = scratchRight[startIndex + DR_STRETCH_HOP + index];
    }
    deck->outBlockPos = 0;
    deck->outBlockCount = DR_STRETCH_HOP;
    return 1;
}

// MARK: - Per-deck low-pass filter

static void deck_filter_reset_state(DRMixDeck *deck) {
    deck->filterWasActive = 0;
    deck->filterHasCoeffs = 0;
    deck->filterZL1 = 0.0;
    deck->filterZL2 = 0.0;
    deck->filterZR1 = 0.0;
    deck->filterZR2 = 0.0;
}

static double deck_filter_clamp_cutoff(double cutoff, double sampleRate) {
    double maximum = sampleRate * 0.45;
    if (maximum > (double)DR_FILTER_CUTOFF_MAX) {
        maximum = (double)DR_FILTER_CUTOFF_MAX;
    }
    if (maximum < (double)DR_FILTER_CUTOFF_MIN) {
        maximum = (double)DR_FILTER_CUTOFF_MIN;
    }
    if (!isfinite(cutoff)) {
        cutoff = maximum;
    }
    if (cutoff < (double)DR_FILTER_CUTOFF_MIN) {
        cutoff = (double)DR_FILTER_CUTOFF_MIN;
    }
    if (cutoff > maximum) {
        cutoff = maximum;
    }
    return cutoff;
}

static void deck_filter_update_coeffs(
    DRMixDeck *deck,
    double cutoff,
    double sampleRate
) {
    cutoff = deck_filter_clamp_cutoff(cutoff, sampleRate);
    if (deck->filterHasCoeffs &&
        fabs(cutoff - deck->filterLastCutoff) < 1e-6) {
        return;
    }
    double w0 = 2.0 * DR_PI * cutoff / sampleRate;
    double cosw = cos(w0);
    double sinw = sin(w0);
    double q = 0.70710678118654752440;
    double alpha = sinw / (2.0 * q);
    double b0 = (1.0 - cosw) * 0.5;
    double b1 = 1.0 - cosw;
    double b2 = (1.0 - cosw) * 0.5;
    double a0 = 1.0 + alpha;
    double a1 = -2.0 * cosw;
    double a2 = 1.0 - alpha;
    deck->filterB0 = b0 / a0;
    deck->filterB1 = b1 / a0;
    deck->filterB2 = b2 / a0;
    deck->filterA1 = a1 / a0;
    deck->filterA2 = a2 / a0;
    deck->filterLastCutoff = cutoff;
    deck->filterHasCoeffs = 1;
}

static void deck_apply_filter(
    DRMixDeck *deck,
    const DRFilterSchedule *schedule,
    int64_t busFrame,
    float *sampleLeft,
    float *sampleRight,
    double sampleRate
) {
    if (schedule == NULL || schedule->pointCount == 0) {
        if (deck->filterWasActive) {
            deck_filter_reset_state(deck);
        }
        return;
    }
    size_t count = schedule->pointCount;
    size_t low = 0;
    size_t high = count;
    while (low < high) {
        size_t middle = low + (high - low) / 2;
        if (schedule->points[middle].busFrame <= busFrame) {
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    if (low == 0) {
        if (deck->filterWasActive) {
            deck_filter_reset_state(deck);
        }
        return;
    }
    size_t active = low - 1;
    DRFilterPoint point = schedule->points[active];
    if (point.isBypassed) {
        if (deck->filterWasActive) {
            deck_filter_reset_state(deck);
        }
        return;
    }
    double cutoff = point.cutoffHz;
    if (active + 1 < count && !schedule->points[active + 1].isBypassed) {
        DRFilterPoint next = schedule->points[active + 1];
        int64_t span = next.busFrame - point.busFrame;
        double t = span > 0
            ? (double)(busFrame - point.busFrame) / (double)span
            : 1.0;
        if (t < 0.0) {
            t = 0.0;
        } else if (t > 1.0) {
            t = 1.0;
        }
        double logCutoff = point.logCutoff +
            (next.logCutoff - point.logCutoff) * t;
        cutoff = exp(logCutoff);
    }
    double wetMix;
    if (DR_FILTER_SMOOTHING_FRAMES == 0) {
        wetMix = 1.0;
    } else {
        wetMix = (double)(busFrame - point.runStartBusFrame + 1) /
            (double)DR_FILTER_SMOOTHING_FRAMES;
        if (wetMix < 0.0) {
            wetMix = 0.0;
        } else if (wetMix > 1.0) {
            wetMix = 1.0;
        }
        if (point.nextBypassBusFrame >= 0) {
            double remaining = (double)(point.nextBypassBusFrame - busFrame);
            double bypassMix = remaining / (double)DR_FILTER_SMOOTHING_FRAMES;
            if (bypassMix < 0.0) {
                bypassMix = 0.0;
            } else if (bypassMix > 1.0) {
                bypassMix = 1.0;
            }
            if (bypassMix < wetMix) {
                wetMix = bypassMix;
            }
        }
    }
    if (wetMix <= 0.0) {
        if (deck->filterWasActive) {
            deck_filter_reset_state(deck);
        }
        return;
    }
    deck->filterWasActive = 1;
    deck_filter_update_coeffs(deck, cutoff, sampleRate);
    double dryLeft = (double)(*sampleLeft);
    double dryRight = (double)(*sampleRight);
    double wetLeft = deck->filterB0 * dryLeft + deck->filterZL1;
    deck->filterZL1 = deck->filterB1 * dryLeft -
        deck->filterA1 * wetLeft + deck->filterZL2;
    deck->filterZL2 = deck->filterB2 * dryLeft - deck->filterA2 * wetLeft;
    double wetRight = deck->filterB0 * dryRight + deck->filterZR1;
    deck->filterZR1 = deck->filterB1 * dryRight -
        deck->filterA1 * wetRight + deck->filterZR2;
    deck->filterZR2 = deck->filterB2 * dryRight - deck->filterA2 * wetRight;
    if (!isfinite(wetLeft) || !isfinite(wetRight)) {
        deck_filter_reset_state(deck);
        return;
    }
    if (fabs(deck->filterZL1) < 1e-24) deck->filterZL1 = 0.0;
    if (fabs(deck->filterZL2) < 1e-24) deck->filterZL2 = 0.0;
    if (fabs(deck->filterZR1) < 1e-24) deck->filterZR1 = 0.0;
    if (fabs(deck->filterZR2) < 1e-24) deck->filterZR2 = 0.0;
    double outputLeft = dryLeft + (wetLeft - dryLeft) * wetMix;
    double outputRight = dryRight + (wetRight - dryRight) * wetMix;
    if (!isfinite(outputLeft) || !isfinite(outputRight)) {
        deck_filter_reset_state(deck);
        return;
    }
    *sampleLeft = (float)outputLeft;
    *sampleRight = (float)outputRight;
}

// MARK: - Deck rendering

static void render_deck(
    DRMixDeck *deck,
    float *outLeft,
    float *outRight,
    size_t frameCount,
    uint64_t busStartFrame,
    double hostTime,
    double sampleRate,
    int *busUnderrun
) {
    if (deck == NULL) {
        return;
    }

    uint64_t resetGeneration = atomic_load_explicit(
        &deck->resetGeneration,
        memory_order_acquire
    );
    if (!deck->initialized || resetGeneration != deck->seenResetGeneration) {
        deck->initialized = 1;
        deck->seenResetGeneration = resetGeneration;
        deck->forceScheduleReload = 1;
        deck->scalarNeedsInit = 1;
        deck->consumingLocal = 0;
        deck->rampActive = 0;
        deck->stoppingFade = 0;
        deck->appliedGain = 0.0f;
        deck->rampFrom = 0.0f;
        deck->rampElapsed = 0;
        deck->rampDuration = 0;
        deck->scheduleIndex = 0;
        deck->scheduleActivated = 0;
        deck->scheduleIndexValid = 0;
        deck->wasRequested = 0;
        deck->rateScheduleValid = 0;
        deck->seenRateSchedule = NULL;
        deck->rateScheduleRate = 0.0f;
        deck->rateScheduleHasApplied = 0;
        deck->lastEffectiveRate = 1.0;
        deck_fifo_reset(deck);
        deck->stretchEngaged = 0;
        deck->stretchHasGrain = 0;
        deck->outBlockPos = 0;
        deck->outBlockCount = 0;
        deck->mediaOffset = 0.0;
        deck_filter_reset_state(deck);
        atomic_store_explicit(&deck->consuming, 0, memory_order_release);
        atomic_store_explicit(&deck->lastUnderrun, 0, memory_order_relaxed);
        atomic_store_explicit(&deck->naturalEnded, 0, memory_order_release);
        atomic_store_explicit(
            &deck->mediaPositionBits,
            double_to_bits(0.0),
            memory_order_release
        );
    }

    DRMixTimeline *timeline = atomic_load_explicit(&deck->timeline, memory_order_acquire);
    if (timeline == NULL || timeline->ring == NULL) {
        deck->consumingLocal = 0;
        atomic_store_explicit(&deck->consuming, 0, memory_order_release);
        return;
    }

    uint64_t clockGeneration = DRPlayerClockControlGeneration(deck->clock);
    int requested = atomic_load_explicit(&deck->requestedPlaying, memory_order_acquire) != 0;
    int64_t startBusFrame = atomic_load_explicit(&deck->startBusFrame, memory_order_acquire);
    uint32_t declick = atomic_load_explicit(&deck->declickFrames, memory_order_acquire);
    uint32_t scalarBits = atomic_load_explicit(&deck->scalarGainBits, memory_order_acquire);
    float scalar = bits_to_float(scalarBits);
    DRGainSchedule *schedule = atomic_load_explicit(&deck->schedule, memory_order_acquire);
    uint32_t playbackRateBits = atomic_load_explicit(
        &deck->playbackRateBits,
        memory_order_acquire
    );
    float scalarRate = sanitize_rate(bits_to_float(playbackRateBits));
    DRRateSchedule *rateSchedule = atomic_load_explicit(
        &deck->rateSchedule,
        memory_order_acquire
    );
    DRRateRamp *rateRamp = atomic_load_explicit(
        &deck->rateRamp,
        memory_order_acquire
    );
    DRFilterSchedule *filterSchedule = atomic_load_explicit(
        &deck->filterSchedule,
        memory_order_acquire
    );

    int scalarChanged = 0;
    if (deck->scalarNeedsInit) {
        deck->seenScalarBits = scalarBits;
        deck->scalarNeedsInit = 0;
    } else if (scalarBits != deck->seenScalarBits) {
        deck->seenScalarBits = scalarBits;
        scalarChanged = 1;
    }

    int scheduleChanged = 0;
    if (deck->forceScheduleReload) {
        deck->seenSchedule = schedule;
        deck->forceScheduleReload = 0;
        deck->scheduleIndex = 0;
        deck->scheduleActivated = 0;
        deck->scheduleIndexValid = 0;
    } else if (schedule != deck->seenSchedule) {
        deck->seenSchedule = schedule;
        deck->scheduleIndex = 0;
        deck->scheduleActivated = 0;
        deck->scheduleIndexValid = 0;
        scheduleChanged = 1;
    }

    int consuming = deck->consumingLocal;
    if (!requested && !consuming) {
        atomic_store_explicit(&deck->lastUnderrun, 0, memory_order_relaxed);
        return;
    }
    if (requested && !consuming &&
        atomic_load_explicit(&deck->naturalEnded, memory_order_acquire) != 0) {
        atomic_store_explicit(&deck->lastUnderrun, 0, memory_order_relaxed);
        return;
    }

    size_t startOffset = 0;
    if (!consuming) {
        uint64_t start = startBusFrame > 0 ? (uint64_t)startBusFrame : 0;
        if (start >= busStartFrame + (uint64_t)frameCount) {
            atomic_store_explicit(&deck->lastUnderrun, 0, memory_order_relaxed);
            return;
        }
        if (start > busStartFrame) {
            startOffset = (size_t)(start - busStartFrame);
        }
        consuming = 1;
        deck->consumingLocal = 1;
        deck->rampActive = 0;
        deck->stoppingFade = 0;
        deck->scheduleIndex = 0;
        deck->scheduleActivated = 0;
        deck->scheduleIndexValid = 0;
        double startDeckFrame = (double)timeline->baseFrame + deck->mediaOffset;
        int envelopeActive = schedule != NULL &&
            schedule->pointCount > 0 &&
            startDeckFrame >= (double)schedule->points[0].frame;
        if (envelopeActive) {
            deck->scheduleActivated = 1;
            deck->appliedGain = eval_schedule(deck, schedule, startDeckFrame);
            deck->rampActive = 0;
        } else if (declick > 0) {
            deck->appliedGain = 0.0f;
            deck->rampActive = 1;
            deck->rampFrom = 0.0f;
            deck->rampElapsed = 0;
            deck->rampDuration = declick;
        } else {
            deck->appliedGain = scalar;
            deck->rampActive = 0;
        }
        deck->wasRequested = 1;
        scalarChanged = 0;
        scheduleChanged = 0;
        atomic_store_explicit(&deck->consuming, 1, memory_order_release);
    } else if (requested && !deck->wasRequested) {
        deck->wasRequested = 1;
        if (deck->stoppingFade) {
            deck->stoppingFade = 0;
            if (declick > 0) {
                deck->rampActive = 1;
                deck->rampFrom = deck->appliedGain;
                deck->rampElapsed = 0;
                deck->rampDuration = declick;
            } else {
                deck->rampActive = 0;
            }
        }
    } else if (!requested && deck->wasRequested) {
        deck->wasRequested = 0;
    }

    if (!requested && consuming && !deck->stoppingFade) {
        if (declick == 0) {
            consuming = 0;
            deck->consumingLocal = 0;
            deck->appliedGain = 0.0f;
            atomic_store_explicit(&deck->consuming, 0, memory_order_release);
        } else {
            deck->stoppingFade = 1;
            deck->rampActive = 1;
            deck->rampFrom = deck->appliedGain;
            deck->rampElapsed = 0;
            deck->rampDuration = declick;
        }
    }

    int underrun = 0;
    int naturalEnded = 0;
    DRPCMRingBuffer *ring = timeline->ring;
    size_t outPos = startOffset;
    if (consuming) {
        deck_fifo_fill(deck, ring);
    }

    while (outPos < frameCount && consuming) {
        int64_t busFrame = (int64_t)(busStartFrame + (uint64_t)outPos);
        double rate = eval_rate(
            deck,
            scalarRate,
            rateSchedule,
            rateRamp,
            busFrame
        );
        uint64_t sourceTotal = 0;
        int sourceEndedKnown = deck_total_if_source_ended(deck, ring, &sourceTotal);
        if (requested && sourceEndedKnown &&
            deck->mediaOffset >= (double)sourceTotal - 1e-9) {
            deck->mediaOffset = (double)sourceTotal;
            naturalEnded = 1;
            consuming = 0;
            deck->consumingLocal = 0;
            atomic_store_explicit(&deck->consuming, 0, memory_order_release);
            break;
        }

        float sampleLeft = 0.0f;
        float sampleRight = 0.0f;
        int underrunThisFrame = 0;

        if (!deck->stretchEngaged) {
            if (fabs((double)rate - 1.0) > 1e-6) {
                deck->stretchEngaged = 1;
                deck->stretchHasGrain = 0;
                deck->outBlockPos = 0;
                deck->outBlockCount = 0;
            } else {
                int64_t sourceOffset = (int64_t)floor(deck->mediaOffset + 0.5);
                if (!deck_fifo_contains(deck, sourceOffset)) {
                    deck_fifo_fill(deck, ring);
                }
                if (deck_fifo_contains(deck, sourceOffset)) {
                    sampleLeft = deck_fifo_left_at(deck, sourceOffset);
                    sampleRight = deck_fifo_right_at(deck, sourceOffset);
                    deck_fifo_discard_before(deck, (uint64_t)sourceOffset + 1u);
                } else if (sourceEndedKnown &&
                           sourceOffset >= 0 &&
                           (uint64_t)sourceOffset >= sourceTotal) {
                    deck->mediaOffset = (double)sourceTotal;
                    naturalEnded = 1;
                    consuming = 0;
                    deck->consumingLocal = 0;
                    atomic_store_explicit(&deck->consuming, 0, memory_order_release);
                    break;
                } else {
                    underrunThisFrame = 1;
                }
            }
        }

        if (!underrunThisFrame && deck->stretchEngaged) {
            if (deck->outBlockPos >= deck->outBlockCount) {
                if (!deck_generate_stretch_block(deck, ring)) {
                    underrunThisFrame = 1;
                }
            }
            if (!underrunThisFrame) {
                uint32_t index = deck->outBlockPos;
                if (index < deck->outBlockCount) {
                    sampleLeft = deck->outBlockLeft[index];
                    sampleRight = deck->outBlockRight[index];
                    deck->outBlockPos = index + 1;
                } else {
                    underrunThisFrame = 1;
                }
            }
        }

        if (underrunThisFrame) {
            if (!requested) {
                consuming = 0;
                deck->consumingLocal = 0;
                deck->rampActive = 0;
                deck->stoppingFade = 0;
                deck->appliedGain = 0.0f;
                atomic_store_explicit(&deck->consuming, 0, memory_order_release);
                break;
            }
            underrun = 1;
            break;
        }

        if (filterSchedule != NULL) {
            deck_apply_filter(
                deck,
                filterSchedule,
                busFrame,
                &sampleLeft,
                &sampleRight,
                sampleRate
            );
        } else if (deck->filterWasActive) {
            deck_filter_reset_state(deck);
        }

        double mediaFrame = (double)timeline->baseFrame + deck->mediaOffset;
        float gain;
        if (!requested) {
            if (deck->rampActive) {
                deck->rampElapsed += 1;
                float progress = deck->rampElapsed >= deck->rampDuration
                    ? 1.0f
                    : (float)deck->rampElapsed / (float)deck->rampDuration;
                gain = deck->rampFrom * (1.0f - progress);
                deck->appliedGain = gain;
                if (deck->rampElapsed >= deck->rampDuration) {
                    deck->rampActive = 0;
                    deck->stoppingFade = 0;
                    deck->appliedGain = 0.0f;
                }
            } else {
                gain = 0.0f;
                deck->appliedGain = 0.0f;
            }
        } else {
            float desired = scalar;
            int envelopeActiveNow = 0;
            if (schedule != NULL && schedule->pointCount > 0) {
                if (!deck->scheduleActivated) {
                    if (mediaFrame >= (double)schedule->points[0].frame) {
                        deck->scheduleActivated = 1;
                        deck->scheduleIndex = 0;
                        deck->scheduleIndexValid = 0;
                        desired = eval_schedule(deck, schedule, mediaFrame);
                        envelopeActiveNow = 1;
                        float diff = desired - deck->appliedGain;
                        if (diff < 0.0f) {
                            diff = -diff;
                        }
                        if (declick > 0 && diff > 1e-5f) {
                            deck->rampActive = 1;
                            deck->rampFrom = deck->appliedGain;
                            deck->rampElapsed = 0;
                            deck->rampDuration = declick;
                        } else if (diff <= 1e-5f) {
                            deck->rampActive = 0;
                            deck->appliedGain = desired;
                        }
                    }
                } else {
                    desired = eval_schedule(deck, schedule, mediaFrame);
                    envelopeActiveNow = 1;
                }
            }
            if ((scalarChanged || scheduleChanged) && !envelopeActiveNow) {
                float diff = desired - deck->appliedGain;
                if (diff < 0.0f) {
                    diff = -diff;
                }
                if (declick > 0 && diff > 1e-5f) {
                    deck->rampActive = 1;
                    deck->rampFrom = deck->appliedGain;
                    deck->rampElapsed = 0;
                    deck->rampDuration = declick;
                } else if (diff <= 1e-5f) {
                    deck->rampActive = 0;
                    deck->appliedGain = desired;
                }
            }
            scalarChanged = 0;
            scheduleChanged = 0;
            if (deck->rampActive) {
                deck->rampElapsed += 1;
                float progress = deck->rampElapsed >= deck->rampDuration
                    ? 1.0f
                    : (float)deck->rampElapsed / (float)deck->rampDuration;
                deck->appliedGain = deck->rampFrom + (desired - deck->rampFrom) * progress;
                if (deck->rampElapsed >= deck->rampDuration) {
                    deck->rampActive = 0;
                    deck->appliedGain = desired;
                }
            } else {
                deck->appliedGain = desired;
            }
            gain = deck->appliedGain;
        }

        if (gain > 1.0f) {
            gain = 1.0f;
        } else if (gain < 0.0f) {
            gain = 0.0f;
        }
        outLeft[outPos] += sampleLeft * gain;
        outRight[outPos] += sampleRight * gain;
        deck->lastEffectiveRate = rate;
        deck->mediaOffset += rate;
        outPos += 1;

        if (requested) {
            sourceEndedKnown = deck_total_if_source_ended(deck, ring, &sourceTotal);
            if (sourceEndedKnown &&
                deck->mediaOffset >= (double)sourceTotal - 1e-9) {
                deck->mediaOffset = (double)sourceTotal;
                naturalEnded = 1;
                consuming = 0;
                deck->consumingLocal = 0;
                atomic_store_explicit(&deck->consuming, 0, memory_order_release);
                break;
            }
        } else if (!deck->stoppingFade && !deck->rampActive) {
            consuming = 0;
            deck->consumingLocal = 0;
            deck->appliedGain = 0.0f;
            atomic_store_explicit(&deck->consuming, 0, memory_order_release);
            break;
        }
    }

    deck->consumingLocal = consuming;
    atomic_store_explicit(
        &deck->consuming,
        deck->consumingLocal ? 1u : 0u,
        memory_order_release
    );
    atomic_store_explicit(
        &deck->lastUnderrun,
        underrun ? 1u : 0u,
        memory_order_relaxed
    );
    if (underrun && busUnderrun != NULL) {
        *busUnderrun = 1;
    }
    if (naturalEnded) {
        atomic_store_explicit(&deck->naturalEnded, 1, memory_order_release);
    }
    atomic_store_explicit(
        &deck->mediaPositionBits,
        double_to_bits(deck->mediaOffset),
        memory_order_release
    );

    if (requested) {
        double baseTime = DRPCMRingBufferTimelineBaseTime(ring);
        double duration = DRPCMRingBufferTimelineDuration(ring);
        double renderedTime = baseTime + deck->mediaOffset / sampleRate;
        if (!(renderedTime >= 0.0)) {
            renderedTime = 0.0;
        }
        if (duration > 0.0 && renderedTime > duration) {
            renderedTime = duration;
        }
        int allowed = DRPlayerClockAdvancingAllowed(deck->clock) != 0;
        int advancing = allowed && !underrun && !naturalEnded && deck->consumingLocal;
        double playbackRate = advancing ? deck->lastEffectiveRate : 0.0;
        if (!(playbackRate >= 0.0) || !isfinite(playbackRate)) {
            playbackRate = 0.0;
        }
        DRPlayerClockPublishRenderAnchor(
            deck->clock,
            clockGeneration,
            renderedTime,
            hostTime,
            duration > 0.0 ? duration : 0.0,
            playbackRate,
            advancing ? 1 : 0
        );
    }
}

void DRMixBusRender(
    DRMixBus *bus,
    float *left,
    float *right,
    size_t frameCount,
    double hostTime,
    double sampleRate
) {
    if (bus == NULL) {
        return;
    }
    atomic_fetch_add_explicit(&bus->renderGeneration, 1, memory_order_seq_cst);
    if (left == NULL || right == NULL || frameCount == 0) {
        atomic_store_explicit(&bus->lastUnderrun, 0, memory_order_relaxed);
        return;
    }
    memset(left, 0, frameCount * sizeof(float));
    memset(right, 0, frameCount * sizeof(float));
    uint64_t busStartFrame = atomic_load_explicit(&bus->framesRendered, memory_order_acquire);
    int busUnderrun = 0;
    for (int slot = 0; slot < bus->maximumDecks; ++slot) {
        DRMixDeck *deck = atomic_load_explicit(&bus->decks[slot], memory_order_acquire);
        if (deck == NULL) {
            continue;
        }
        render_deck(
            deck,
            left,
            right,
            frameCount,
            busStartFrame,
            hostTime,
            sampleRate,
            &busUnderrun
        );
    }
    float masterTarget = bits_to_float(
        atomic_load_explicit(&bus->masterGainBits, memory_order_acquire)
    );
    uint32_t declickFrames = atomic_load_explicit(
        &bus->declickFrames,
        memory_order_acquire
    );
    if (!bus->masterInitialized) {
        bus->masterInitialized = 1;
        bus->masterGainCurrent = masterTarget;
        bus->masterGainTarget = masterTarget;
        bus->masterGainFrom = masterTarget;
        bus->masterRampElapsed = 0;
        bus->masterRampDuration = 0;
    } else if (masterTarget != bus->masterGainTarget) {
        bus->masterGainFrom = bus->masterGainCurrent;
        bus->masterGainTarget = masterTarget;
        if (declickFrames == 0) {
            bus->masterGainCurrent = masterTarget;
            bus->masterRampElapsed = 0;
            bus->masterRampDuration = 0;
        } else {
            bus->masterRampElapsed = 0;
            bus->masterRampDuration = declickFrames;
        }
    }
    if (bus->masterRampElapsed < bus->masterRampDuration) {
        for (size_t index = 0; index < frameCount; ++index) {
            if (bus->masterRampElapsed < bus->masterRampDuration) {
                bus->masterRampElapsed += 1;
                float progress = bus->masterRampElapsed >= bus->masterRampDuration
                    ? 1.0f
                    : (float)bus->masterRampElapsed / (float)bus->masterRampDuration;
                bus->masterGainCurrent = bus->masterGainFrom +
                    (bus->masterGainTarget - bus->masterGainFrom) * progress;
            } else {
                bus->masterGainCurrent = bus->masterGainTarget;
            }
            left[index] *= bus->masterGainCurrent;
            right[index] *= bus->masterGainCurrent;
        }
    } else if (bus->masterGainCurrent != 1.0f) {
        for (size_t index = 0; index < frameCount; ++index) {
            left[index] *= bus->masterGainCurrent;
            right[index] *= bus->masterGainCurrent;
        }
    }
    atomic_store_explicit(
        &bus->framesRendered,
        busStartFrame + (uint64_t)frameCount,
        memory_order_release
    );
    atomic_store_explicit(
        &bus->lastUnderrun,
        busUnderrun ? 1u : 0u,
        memory_order_relaxed
    );
}
