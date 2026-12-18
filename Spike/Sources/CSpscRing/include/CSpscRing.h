#ifndef CSpscRing_h
#define CSpscRing_h

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Single-producer, single-consumer lock-free ring buffer of interleaved
/// 32-bit float PCM frames.
///
/// - Create and destroy from the owner thread; never from a real-time render
///   callback.
/// - Write must be called from exactly one producer thread (e.g. decoder).
/// - Read must be called from exactly one consumer thread (e.g. render callback).
/// - Capacity must be a non-zero power of two.
/// - Write and read perform no allocation and take no locks.
typedef struct DRPCMRingBuffer DRPCMRingBuffer;

DRPCMRingBuffer *DRPCMRingBufferCreate(size_t capacityFrames, size_t channels);
void DRPCMRingBufferDestroy(DRPCMRingBuffer *ring);

size_t DRPCMRingBufferCapacityFrames(const DRPCMRingBuffer *ring);
size_t DRPCMRingBufferChannels(const DRPCMRingBuffer *ring);
size_t DRPCMRingBufferAvailableRead(const DRPCMRingBuffer *ring);
size_t DRPCMRingBufferAvailableWrite(const DRPCMRingBuffer *ring);

/// Writes up to frameCount interleaved frames. Returns frames written.
size_t DRPCMRingBufferWrite(DRPCMRingBuffer *ring, const float *frames, size_t frameCount);

/// Reads up to frameCount interleaved frames. Returns frames read.
size_t DRPCMRingBufferRead(DRPCMRingBuffer *ring, float *frames, size_t frameCount);

#ifdef __cplusplus
}
#endif

#endif /* CSpscRing_h */
