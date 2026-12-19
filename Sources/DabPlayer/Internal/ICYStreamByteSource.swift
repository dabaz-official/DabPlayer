import Foundation

private final class ICYStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    weak var owner: ICYStreamingByteSource?

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let owner else {
            completionHandler(.cancel)
            return
        }
        completionHandler(owner.handleResponse(response))
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        owner?.handleData(data, task: dataTask)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        owner?.handleCompletion(error: error)
        if let error = error as NSError?,
           error.domain == NSURLErrorDomain,
           error.code == NSURLErrorCancelled {
            session.invalidateAndCancel()
        } else {
            session.finishTasksAndInvalidate()
        }
    }
}

/// Sequential HTTP byte source for ICY-shoutcast/icecast streams (and other
/// responses without a fixed length). It requests `Icy-MetaData: 1`, strips
/// in-band metadata blocks according to `icy-metaint`, and exposes logical
/// audio bytes through an append-only bounded window. The source is
/// non-seekable and reports an unknown length.
final class ICYStreamingByteSource: ByteSource, @unchecked Sendable {
    private static let tailProbeThreshold = Int64.max - 4_096
    private static let maxReadChunk = 8_192
    private static let retainLookbackBytes: Int64 = 256 * 1024
    private static let maxBufferedBodyBytes = 512 * 1024

    let size: Int64 = .max
    var isSeekable: Bool { false }

    private let condition = NSCondition()
    private let delegate = ICYStreamDelegate()
    private var session: URLSession?
    private var task: URLSessionDataTask?

    private var responseHandled = false
    private var startError: ByteSourceError?
    private var streamError: ByteSourceError?
    private var finished = false
    private var metaint = 0
    private var demuxer: ICYStreamDemuxer?
    private var rawBuffer = Data()
    private var logicalBuffer = Data()
    private var logicalBaseOffset: Int64 = 0
    private var highestRequestedOffset: Int64 = 0
    private var isSuspended = false

    private var metadataSnapshot: [String: String] = [:]
    private var lastQueuedMetadata: [String: String]?
    private var pendingMetadataEvents: [[String: String]] = []

    init(url: URL, headers: [String: String], timeout: TimeInterval = 30) throws {
        let requestHeaders = headersRequestingICYMetadata(headers)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeout
        for (name, value) in requestHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = timeout
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "DabPlayer.ICYStream"
        let session = URLSession(
            configuration: configuration,
            delegate: delegate,
            delegateQueue: queue
        )
        let task = session.dataTask(with: request)
        self.session = session
        self.task = task
        delegate.owner = self
        task.resume()

        do {
            try waitForResponse(timeout: timeout)
        } catch {
            task.cancel()
            session.invalidateAndCancel()
            throw error
        }
    }

    deinit {
        task?.cancel()
        session?.invalidateAndCancel()
    }

    func read(at offset: Int64, count: Int) throws -> Data {
        // AudioToolbox probes near the declared file size for trailing tags;
        // the synthetic length is unknown, so report an empty tail immediately.
        if offset >= Self.tailProbeThreshold {
            return Data()
        }
        guard offset >= 0, count > 0 else { return Data() }

        condition.lock()
        defer { condition.unlock() }
        while true {
            parseAvailableLocked()
            if offset < logicalBaseOffset {
                throw ByteSourceError.transport("stream read requested behind retained buffer")
            }
            let availableEnd = logicalBaseOffset + Int64(logicalBuffer.count)
            if offset < availableEnd {
                let start = Int(offset - logicalBaseOffset)
                let take = min(count, Self.maxReadChunk, logicalBuffer.count - start)
                let data = logicalBuffer.subdata(in: start..<(start + take))
                highestRequestedOffset = max(highestRequestedOffset, offset)
                pruneAndResumeIfNeededLocked()
                return data
            }
            if let streamError {
                throw streamError
            }
            if finished {
                return Data()
            }
            if Task.isCancelled {
                throw CancellationError()
            }
            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.05))
        }
    }

    func drainMetadataEvents() -> [[String: String]] {
        condition.lock()
        defer { condition.unlock() }
        let events = pendingMetadataEvents
        pendingMetadataEvents.removeAll(keepingCapacity: true)
        return events
    }

    fileprivate func handleResponse(_ response: URLResponse) -> URLSession.ResponseDisposition {
        guard let httpResponse = response as? HTTPURLResponse else {
            failStart(.transport("non-HTTP response"))
            return .cancel
        }
        var headers: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            headers[String(describing: key).lowercased()] = String(describing: value)
        }
        guard httpResponse.statusCode == 200 else {
            failStart(.badStatus(httpResponse.statusCode))
            return .cancel
        }
        var parsedMetaint = 0
        if let value = headers["icy-metaint"] {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsed = Int(trimmed), parsed > 0 else {
                failStart(.invalidICYMetadata("icy-metaint=\(value)"))
                return .cancel
            }
            parsedMetaint = parsed
        }

        condition.lock()
        defer { condition.unlock() }
        if parsedMetaint > 0 {
            metaint = parsedMetaint
            demuxer = ICYStreamDemuxer(metaint: parsedMetaint)
        }
        let staticFields = ICYMetadataParser.headerFields(from: headers)
        if !staticFields.isEmpty {
            metadataSnapshot = staticFields
            lastQueuedMetadata = staticFields
            pendingMetadataEvents.append(staticFields)
        }
        responseHandled = true
        condition.broadcast()
        return .allow
    }

    fileprivate func handleData(_ data: Data, task: URLSessionDataTask) {
        guard !data.isEmpty else { return }
        condition.lock()
        defer { condition.unlock() }
        guard responseHandled, startError == nil, !finished else { return }
        rawBuffer.append(data)
        if !isSuspended,
           rawBuffer.count + logicalBuffer.count > Self.maxBufferedBodyBytes {
            isSuspended = true
            task.suspend()
        }
        condition.broadcast()
    }

    fileprivate func handleCompletion(error: Error?) {
        condition.lock()
        defer { condition.unlock() }
        if let error {
            let nsError = error as NSError
            let isCancelled = nsError.domain == NSURLErrorDomain
                && nsError.code == NSURLErrorCancelled
            if !isCancelled, startError == nil {
                streamError = .transport(error.localizedDescription)
            }
        }
        if !responseHandled {
            if startError == nil {
                startError = .transport("stream ended before HTTP response")
            }
            responseHandled = true
        }
        finished = true
        condition.broadcast()
    }

    private func failStart(_ error: ByteSourceError) {
        condition.lock()
        startError = error
        responseHandled = true
        condition.broadcast()
        condition.unlock()
    }

    private func waitForResponse(timeout: TimeInterval) throws {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date(timeIntervalSinceNow: timeout + 1)
        while !responseHandled {
            if let startError {
                throw startError
            }
            if Task.isCancelled {
                throw CancellationError()
            }
            if Date() >= deadline {
                throw ByteSourceError.timeout
            }
            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.05))
        }
        if let startError {
            throw startError
        }
    }

    private func parseAvailableLocked() {
        guard !rawBuffer.isEmpty else { return }
        guard var demuxer else {
            logicalBuffer.append(rawBuffer)
            rawBuffer.removeAll(keepingCapacity: true)
            return
        }
        let result = demuxer.consume(rawBuffer)
        self.demuxer = demuxer
        if !result.audio.isEmpty {
            logicalBuffer.append(result.audio)
        }
        if result.consumed >= rawBuffer.count {
            rawBuffer.removeAll(keepingCapacity: true)
        } else {
            rawBuffer.removeFirst(result.consumed)
        }
        for block in result.metadataBlocks {
            let fields = ICYMetadataParser.parseMetadataBlock(block)
            guard !fields.isEmpty else { continue }
            for (key, value) in fields {
                metadataSnapshot[key] = value
            }
            if metadataSnapshot != lastQueuedMetadata {
                lastQueuedMetadata = metadataSnapshot
                pendingMetadataEvents.append(metadataSnapshot)
            }
        }
    }

    private func pruneAndResumeIfNeededLocked() {
        let keepFrom = highestRequestedOffset - Self.retainLookbackBytes
        if keepFrom > logicalBaseOffset {
            let drop = min(Int(keepFrom - logicalBaseOffset), logicalBuffer.count)
            if drop >= 64 * 1024 {
                logicalBuffer.removeFirst(drop)
                logicalBaseOffset += Int64(drop)
            }
        }
        if isSuspended,
           rawBuffer.count + logicalBuffer.count < Self.maxBufferedBodyBytes / 2 {
            isSuspended = false
            task?.resume()
        }
    }
}
