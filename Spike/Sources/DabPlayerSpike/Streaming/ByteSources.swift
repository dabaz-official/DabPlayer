import Foundation

public protocol RemoteByteSource: AnyObject, Sendable {
    var size: Int64 { get }
    func read(at offset: Int64, count: Int) throws -> Data
    var bytesFetched: Int { get }
    var payloadRequestCount: Int { get }
}

public struct RangeFetchRecord: Sendable, Equatable {
    public let start: Int64
    public let endInclusive: Int64
    public let bytes: Int
}

public final class MemoryByteSource: RemoteByteSource, @unchecked Sendable {
    private let data: Data
    public let size: Int64
    public let bytesFetched: Int
    public let payloadRequestCount: Int

    public init(data: Data, bytesFetched: Int? = nil, payloadRequestCount: Int = 0) {
        self.data = data
        self.size = Int64(data.count)
        self.bytesFetched = bytesFetched ?? data.count
        self.payloadRequestCount = payloadRequestCount
    }

    public func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, offset < size, count > 0 else { return Data() }
        let start = Int(offset)
        let end = min(Int(offset) + count, data.count)
        return data.subdata(in: start..<end)
    }
}

public final class BlockCachedHTTPSource: RemoteByteSource, @unchecked Sendable {
    private let url: URL
    private let blockSize: Int
    private let maxCachedBlocks: Int?
    private let lock = NSLock()
    private var blocks: [Int64: Data] = [:]
    private var cacheOrder: [Int64] = []
    private var fetchedBytes = 0
    private var payloadRequests = 0
    private var headRequests = 0
    private var records: [RangeFetchRecord] = []

    public let size: Int64
    public let cacheCapacityBytes: Int?

    public init(url: URL, blockSize: Int, maxCachedBlocks: Int? = nil) throws {
        guard blockSize > 0 else {
            throw HTTPRangeClientError.transport("blockSize must be positive")
        }
        if let maxCachedBlocks, maxCachedBlocks <= 0 {
            throw HTTPRangeClientError.transport("maxCachedBlocks must be positive")
        }
        self.url = url
        self.blockSize = blockSize
        self.maxCachedBlocks = maxCachedBlocks
        self.cacheCapacityBytes = maxCachedBlocks.map { $0 * blockSize }

        let response = try HTTPRangeClient.head(url: url)
        guard response.statusCode == 200 else {
            throw HTTPRangeClientError.badStatus(response.statusCode)
        }
        guard let lengthText = response.header("content-length"),
              let length = Int64(lengthText)
        else {
            throw HTTPRangeClientError.missingHeader("Content-Length")
        }
        self.size = length
        self.headRequests = 1
    }

    public var bytesFetched: Int {
        lock.lock()
        defer { lock.unlock() }
        return fetchedBytes
    }

    public var payloadRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return payloadRequests
    }

    public var headRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return headRequests
    }

    public var fetchLog: [RangeFetchRecord] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }

    public func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count > 0 else { return Data() }
        guard offset < size else { return Data() }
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
        let response = try HTTPRangeClient.fetchRange(url: url, start: start, endInclusive: last)

        let expectedHeader = "bytes \(start)-\(last)/\(size)"
        var body: Data
        switch response.statusCode {
        case 206:
            guard response.header("content-range") == expectedHeader else {
                throw HTTPRangeClientError.invalidRangeResponse(
                    expected: expectedHeader,
                    actual: response.header("content-range")
                )
            }
            body = response.body
        case 200:
            // Only acceptable when the server returned the whole file for the
            // whole-file range (small file <= one block).
            guard start == 0, last == size - 1 else {
                throw HTTPRangeClientError.badStatus(200)
            }
            body = response.body
        default:
            throw HTTPRangeClientError.badStatus(response.statusCode)
        }

        let expectedCount = Int(last - start + 1)
        guard body.count == expectedCount else {
            throw HTTPRangeClientError.truncatedBody(expected: expectedCount, actual: body.count)
        }

        lock.lock()
        blocks[index] = body
        cacheOrder.append(index)
        if let maxCachedBlocks {
            while cacheOrder.count > maxCachedBlocks {
                let evicted = cacheOrder.removeFirst()
                blocks.removeValue(forKey: evicted)
            }
        }
        fetchedBytes += body.count
        payloadRequests += 1
        records.append(RangeFetchRecord(start: start, endInclusive: last, bytes: body.count))
        lock.unlock()
        return body
    }
}
