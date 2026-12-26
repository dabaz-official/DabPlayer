import CDabPlayerRing
import Foundation

/// Swift owner for an immutable C timeline pointing at one PCM ring.
final class DeckTimelineHandle: @unchecked Sendable {
    let handle: OpaquePointer
    let ring: PCMRingBuffer
    let baseFrame: Int64

    init?(ring: PCMRingBuffer, baseFrame: Int64) {
        guard let handle = DRMixTimelineCreate(ring.handle, baseFrame) else {
            return nil
        }
        self.handle = handle
        self.ring = ring
        self.baseFrame = baseFrame
    }

    deinit {
        DRMixTimelineDestroy(handle)
    }
}

/// Swift owner for an immutable C gain schedule.
final class GainScheduleHandle: @unchecked Sendable {
    let handle: OpaquePointer
    let envelope: DeckGainEnvelope

    init?(envelope: DeckGainEnvelope) {
        guard !envelope.points.isEmpty,
              let handle = DRGainScheduleCreate(envelope.points.count)
        else {
            return nil
        }
        for (index, point) in envelope.points.enumerated() {
            DRGainScheduleSetPoint(handle, index, point.frame, point.gain)
        }
        self.handle = handle
        self.envelope = envelope
    }

    deinit {
        DRGainScheduleDestroy(handle)
    }
}


/// Swift owner for an immutable C playback-rate schedule.
final class RateScheduleHandle: @unchecked Sendable {
    let handle: OpaquePointer
    let points: [DeckPlaybackRatePoint]

    init?(points: [DeckPlaybackRatePoint]) {
        guard !points.isEmpty,
              let handle = DRRateScheduleCreate(points.count)
        else {
            return nil
        }
        for (index, point) in points.enumerated() {
            DRRateScheduleSetPoint(handle, index, point.busFrame, point.rate)
        }
        self.handle = handle
        self.points = points
    }

    deinit {
        DRRateScheduleDestroy(handle)
    }
}

/// Swift owner for an immutable C continuous playback-rate ramp.
final class RateRampHandle: @unchecked Sendable {
    let handle: OpaquePointer
    let ramp: DeckPlaybackRateRamp

    init?(ramp: DeckPlaybackRateRamp) {
        guard let handle = DRRateRampCreate(
            ramp.startBusFrame,
            ramp.endBusFrame,
            ramp.startRate,
            ramp.endRate
        ) else {
            return nil
        }
        self.handle = handle
        self.ramp = ramp
    }

    deinit {
        DRRateRampDestroy(handle)
    }
}

/// Swift owner for an immutable C low-pass filter schedule.
final class FilterScheduleHandle: @unchecked Sendable {
    let handle: OpaquePointer
    let points: [DeckFilterPoint]

    init?(points: [DeckFilterPoint]) {
        guard !points.isEmpty,
              let handle = DRFilterScheduleCreate(points.count)
        else {
            return nil
        }
        for (index, point) in points.enumerated() {
            DRFilterScheduleSetPoint(
                handle,
                index,
                point.busFrame,
                point.isBypassed ? 1 : 0,
                point.cutoffHz
            )
        }
        DRFilterScheduleFinalize(handle)
        self.handle = handle
        self.points = points
    }

    deinit {
        DRFilterScheduleDestroy(handle)
    }
}

/// Swift owner for one C deck control block.
final class DeckMixControl: @unchecked Sendable {
    let handle: OpaquePointer
    let clockHandle: OpaquePointer

    init?(sampleRate: Double) {
        guard let handle = DRMixDeckCreate(sampleRate) else {
            return nil
        }
        self.handle = handle
        guard let clock = DRMixDeckClock(handle) else {
            DRMixDeckDestroy(handle)
            return nil
        }
        self.clockHandle = clock
    }

    deinit {
        DRMixDeckDestroy(handle)
    }

    func replaceTimeline(_ timeline: DeckTimelineHandle?) {
        _ = DRMixDeckReplaceTimelineAndReset(handle, timeline?.handle)
    }

    func setPlaying(_ playing: Bool, startBusFrame: Int64) {
        DRMixDeckSetPlayingRequest(handle, playing ? 1 : 0, startBusFrame)
    }

    func setScalarGain(_ gain: Float) {
        DRMixDeckSetScalarGain(handle, gain)
    }

    func setSchedule(_ schedule: GainScheduleHandle?) {
        _ = DRMixDeckSetSchedule(handle, schedule?.handle)
    }

    func setPlaybackRate(_ rate: Float) {
        DRMixDeckSetPlaybackRate(handle, rate)
    }

    func setRateSchedule(_ schedule: RateScheduleHandle?) {
        _ = DRMixDeckSetRateSchedule(handle, schedule?.handle)
    }

    func setRateRamp(_ ramp: RateRampHandle?) {
        _ = DRMixDeckSetRateRamp(handle, ramp?.handle)
    }

    func setFilterSchedule(_ schedule: FilterScheduleHandle?) {
        _ = DRMixDeckSetFilterSchedule(handle, schedule?.handle)
    }

    var mediaPositionFrames: Double {
        DRMixDeckMediaPositionFrames(handle)
    }

    func setDeclickFrames(_ frames: Int) {
        DRMixDeckSetDeclickFrames(handle, UInt32(max(0, frames)))
    }

    var naturalEnded: Bool {
        DRMixDeckNaturalEnded(handle) != 0
    }

    var consuming: Bool {
        DRMixDeckConsuming(handle) != 0
    }

    var lastRenderUnderrun: Bool {
        DRMixDeckLastRenderUnderrun(handle) != 0
    }
}

extension PlayerClock {
    init(snapshot: DRPlayerClockSnapshot, outputLatency: TimeInterval) {
        self.init(
            renderedTime: snapshot.renderedTime,
            referenceHostTime: snapshot.referenceHostTime,
            duration: snapshot.duration,
            playbackRate: snapshot.playbackRate,
            outputLatency: outputLatency,
            isAdvancing: snapshot.isAdvancing != 0
        )
    }
}
