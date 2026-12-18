import Foundation

/// Parsed MPEG Layer III frame header.
struct MP3FrameHeader: Sendable, Equatable {
    let versionRaw: UInt8
    let layerBits: UInt8
    let bitrate: Int
    let sampleRate: Int
    let padding: Int
    let channelMode: UInt8
    let frameSamples: Int
    let frameLength: Int

    var isMPEG1: Bool { versionRaw == 3 }

    static func parse(bytes: [UInt8], offset: Int) -> MP3FrameHeader? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        let b0 = bytes[offset]
        let b1 = bytes[offset + 1]
        let b2 = bytes[offset + 2]
        let b3 = bytes[offset + 3]
        guard b0 == 0xFF, (b1 & 0xE0) == 0xE0 else { return nil }
        let versionRaw = (b1 >> 3) & 0x03
        let layerBits = (b1 >> 1) & 0x03
        guard versionRaw != 1, layerBits == 1 else { return nil } // Layer III only
        let bitrateIndex = Int((b2 >> 4) & 0x0F)
        let sampleRateIndex = Int((b2 >> 2) & 0x03)
        let padding = Int((b2 >> 1) & 0x01)
        let channelMode = (b3 >> 6) & 0x03
        guard sampleRateIndex < 3 else { return nil }
        let mpeg1Bitrates = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
        let mpeg2Bitrates = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0]
        let table = versionRaw == 3 ? mpeg1Bitrates : mpeg2Bitrates
        guard bitrateIndex > 0, bitrateIndex < table.count else { return nil }
        let bitrate = table[bitrateIndex] * 1_000
        guard bitrate > 0 else { return nil }
        let baseRates = [44_100, 48_000, 32_000]
        let divisor = versionRaw == 3 ? 1 : (versionRaw == 2 ? 2 : 4)
        let sampleRate = baseRates[sampleRateIndex] / divisor
        let frameSamples = versionRaw == 3 ? 1_152 : 576
        let length: Int
        if versionRaw == 3 {
            length = (144 * bitrate / sampleRate) + padding
        } else {
            length = (72 * bitrate / sampleRate) + padding
        }
        guard length >= 24 else { return nil }
        return MP3FrameHeader(
            versionRaw: versionRaw,
            layerBits: layerBits,
            bitrate: bitrate,
            sampleRate: sampleRate,
            padding: padding,
            channelMode: channelMode,
            frameSamples: frameSamples,
            frameLength: length
        )
    }
}

struct MP3StreamInfo: Sendable {
    let versionRaw: UInt8
    let bitrate: Int
    let sampleRate: Int
    let channelMode: UInt8
    let frameSamples: Int
    let audioStartByte: Int64
    let tagKind: String?
    let totalAudioFrames: Int64?
    let totalBytes: Int64?
    let toc: [UInt8]?
    let encoderDelay: Int?
    let encoderPadding: Int?
    let hasLameTag: Bool
    let firstFrameData: [UInt8]?
    let framesFieldOffset: Int?
    let bytesFieldOffset: Int?
    let tocOffset: Int?
    let lameOffset: Int?
}

struct MP3SeekPlan: Sendable {
    let anchorByteOffset: Int64
    let anchorFrameIndex: Int64
    let discardFrames: Int64
    let duration: TimeInterval
    let totalTrimmedFrames: Int64
    let frameSamples: Int
    let bitrate: Int
    let sampleRate: Int
    /// Patched copy of the source Info/Xing frame declaring the window's
    /// frame count and zero encoder delay/padding, so AudioToolbox does not
    /// scan the windowed stream to determine its length.
    let headerPrefix: Data
}

enum MP3SeekPlannerError: Error, CustomStringConvertible, Sendable {
    case readFailed(String)

    var description: String {
        switch self {
        case .readFailed(let message): return "MP3 seek probe read failed: \(message)"
        }
    }
}

/// Plans a byte-range MP3 seek for LAME CBR `Info` streams. The plan locates a
/// frame boundary near the target using the bounded average frame length of
/// balanced-padding CBR streams, then the caller opens a decoder over a
/// windowed byte source and discards leading frames to the exact target frame.
enum MP3SeekPlanner {
    private static let warmupFrames: Int64 = 4_608
    private static let maxLeadFrames: Int64 = 8

    static func makePlan(
        source: any ByteSource,
        targetOutputFrame: Int64,
        outputSampleRate: Double
    ) throws -> MP3SeekPlan? {
        guard targetOutputFrame >= 0, outputSampleRate > 0,
              let info = try probe(source)
        else {
            return nil
        }
        // Frame-exact window discard assumes 1:1 source/output sampling.
        guard Double(info.sampleRate) == outputSampleRate else { return nil }
        guard info.tagKind == "Info",
              let delay = info.encoderDelay,
              let padding = info.encoderPadding,
              let totalFrames = info.totalAudioFrames,
              totalFrames > 0
        else {
            return nil
        }
        let trimmedFrames = totalFrames * Int64(info.frameSamples)
            - Int64(delay)
            - Int64(padding)
        guard trimmedFrames > 0, targetOutputFrame <= trimmedFrames else { return nil }
        let targetRawSample = targetOutputFrame + Int64(delay)
        let targetRawFrame = targetRawSample / Int64(info.frameSamples)
        guard targetRawFrame < totalFrames else { return nil }

        let nominalAnchor = max(0, targetRawFrame - maxLeadFrames)
        let rawTargetFrameOffset = targetRawSample % Int64(info.frameSamples)
        let nominalDiscard = rawTargetFrameOffset
            + (targetRawFrame - nominalAnchor) * Int64(info.frameSamples)
        guard nominalDiscard >= warmupFrames else { return nil }

        let frameBytes = max(4, (info.versionRaw == 3
            ? 144 * info.bitrate / info.sampleRate
            : 72 * info.bitrate / info.sampleRate) + 1)
        let num = Int64(info.frameSamples) * Int64(info.bitrate)
        let den = Int64(8 * info.sampleRate)
        let averageBytes = Double(num) / Double(den)
        let estimatedRelative = Double(nominalAnchor) * averageBytes
        let estimatedByte = Double(info.audioStartByte) + estimatedRelative
        let margin = Int64(max(32, frameBytes * 6))
        let readStart = max(info.audioStartByte, Int64(estimatedByte.rounded()) - margin)
        let desiredCount = margin * 2 + Int64(frameBytes) * 4
        let count = Int(min(desiredCount, source.size - readStart))
        guard count > 4 else { return nil }
        let data: Data
        do {
            data = try source.read(at: readStart, count: count)
        } catch {
            throw MP3SeekPlannerError.readFailed(String(describing: error))
        }
        guard data.count > 8 else { return nil }
        let bytes = [UInt8](data)

        var candidates: [(byteOffset: Int64, frameIndex: Int64)] = []
        let lastPosition = bytes.count - 4
        var position = 0
        while position <= lastPosition {
            if bytes[position] == 0xFF,
               let first = MP3FrameHeader.parse(bytes: bytes, offset: position),
               matches(first, info),
               first.frameLength > 0,
               position + first.frameLength + 4 <= bytes.count,
               let second = MP3FrameHeader.parse(
                   bytes: bytes,
                   offset: position + first.frameLength
               ),
               matches(second, info),
               position + first.frameLength + second.frameLength + 4 <= bytes.count,
               let third = MP3FrameHeader.parse(
                   bytes: bytes,
                   offset: position + first.frameLength + second.frameLength
               ),
               matches(third, info) {
                let fileOffset = readStart + Int64(position)
                let relative = Double(fileOffset - info.audioStartByte)
                // Balanced-padding LAME CBR frame offsets stay within one byte
                // of the rational average; the +0.98 offset resolves the floor.
                let estimate = Int64(floor((relative + 0.98) * Double(den) / Double(num)))
                if estimate >= 0, estimate < totalFrames,
                   abs(estimate - nominalAnchor) <= 4 {
                    candidates.append((fileOffset, estimate))
                }
                position += max(1, first.frameLength)
                continue
            }
            position += 1
        }

        guard !candidates.isEmpty else { return nil }
        var chosen: (byteOffset: Int64, frameIndex: Int64, discard: Int64)?
        for candidate in candidates.sorted(by: {
            abs($0.frameIndex - nominalAnchor) < abs($1.frameIndex - nominalAnchor)
        }) {
            let discard = targetRawSample - candidate.frameIndex * Int64(info.frameSamples)
            guard candidate.frameIndex <= targetRawFrame,
                  discard >= warmupFrames,
                  discard <= nominalDiscard + Int64(info.frameSamples) * 2
            else {
                continue
            }
            chosen = (candidate.byteOffset, candidate.frameIndex, discard)
            break
        }
        guard let chosen else { return nil }

        guard let firstFrame = info.firstFrameData,
              let framesFieldOffset = info.framesFieldOffset,
              let lameOffset = info.lameOffset
        else {
            return nil
        }
        var header = firstFrame
        let windowFrames = totalFrames - chosen.frameIndex
        let clampedFrames = UInt32(min(windowFrames, Int64(UInt32.max)))
        writeUInt32(&header, at: framesFieldOffset, value: clampedFrames)
        if let bytesFieldOffset = info.bytesFieldOffset {
            let windowBytes = source.size - chosen.byteOffset + Int64(header.count)
            let clampedBytes = UInt32(min(max(0, windowBytes), Int64(UInt32.max)))
            writeUInt32(&header, at: bytesFieldOffset, value: clampedBytes)
        }
        if let tocOffset = info.tocOffset {
            for index in 0..<100 {
                header[tocOffset + index] = 0
            }
        }
        // The window starts at a frame boundary after the original encoder
        // delay, so set LAME delay to 0 while keeping the original trailing
        // padding so the decoder trims the end to the source timeline.
        if lameOffset + 23 < header.count {
            let packed = UInt32(padding & 0x0FFF)
            header[lameOffset + 21] = UInt8((packed >> 16) & 0xFF)
            header[lameOffset + 22] = UInt8((packed >> 8) & 0xFF)
            header[lameOffset + 23] = UInt8(packed & 0xFF)
        }

        let duration = Double(trimmedFrames) / Double(info.sampleRate)
        return MP3SeekPlan(
            anchorByteOffset: chosen.byteOffset,
            anchorFrameIndex: chosen.frameIndex,
            discardFrames: chosen.discard,
            duration: duration,
            totalTrimmedFrames: trimmedFrames,
            frameSamples: info.frameSamples,
            bitrate: info.bitrate,
            sampleRate: info.sampleRate,
            headerPrefix: Data(header)
        )
    }

    private static func matches(_ header: MP3FrameHeader, _ info: MP3StreamInfo) -> Bool {
        header.versionRaw == info.versionRaw
            && header.layerBits == 1
            && header.bitrate == info.bitrate
            && header.sampleRate == info.sampleRate
            && header.channelMode == info.channelMode
    }

    static func probe(_ source: any ByteSource) throws -> MP3StreamInfo? {
        guard source.size >= 10 else { return nil }
        let prefix: Data
        do {
            prefix = try source.read(at: 0, count: 10)
        } catch {
            throw MP3SeekPlannerError.readFailed(String(describing: error))
        }
        guard prefix.count >= 4 else { return nil }
        let prefixBytes = [UInt8](prefix)
        var searchStart: Int64 = 0
        if prefix.count >= 10, prefixBytes[0] == 0x49, prefixBytes[1] == 0x44, prefixBytes[2] == 0x33 {
            let size = Int64(prefixBytes[6] & 0x7F) << 21
                | Int64(prefixBytes[7] & 0x7F) << 14
                | Int64(prefixBytes[8] & 0x7F) << 7
                | Int64(prefixBytes[9] & 0x7F)
            searchStart = 10 + size
        }
        guard searchStart + 4 <= source.size else { return nil }
        let headerData: Data
        do {
            headerData = try source.read(at: searchStart, count: 4)
        } catch {
            throw MP3SeekPlannerError.readFailed(String(describing: error))
        }
        guard headerData.count >= 4 else { return nil }
        let headerBytes = [UInt8](headerData)
        guard let firstHeader = MP3FrameHeader.parse(bytes: headerBytes, offset: 0) else {
            return nil
        }
        let sideInfoSize: Int
        if firstHeader.isMPEG1 {
            sideInfoSize = firstHeader.channelMode == 3 ? 17 : 32
        } else {
            sideInfoSize = firstHeader.channelMode == 3 ? 9 : 17
        }
        let tagReadSize = min(Int64(firstHeader.frameLength), source.size - searchStart)
        guard tagReadSize >= 4 + Int64(sideInfoSize) + 4 else { return nil }
        let frameData: Data
        do {
            frameData = try source.read(at: searchStart, count: Int(tagReadSize))
        } catch {
            throw MP3SeekPlannerError.readFailed(String(describing: error))
        }
        let frameBytes = [UInt8](frameData)
        let tagOffset = 4 + sideInfoSize
        guard tagOffset + 8 <= frameBytes.count else { return nil }
        let rawTag = String(bytes: frameBytes[tagOffset..<(tagOffset + 4)], encoding: .ascii) ?? ""
        guard rawTag == "Xing" || rawTag == "Info" else {
            // Valid MPEG Layer III stream without Xing/Info trim metadata. The
            // first frame is audio; callers such as assumeEncoderDelay use
            // this to distinguish untagged MP3 from non-MP3 sources.
            return MP3StreamInfo(
                versionRaw: firstHeader.versionRaw,
                bitrate: firstHeader.bitrate,
                sampleRate: firstHeader.sampleRate,
                channelMode: firstHeader.channelMode,
                frameSamples: firstHeader.frameSamples,
                audioStartByte: searchStart,
                tagKind: nil,
                totalAudioFrames: nil,
                totalBytes: nil,
                toc: nil,
                encoderDelay: nil,
                encoderPadding: nil,
                hasLameTag: false,
                firstFrameData: nil,
                framesFieldOffset: nil,
                bytesFieldOffset: nil,
                tocOffset: nil,
                lameOffset: nil
            )
        }
        let tagKind = rawTag
        let flags = UInt32(frameBytes[tagOffset + 4]) << 24
            | UInt32(frameBytes[tagOffset + 5]) << 16
            | UInt32(frameBytes[tagOffset + 6]) << 8
            | UInt32(frameBytes[tagOffset + 7])
        var cursor = tagOffset + 8
        var totalFrames: Int64?
        var totalBytes: Int64?
        var toc: [UInt8]?
        var framesFieldOffset: Int?
        var bytesFieldOffset: Int?
        var tocOffset: Int?
        if flags & 0x1 != 0 {
            guard cursor + 4 <= frameBytes.count else { return nil }
            framesFieldOffset = cursor
            totalFrames = Int64(readUInt32(frameBytes, cursor))
            cursor += 4
        }
        if flags & 0x2 != 0 {
            guard cursor + 4 <= frameBytes.count else { return nil }
            bytesFieldOffset = cursor
            totalBytes = Int64(readUInt32(frameBytes, cursor))
            cursor += 4
        }
        if flags & 0x4 != 0 {
            guard cursor + 100 <= frameBytes.count else { return nil }
            tocOffset = cursor
            toc = Array(frameBytes[cursor..<(cursor + 100)])
            cursor += 100
        }
        if flags & 0x8 != 0 {
            cursor += 4
        }
        var delay: Int?
        var padding: Int?
        var hasLame = false
        var lameOffset: Int?
        if cursor + 24 <= frameBytes.count,
           frameBytes[cursor] == 0x4C, // 'L'
           frameBytes[cursor + 1] == 0x41, // 'A'
           frameBytes[cursor + 2] == 0x4D, // 'M'
           frameBytes[cursor + 3] == 0x45 { // 'E'
            hasLame = true
            lameOffset = cursor
            let packed = UInt32(frameBytes[cursor + 21]) << 16
                | UInt32(frameBytes[cursor + 22]) << 8
                | UInt32(frameBytes[cursor + 23])
            delay = Int(packed >> 12)
            padding = Int(packed & 0x0FFF)
        }
        return MP3StreamInfo(
            versionRaw: firstHeader.versionRaw,
            bitrate: firstHeader.bitrate,
            sampleRate: firstHeader.sampleRate,
            channelMode: firstHeader.channelMode,
            frameSamples: firstHeader.frameSamples,
            audioStartByte: searchStart + Int64(firstHeader.frameLength),
            tagKind: tagKind,
            totalAudioFrames: totalFrames,
            totalBytes: totalBytes,
            toc: toc,
            encoderDelay: delay,
            encoderPadding: padding,
            hasLameTag: hasLame,
            firstFrameData: frameBytes,
            framesFieldOffset: framesFieldOffset,
            bytesFieldOffset: bytesFieldOffset,
            tocOffset: tocOffset,
            lameOffset: lameOffset
        )
    }

    private static func writeUInt32(_ bytes: inout [UInt8], at offset: Int, value: UInt32) {
        bytes[offset] = UInt8((value >> 24) & 0xFF)
        bytes[offset + 1] = UInt8((value >> 16) & 0xFF)
        bytes[offset + 2] = UInt8((value >> 8) & 0xFF)
        bytes[offset + 3] = UInt8(value & 0xFF)
    }

    private static func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 24
            | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8
            | UInt32(bytes[offset + 3])
    }
}
