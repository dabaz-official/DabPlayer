import Foundation

enum LocalFixtureServerError: Error, CustomStringConvertible {
    case processFailedToStart(String)
    case badStartupLine(String)

    var description: String {
        switch self {
        case .processFailedToStart(let output): return "local server failed to start: \(output)"
        case .badStartupLine(let line): return "local server printed unexpected startup line: \(line)"
        }
    }
}

final class LocalFixtureServer {
    let process: Process
    let port: Int
    let fixturesURL: URL

    static var spikeDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DabPlayerSpikeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // Spike
    }

    static var fixturesDirectory: URL {
        spikeDirectory.appendingPathComponent("Fixtures", isDirectory: true)
    }

    init(rateBytesPerSecond: Int? = nil) throws {
        let script = Self.spikeDirectory.appendingPathComponent("Scripts/local_http_server.py")
        let fixtures = Self.fixturesDirectory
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
            throw LocalFixtureServerError.processFailedToStart(String(describing: error))
        }

        let handle = outputPipe.fileHandleForReading
        var lineData = Data()
        while true {
            let byte: Data
            do {
                byte = try handle.read(upToCount: 1) ?? Data()
            } catch {
                process.terminate()
                throw LocalFixtureServerError.processFailedToStart(String(describing: error))
            }
            if byte.isEmpty || byte == Data([0x0A]) {
                break
            }
            lineData.append(byte)
        }
        let line = String(decoding: lineData, as: UTF8.self)
        guard let marker = line.range(of: "http://127.0.0.1:") else {
            process.terminate()
            throw LocalFixtureServerError.badStartupLine(line)
        }
        let portText = line[marker.upperBound...].prefix { $0.isNumber }
        guard let port = Int(portText) else {
            process.terminate()
            throw LocalFixtureServerError.badStartupLine(line)
        }
        self.process = process
        self.port = port
        self.fixturesURL = fixtures
    }

    func url(for fixtureName: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)/\(fixtureName)")!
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
