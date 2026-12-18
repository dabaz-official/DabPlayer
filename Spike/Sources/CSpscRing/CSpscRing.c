#include "CSpscRing.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct DRPCMRingBuffer {
    size_t capacityFrames;
    size_t mask;
    size_t channels;
    float *storage;
    // Free-running frame counters. Producer owns writeIndex; consumer owns
    // readIndex. Each side loads the other counter with acquire ordering and
    // publishes its own counter with release ordering.
    _Atomic uint64_t writeIndex;
    _Atomic uint64_t readIndex;
};

static int is_power_of_two(size_t value) {
    return value != 0 && (value & (value - 1)) == 0;
}

DRPCMRingBuffer *DRPCMRingBufferCreate(size_t capacityFrames, size_t channels) {
    if (!is_power_of_two(capacityFrames) || channels == 0) {
        return NULL;
    }
    if (capacityFrames > SIZE_MAX / channels / sizeof(float)) {
        return NULL;
    }
    DRPCMRingBuffer *ring = (DRPCMRingBuffer *)calloc(1, sizeof(DRPCMRingBuffer));
    if (ring == NULL) {
        return NULL;
    }
    ring->storage = (float *)calloc(capacityFrames * channels, sizeof(float));
    if (ring->storage == NULL) {
        free(ring);
        return NULL;
    }
    ring->capacityFrames = capacityFrames;
    ring->mask = capacityFrames - 1;
    ring->channels = channels;
    atomic_init(&ring->writeIndex, 0);
    atomic_init(&ring->readIndex, 0);
    return ring;
}

void DRPCMRingBufferDestroy(DRPCMRingBuffer *ring) {
    if (ring == NULL) {
        return;
    }
    free(ring->storage);
    free(ring);
}

size_t DRPCMRingBufferCapacityFrames(const DRPCMRingBuffer *ring) {
    return ring->capacityFrames;
}

size_t DRPCMRingBufferChannels(const DRPCMRingBuffer *ring) {
    return ring->channels;
}

size_t DRPCMRingBufferAvailableRead(const DRPCMRingBuffer *ring) {
    uint64_t writeIndex = atomic_load_explicit(&ring->writeIndex, memory_order_acquire);
    uint64_t readIndex = atomic_load_explicit(&ring->readIndex, memory_order_relaxed);
    uint64_t used = writeIndex - readIndex;
    return used > ring->capacityFrames ? ring->capacityFrames : (size_t)used;
}

size_t DRPCMRingBufferAvailableWrite(const DRPCMRingBuffer *ring) {
    uint64_t writeIndex = atomic_load_explicit(&ring->writeIndex, memory_order_relaxed);
    uint64_t readIndex = atomic_load_explicit(&ring->readIndex, memory_order_acquire);
    uint64_t used = writeIndex - readIndex;
    if (used >= ring->capacityFrames) {
        return 0;
    }
    return ring->capacityFrames - (size_t)used;
}

size_t DRPCMRingBufferWrite(DRPCMRingBuffer *ring, const float *frames, size_t frameCount) {
    uint64_t writeIndex = atomic_load_explicit(&ring->writeIndex, memory_order_relaxed);
    uint64_t readIndex = atomic_load_explicit(&ring->readIndex, memory_order_acquire);
    uint64_t used = writeIndex - readIndex;
    size_t freeFrames = used >= ring->capacityFrames ? 0 : ring->capacityFrames - (size_t)used;
    if (frameCount > freeFrames) {
        frameCount = freeFrames;
    }
    if (frameCount == 0) {
        return 0;
    }

    size_t writeOffset = (size_t)(writeIndex & ring->mask);
    size_t firstFrames = ring->capacityFrames - writeOffset;
    if (firstFrames > frameCount) {
        firstFrames = frameCount;
    }
    size_t rowBytes = ring->channels * sizeof(float);
    memcpy(ring->storage + writeOffset * ring->channels, frames, firstFrames * rowBytes);
    size_t remainingFrames = frameCount - firstFrames;
    if (remainingFrames > 0) {
        memcpy(ring->storage, frames + firstFrames * ring->channels, remainingFrames * rowBytes);
    }

    // Release publish: all sample writes above happen before the consumer sees
    // the updated writeIndex.
    atomic_store_explicit(&ring->writeIndex, writeIndex + frameCount, memory_order_release);
    return frameCount;
}

size_t DRPCMRingBufferRead(DRPCMRingBuffer *ring, float *frames, size_t frameCount) {
    uint64_t readIndex = atomic_load_explicit(&ring->readIndex, memory_order_relaxed);
    uint64_t writeIndex = atomic_load_explicit(&ring->writeIndex, memory_order_acquire);
    uint64_t available = writeIndex - readIndex;
    if (available > ring->capacityFrames) {
        available = ring->capacityFrames;
    }
    if (frameCount > available) {
        frameCount = (size_t)available;
    }
    if (frameCount == 0) {
        return 0;
    }

    size_t readOffset = (size_t)(readIndex & ring->mask);
    size_t firstFrames = ring->capacityFrames - readOffset;
    if (firstFrames > frameCount) {
        firstFrames = frameCount;
    }
    size_t rowBytes = ring->channels * sizeof(float);
    memcpy(frames, ring->storage + readOffset * ring->channels, firstFrames * rowBytes);
    size_t remainingFrames = frameCount - firstFrames;
    if (remainingFrames > 0) {
        memcpy(frames + firstFrames * ring->channels, ring->storage, remainingFrames * rowBytes);
    }

    // Release publish: all sample reads above finish before the producer sees
    // the freed space.
    atomic_store_explicit(&ring->readIndex, readIndex + frameCount, memory_order_release);
    return frameCount;
}
