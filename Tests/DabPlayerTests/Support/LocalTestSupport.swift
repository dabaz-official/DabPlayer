import Foundation
@testable import DabPlayer

enum TestFixtures {
    static var directory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Support
            .deletingLastPathComponent() // DabPlayerTests
            .appendingPathComponent("Fixtures", isDirectory: true)
    }

    static func url(_ name: String) -> URL {
        directory.appendingPathComponent(name)
    }
}

@MainActor
func waitUntil(
    timeout: TimeInterval = 3.0,
    _ condition: @escaping @MainActor () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(timeout)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

@MainActor
final class EventRecorder: DabPlayerDelegate {
    private(set) var events: [PlayerEvent] = []

    func reset() {
        events.removeAll()
    }

    func dabPlayer(_ player: DabPlayer, didEmit event: PlayerEvent) {
        events.append(event)
    }

    var stateChanges: [PlayerState] {
        events.compactMap { event in
            if case .stateChanged(let state) = event { return state }
            return nil
        }
    }

    var progressEvents: [PlayerProgress] {
        events.compactMap { event in
            if case .progress(let progress) = event { return progress }
            return nil
        }
    }

    var queueEndedCount: Int {
        events.filter { event in
            if case .queueEnded = event { return true }
            return false
        }.count
    }

    var entryChangeIDs: [String?] {
        events.compactMap { event in
            if case .currentEntryChanged(let entryID) = event { return entryID }
            return nil
        }
    }

    var failures: [PlayerError] {
        events.compactMap { event in
            if case .stateChanged(.failed(_, let error)) = event { return error }
            return nil
        }
    }

    var metadataEvents: [[String: String]] {
        events.compactMap { event in
            if case .metadata(let fields) = event { return fields }
            return nil
        }
    }
}

final class ResolverRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var reasonsStorage: [ResolveReason] = []

    func record(_ reason: ResolveReason) {
        lock.lock()
        reasonsStorage.append(reason)
        lock.unlock()
    }

    var reasons: [ResolveReason] {
        lock.lock()
        defer { lock.unlock() }
        return reasonsStorage
    }
}

func decodeReferenceFixture(_ name: String, sampleRate: Double = 44_100) throws -> StereoSamples {
    let source = try FileByteSource(url: TestFixtures.url(name))
    let decoder = try PCMDecoder(source: source)
    _ = try decoder.configure(sampleRate: sampleRate)
    var left = [Float](repeating: 0, count: 4_096)
    var right = [Float](repeating: 0, count: 4_096)
    var outputLeft: [Float] = []
    var outputRight: [Float] = []
    while true {
        let count = try left.withUnsafeMutableBufferPointer { leftBuffer in
            try right.withUnsafeMutableBufferPointer { rightBuffer in
                try decoder.readPlanar(
                    maxFrames: 4_096,
                    left: leftBuffer.baseAddress!,
                    right: rightBuffer.baseAddress!
                )
            }
        }
        if count == 0 { break }
        outputLeft.append(contentsOf: left[0..<count])
        outputRight.append(contentsOf: right[0..<count])
    }
    return StereoSamples(left: outputLeft, right: outputRight)
}

enum LocalTestServerError: Error, CustomStringConvertible {
    case processFailedToStart(String)
    case badStartupLine(String)

    var description: String {
        switch self {
        case .processFailedToStart(let output): return "local server failed to start: \(output)"
        case .badStartupLine(let line): return "local server printed unexpected startup line: \(line)"
        }
    }
}

final class LocalTestServer: @unchecked Sendable {
    let process: Process
    let port: Int
    let fixturesURL: URL

    init(rateBytesPerSecond: Int? = nil, fixtures: URL = TestFixtures.directory) throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("local_http_server.py")
        var arguments = [
            "python3",
            script.path,
            "--root",
            fixtures.path,
            "--port",
            "0",
            "--quiet",
        ]
        if let rateBytesPerSecond {
            arguments += ["--rate", String(rateBytesPerSecond)]
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw LocalTestServerError.processFailedToStart(String(describing: error))
        }

        let handle = outputPipe.fileHandleForReading
        var lineData = Data()
        while true {
            let byte: Data
            do {
                byte = try handle.read(upToCount: 1) ?? Data()
            } catch {
                process.terminate()
                throw LocalTestServerError.processFailedToStart(String(describing: error))
            }
            if byte.isEmpty || byte == Data([0x0A]) {
                break
            }
            lineData.append(byte)
        }
        let line = String(decoding: lineData, as: UTF8.self)
        guard let marker = line.range(of: "http://127.0.0.1:") else {
            process.terminate()
            throw LocalTestServerError.badStartupLine(line)
        }
        let portText = line[marker.upperBound...].prefix { $0.isNumber }
        guard let port = Int(portText) else {
            process.terminate()
            throw LocalTestServerError.badStartupLine(line)
        }
        self.process = process
        self.port = port
        self.fixturesURL = fixtures
    }

    func url(for fixtureName: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)/\(fixtureName)")!
    }

    func url(for fixtureName: String, queryItems: [URLQueryItem]) -> URL {
        var components = URLComponents(url: url(for: fixtureName), resolvingAgainstBaseURL: false)!
        components.queryItems = queryItems
        return components.url!
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }

    deinit {
        stop()
    }
}
