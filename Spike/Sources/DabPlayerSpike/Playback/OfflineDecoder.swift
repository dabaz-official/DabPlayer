import AudioToolbox
import Foundation

/// Offline decode helper for spike tests: decodes a complete local fixture
/// through AudioFile/ExtAudioFile into Float32 mono PCM at 44.1 kHz.
public enum OfflineDecoder {
    public static func decodeAll(
        source: any RemoteByteSource,
        fileTypeHint: AudioFileTypeID = 0,
        sampleRate: Double = 44_100
    ) throws -> [Float] {
        let audio = try CallbackAudioFile(source: source, fileTypeHint: fileTypeHint)
        try audio.configurePCMOutput(sampleRate: sampleRate, channels: 1)
        var output: [Float] = []
        while true {
            let chunk = try audio.readPCM(maxFrames: 4096)
            if chunk.isEmpty { break }
            output.append(contentsOf: chunk)
        }
        return output
    }

    public static func decodeFixture(named name: String) throws -> [Float] {
        let fixtures = LocalFixturePaths.fixturesDirectory
        let data = try Data(contentsOf: fixtures.appendingPathComponent(name))
        return try decodeAll(source: MemoryByteSource(data: data))
    }
}

/// Small path helper usable from both app/test code (tests only).
public enum LocalFixturePaths {
    public static var spikeDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Playback
            .deletingLastPathComponent() // DabPlayerSpike
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // Spike
    }

    public static var fixturesDirectory: URL {
        spikeDirectory.appendingPathComponent("Fixtures", isDirectory: true)
    }
}
