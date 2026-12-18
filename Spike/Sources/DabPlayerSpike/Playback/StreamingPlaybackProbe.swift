import AudioToolbox
import Foundation

public struct StreamingPlaybackResult: Sendable {
    public let fixture: String
    public let fileSize: Int64
    public let startupThresholdFrames: Int
    public let startupObservedFrames: Int
    public let startupTime: TimeInterval
    public let bytesBeforeStartup: Int
    public let payloadRequestsBeforeStartup: Int
    public let headRequestsBeforeStartup: Int
    public let ringCapacityFrames: Int
    public let ringCapacityBytes: Int
    public let blockCacheCapacityBytes: Int?
    public let peakRingOccupancyFrames: Int
    public let decodedFrames: Int
    public let renderedFrames: Int
    public let firstNonZeroRenderedFrame: Int?
    public let timeToFirstRenderedNonZero: TimeInterval?
    public let maxAbsDiffFromExpected: Float
    public let renderedPCM: [Float]
}

public enum StreamingPlaybackError: Error, CustomStringConvertible, Sendable {
    case producerFailed(String)
    case startupTimedOut
    case renderMismatch(expected: Int, actual: Int)

    public var description: String {
        switch self {
        case .producerFailed(let message): return "decode producer failed: \(message)"
        case .startupTimedOut: return "producer did not reach the startup threshold"
        case .renderMismatch(let expected, let actual):
            return "rendered \(actual) frames, expected \(expected)"
        }
    }
}

private final class ProducerState: @unchecked Sendable {
    private let lock = NSLock()
    private var sourceStorage: (any RemoteByteSource)?
    private var errorStorage: String?
    private var finishedStorage = false
    private var decodedFramesStorage = 0
    private var peakOccupancyStorage = 0

    func setSource(_ source: any RemoteByteSource) {
        lock.lock()
        sourceStorage = source
        lock.unlock()
    }

    func setError(_ error: Error) {
        lock.lock()
        errorStorage = String(describing: error)
        lock.unlock()
    }

    func setFinished() {
        lock.lock()
        finishedStorage = true
        lock.unlock()
    }

    func addDecodedFrames(_ count: Int) {
        lock.lock()
        decodedFramesStorage += count
        lock.unlock()
    }

    func recordPeakOccupancy(_ count: Int) {
        lock.lock()
        if count > peakOccupancyStorage { peakOccupancyStorage = count }
        lock.unlock()
    }

    var snapshot: (source: (any RemoteByteSource)?, error: String?, finished: Bool, decodedFrames: Int, peakOccupancy: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (sourceStorage, errorStorage, finishedStorage, decodedFramesStorage, peakOccupancyStorage)
    }
}

/// Streams an MP3/M4A resource from a local HTTP server, decodes it on a
/// background thread into a bounded SPSC ring, and plays it through
/// AVAudioEngine's AVAudioSourceNode in offline manual rendering mode.
public enum StreamingPlaybackProbe {
    public static func measure(
        url: URL,
        fixtureName: String,
        fileTypeHint: AudioFileTypeID = 0,
        sampleRate: Double = 44_100,
        ringCapacityFrames: Int = 8_192,
        startupThresholdFrames: Int = 4_096,
        blockSize: Int = 8_192,
        maxCachedBlocks: Int = 16
    ) throws -> StreamingPlaybackResult {
        let ring = try makeRing(capacityFrames: ringCapacityFrames, channels: 1)
        let renderer = try SourceNodeRenderer(ring: ring, sampleRate: sampleRate)
        try renderer.start()
        defer { renderer.stop() }

        let state = ProducerState()
        let start = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let source = try BlockCachedHTTPSource(
                    url: url,
                    blockSize: blockSize,
                    maxCachedBlocks: maxCachedBlocks
                )
                state.setSource(source)
                let audio = try CallbackAudioFile(source: source, fileTypeHint: fileTypeHint)
                try audio.configurePCMOutput(sampleRate: sampleRate, channels: 1)
                while true {
                    let chunk = try audio.readPCM(maxFrames: 4_096)
                    if chunk.isEmpty { break }
                    var offset = 0
                    while offset < chunk.count {
                        let written = chunk.withUnsafeBufferPointer { buffer in
                            ring.write(buffer.baseAddress! + offset, frameCount: chunk.count - offset)
                        }
                        if written == 0 {
                            usleep(100)
                        } else {
                            offset += written
                            state.addDecodedFrames(written)
                        }
                        state.recordPeakOccupancy(ring.availableRead)
                    }
                }
            } catch {
                state.setError(error)
            }
            state.setFinished()
        }

        // Wait for the startup threshold before starting to render.
        var startupObservedFrames = 0
        var startupTime: TimeInterval = 0
        var bytesAtStartup = 0
        var requestsAtStartup = 0
        var headRequestsAtStartup = 0
        var peakOccupancy = 0

        while true {
            let snapshot = state.snapshot
            if let source = snapshot.source {
                let bytes = source.bytesFetched
                let requests = source.payloadRequestCount
                let headRequests = (source as? BlockCachedHTTPSource)?.headRequestCount ?? 0
                let occupancy = ring.availableRead
                peakOccupancy = max(peakOccupancy, snapshot.peakOccupancy, occupancy)
                if occupancy >= startupThresholdFrames || (snapshot.finished && occupancy > 0) {
                    let now = DispatchTime.now().uptimeNanoseconds
                    startupObservedFrames = occupancy
                    startupTime = Double(now &- start) / 1_000_000_000
                    bytesAtStartup = bytes
                    requestsAtStartup = requests
                    headRequestsAtStartup = headRequests
                    break
                }
            }
            if let error = snapshot.error {
                throw StreamingPlaybackError.producerFailed(error)
            }
            if snapshot.finished && ring.availableRead == 0 {
                throw StreamingPlaybackError.producerFailed("producer finished before any PCM was available")
            }
            if Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000_000 > 30 {
                throw StreamingPlaybackError.startupTimedOut
            }
            usleep(200)
        }

        // Progressive offline rendering: render only when the ring has enough
        // frames (or the producer is finished) so the pull graph never underruns.
        var rendered: [Float] = []
        var firstNonZeroFrame: Int?
        var firstNonZeroTime: TimeInterval?
        while true {
            let snapshot = state.snapshot
            if let error = snapshot.error {
                throw StreamingPlaybackError.producerFailed(error)
            }
            let available = ring.availableRead
            peakOccupancy = max(peakOccupancy, snapshot.peakOccupancy, available)
            if available > 0 && (available >= 4_096 || snapshot.finished) {
                let toRender = min(4_096, available)
                let chunk = try renderer.render(maxFrames: toRender)
                guard chunk.count == toRender else {
                    throw StreamingPlaybackError.renderMismatch(expected: toRender, actual: chunk.count)
                }
                if firstNonZeroFrame == nil, let offset = chunk.firstIndex(where: { $0 != 0 }) {
                    firstNonZeroFrame = rendered.count + offset
                    let now = DispatchTime.now().uptimeNanoseconds
                    firstNonZeroTime = Double(now &- start) / 1_000_000_000
                }
                rendered.append(contentsOf: chunk)
                continue
            }
            if snapshot.finished && available == 0 {
                break
            }
            usleep(200)
        }

        let final = state.snapshot
        let source = final.source
        let expectedFrames = try OfflineDecoder.decodeFixture(named: fixtureName)
        let expectedCount = min(expectedFrames.count, rendered.count)
        var maxDiff: Float = 0
        for index in 0..<expectedCount {
            maxDiff = max(maxDiff, abs(expectedFrames[index] - rendered[index]))
        }
        if expectedFrames.count != rendered.count {
            maxDiff = .infinity
        }

        return StreamingPlaybackResult(
            fixture: fixtureName,
            fileSize: source?.size ?? 0,
            startupThresholdFrames: startupThresholdFrames,
            startupObservedFrames: startupObservedFrames,
            startupTime: startupTime,
            bytesBeforeStartup: bytesAtStartup,
            payloadRequestsBeforeStartup: requestsAtStartup,
            headRequestsBeforeStartup: headRequestsAtStartup,
            ringCapacityFrames: ringCapacityFrames,
            ringCapacityBytes: ringCapacityFrames * ring.channels * MemoryLayout<Float>.size,
            blockCacheCapacityBytes: (source as? BlockCachedHTTPSource)?.cacheCapacityBytes,
            peakRingOccupancyFrames: peakOccupancy,
            decodedFrames: final.decodedFrames,
            renderedFrames: rendered.count,
            firstNonZeroRenderedFrame: firstNonZeroFrame,
            timeToFirstRenderedNonZero: firstNonZeroTime,
            maxAbsDiffFromExpected: maxDiff,
            renderedPCM: rendered
        )
    }

    private static func makeRing(capacityFrames: Int, channels: Int) throws -> PCMRingBuffer {
        guard let ring = PCMRingBuffer(capacityFrames: capacityFrames, channels: channels) else {
            throw AudioGraphError.formatCreationFailed
        }
        return ring
    }
}
