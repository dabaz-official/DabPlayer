#include "CDabPlayerRing.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct DRPCMRingBuffer {
    size_t capacityFrames;
    size_t mask;
    float *leftStorage;
    float *rightStorage;
    _Atomic uint64_t writeIndex;
    _Atomic uint64_t readIndex;
    _Atomic uint32_t lastRenderUnderrun;
};

static int is_power_of_two(size_t value) {
    return value != 0 && (value & (value - 1)) == 0;
}

DRPCMRingBuffer *DRPCMRingBufferCreate(size_t capacityFrames) {
    if (!is_power_of_two(capacityFrames) || capacityFrames > SIZE_MAX / sizeof(float)) {
        return NULL;
    }
    DRPCMRingBuffer *ring = (DRPCMRingBuffer *)calloc(1, sizeof(DRPCMRingBuffer));
    if (ring == NULL) {
        return NULL;
    }
    ring->leftStorage = (float *)calloc(capacityFrames, sizeof(float));
    ring->rightStorage = (float *)calloc(capacityFrames, sizeof(float));
    if (ring->leftStorage == NULL || ring->rightStorage == NULL) {
        free(ring->leftStorage);
        free(ring->rightStorage);
        free(ring);
        return NULL;
    }
    ring->capacityFrames = capacityFrames;
    ring->mask = capacityFrames - 1;
    atomic_init(&ring->writeIndex, 0);
    atomic_init(&ring->readIndex, 0);
    atomic_init(&ring->lastRenderUnderrun, 0);
    return ring;
}

void DRPCMRingBufferDestroy(DRPCMRingBuffer *ring) {
    if (ring == NULL) {
        return;
    }
    free(ring->leftStorage);
    free(ring->rightStorage);
    free(ring);
}

size_t DRPCMRingBufferCapacityFrames(const DRPCMRingBuffer *ring) {
    return ring->capacityFrames;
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

size_t DRPCMRingBufferWriteStereo(
    DRPCMRingBuffer *ring,
    const float *left,
    const float *right,
    size_t frameCount
) {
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
    size_t bytes = firstFrames * sizeof(float);
    memcpy(ring->leftStorage + writeOffset, left, bytes);
    memcpy(ring->rightStorage + writeOffset, right, bytes);
    size_t remainingFrames = frameCount - firstFrames;
    if (remainingFrames > 0) {
        size_t remainingBytes = remainingFrames * sizeof(float);
        memcpy(ring->leftStorage, left + firstFrames, remainingBytes);
        memcpy(ring->rightStorage, right + firstFrames, remainingBytes);
    }

    // Release publish: sample writes happen before the consumer sees the new index.
    atomic_store_explicit(&ring->writeIndex, writeIndex + frameCount, memory_order_release);
    return frameCount;
}

size_t DRPCMRingBufferReadStereo(
    DRPCMRingBuffer *ring,
    float *left,
    float *right,
    size_t frameCount
) {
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
    size_t bytes = firstFrames * sizeof(float);
    memcpy(left, ring->leftStorage + readOffset, bytes);
    memcpy(right, ring->rightStorage + readOffset, bytes);
    size_t remainingFrames = frameCount - firstFrames;
    if (remainingFrames > 0) {
        size_t remainingBytes = remainingFrames * sizeof(float);
        memcpy(left + firstFrames, ring->leftStorage, remainingBytes);
        memcpy(right + firstFrames, ring->rightStorage, remainingBytes);
    }

    // Release publish: sample reads finish before the producer sees the freed space.
    atomic_store_explicit(&ring->readIndex, readIndex + frameCount, memory_order_release);
    return frameCount;
}

uint64_t DRPCMRingBufferFramesWritten(const DRPCMRingBuffer *ring) {
    return atomic_load_explicit(&ring->writeIndex, memory_order_acquire);
}

uint64_t DRPCMRingBufferFramesRead(const DRPCMRingBuffer *ring) {
    return atomic_load_explicit(&ring->readIndex, memory_order_acquire);
}

void DRPCMRingBufferSetLastRenderUnderrun(DRPCMRingBuffer *ring, int didUnderrun) {
    atomic_store_explicit(
        &ring->lastRenderUnderrun,
        didUnderrun ? 1u : 0u,
        memory_order_relaxed
    );
}

int DRPCMRingBufferLastRenderUnderrun(const DRPCMRingBuffer *ring) {
    return atomic_load_explicit(&ring->lastRenderUnderrun, memory_order_relaxed) != 0;
}
