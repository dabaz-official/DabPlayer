import Foundation

public struct HTTPResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

public enum HTTPRangeClientError: Error, CustomStringConvertible, Sendable {
    case transport(String)
    case timeout
    case badStatus(Int)
    case missingHeader(String)
    case invalidRangeResponse(expected: String, actual: String?)
    case truncatedBody(expected: Int, actual: Int)

    public var description: String {
        switch self {
        case .transport(let message): return "transport error: \(message)"
        case .timeout: return "request timed out"
        case .badStatus(let code): return "unexpected HTTP status \(code)"
        case .missingHeader(let name): return "missing HTTP header \(name)"
        case .invalidRangeResponse(let expected, let actual):
            return "unexpected Content-Range: expected \(expected), got \(actual ?? "nil")"
        case .truncatedBody(let expected, let actual):
            return "truncated body: expected \(expected) bytes, got \(actual)"
        }
    }
}

private final class ResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<HTTPResponse, HTTPRangeClientError>?

    func store(_ value: Result<HTTPResponse, HTTPRangeClientError>) {
        lock.lock()
        result = value
        lock.unlock()
    }

    func load() -> Result<HTTPResponse, HTTPRangeClientError>? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }
}

/// Synchronous HTTP helper used only by the Phase 0 spike (not a real-time
/// component). Supports GET, HEAD, and single byte ranges.
public enum HTTPRangeClient {
    public static func fetch(
        url: URL,
        range: ClosedRange<Int64>? = nil,
        method: String = "GET",
        timeout: TimeInterval = 30
    ) throws -> HTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeout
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
            var headers: [String: String] = [:]
            for (key, value) in httpResponse.allHeaderFields {
                headers[String(describing: key).lowercased()] = String(describing: value)
            }
            box.store(.success(HTTPResponse(
                statusCode: httpResponse.statusCode,
                headers: headers,
                body: data ?? Data()
            )))
        }
        task.resume()
        if semaphore.wait(timeout: .now() + timeout + 1) == .timedOut {
            task.cancel()
            throw HTTPRangeClientError.timeout
        }
        guard let result = box.load() else {
            throw HTTPRangeClientError.transport("no response recorded")
        }
        return try result.get()
    }

    public static func head(url: URL, timeout: TimeInterval = 30) throws -> HTTPResponse {
        try fetch(url: url, range: nil, method: "HEAD", timeout: timeout)
    }

    public static func fetchRange(url: URL, start: Int64, endInclusive: Int64) throws -> HTTPResponse {
        try fetch(url: url, range: start...endInclusive)
    }

    public static func fetchFull(url: URL) throws -> HTTPResponse {
        try fetch(url: url, range: nil)
    }
}
