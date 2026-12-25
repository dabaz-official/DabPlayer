#include "CDabPlayerMix.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct DRMixTimeline {
    DRPCMRingBuffer *ring;
    int64_t baseFrame;
};

struct DRGainSchedule {
    size_t pointCount;
    DRGainPoint points[];
};

struct DRMixDeck {
    double sampleRate;
    DRPlayerClock *clock;

    _Atomic(DRMixTimeline *) timeline;
    _Atomic(DRGainSchedule *) schedule;
    _Atomic(uint32_t) scalarGainBits;
    _Atomic(uint32_t) requestedPlaying;
    _Atomic(uint32_t) resetGeneration;
    _Atomic(int64_t) startBusFrame;
    _Atomic(uint32_t) declickFrames;

    _Atomic(uint32_t) naturalEnded;
    _Atomic(uint32_t) consuming;
    _Atomic(uint32_t) lastUnderrun;

    // Render-thread-local state.
    int initialized;
    uint64_t seenResetGeneration;
    int forceScheduleReload;
    int scalarNeedsInit;
    uint64_t seenScalarBits;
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

static float eval_schedule(DRMixDeck *deck, DRGainSchedule *schedule, int64_t frame) {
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
    if (frame < schedule->points[deck->scheduleIndex].frame) {
        deck->scheduleIndex = 0;
    }
    while (deck->scheduleIndex + 1 < count &&
           frame >= schedule->points[deck->scheduleIndex + 1].frame) {
        deck->scheduleIndex += 1;
    }
    if (deck->scheduleIndex + 1 >= count) {
        return schedule->points[count - 1].gain;
    }
    DRGainPoint p0 = schedule->points[deck->scheduleIndex];
    DRGainPoint p1 = schedule->points[deck->scheduleIndex + 1];
    if (frame <= p0.frame) {
        return p0.gain;
    }
    if (p1.frame <= p0.frame) {
        return p1.gain;
    }
    double t = (double)(frame - p0.frame) / (double)(p1.frame - p0.frame);
    if (t < 0.0) {
        t = 0.0;
    } else if (t > 1.0) {
        t = 1.0;
    }
    return (float)((double)p0.gain + ((double)p1.gain - (double)p0.gain) * t);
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
    atomic_init(&deck->timeline, NULL);
    atomic_init(&deck->schedule, NULL);
    atomic_init(&deck->scalarGainBits, float_to_bits(1.0f));
    atomic_init(&deck->requestedPlaying, 0);
    atomic_init(&deck->resetGeneration, 0);
    atomic_init(&deck->startBusFrame, 0);
    atomic_init(&deck->declickFrames, 64);
    atomic_init(&deck->naturalEnded, 0);
    atomic_init(&deck->consuming, 0);
    atomic_init(&deck->lastUnderrun, 0);
    deck->seenScalarBits = float_to_bits(1.0f);
    deck->scalarNeedsInit = 0;
    deck->forceScheduleReload = 1;
    deck->scheduleIndexValid = 0;
    return deck;
}

void DRMixDeckDestroy(DRMixDeck *deck) {
    if (deck == NULL) {
        return;
    }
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
        atomic_store_explicit(&deck->consuming, 0, memory_order_release);
        atomic_store_explicit(&deck->lastUnderrun, 0, memory_order_relaxed);
        atomic_store_explicit(&deck->naturalEnded, 0, memory_order_release);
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
        int64_t startDeckFrame = timeline->baseFrame +
            (int64_t)DRPCMRingBufferFramesRead(timeline->ring);
        int envelopeActive = schedule != NULL &&
            schedule->pointCount > 0 &&
            startDeckFrame >= schedule->points[0].frame;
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
    float tempLeft[512];
    float tempRight[512];

    while (outPos < frameCount && consuming) {
        size_t want = frameCount - outPos;
        if (!requested && deck->rampActive && deck->stoppingFade) {
            uint32_t remaining = deck->rampDuration > deck->rampElapsed
                ? deck->rampDuration - deck->rampElapsed
                : 0;
            if (remaining == 0) {
                consuming = 0;
                deck->consumingLocal = 0;
                deck->rampActive = 0;
                deck->stoppingFade = 0;
                deck->appliedGain = 0.0f;
                atomic_store_explicit(&deck->consuming, 0, memory_order_release);
                break;
            }
            if (want > remaining) {
                want = remaining;
            }
        }
        size_t available = DRPCMRingBufferAvailableRead(ring);
        if (available == 0) {
            if (!requested) {
                consuming = 0;
                deck->consumingLocal = 0;
                deck->rampActive = 0;
                deck->stoppingFade = 0;
                deck->appliedGain = 0.0f;
                atomic_store_explicit(&deck->consuming, 0, memory_order_release);
                break;
            }
            if (DRPCMRingBufferSourceEnded(ring)) {
                naturalEnded = 1;
                consuming = 0;
                deck->consumingLocal = 0;
                deck->stoppingFade = 0;
                atomic_store_explicit(&deck->consuming, 0, memory_order_release);
                break;
            }
            underrun = 1;
            break;
        }
        size_t chunk = want;
        if (chunk > available) {
            chunk = available;
        }
        if (chunk > 512) {
            chunk = 512;
        }
        uint64_t framesBefore = DRPCMRingBufferFramesRead(ring);
        size_t got = DRPCMRingBufferReadStereo(ring, tempLeft, tempRight, chunk);
        if (got == 0) {
            underrun = 1;
            break;
        }
        for (size_t index = 0; index < got; ++index) {
            int64_t deckFrame = timeline->baseFrame +
                (int64_t)(framesBefore + (uint64_t)index);
            float gain = deck->appliedGain;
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
                        if (deckFrame >= schedule->points[0].frame) {
                            deck->scheduleActivated = 1;
                            deck->scheduleIndex = 0;
                            deck->scheduleIndexValid = 0;
                            desired = eval_schedule(deck, schedule, deckFrame);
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
                        desired = eval_schedule(deck, schedule, deckFrame);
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
            outLeft[outPos + index] += tempLeft[index] * gain;
            outRight[outPos + index] += tempRight[index] * gain;
        }
        outPos += got;
        if (!requested && !deck->stoppingFade && !deck->rampActive) {
            consuming = 0;
            deck->consumingLocal = 0;
            deck->appliedGain = 0.0f;
            atomic_store_explicit(&deck->consuming, 0, memory_order_release);
            break;
        }
    }

    if (consuming != deck->consumingLocal) {
        deck->consumingLocal = consuming;
    }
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

    if (requested) {
        uint64_t framesRead = DRPCMRingBufferFramesRead(ring);
        double baseTime = DRPCMRingBufferTimelineBaseTime(ring);
        double duration = DRPCMRingBufferTimelineDuration(ring);
        double renderedTime = baseTime + (double)framesRead / sampleRate;
        if (!(renderedTime >= 0.0)) {
            renderedTime = 0.0;
        }
        if (duration > 0.0 && renderedTime > duration) {
            renderedTime = duration;
        }
        int allowed = DRPlayerClockAdvancingAllowed(deck->clock) != 0;
        int advancing = allowed && !underrun && !naturalEnded && deck->consumingLocal;
        double playbackRate = advancing ? DRPlayerClockPlaybackRate(deck->clock) : 0.0;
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
