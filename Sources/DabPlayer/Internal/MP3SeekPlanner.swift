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
    /// Trimmed output-timeline frames (in output sample rate) for the full stream.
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

/// Plans a byte-range MP3 seek for LAME `Info` (CBR) and `Xing` (VBR) streams,
/// including resampled output. The plan locates a frame boundary near the
/// target (using CBR average frame length or the Xing TOC) on the decoder's
/// output phase grid, then the caller opens a decoder over a windowed byte
/// source and discards leading frames to the exact target frame.
enum MP3SeekPlanner {
    private static let warmupFrames: Int64 = 4_608
    private static let maxLeadFrames: Int64 = 8
    private static let maxLocateAttempts = 16

    /// Estimated timeline for a CBR MP3 with no Xing/Info tag. The estimate
    /// uses the first frame's bitrate and the remaining file size, avoiding a
    /// full-stream AudioToolbox scan for duration.
    static func untaggedCBRTimeline(
        source: any ByteSource,
        info: MP3StreamInfo,
        outputSampleRate: Double
    ) -> (duration: TimeInterval, totalOutputFrames: Int64, totalFrames: Int64)? {
        guard info.tagKind == nil,
              info.bitrate > 0,
              info.sampleRate > 0,
              info.frameSamples > 0,
              let outputRate = integerRate(outputSampleRate),
              source.size > info.audioStartByte
        else {
            return nil
        }
        let frameSamples = Int64(info.frameSamples)
        let sourceRate = Int64(info.sampleRate)
        let averageFrameBytes = Double(frameSamples * Int64(info.bitrate)) / Double(8 * sourceRate)
        guard averageFrameBytes > 0 else { return nil }
        let audioBytes = Double(source.size - info.audioStartByte)
        let totalFrames = max(0, Int64((audioBytes / averageFrameBytes).rounded()))
        guard totalFrames > 0 else { return nil }
        let totalSourceSamples = totalFrames * frameSamples
        let duration = Double(totalSourceSamples) / Double(sourceRate)
        let totalOutputFrames = Int64(
            (Double(totalSourceSamples) * Double(outputRate) / Double(sourceRate)).rounded()
        )
        guard totalOutputFrames > 0 else { return nil }
        return (duration, totalOutputFrames, totalFrames)
    }

    static func makePlan(
        source: any ByteSource,
        targetOutputFrame: Int64,
        outputSampleRate: Double
    ) throws -> MP3SeekPlan? {
        guard targetOutputFrame >= 0,
              let outputRate = integerRate(outputSampleRate),
              let info = try probe(source)
        else {
            return nil
        }
        if info.tagKind == nil {
            guard let timeline = untaggedCBRTimeline(
                source: source,
                info: info,
                outputSampleRate: outputSampleRate
            ), targetOutputFrame <= timeline.totalOutputFrames else {
                return nil
            }
            return try makeCBRPlan(
                source: source,
                info: info,
                delay: 0,
                padding: 0,
                totalFrames: timeline.totalFrames,
                targetOutputFrame: targetOutputFrame,
                outputRate: outputRate,
                totalTrimmedOutputFrames: timeline.totalOutputFrames,
                duration: timeline.duration
            )
        }
        guard let tagKind = info.tagKind, tagKind == "Info" || tagKind == "Xing",
              let totalFrames = info.totalAudioFrames,
              totalFrames > 0
        else {
            return nil
        }
        // Info/Xing streams without a LAME extension (for example FFmpeg's
        // `Info` tag) carry no delay/padding fields; AudioToolbox plays those
        // frames untrimmed, so their timeline uses zero trim values.
        let delay = info.encoderDelay ?? 0
        let padding = info.encoderPadding ?? 0
        let trimmedSourceFrames = totalFrames * Int64(info.frameSamples)
            - Int64(delay)
            - Int64(padding)
        guard trimmedSourceFrames > 0 else { return nil }
        let totalOutputFrames = Int64(
            (Double(trimmedSourceFrames) * Double(outputRate) / Double(info.sampleRate)).rounded()
        )
        guard totalOutputFrames > 0, targetOutputFrame <= totalOutputFrames else { return nil }
        let duration = Double(totalOutputFrames) / Double(outputRate)

        if tagKind == "Xing" {
            return try makeVBRPlan(
                source: source,
                info: info,
                delay: delay,
                padding: padding,
                totalFrames: totalFrames,
                targetOutputFrame: targetOutputFrame,
                outputRate: outputRate,
                totalTrimmedOutputFrames: totalOutputFrames,
                duration: duration
            )
        }
        return try makeCBRPlan(
            source: source,
            info: info,
            delay: delay,
            padding: padding,
            totalFrames: totalFrames,
            targetOutputFrame: targetOutputFrame,
            outputRate: outputRate,
            totalTrimmedOutputFrames: totalOutputFrames,
            duration: duration
        )
    }

    private static func makeCBRPlan(
        source: any ByteSource,
        info: MP3StreamInfo,
        delay: Int,
        padding: Int,
        totalFrames: Int64,
        targetOutputFrame: Int64,
        outputRate: Int,
        totalTrimmedOutputFrames: Int64,
        duration: TimeInterval
    ) throws -> MP3SeekPlan? {
        let frameSamples = Int64(info.frameSamples)
        let sourceRate = Int64(info.sampleRate)
        let outputRate64 = Int64(outputRate)
        let targetRawSample = Double(targetOutputFrame) * Double(sourceRate) / Double(outputRate64)
            + Double(delay)
        let targetRawFrame = Int64(floor(targetRawSample / Double(frameSamples)))
        let desiredAnchor = max(0, targetRawFrame - maxLeadFrames)
        guard let anchorFrame = alignedAnchorFrame(
            atMost: desiredAnchor,
            frameSamples: info.frameSamples,
            sourceRate: info.sampleRate,
            outputRate: outputRate
        ) else {
            return nil
        }
        guard anchorFrame < totalFrames else { return nil }
        guard let discard = outputDiscardFrames(
            targetOutputFrame: targetOutputFrame,
            anchorFrame: anchorFrame,
            frameSamples: info.frameSamples,
            delay: Int64(delay),
            sourceRate: sourceRate,
            outputRate: outputRate64
        ) else {
            return nil
        }
        guard discard >= warmupFrames, discard <= maxWarmupOutputFrames(info: info, outputRate: outputRate) else {
            return nil
        }
        guard let anchorByte = try locateCBRFrameAnchor(
            source: source,
            info: info,
            anchorFrameIndex: anchorFrame
        ) else {
            return nil
        }
        return buildPlan(
            source: source,
            info: info,
            delay: delay,
            padding: padding,
            totalFrames: totalFrames,
            anchorByteOffset: anchorByte,
            anchorFrameIndex: anchorFrame,
            discardFrames: discard,
            totalTrimmedOutputFrames: totalTrimmedOutputFrames,
            duration: duration
        )
    }

    private static func makeVBRPlan(
        source: any ByteSource,
        info: MP3StreamInfo,
        delay: Int,
        padding: Int,
        totalFrames: Int64,
        targetOutputFrame: Int64,
        outputRate: Int,
        totalTrimmedOutputFrames: Int64,
        duration: TimeInterval
    ) throws -> MP3SeekPlan? {
        guard let toc = info.toc, toc.count == 100 else { return nil }
        let audioBytes = source.size - info.audioStartByte
        guard audioBytes > 0 else { return nil }
        let frameSamples = Int64(info.frameSamples)
        let sourceRate = Int64(info.sampleRate)
        let outputRate64 = Int64(outputRate)
        let targetRawSample = Double(targetOutputFrame) * Double(sourceRate) / Double(outputRate64)
            + Double(delay)
        let targetRawFrame = Int64(floor(targetRawSample / Double(frameSamples)))
        let desiredAnchor = max(0, targetRawFrame - maxLeadFrames)
        let modulus = alignmentModulus(
            frameSamples: info.frameSamples,
            sourceRate: info.sampleRate,
            outputRate: outputRate
        )
        let maxWarmup = maxWarmupOutputFrames(info: info, outputRate: outputRate)
        var anchorFrame = (desiredAnchor / modulus) * modulus
        var attempts = 0
        while anchorFrame >= 0, attempts < maxLocateAttempts {
            attempts += 1
            if anchorFrame < totalFrames,
               let discard = outputDiscardFrames(
                   targetOutputFrame: targetOutputFrame,
                   anchorFrame: anchorFrame,
                   frameSamples: info.frameSamples,
                   delay: Int64(delay),
                   sourceRate: sourceRate,
                   outputRate: outputRate64
               ) {
                if discard >= warmupFrames, discard <= maxWarmup,
                   let anchorByte = try locateVBRFrameAnchor(
                       source: source,
                       info: info,
                       toc: toc,
                       anchorFrameIndex: anchorFrame,
                       audioBytes: audioBytes
                   ) {
                    return buildPlan(
                        source: source,
                        info: info,
                        delay: delay,
                        padding: padding,
                        totalFrames: totalFrames,
                        anchorByteOffset: anchorByte,
                        anchorFrameIndex: anchorFrame,
                        discardFrames: discard,
                        totalTrimmedOutputFrames: totalTrimmedOutputFrames,
                        duration: duration
                    )
                }
                if discard > maxWarmup { break }
            }
            anchorFrame -= modulus
        }
        return nil
    }

    private static func buildPlan(
        source: any ByteSource,
        info: MP3StreamInfo,
        delay: Int,
        padding: Int,
        totalFrames: Int64,
        anchorByteOffset: Int64,
        anchorFrameIndex: Int64,
        discardFrames: Int64,
        totalTrimmedOutputFrames: Int64,
        duration: TimeInterval
    ) -> MP3SeekPlan? {
        if info.tagKind == nil {
            // Untagged CBR windows start directly on an audio frame; there is
            // no synthetic Info frame to prepend.
            return MP3SeekPlan(
                anchorByteOffset: anchorByteOffset,
                anchorFrameIndex: anchorFrameIndex,
                discardFrames: discardFrames,
                duration: duration,
                totalTrimmedFrames: totalTrimmedOutputFrames,
                frameSamples: info.frameSamples,
                bitrate: info.bitrate,
                sampleRate: info.sampleRate,
                headerPrefix: Data()
            )
        }
        guard let firstFrame = info.firstFrameData,
              let framesFieldOffset = info.framesFieldOffset
        else {
            return nil
        }
        var header = firstFrame
        let windowFrames = totalFrames - anchorFrameIndex
        let clampedFrames = UInt32(min(windowFrames, Int64(UInt32.max)))
        writeUInt32(&header, at: framesFieldOffset, value: clampedFrames)
        if let bytesFieldOffset = info.bytesFieldOffset {
            let windowBytes = source.size - anchorByteOffset + Int64(header.count)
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
        if let lameOffset = info.lameOffset, lameOffset + 23 < header.count {
            let packed = UInt32(padding & 0x0FFF)
            header[lameOffset + 21] = UInt8((packed >> 16) & 0xFF)
            header[lameOffset + 22] = UInt8((packed >> 8) & 0xFF)
            header[lameOffset + 23] = UInt8(packed & 0xFF)
        }
        return MP3SeekPlan(
            anchorByteOffset: anchorByteOffset,
            anchorFrameIndex: anchorFrameIndex,
            discardFrames: discardFrames,
            duration: duration,
            totalTrimmedFrames: totalTrimmedOutputFrames,
            frameSamples: info.frameSamples,
            bitrate: info.bitrate,
            sampleRate: info.sampleRate,
            headerPrefix: Data(header)
        )
    }

    private static func locateCBRFrameAnchor(
        source: any ByteSource,
        info: MP3StreamInfo,
        anchorFrameIndex: Int64
    ) throws -> Int64? {
        let frameBytes = max(4, (info.versionRaw == 3
            ? 144 * info.bitrate / info.sampleRate
            : 72 * info.bitrate / info.sampleRate) + 1)
        let num = Int64(info.frameSamples) * Int64(info.bitrate)
        let den = Int64(8 * info.sampleRate)
        let averageBytes = Double(num) / Double(den)
        let estimatedRelative = Double(anchorFrameIndex) * averageBytes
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
        var best: (offset: Int64, estimated: Int64)?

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
                let estimate = Int64(floor((relative + 0.98) * Double(den) / Double(num)))
                if estimate == anchorFrameIndex {
                    let distance = abs(fileOffset - Int64(estimatedByte.rounded()))
                    if best == nil || distance < abs(best!.offset - Int64(estimatedByte.rounded())) {
                        best = (fileOffset, estimate)
                    }
                }
                position += max(1, first.frameLength)
                continue
            }
            position += 1
        }
        return best?.offset
    }

    private static func locateVBRFrameAnchor(
        source: any ByteSource,
        info: MP3StreamInfo,
        toc: [UInt8],
        anchorFrameIndex: Int64,
        audioBytes: Int64
    ) throws -> Int64? {
        let totalFrames = info.totalAudioFrames ?? 0
        guard totalFrames > 0, anchorFrameIndex >= 0, anchorFrameIndex < totalFrames else {
            return nil
        }
        func tocFrameIndex(_ index: Int) -> Int64 {
            Int64(index) * totalFrames / 100
        }
        // Bracket the anchor with two TOC frame indices whose scaled byte
        // values are distinct, then locate that chain and pick the anchor's
        // frame within it.
        var upperIndex: Int?
        for index in 1..<100 where tocFrameIndex(index) >= anchorFrameIndex {
            upperIndex = index
            break
        }
        guard let upperIndex else { return nil }
        var lowerIndex = upperIndex - 1
        while lowerIndex >= 0, toc[lowerIndex] >= toc[upperIndex] {
            lowerIndex -= 1
        }
        guard lowerIndex >= 0, toc[lowerIndex] < toc[upperIndex] else { return nil }
        let lowerFrameIndex = tocFrameIndex(lowerIndex)
        let upperFrameIndex = tocFrameIndex(upperIndex)
        let deltaToUpper = upperFrameIndex - lowerFrameIndex
        let deltaToAnchor = anchorFrameIndex - lowerFrameIndex
        guard deltaToUpper > 0, deltaToUpper < 100_000,
              deltaToAnchor >= 0, deltaToAnchor <= deltaToUpper
        else {
            return nil
        }

        func endRange(scaled: UInt8) -> (Int64, Int64) {
            let value = Int64(scaled)
            let low = (value * audioBytes + 255) / 256
            let high = ((value + 1) * audioBytes + 255) / 256
            return (low, high)
        }
        let (lowLower, highLower) = endRange(scaled: toc[lowerIndex])
        let (lowUpper, highUpper) = endRange(scaled: toc[upperIndex])
        let maxFrameBytes = Int64(max(32, (info.versionRaw == 3
            ? 144 * 320_000 / info.sampleRate
            : 72 * 160_000 / info.sampleRate) + 1))
        let readStartRelative = max(0, lowLower - maxFrameBytes * 2)
        let readEndRelative = min(audioBytes, highUpper + maxFrameBytes * 2)
        let count = Int(readEndRelative - readStartRelative)
        guard count > 8, count <= 4_000_000 else { return nil }
        let data: Data
        do {
            data = try source.read(
                at: info.audioStartByte + readStartRelative,
                count: count
            )
        } catch {
            throw MP3SeekPlannerError.readFailed(String(describing: error))
        }
        guard data.count > 8 else { return nil }
        let bytes = [UInt8](data)

        var matches: [Int64] = []
        var position = 0
        let limit = bytes.count - 4
        while position <= limit {
            guard bytes[position] == 0xFF,
                  let header = MP3FrameHeader.parse(bytes: bytes, offset: position),
                  matchesVBR(header, info)
            else {
                position += 1
                continue
            }
            // Collect the contiguous frame chain starting here.
            var chain: [(position: Int, header: MP3FrameHeader)] = [(position, header)]
            var cursor = position + header.frameLength
            while cursor + 4 <= bytes.count,
                  let nextHeader = MP3FrameHeader.parse(bytes: bytes, offset: cursor),
                  matchesVBR(nextHeader, info) {
                chain.append((cursor, nextHeader))
                cursor += nextHeader.frameLength
            }
            let deltaUpper = Int(deltaToUpper)
            if chain.count >= deltaUpper + 1 {
                let deltaAnchor = Int(deltaToAnchor)
                let upper = chain.count - deltaUpper
                for chainIndex in 0..<upper {
                    let lowerFrame = chain[chainIndex]
                    let upperFrame = chain[chainIndex + deltaUpper]
                    let lowerEnd = readStartRelative
                        + Int64(lowerFrame.position + lowerFrame.header.frameLength)
                    let upperEnd = readStartRelative
                        + Int64(upperFrame.position + upperFrame.header.frameLength)
                    if lowerEnd >= lowLower, lowerEnd < highLower,
                       upperEnd >= lowUpper, upperEnd < highUpper {
                        let anchorFrame = chain[chainIndex + deltaAnchor]
                        matches.append(
                            info.audioStartByte + readStartRelative + Int64(anchorFrame.position)
                        )
                    }
                }
            }
            if chain.count >= 2 {
                position = cursor > position ? cursor : position + 1
            } else {
                position += 1
            }
        }
        // Ambiguous matches fall back to the scanning system seek to preserve
        // exact frame positioning.
        guard matches.count == 1 else { return nil }
        return matches[0]
    }

    private static func integerRate(_ rate: Double) -> Int? {
        guard rate > 0, rate.isFinite else { return nil }
        let rounded = rate.rounded()
        guard abs(rate - rounded) < 1e-6, rounded <= Double(Int32.max) else { return nil }
        return Int(rounded)
    }

    private static func alignmentModulus(
        frameSamples: Int,
        sourceRate: Int,
        outputRate: Int
    ) -> Int64 {
        // Windowed resampling uses a grid anchored at the window's first raw
        // source sample. Require that grid to coincide with the full-stream
        // raw output grid: anchorFrame * frameSamples * outputRate / sourceRate
        // must be an integer.
        let a = Int64(frameSamples) * Int64(outputRate)
        let divisor = greatestCommonDivisor(a, Int64(sourceRate))
        return Int64(sourceRate) / divisor
    }

    private static func alignedAnchorFrame(
        atMost desired: Int64,
        frameSamples: Int,
        sourceRate: Int,
        outputRate: Int
    ) -> Int64? {
        guard desired >= 0 else { return nil }
        let modulus = alignmentModulus(
            frameSamples: frameSamples,
            sourceRate: sourceRate,
            outputRate: outputRate
        )
        return (desired / modulus) * modulus
    }

    private static func outputDiscardFrames(
        targetOutputFrame: Int64,
        anchorFrame: Int64,
        frameSamples: Int,
        delay: Int64,
        sourceRate: Int64,
        outputRate: Int64
    ) -> Int64? {
        let numerator = anchorFrame * Int64(frameSamples) * outputRate
        guard numerator % sourceRate == 0 else { return nil }
        let shiftFromRawStart = numerator / sourceRate
        // AudioToolbox trims the leading encoder delay in the output timeline
        // (rounded to output frames) when resampling; the same offset applies
        // at the matching-rate limit (delayOut == delay).
        let delayOutputFrames = Int64(
            (Double(delay) * Double(outputRate) / Double(sourceRate)).rounded()
        )
        return targetOutputFrame - shiftFromRawStart + delayOutputFrames
    }

    private static func maxWarmupOutputFrames(
        info: MP3StreamInfo,
        outputRate: Int
    ) -> Int64 {
        let extra = Int64(
            (64.0 * Double(info.frameSamples) * Double(outputRate) / Double(info.sampleRate)).rounded()
        )
        return warmupFrames + extra
    }

    private static func greatestCommonDivisor(_ a: Int64, _ b: Int64) -> Int64 {
        var x = abs(a)
        var y = abs(b)
        while y != 0 {
            let remainder = x % y
            x = y
            y = remainder
        }
        return x
    }

    private static func matchesVBR(_ header: MP3FrameHeader, _ info: MP3StreamInfo) -> Bool {
        // The Xing/Info header frame can use a different channel mode than
        // the audio frames that follow it (FFmpeg writes a stereo Info frame
        // ahead of joint-stereo audio), so channel mode is not compared here.
        header.versionRaw == info.versionRaw
            && header.layerBits == 1
            && header.sampleRate == info.sampleRate
            && header.bitrate > 0
    }

    private static func matches(_ header: MP3FrameHeader, _ info: MP3StreamInfo) -> Bool {
        header.versionRaw == info.versionRaw
            && header.layerBits == 1
            && header.bitrate == info.bitrate
            && header.sampleRate == info.sampleRate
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
        let encoderLength = min(9, frameBytes.count - cursor)
        let encoderName: String
        if encoderLength > 0 {
            encoderName = String(bytes: frameBytes[cursor..<(cursor + encoderLength)], encoding: .ascii) ?? ""
        } else {
            encoderName = ""
        }
        let usesLameLayout = encoderName.hasPrefix("LAME") || encoderName.hasPrefix("Lav")
        if usesLameLayout, cursor + 24 <= frameBytes.count {
            if encoderName.hasPrefix("LAME") {
                hasLame = true
            }
            // FFmpeg's `Lavc`/`Lavf` tag keeps the LAME extension layout
            // (including encoder delay/padding at +21...+23) even though the
            // encoder name is not "LAME"; AudioToolbox still honors them.
            lameOffset = cursor
            let packed = UInt32(frameBytes[cursor + 21]) << 16
                | UInt32(frameBytes[cursor + 22]) << 8
                | UInt32(frameBytes[cursor + 23])
            let candidateDelay = Int(packed >> 12)
            let candidatePadding = Int(packed & 0x0FFF)
            if candidateDelay <= 5_760, candidatePadding <= 5_760 {
                delay = candidateDelay
                padding = candidatePadding
            } else {
                lameOffset = nil
            }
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
