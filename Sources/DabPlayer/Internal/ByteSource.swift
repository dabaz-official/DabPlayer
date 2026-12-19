import Foundation

protocol ByteSource: AnyObject, Sendable {
    var size: Int64 { get }
    var isSeekable: Bool { get }
    func read(at offset: Int64, count: Int) throws -> Data
    /// Drain stream metadata snapshots parsed since the previous call.
    func drainMetadataEvents() -> [[String: String]]
}

extension ByteSource {
    var isSeekable: Bool { true }
    func drainMetadataEvents() -> [[String: String]] { [] }
}

enum ByteSourceError: Error, CustomStringConvertible, Sendable {
    case invalidURL
    case transport(String)
    case timeout
    case badStatus(Int)
    case missingHeader(String)
    case invalidRangeResponse(expected: String, actual: String?)
    case truncatedBody(expected: Int, actual: Int)
    case fileOpenFailed(path: String, code: Int32)
    case fileReadFailed(path: String, code: Int32)
    case invalidICYMetadata(String)

    var description: String {
        switch self {
        case .invalidURL: return "invalid URL"
        case .transport(let message): return "transport error: \(message)"
        case .timeout: return "request timed out"
        case .badStatus(let code): return "unexpected HTTP status \(code)"
        case .missingHeader(let name): return "missing HTTP header \(name)"
        case .invalidRangeResponse(let expected, let actual):
            return "unexpected Content-Range: expected \(expected), got \(actual ?? "nil")"
        case .truncatedBody(let expected, let actual):
            return "truncated body: expected \(expected) bytes, got \(actual)"
        case .fileOpenFailed(let path, let code):
            return "could not open file \(path) (errno \(code))"
        case .fileReadFailed(let path, let code):
            return "could not read file \(path) (errno \(code))"
        case .invalidICYMetadata(let message):
            return "invalid ICY metadata: \(message)"
        }
    }
}

struct HTTPResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

private final class ResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<HTTPResponse, ByteSourceError>?

    func store(_ value: Result<HTTPResponse, ByteSourceError>) {
        lock.lock()
        result = value
        lock.unlock()
    }

    func load() -> Result<HTTPResponse, ByteSourceError>? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }
}

/// Synchronous HTTP helper used only on background decode/producer queues.
enum HTTPRangeClient {
    static func fetch(
        url: URL,
        headers: [String: String],
        range: ClosedRange<Int64>? = nil,
        method: String = "GET",
        timeout: TimeInterval = 30
    ) throws -> HTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeout
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        }

        let box = ResponseBox()
        let semaphore = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error {
                box.store(.failure(.transport(error.localizedDescription)))
                return
            }
            guard let httpResponse = response as? HTTPURLResponse else {
                box.store(.failure(.transport("non-HTTP response")))
                return
            }
            var responseHeaders: [String: String] = [:]
            for (key, value) in httpResponse.allHeaderFields {
                responseHeaders[String(describing: key).lowercased()] = String(describing: value)
            }
            box.store(.success(HTTPResponse(
                statusCode: httpResponse.statusCode,
                headers: responseHeaders,
                body: data ?? Data()
            )))
        }
        task.resume()
        if semaphore.wait(timeout: .now() + timeout + 1) == .timedOut {
            task.cancel()
            throw ByteSourceError.timeout
        }
        guard let result = box.load() else {
            throw ByteSourceError.transport("no response recorded")
        }
        return try result.get()
    }
}

/// Bounded LRU block cache over HTTP Range requests. Every byte is fetched on
/// the producer thread; the render callback never touches this class.
final class HTTPRangeByteSource: ByteSource, @unchecked Sendable {
    private let url: URL
    private let headers: [String: String]
    private let blockSize: Int
    private let maxCachedBlocks: Int
    private let fetchChunkBlocks: Int
    private let lock = NSLock()
    private var blocks: [Int64: Data] = [:]
    private var cacheOrder: [Int64] = []
    private var fetchedPayloadBytesStorage = 0
    private var payloadRequestsStorage = 0
    let size: Int64
    let cacheCapacityBytes: Int

    init(
        url: URL,
        headers: [String: String],
        blockSize: Int = 8_192,
        maxCachedBlocks: Int = 16,
        fetchChunkBlocks: Int = 1,
        preflight: HTTPResponse? = nil
    ) throws {
        guard blockSize > 0, maxCachedBlocks > 0 else {
            throw ByteSourceError.invalidURL
        }
        self.url = url
        self.headers = headers
        self.blockSize = blockSize
        self.maxCachedBlocks = maxCachedBlocks
        self.fetchChunkBlocks = min(max(1, fetchChunkBlocks), maxCachedBlocks)
        self.cacheCapacityBytes = blockSize * maxCachedBlocks

        let headResponse: HTTPResponse
        if let preflight {
            headResponse = preflight
        } else {
            headResponse = try HTTPRangeClient.fetch(url: url, headers: headers, method: "HEAD")
        }
        var totalSize: Int64?
        if headResponse.statusCode == 200,
           let lengthText = headResponse.header("content-length"),
           let length = Int64(lengthText),
           length >= 0 {
            totalSize = length
        } else {
            // Fall back to a one-byte range probe for servers that reject HEAD.
            let probe = try HTTPRangeClient.fetch(
                url: url,
                headers: headers,
                range: 0...0,
                method: "GET"
            )
            if probe.statusCode == 206, let rangeHeader = probe.header("content-range"),
               let slash = rangeHeader.lastIndex(of: "/"),
               let total = Int64(rangeHeader[rangeHeader.index(after: slash)...]) {
                totalSize = total
            } else if probe.statusCode == 200 {
                totalSize = Int64(probe.body.count)
            }
        }
        guard let resolvedSize = totalSize else {
            throw ByteSourceError.missingHeader("Content-Length")
        }
        self.size = resolvedSize
    }

    /// Internal observation for seek/stream tests: payload bytes received.
    var fetchedPayloadBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return fetchedPayloadBytesStorage
    }

    /// Internal observation for seek/stream tests: Range GET count served.
    var payloadRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return payloadRequestsStorage
    }

    func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count > 0, offset < size else { return Data() }
        let endExclusive = min(offset + Int64(count), size)
        var cursor = offset
        var result = Data()
        result.reserveCapacity(Int(endExclusive - offset))

        while cursor < endExclusive {
            let blockIndex = cursor / Int64(blockSize)
            let block = try blockData(index: blockIndex)
            let blockStart = blockIndex * Int64(blockSize)
            let within = Int(cursor - blockStart)
            guard within < block.count else { break }
            let take = min(Int(endExclusive - cursor), block.count - within)
            result.append(block.subdata(in: within..<(within + take)))
            cursor += Int64(take)
        }
        return result
    }

    private func blockData(index: Int64) throws -> Data {
        lock.lock()
        if let existing = blocks[index] {
            if let position = cacheOrder.firstIndex(of: index) {
                cacheOrder.remove(at: position)
                cacheOrder.append(index)
            }
            lock.unlock()
            return existing
        }
        lock.unlock()

        let firstBlock = fetchChunkBlocks > 1
            ? (index / Int64(fetchChunkBlocks)) * Int64(fetchChunkBlocks)
            : index
        var lastBlock = firstBlock + Int64(fetchChunkBlocks) - 1
        let totalBlocks = (size + Int64(blockSize) - 1) / Int64(blockSize)
        if lastBlock >= totalBlocks {
            lastBlock = totalBlocks - 1
        }
        let start = firstBlock * Int64(blockSize)
        let last = min((lastBlock + 1) * Int64(blockSize) - 1, size - 1)
        let response = try HTTPRangeClient.fetch(
            url: url,
            headers: headers,
            range: start...last,
            method: "GET"
        )

        let expectedHeader = "bytes \(start)-\(last)/\(size)"
        let body: Data
        switch response.statusCode {
        case 206:
            guard response.header("content-range") == expectedHeader else {
                throw ByteSourceError.invalidRangeResponse(
                    expected: expectedHeader,
                    actual: response.header("content-range")
                )
            }
            body = response.body
        case 200:
            guard start == 0, last == size - 1 else {
                throw ByteSourceError.badStatus(200)
            }
            body = response.body
        default:
            throw ByteSourceError.badStatus(response.statusCode)
        }

        let expectedCount = Int(last - start + 1)
        guard body.count == expectedCount else {
            throw ByteSourceError.truncatedBody(expected: expectedCount, actual: body.count)
        }

        var requested: Data?
        var chunkBlocks: [(Int64, Data)] = []
        if fetchChunkBlocks > 1 {
            let byteCount = Int64(body.count)
            var blockIndex = firstBlock
            var cursor = 0
            while byteCount - Int64(cursor) > 0 {
                let blockStart = (blockIndex - firstBlock) * Int64(blockSize)
                guard blockStart < byteCount else { break }
                let blockEnd = min(blockStart + Int64(blockSize), byteCount)
                let slice = body.subdata(in: Int(blockStart)..<Int(blockEnd))
                chunkBlocks.append((blockIndex, slice))
                if blockIndex == index {
                    requested = slice
                }
                blockIndex += 1
                cursor = Int(blockEnd)
            }
        } else {
            requested = body
        }

        lock.lock()
        if fetchChunkBlocks > 1 {
            for (blockIndex, block) in chunkBlocks {
                blocks[blockIndex] = block
                if let position = cacheOrder.firstIndex(of: blockIndex) {
                    cacheOrder.remove(at: position)
                }
                cacheOrder.append(blockIndex)
            }
        } else {
            blocks[firstBlock] = body
            cacheOrder.append(firstBlock)
        }
        while cacheOrder.count > maxCachedBlocks {
            let evicted = cacheOrder.removeFirst()
            blocks.removeValue(forKey: evicted)
        }
        fetchedPayloadBytesStorage += body.count
        payloadRequestsStorage += 1
        lock.unlock()
        return requested ?? body
    }
}

/// Adds `Icy-MetaData: 1` unless the host already supplied that header
/// (matched case-insensitively).
func headersRequestingICYMetadata(_ headers: [String: String]) -> [String: String] {
    if headers.keys.contains(where: { $0.lowercased() == "icy-metadata" }) {
        return headers
    }
    var result = headers
    result["Icy-MetaData"] = "1"
    return result
}

/// Selects between the range-addressable byte source for fixed files and the
/// sequential ICY-capable streaming source for live/chunked responses.
enum HTTPRemoteByteSourceFactory {
    static func make(
        url: URL,
        headers: [String: String],
        blockSize: Int = 8_192,
        maxCachedBlocks: Int = 16,
        fetchChunkBlocks: Int = 4,
        preferSequential: Bool = false
    ) throws -> any ByteSource {
        let icyHeaders = headersRequestingICYMetadata(headers)
        if preferSequential {
            // Reconnecting a live sequential stream skips the HEAD selection
            // round-trip and opens the streaming GET directly.
            return try ICYStreamingByteSource(url: url, headers: icyHeaders)
        }
        let headResponse = try HTTPRangeClient.fetch(
            url: url,
            headers: icyHeaders,
            method: "HEAD"
        )
        if headResponse.statusCode == 200,
           (headResponse.header("icy-metaint") != nil || headResponse.header("content-length") == nil) {
            return try ICYStreamingByteSource(url: url, headers: icyHeaders)
        }
        return try HTTPRangeByteSource(
            url: url,
            headers: headers,
            blockSize: blockSize,
            maxCachedBlocks: maxCachedBlocks,
            fetchChunkBlocks: fetchChunkBlocks,
            preflight: headResponse
        )
    }
}

/// Maps a window starting at `startOffset` of another byte source onto a new
/// zero-based stream. Used for byte-range MP3/FLAC seek windows.
final class WindowedByteSource: ByteSource, @unchecked Sendable {
    private let base: any ByteSource
    private let startOffset: Int64
    private let prefix: Data
    private let readCap: Int
    let size: Int64

    init(base: any ByteSource, startOffset: Int64, prefix: Data = Data(), readCap: Int = 8_192) {
        self.base = base
        self.startOffset = max(0, min(startOffset, base.size))
        self.prefix = prefix
        self.readCap = max(1, readCap)
        self.size = Int64(prefix.count) + (base.size - self.startOffset)
    }

    func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count > 0, offset < size else { return Data() }
        // The callback parser accepts short reads; capping prevents its large
        // read-ahead request from fetching an entire compressed block window.
        let bounded = min(count, Int(size - offset), readCap)
        let prefixCount = Int64(prefix.count)
        if offset < prefixCount {
            let prefixOffset = Int(offset)
            let fromPrefix = min(bounded, prefix.count - prefixOffset)
            var result = prefix.subdata(in: prefixOffset..<(prefixOffset + fromPrefix))
            let remaining = bounded - fromPrefix
            if remaining > 0 {
                let baseOffset = offset + Int64(fromPrefix) - prefixCount
                result.append(try base.read(at: startOffset + baseOffset, count: remaining))
            }
            return result
        }
        return try base.read(at: startOffset + offset - prefixCount, count: bounded)
    }
}

/// Local file byte source using pread; reads only the requested bytes.
final class FileByteSource: ByteSource, @unchecked Sendable {
    private let path: String
    private let descriptor: Int32
    let size: Int64

    init(url: URL) throws {
        let path = url.path
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else {
            throw ByteSourceError.fileOpenFailed(path: path, code: errno)
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            close(descriptor)
            throw ByteSourceError.fileOpenFailed(path: path, code: code)
        }
        self.path = path
        self.descriptor = descriptor
        self.size = Int64(info.st_size)
    }

    deinit {
        close(descriptor)
    }

    func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count > 0, offset < size else { return Data() }
        let toRead = min(count, Int(size - offset))
        var data = Data(count: toRead)
        let bytesRead = data.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return pread(descriptor, base, toRead, off_t(offset))
        }
        if bytesRead < 0 {
            throw ByteSourceError.fileReadFailed(path: path, code: errno)
        }
        if bytesRead < toRead {
            data.removeSubrange(bytesRead..<toRead)
        }
        return data
    }
}
