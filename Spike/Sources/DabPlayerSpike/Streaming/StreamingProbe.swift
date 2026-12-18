import AudioToolbox
import Foundation

public struct StreamingStartupResult: Sendable {
    public let strategy: String
    public let fileSize: Int64
    public let blockSize: Int?
    public let bytesBeforeFirstPCM: Int
    public let payloadRequestsBeforeFirstPCM: Int
    public let headRequests: Int
    public let timeToFirstPCM: TimeInterval
    public let firstNonZeroBlockFrames: Int
    public let totalDecodedFrames: Int
    public let totalBytesFetched: Int
    public let totalPayloadRequests: Int
    public let fetchLogBeforeFirstPCM: [RangeFetchRecord]
}

public enum StreamingProbeError: Error, CustomStringConvertible, Sendable {
    case unexpectedStatus(Int)
    case noNonZeroPCMDecoded

    public var description: String {
        switch self {
        case .unexpectedStatus(let status): return "unexpected HTTP status \(status)"
        case .noNonZeroPCMDecoded: return "decoded stream produced no non-zero PCM"
        }
    }
}

/// Measures time-to-first-decoded-PCM and bytes fetched before that point for
/// two M4A access strategies:
/// - whole-file: download the complete resource, then parse/decode from memory
/// - block-cached range: HEAD size, lazy Range GETs in fixed-size blocks through
///   AudioFileOpenWithCallbacks / ExtAudioFile
public enum StreamingProbe {
    public static func measureWholeFile(
        url: URL,
        fileTypeHint: AudioFileTypeID = kAudioFileMPEG4Type
    ) throws -> StreamingStartupResult {
        let start = DispatchTime.now().uptimeNanoseconds
        let response = try HTTPRangeClient.fetchFull(url: url)
        guard response.statusCode == 200 else {
            throw StreamingProbeError.unexpectedStatus(response.statusCode)
        }
        let data = response.body
        let source = MemoryByteSource(
            data: data,
            bytesFetched: data.count,
            payloadRequestCount: 1
        )
        let audio = try CallbackAudioFile(source: source, fileTypeHint: fileTypeHint)
        try audio.configurePCMOutput()

        var totalFrames = 0
        var firstNonZeroFrames = 0
        var timeToFirst: TimeInterval = 0
        var bytesAtFirst = 0
        var requestsAtFirst = 0
        var headRequests = 0

        while true {
            let chunk = try audio.readPCM(maxFrames: 4096)
            if chunk.isEmpty { break }
            totalFrames += chunk.count
            if firstNonZeroFrames == 0 {
                let peak = chunk.reduce(Float(0)) { max($0, abs($1)) }
                if peak > 0 {
                    let now = DispatchTime.now().uptimeNanoseconds
                    timeToFirst = Double(now &- start) / 1_000_000_000
                    firstNonZeroFrames = chunk.count
                    bytesAtFirst = source.bytesFetched
                    requestsAtFirst = source.payloadRequestCount
                    headRequests = 0
                }
            }
        }
        guard firstNonZeroFrames > 0 else {
            throw StreamingProbeError.noNonZeroPCMDecoded
        }
        return StreamingStartupResult(
            strategy: "whole-file",
            fileSize: source.size,
            blockSize: nil,
            bytesBeforeFirstPCM: bytesAtFirst,
            payloadRequestsBeforeFirstPCM: requestsAtFirst,
            headRequests: headRequests,
            timeToFirstPCM: timeToFirst,
            firstNonZeroBlockFrames: firstNonZeroFrames,
            totalDecodedFrames: totalFrames,
            totalBytesFetched: source.bytesFetched,
            totalPayloadRequests: source.payloadRequestCount,
            fetchLogBeforeFirstPCM: []
        )
    }

    public static func measureBlockCachedRange(
        url: URL,
        blockSize: Int,
        fileTypeHint: AudioFileTypeID = kAudioFileMPEG4Type
    ) throws -> StreamingStartupResult {
        let start = DispatchTime.now().uptimeNanoseconds
        let source = try BlockCachedHTTPSource(url: url, blockSize: blockSize)
        let audio = try CallbackAudioFile(source: source, fileTypeHint: fileTypeHint)
        try audio.configurePCMOutput()

        var totalFrames = 0
        var firstNonZeroFrames = 0
        var timeToFirst: TimeInterval = 0
        var bytesAtFirst = 0
        var requestsAtFirst = 0
        var headRequests = 0
        var logAtFirst: [RangeFetchRecord] = []

        while true {
            let chunk = try audio.readPCM(maxFrames: 4096)
            if chunk.isEmpty { break }
            totalFrames += chunk.count
            if firstNonZeroFrames == 0 {
                let peak = chunk.reduce(Float(0)) { max($0, abs($1)) }
                if peak > 0 {
                    let now = DispatchTime.now().uptimeNanoseconds
                    timeToFirst = Double(now &- start) / 1_000_000_000
                    firstNonZeroFrames = chunk.count
                    bytesAtFirst = source.bytesFetched
                    requestsAtFirst = source.payloadRequestCount
                    headRequests = source.headRequestCount
                    logAtFirst = source.fetchLog
                }
            }
        }
        guard firstNonZeroFrames > 0 else {
            throw StreamingProbeError.noNonZeroPCMDecoded
        }
        return StreamingStartupResult(
            strategy: "block-cached-range",
            fileSize: source.size,
            blockSize: blockSize,
            bytesBeforeFirstPCM: bytesAtFirst,
            payloadRequestsBeforeFirstPCM: requestsAtFirst,
            headRequests: headRequests,
            timeToFirstPCM: timeToFirst,
            firstNonZeroBlockFrames: firstNonZeroFrames,
            totalDecodedFrames: totalFrames,
            totalBytesFetched: source.bytesFetched,
            totalPayloadRequests: source.payloadRequestCount,
            fetchLogBeforeFirstPCM: logAtFirst
        )
    }
}
