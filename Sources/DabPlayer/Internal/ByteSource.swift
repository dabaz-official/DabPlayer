import Foundation

protocol ByteSource: AnyObject, Sendable {
    var size: Int64 { get }
    func read(at offset: Int64, count: Int) throws -> Data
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
    private let lock = NSLock()
    private var blocks: [Int64: Data] = [:]
    private var cacheOrder: [Int64] = []
    let size: Int64
    let cacheCapacityBytes: Int

    init(url: URL, headers: [String: String], blockSize: Int = 8_192, maxCachedBlocks: Int = 16) throws {
        guard blockSize > 0, maxCachedBlocks > 0 else {
            throw ByteSourceError.invalidURL
        }
        self.url = url
        self.headers = headers
        self.blockSize = blockSize
        self.maxCachedBlocks = maxCachedBlocks
        self.cacheCapacityBytes = blockSize * maxCachedBlocks

        let headResponse: HTTPResponse
        do {
            headResponse = try HTTPRangeClient.fetch(url: url, headers: headers, method: "HEAD")
        } catch {
            throw error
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

        let start = index * Int64(blockSize)
        let last = min(start + Int64(blockSize) - 1, size - 1)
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

        lock.lock()
        blocks[index] = body
        cacheOrder.append(index)
        while cacheOrder.count > maxCachedBlocks {
            let evicted = cacheOrder.removeFirst()
            blocks.removeValue(forKey: evicted)
        }
        lock.unlock()
        return body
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
