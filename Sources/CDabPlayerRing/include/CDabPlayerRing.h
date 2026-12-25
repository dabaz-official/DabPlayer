#ifndef CDabPlayerRing_h
#define CDabPlayerRing_h

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Single-producer, single-consumer lock-free stereo planar Float32 PCM ring.
///
/// - One producer thread calls DRPCMRingBufferWriteStereo.
/// - One consumer thread (the audio render callback) calls
///   DRPCMRingBufferReadStereo.
/// - Create and destroy on the owner thread, never in a render callback.
/// - Write and read perform no allocation and take no locks.
/// - Capacity must be a non-zero power of two.
typedef struct DRPCMRingBuffer DRPCMRingBuffer;

DRPCMRingBuffer *DRPCMRingBufferCreate(size_t capacityFrames);
void DRPCMRingBufferDestroy(DRPCMRingBuffer *ring);

size_t DRPCMRingBufferCapacityFrames(const DRPCMRingBuffer *ring);
size_t DRPCMRingBufferAvailableRead(const DRPCMRingBuffer *ring);
size_t DRPCMRingBufferAvailableWrite(const DRPCMRingBuffer *ring);

/// Writes up to frameCount planar stereo frames. Returns frames written.
size_t DRPCMRingBufferWriteStereo(
    DRPCMRingBuffer *ring,
    const float *left,
    const float *right,
    size_t frameCount
);

/// Reads up to frameCount planar stereo frames. Returns frames read.
size_t DRPCMRingBufferReadStereo(
    DRPCMRingBuffer *ring,
    float *left,
    float *right,
    size_t frameCount
);

/// Total frames written since creation (free-running count for this ring).
uint64_t DRPCMRingBufferFramesWritten(const DRPCMRingBuffer *ring);

/// Total frames read by the render callback since creation.
uint64_t DRPCMRingBufferFramesRead(const DRPCMRingBuffer *ring);

/// Records whether the most recent render callback had an underrun. Uses
/// relaxed atomics so the render callback never blocks.
void DRPCMRingBufferSetLastRenderUnderrun(DRPCMRingBuffer *ring, int didUnderrun);
int DRPCMRingBufferLastRenderUnderrun(const DRPCMRingBuffer *ring);

/// Marks that the producer has written every frame this ring will ever hold.
void DRPCMRingBufferMarkSourceEnded(DRPCMRingBuffer *ring);
int DRPCMRingBufferSourceEnded(const DRPCMRingBuffer *ring);

/// Timeline metadata for the ring's playback position. `baseTime` is the
/// media time of the ring's first frame (nonzero after a seek); `duration` is
/// the active entry duration in seconds (zero when unknown). Writes are
/// atomic so the render callback can read them without locking.
void DRPCMRingBufferSetTimelineBaseTime(DRPCMRingBuffer *ring, double baseTime);
void DRPCMRingBufferSetTimelineDuration(DRPCMRingBuffer *ring, double duration);
double DRPCMRingBufferTimelineBaseTime(const DRPCMRingBuffer *ring);
double DRPCMRingBufferTimelineDuration(const DRPCMRingBuffer *ring);

/// Router connecting a current playback ring to an optional preloaded next
/// ring. The render callback reads from current and switches to next
/// atomically when current is ended and drained, filling the same callback
/// seamlessly across the boundary.
typedef struct DRRingRouter DRRingRouter;

DRRingRouter *DRRingRouterCreate(void);
void DRRingRouterDestroy(DRRingRouter *router);

void DRRingRouterSetCurrent(DRRingRouter *router, DRPCMRingBuffer *ring);
void DRRingRouterSetNext(DRRingRouter *router, DRPCMRingBuffer *ring);
DRPCMRingBuffer *DRRingRouterGetCurrent(const DRRingRouter *router);

size_t DRRingRouterReadStereo(
    DRRingRouter *router,
    float *left,
    float *right,
    size_t frameCount
);

/// Attempts to switch current to next when current is ended and drained.
/// Returns 1 if a switch happened.
int DRRingRouterPromoteNextIfReady(DRRingRouter *router);

uint64_t DRRingRouterSwitchCount(const DRRingRouter *router);
uint64_t DRRingRouterCurrentFramesRead(const DRRingRouter *router);
uint64_t DRRingRouterCurrentFramesWritten(const DRRingRouter *router);
void DRRingRouterSetLastRenderUnderrun(DRRingRouter *router, int didUnderrun);
int DRRingRouterLastRenderUnderrun(const DRRingRouter *router);

/// Lock-free playback clock shared between the real-time render callback and
/// the main thread.
///
/// The clock keeps two single-writer snapshots:
/// - the control snapshot, written on the owner/main thread on transport or
///   timeline changes (seek, entry switch, pause, rate, duration);
/// - the render anchor, written only by the render callback on every buffer
///   and tagged with the control generation it observed.
///
/// Reads return the render anchor when it belongs to the latest control
/// generation, otherwise the control snapshot. Both snapshots use a seqlock
/// with a single writer; the render callback never blocks, allocates, or
/// spins on a writer lock.
typedef struct DRPlayerClock DRPlayerClock;

typedef struct {
    double renderedTime;
    double referenceHostTime;
    double duration;
    double playbackRate;
    uint32_t isAdvancing;
    uint64_t generation;
} DRPlayerClockSnapshot;

DRPlayerClock *DRPlayerClockCreate(void);
void DRPlayerClockDestroy(DRPlayerClock *clock);

/// Publishes the main-thread control snapshot and advances the control
/// generation. Must be called from a single owner thread.
void DRPlayerClockPublishControl(
    DRPlayerClock *clock,
    double renderedTime,
    double referenceHostTime,
    double duration,
    double playbackRate,
    int isAdvancing
);

/// Publishes a render-callback anchor for `generation`. Must be called from
/// the single audio render thread and performs no allocation or locking.
void DRPlayerClockPublishRenderAnchor(
    DRPlayerClock *clock,
    uint64_t generation,
    double renderedTime,
    double referenceHostTime,
    double duration,
    double playbackRate,
    int isAdvancing
);

uint64_t DRPlayerClockControlGeneration(const DRPlayerClock *clock);

/// Reads the effective snapshot. Allocation-free and lock-free.
void DRPlayerClockRead(DRPlayerClock *clock, DRPlayerClockSnapshot *snapshot);

void DRPlayerClockSetPlaybackRate(DRPlayerClock *clock, double rate);
double DRPlayerClockPlaybackRate(const DRPlayerClock *clock);
void DRPlayerClockSetAdvancingAllowed(DRPlayerClock *clock, int allowed);
int DRPlayerClockAdvancingAllowed(const DRPlayerClock *clock);
void DRPlayerClockSetOutputLatency(DRPlayerClock *clock, double latency);
double DRPlayerClockOutputLatency(const DRPlayerClock *clock);

#ifdef __cplusplus
}
#endif

#include "CDabPlayerMix.h"

#endif /* CDabPlayerRing_h */
