import AudioToolbox
import Foundation

public struct SeekProbeResult: Sendable {
    public let fixture: String
    public let fileSize: Int64
    public let targetFrame: Int64
    public let targetTime: TimeInterval
    public let openTime: TimeInterval
    public let openBytes: Int
    public let openPayloadRequests: Int
    public let preSeekDecodedFrames: Int
    public let seekCallTime: TimeInterval
    public let seekTimeToFirstChunk: TimeInterval
    public let seekBytesToFirstChunk: Int
    public let seekRequestsToFirstChunk: Int
    public let seekCollectTime: TimeInterval
    public let seekBytesTotal: Int
    public let seekTotalRequests: Int
    public let collectedFrames: Int
    public let positionErrorFrames: Int
    public let referenceOnsetOffset: Int
    public let seekedOnsetOffset: Int
    public let alignedMaxAbsDiff: Float
    public let bytesBeforeSeek: Int
    public let requestsBeforeSeek: Int
    public let preSeekFetchLog: [RangeFetchRecord]
    public let seekFetchLog: [RangeFetchRecord]
}

public enum SeekProbeError: Error, CustomStringConvertible, Sendable {
    case emptyChunkBeforeSeek
    case onsetNotFound(fixture: String, threshold: Float)
    case alignedWindowOutOfRange

    public var description: String {
        switch self {
        case .emptyChunkBeforeSeek: return "no PCM decoded before seek"
        case .onsetNotFound(let fixture, let threshold):
            return "\(fixture): no marker onset above threshold \(threshold)"
        case .alignedWindowOutOfRange: return "aligned reference window is out of range"
        }
    }
}

/// Measures HTTP Range seek cost and decoded position accuracy through
/// AudioFileOpenWithCallbacks / ExtAudioFileSeek on a marker-track fixture.
/// The target is expected to lie in silence before a burst so the burst onset
/// inside the post-seek window reveals any frame offset.
public enum SeekProbe {
    public static func measure(
        url: URL,
        fixtureName: String,
        targetFrame: Int64,
        fileTypeHint: AudioFileTypeID = 0,
        blockSize: Int = 8_192,
        maxCachedBlocks: Int = 16,
        collectedFrames: Int = 16_384,
        onsetThreshold: Float = 0.05
    ) throws -> SeekProbeResult {
        let source = try BlockCachedHTTPSource(
            url: url,
            blockSize: blockSize,
            maxCachedBlocks: maxCachedBlocks
        )
        let openStart = DispatchTime.now().uptimeNanoseconds
        let audio = try CallbackAudioFile(source: source, fileTypeHint: fileTypeHint)
        try audio.configurePCMOutput()
        let openTime = elapsed(since: openStart)
        let openBytes = source.bytesFetched
        let openRequests = source.payloadRequestCount

        // Decode a little from the start to exercise the initial streaming path
        // before seeking.
        let preChunk = try audio.readPCM(maxFrames: 4_096)
        guard !preChunk.isEmpty else {
            throw SeekProbeError.emptyChunkBeforeSeek
        }
        let bytesBeforeSeek = source.bytesFetched
        let requestsBeforeSeek = source.payloadRequestCount
        let preSeekFetchLog = source.fetchLog
        let logCountBeforeSeek = preSeekFetchLog.count

        let seekStart = DispatchTime.now().uptimeNanoseconds
        try audio.seek(toFrame: targetFrame)
        let seekCallTime = elapsed(since: seekStart)
        let firstChunk = try audio.readPCM(maxFrames: 4_096)
        let seekTimeToFirstChunk = elapsed(since: seekStart)
        let bytesToFirstChunk = source.bytesFetched - bytesBeforeSeek
        let requestsToFirstChunk = source.payloadRequestCount - requestsBeforeSeek

        var collected = firstChunk
        while collected.count < collectedFrames {
            let chunk = try audio.readPCM(maxFrames: 4_096)
            if chunk.isEmpty { break }
            collected.append(contentsOf: chunk)
        }
        let seekCollectTime = elapsed(since: seekStart)
        let seekBytesTotal = source.bytesFetched - bytesBeforeSeek
        let seekTotalRequests = source.payloadRequestCount - requestsBeforeSeek
        let seekFetchLog = Array(source.fetchLog.dropFirst(logCountBeforeSeek))

        let reference = try OfflineDecoder.decodeFixture(named: fixtureName)
        let targetIndex = Int(targetFrame)
        guard targetIndex >= 0, targetIndex < reference.count else {
            throw SeekProbeError.alignedWindowOutOfRange
        }
        let referenceCount = min(collected.count, reference.count - targetIndex)
        let referenceSlice = Array(reference[targetIndex..<(targetIndex + referenceCount)])
        guard let referenceOnset = firstOnset(in: referenceSlice, threshold: onsetThreshold) else {
            throw SeekProbeError.onsetNotFound(fixture: fixtureName, threshold: onsetThreshold)
        }
        guard let seekedOnset = firstOnset(in: collected, threshold: onsetThreshold) else {
            throw SeekProbeError.onsetNotFound(fixture: fixtureName, threshold: onsetThreshold)
        }

        // If the seeked output starts at frame S and the reference window starts
        // at T, the marker onset appears at (M - S) vs (M - T), so S - T equals
        // referenceOnset - seekedOnset.
        let positionError = referenceOnset - seekedOnset
        let alignedReferenceStart = targetIndex + positionError
        let alignedCount = min(collected.count, reference.count - alignedReferenceStart)
        guard alignedReferenceStart >= 0, alignedCount > 0 else {
            throw SeekProbeError.alignedWindowOutOfRange
        }
        var maxDiff: Float = 0
        for index in 0..<alignedCount {
            maxDiff = max(maxDiff, abs(reference[alignedReferenceStart + index] - collected[index]))
        }
        if alignedCount < collected.count {
            maxDiff = .infinity
        }

        return SeekProbeResult(
            fixture: fixtureName,
            fileSize: source.size,
            targetFrame: targetFrame,
            targetTime: Double(targetFrame) / 44_100.0,
            openTime: openTime,
            openBytes: openBytes,
            openPayloadRequests: openRequests,
            preSeekDecodedFrames: preChunk.count,
            seekCallTime: seekCallTime,
            seekTimeToFirstChunk: seekTimeToFirstChunk,
            seekBytesToFirstChunk: bytesToFirstChunk,
            seekRequestsToFirstChunk: requestsToFirstChunk,
            seekCollectTime: seekCollectTime,
            seekBytesTotal: seekBytesTotal,
            seekTotalRequests: seekTotalRequests,
            collectedFrames: collected.count,
            positionErrorFrames: positionError,
            referenceOnsetOffset: referenceOnset,
            seekedOnsetOffset: seekedOnset,
            alignedMaxAbsDiff: maxDiff,
            bytesBeforeSeek: bytesBeforeSeek,
            requestsBeforeSeek: requestsBeforeSeek,
            preSeekFetchLog: preSeekFetchLog,
            seekFetchLog: seekFetchLog
        )
    }

    private static func firstOnset(in samples: [Float], threshold: Float) -> Int? {
        samples.firstIndex { abs($0) > threshold }
    }

    private static func elapsed(since start: UInt64) -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000_000
    }
}
