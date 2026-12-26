import Foundation

/// Disk-backed FIFO spool for decoded playback PCM that the producer has
/// advanced past while fulfilling a full-entry analysis reader request. The
/// playback ring remains untouched and receives these frames in order as its
/// consumer frees space. Used only on the producer background task.
final class PCMPlaybackSpool {
    private let url: URL
    private let handle: FileHandle
    private var readOffset: UInt64 = 0
    private var writeOffset: UInt64 = 0
    private var pendingLeft: [Float] = []
    private var pendingRight: [Float] = []
    private var pendingOffset = 0
    private var cleaned = false
    private(set) var unwrittenFrames: Int64 = 0

    init() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dabplayer-pcm-spool-\(UUID().uuidString).pcm")
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let handle = try? FileHandle(forUpdating: url)
        else {
            throw CocoaError(.fileWriteUnknown)
        }
        self.url = url
        self.handle = handle
    }

    deinit {
        cleanup()
    }

    func cleanup() {
        if cleaned {
            return
        }
        cleaned = true
        try? handle.close()
        try? FileManager.default.removeItem(at: url)
    }

    func append(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        frameCount: Int
    ) throws {
        guard frameCount > 0 else { return }
        var count = UInt32(frameCount)
        var data = Data(capacity: 4 + frameCount * MemoryLayout<Float>.size * 2)
        withUnsafeBytes(of: &count) { bytes in
            data.append(contentsOf: bytes)
        }
        data.append(Data(
            bytes: left,
            count: frameCount * MemoryLayout<Float>.size
        ))
        data.append(Data(
            bytes: right,
            count: frameCount * MemoryLayout<Float>.size
        ))
        try handle.seek(toOffset: writeOffset)
        try handle.write(contentsOf: data)
        writeOffset += UInt64(data.count)
        unwrittenFrames += Int64(frameCount)
    }

    /// Writes as many spooled frames into the playback ring as fit right now.
    @discardableResult
    func pump(into ring: PCMRingBuffer) throws -> Int {
        var totalWritten = 0
        while true {
            if pendingOffset >= pendingLeft.count {
                pendingLeft.removeAll(keepingCapacity: true)
                pendingRight.removeAll(keepingCapacity: true)
                pendingOffset = 0
                if readOffset >= writeOffset {
                    break
                }
                try handle.seek(toOffset: readOffset)
                let header = try readExactly(4)
                var count: UInt32 = 0
                _ = withUnsafeMutableBytes(of: &count) { destination in
                    header.copyBytes(
                        to: destination,
                        count: MemoryLayout<UInt32>.size
                    )
                }
                let frameCount = Int(count)
                guard frameCount > 0 else {
                    readOffset += 4
                    continue
                }
                let leftData = try readExactly(frameCount * MemoryLayout<Float>.size)
                let rightData = try readExactly(frameCount * MemoryLayout<Float>.size)
                pendingLeft = [Float](repeating: 0, count: frameCount)
                pendingRight = [Float](repeating: 0, count: frameCount)
                _ = pendingLeft.withUnsafeMutableBytes { destination in
                    leftData.copyBytes(to: destination, count: leftData.count)
                }
                _ = pendingRight.withUnsafeMutableBytes { destination in
                    rightData.copyBytes(to: destination, count: rightData.count)
                }
                readOffset += UInt64(4 + frameCount * MemoryLayout<Float>.size * 2)
            }
            let available = ring.availableWrite
            if available <= 0 {
                break
            }
            let remaining = pendingLeft.count - pendingOffset
            let count = min(remaining, available)
            if count <= 0 {
                break
            }
            let written = pendingLeft.withUnsafeBufferPointer { left in
                pendingRight.withUnsafeBufferPointer { right in
                    ring.write(
                        left: left.baseAddress! + pendingOffset,
                        right: right.baseAddress! + pendingOffset,
                        frameCount: count
                    )
                }
            }
            if written <= 0 {
                break
            }
            pendingOffset += written
            unwrittenFrames = max(0, unwrittenFrames - Int64(written))
            totalWritten += written
        }
        if unwrittenFrames == 0 && pendingOffset >= pendingLeft.count &&
            readOffset >= writeOffset {
            pendingLeft.removeAll(keepingCapacity: true)
            pendingRight.removeAll(keepingCapacity: true)
            pendingOffset = 0
            readOffset = 0
            writeOffset = 0
            try? handle.truncate(atOffset: 0)
        }
        return totalWritten
    }

    private func readExactly(_ count: Int) throws -> Data {
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            let remaining = count - data.count
            guard let piece = try handle.read(upToCount: remaining),
                  !piece.isEmpty
            else {
                throw CocoaError(.fileReadCorruptFile)
            }
            data.append(piece)
        }
        return data
    }
}
