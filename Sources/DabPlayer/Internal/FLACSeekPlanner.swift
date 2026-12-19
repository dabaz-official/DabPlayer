import Foundation

struct FLACSeekPlan: Sendable {
    let anchorByteOffset: Int64
    let anchorSample: Int64
    let discardFrames: Int64
    let duration: TimeInterval
    /// Trimmed output-timeline frames (in output sample rate) for the full stream.
    let totalTrimmedFrames: Int64
    let sampleRate: Int
    /// Synthetic single-STREAMINFO header dropping later metadata blocks and
    /// declaring the window's remaining source samples, so AudioToolbox starts
    /// decoding at a frame boundary and reports the window's own length.
    let headerPrefix: Data
}

enum FLACSeekPlannerError: Error, CustomStringConvertible, Sendable {
    case readFailed(String)

    var description: String {
        switch self {
        case .readFailed(let message): return "FLAC seek probe read failed: \(message)"
        }
    }
}

private struct FLACStreamInfo: Sendable {
    let blockSize: Int
    let maxFrameSize: Int
    let sampleRate: Int
    let channels: Int
    let bitsPerSample: Int
    let totalSamples: Int64
    let streamInfoBytes: [UInt8]
    let audioStartByte: Int64
    let seekpoints: [FLACSeekpoint]
}

private struct FLACSeekpoint: Sendable {
    let sampleNumber: Int64
    let streamOffset: Int64
}

private struct FLACFrameHeader: Sendable {
    let sampleStart: Int64
    let blockSize: Int
    let headerLength: Int
}

private struct FLACLocatedHeader: Sendable {
    let relativeOffset: Int64
    let sampleStart: Int64
}

/// Plans a bounded byte-range seek for native FLAC streams. It reads FLAC
/// metadata (STREAMINFO and optional SEEKTABLE) and probes frame headers with
/// bounded single-window reads, then returns a synthetic STREAMINFO prefix for
/// a windowed decoder starting at a phase-aligned frame boundary.
enum FLACSeekPlanner {
    private static let maxMetadataBlocks = 1_024
    private static let maxSeektableBytes = 1_048_576
    private static let maxFrameSize = 262_144
    private static let maxProbeAttempts = 10
    private static let resampledWarmupOutputFrames: Int64 = 512

    static func makePlan(
        source: any ByteSource,
        targetOutputFrame: Int64,
        outputSampleRate: Double
    ) throws -> FLACSeekPlan? {
        guard targetOutputFrame >= 0, let outputRate = integerRate(outputSampleRate) else {
            return nil
        }
        guard let info = try probe(source), info.totalSamples > 0 else {
            return nil
        }
        let sourceRate = Int64(info.sampleRate)
        let outputRate64 = Int64(outputRate)
        guard sourceRate > 0, outputRate64 > 0 else { return nil }
        let totalOutputFrames = Int64(
            (Double(info.totalSamples) * Double(outputRate64) / Double(sourceRate)).rounded()
        )
        guard totalOutputFrames > 0, targetOutputFrame <= totalOutputFrames else {
            return nil
        }
        let audioBytes = source.size - info.audioStartByte
        guard audioBytes > 0 else { return nil }

        // A windowed decoder resamples from its first sample. To reproduce the
        // full-stream output grid exactly, the anchor sample must map to an
        // integer output frame: anchorSample * outputRate / sourceRate must be
        // an integer. With fixed block size B and full frames starting at
        // n * B, this holds when n is a multiple of phaseModulus / gcd(B, phaseModulus).
        let blockSize = Int64(info.blockSize)
        guard blockSize > 0 else { return nil }
        let gcdRate = greatestCommonDivisor(sourceRate, outputRate64)
        let phaseModulus = sourceRate / gcdRate
        let outputScale = outputRate64 / gcdRate
        let blockGcd = greatestCommonDivisor(blockSize, phaseModulus)
        let framePeriod = phaseModulus / blockGcd
        let blockMultiplier = blockSize / blockGcd
        guard framePeriod > 0, blockMultiplier > 0,
              !multiplied(blockMultiplier, outputScale).overflow
        else {
            return nil
        }
        let outputFramesPerPeriod = blockMultiplier * outputScale
        guard outputFramesPerPeriod > 0 else { return nil }
        let samplesPerPeriod = multiplied(framePeriod, blockSize)
        guard !samplesPerPeriod.overflow, samplesPerPeriod.value > 0 else {
            return nil
        }

        let maxPeriodByStream = (info.totalSamples - 1) / samplesPerPeriod.value
        let maxPeriodByOutput: Int64
        if sourceRate == outputRate64 {
            maxPeriodByOutput = targetOutputFrame / outputFramesPerPeriod
        } else if targetOutputFrame >= resampledWarmupOutputFrames {
            // Leave enough decoded output before the target for AudioToolbox's
            // resampler history to converge. Period zero starts at frame zero,
            // so it is always exact regardless of the target offset.
            maxPeriodByOutput = (targetOutputFrame - resampledWarmupOutputFrames)
                / outputFramesPerPeriod
        } else {
            maxPeriodByOutput = 0
        }
        let period = min(maxPeriodByOutput, maxPeriodByStream)
        let anchorFrameCount = multiplied(period, framePeriod)
        let anchorSampleCalc = multiplied(period, samplesPerPeriod.value)
        let anchorOutputCalc = multiplied(period, outputFramesPerPeriod)
        guard !anchorFrameCount.overflow,
              !anchorSampleCalc.overflow,
              !anchorOutputCalc.overflow
        else {
            return nil
        }
        let anchorSample = anchorSampleCalc.value
        let anchorOutputFrame = anchorOutputCalc.value
        guard anchorSample < info.totalSamples,
              anchorOutputFrame <= targetOutputFrame
        else {
            return nil
        }
        let discardFrames = targetOutputFrame - anchorOutputFrame

        let anchorByteOffset: Int64
        if period == 0 {
            // Frame zero is always phase-aligned and begins at the first audio
            // byte after metadata.
            anchorByteOffset = info.audioStartByte
        } else {
            guard let relativeOffset = try locateFrame(
                source: source,
                info: info,
                audioBytes: audioBytes,
                targetSample: anchorSample
            ) else {
                return nil
            }
            anchorByteOffset = info.audioStartByte + relativeOffset
        }
        let remainingSamples = info.totalSamples - anchorSample
        guard let prefix = makeHeaderPrefix(info: info, remainingSamples: remainingSamples) else {
            return nil
        }
        return FLACSeekPlan(
            anchorByteOffset: anchorByteOffset,
            anchorSample: anchorSample,
            discardFrames: discardFrames,
            duration: Double(totalOutputFrames) / Double(outputRate64),
            totalTrimmedFrames: totalOutputFrames,
            sampleRate: info.sampleRate,
            headerPrefix: prefix
        )
    }

    private static func probe(_ source: any ByteSource) throws -> FLACStreamInfo? {
        guard source.size >= 8 else { return nil }
        let magic = try read(source, at: 0, count: 4)
        guard Array(magic) == [0x66, 0x4C, 0x61, 0x43] else { return nil } // "fLaC"
        var offset: Int64 = 4
        var streamInfo: (
            minBlock: Int,
            maxBlock: Int,
            minFrame: Int,
            maxFrame: Int,
            sampleRate: Int,
            channels: Int,
            bits: Int,
            total: Int64,
            bytes: [UInt8]
        )?
        var seekpoints: [FLACSeekpoint] = []
        var sawLastBlock = false
        var blocks = 0
        while offset + 4 <= source.size, blocks < maxMetadataBlocks {
            blocks += 1
            let header = try read(source, at: offset, count: 4)
            guard header.count == 4 else { return nil }
            let headerBytes = [UInt8](header)
            let isLast = (headerBytes[0] & 0x80) != 0
            let blockType = headerBytes[0] & 0x7F
            let blockLength = Int(headerBytes[1]) << 16
                | Int(headerBytes[2]) << 8
                | Int(headerBytes[3])
            guard blockLength >= 0, offset + 4 + Int64(blockLength) <= source.size else {
                return nil
            }
            if blocks == 1, blockType != 0 {
                return nil
            }
            if blockType == 0 {
                guard blockLength == 34, streamInfo == nil else { return nil }
                let body = try read(source, at: offset + 4, count: 34)
                guard body.count == 34 else { return nil }
                let b = [UInt8](body)
                let minBlock = Int(b[0]) << 8 | Int(b[1])
                let maxBlock = Int(b[2]) << 8 | Int(b[3])
                let minFrame = Int(b[4]) << 16 | Int(b[5]) << 8 | Int(b[6])
                let maxFrame = Int(b[7]) << 16 | Int(b[8]) << 8 | Int(b[9])
                let sampleRate = Int(b[10]) << 12 | Int(b[11]) << 4 | Int(b[12]) >> 4
                let channels = Int((b[12] >> 1) & 0x07) + 1
                let bits = Int(((b[12] & 0x01) << 4) | ((b[13] >> 4) & 0x0F)) + 1
                let total = Int64(
                    UInt64(b[13] & 0x0F) << 32
                        | UInt64(b[14]) << 24
                        | UInt64(b[15]) << 16
                        | UInt64(b[16]) << 8
                        | UInt64(b[17])
                )
                guard sampleRate > 0,
                      sampleRate <= 655_350,
                      channels >= 1, channels <= 8,
                      bits >= 4, bits <= 32,
                      minBlock > 0, maxBlock >= minBlock,
                      minFrame >= 0, maxFrame >= minFrame
                else {
                    return nil
                }
                streamInfo = (
                    minBlock,
                    maxBlock,
                    minFrame,
                    maxFrame,
                    sampleRate,
                    channels,
                    bits,
                    total,
                    b
                )
            } else if blockType == 3, blockLength > 0,
                      blockLength <= maxSeektableBytes, blockLength % 18 == 0 {
                let body = try read(source, at: offset + 4, count: blockLength)
                guard body.count == blockLength else { return nil }
                let b = [UInt8](body)
                var entryOffset = 0
                while entryOffset + 18 <= b.count {
                    let sampleNumber = readUInt64(b, entryOffset)
                    let streamOffset = readUInt64(b, entryOffset + 8)
                    if sampleNumber != UInt64.max,
                       streamOffset != UInt64.max,
                       sampleNumber <= UInt64(Int64.max),
                       streamOffset <= UInt64(Int64.max) {
                        seekpoints.append(FLACSeekpoint(
                            sampleNumber: Int64(sampleNumber),
                            streamOffset: Int64(streamOffset)
                        ))
                    }
                    entryOffset += 18
                }
            }
            offset += 4 + Int64(blockLength)
            if isLast {
                sawLastBlock = true
                break
            }
        }
        guard sawLastBlock, let info = streamInfo else { return nil }
        let audioBytes = source.size - offset
        guard audioBytes > 0, info.total > 0,
              info.maxFrame > 0, info.maxFrame <= maxFrameSize
        else {
            return nil
        }
        let validSeekpoints = seekpoints
            .filter {
                $0.sampleNumber >= 0
                    && $0.sampleNumber < info.total
                    && $0.streamOffset >= 0
                    && $0.streamOffset < audioBytes
            }
            .sorted { $0.sampleNumber < $1.sampleNumber }
        return FLACStreamInfo(
            blockSize: info.maxBlock,
            maxFrameSize: info.maxFrame,
            sampleRate: info.sampleRate,
            channels: info.channels,
            bitsPerSample: info.bits,
            totalSamples: info.total,
            streamInfoBytes: info.bytes,
            audioStartByte: offset,
            seekpoints: validSeekpoints
        )
    }

    private static func locateFrame(
        source: any ByteSource,
        info: FLACStreamInfo,
        audioBytes: Int64,
        targetSample: Int64
    ) throws -> Int64? {
        guard targetSample > 0, targetSample < info.totalSamples else {
            return targetSample == 0 ? 0 : nil
        }
        let frameBytes = Int64(info.maxFrameSize)
        let windowSize = min(audioBytes, frameBytes + 32)
        guard windowSize >= 6 else { return nil }
        var lowByte: Int64 = 0
        var highByte: Int64 = audioBytes - 1
        var lowerHeader: FLACLocatedHeader?
        var upperHeader: FLACLocatedHeader?
        var lastProbe: Int64?
        var lastWindowStart: Int64?
        var lastWindowEnd: Int64?

        for _ in 0..<maxProbeAttempts {
            guard lowByte <= highByte else { return nil }
            var proposed: Int64
            if let lowerHeader, let upperHeader,
               upperHeader.sampleStart > lowerHeader.sampleStart,
               upperHeader.relativeOffset > lowerHeader.relativeOffset {
                let fraction = Double(targetSample - lowerHeader.sampleStart)
                    / Double(upperHeader.sampleStart - lowerHeader.sampleStart)
                let interpolated = Double(lowerHeader.relativeOffset)
                    + fraction * Double(upperHeader.relativeOffset - lowerHeader.relativeOffset)
                proposed = Int64(interpolated.rounded())
            } else {
                proposed = Int64(
                    estimatedRelativeOffset(
                        info: info,
                        audioBytes: audioBytes,
                        targetSample: targetSample
                    ).rounded()
                )
            }
            if let lastWindowStart, let lastWindowEnd,
               proposed >= lastWindowStart, proposed <= lastWindowEnd {
                proposed = lowByte + (highByte - lowByte) / 2
            }
            var probeOffset: Int64
            if proposed >= lowByte, proposed <= highByte {
                probeOffset = proposed
            } else {
                probeOffset = lowByte + (highByte - lowByte) / 2
            }
            if probeOffset == lastProbe {
                probeOffset = lowByte + (highByte - lowByte) / 2
            }
            lastProbe = probeOffset

            var windowStart = probeOffset - frameBytes / 2
            windowStart = max(0, min(windowStart, audioBytes - windowSize))
            let count = Int(windowSize)
            guard count >= 6 else { return nil }
            let data = try read(
                source,
                at: info.audioStartByte + windowStart,
                count: count
            )
            guard data.count >= 6 else { return nil }
            let bytes = [UInt8](data)
            let headers = scanFrameHeaders(
                in: bytes,
                baseOffset: windowStart,
                info: info
            )
            lastWindowStart = windowStart
            lastWindowEnd = windowStart + Int64(bytes.count) - 1
            if let exact = headers.first(where: { $0.sampleStart == targetSample }) {
                return exact.relativeOffset
            }
            let before = headers.last(where: { $0.sampleStart < targetSample })
            let after = headers.first(where: { $0.sampleStart > targetSample })
            if before != nil, after != nil {
                // Both brackets are in the scanned window, so the target
                // header would have appeared between them in a valid stream.
                return nil
            }
            if let before {
                lowByte = max(lowByte, before.relativeOffset + 1)
                if lowerHeader == nil || before.sampleStart > lowerHeader!.sampleStart {
                    lowerHeader = before
                }
            } else if let after {
                guard windowStart > 0 else { return nil }
                highByte = min(highByte, windowStart - 1)
                if upperHeader == nil || after.sampleStart < upperHeader!.sampleStart {
                    upperHeader = after
                }
            } else {
                guard windowStart > 0 else { return nil }
                highByte = min(highByte, windowStart - 1)
            }
        }
        return nil
    }

    private static func scanFrameHeaders(
        in bytes: [UInt8],
        baseOffset: Int64,
        info: FLACStreamInfo
    ) -> [FLACLocatedHeader] {
        var headers: [FLACLocatedHeader] = []
        let limit = bytes.count - 6
        var index = 0
        while index <= limit {
            if bytes[index] == 0xFF,
               (bytes[index + 1] & 0xFE) == 0xF8,
               let header = parseFrameHeader(bytes: bytes, offset: index, info: info) {
                let located = FLACLocatedHeader(
                    relativeOffset: baseOffset + Int64(index),
                    sampleStart: header.sampleStart
                )
                if headers.last?.relativeOffset != located.relativeOffset {
                    headers.append(located)
                }
                index += max(1, header.headerLength)
            } else {
                index += 1
            }
        }
        return headers
    }

    private static func estimatedRelativeOffset(
        info: FLACStreamInfo,
        audioBytes: Int64,
        targetSample: Int64
    ) -> Double {
        let globalBytesPerSample = Double(audioBytes) / Double(info.totalSamples)
        if !info.seekpoints.isEmpty {
            if let exact = info.seekpoints.first(where: { $0.sampleNumber == targetSample }) {
                return Double(exact.streamOffset)
            }
            if let lower = info.seekpoints.last(where: { $0.sampleNumber < targetSample }),
               let upper = info.seekpoints.first(where: { $0.sampleNumber > targetSample }),
               upper.sampleNumber > lower.sampleNumber {
                let fraction = Double(targetSample - lower.sampleNumber)
                    / Double(upper.sampleNumber - lower.sampleNumber)
                return Double(lower.streamOffset)
                    + fraction * Double(upper.streamOffset - lower.streamOffset)
            }
            if let lower = info.seekpoints.last(where: { $0.sampleNumber < targetSample }) {
                return Double(lower.streamOffset)
                    + Double(targetSample - lower.sampleNumber) * globalBytesPerSample
            }
            if let first = info.seekpoints.first(where: { $0.sampleNumber > targetSample }) {
                return max(
                    0,
                    Double(first.streamOffset)
                        - Double(first.sampleNumber - targetSample) * globalBytesPerSample
                )
            }
        }
        return Double(targetSample) * globalBytesPerSample
    }

    private static func parseFrameHeader(
        bytes: [UInt8],
        offset: Int,
        info: FLACStreamInfo
    ) -> FLACFrameHeader? {
        guard offset >= 0, offset + 6 <= bytes.count else { return nil }
        guard bytes[offset] == 0xFF, (bytes[offset + 1] & 0xFE) == 0xF8 else {
            return nil
        }
        let b1 = bytes[offset + 1]
        let b2 = bytes[offset + 2]
        let b3 = bytes[offset + 3]
        guard (b3 & 0x01) == 0 else { return nil }
        // Fixed-blocksize stream: variable-blocksize streams fall back to the
        // system decoder seek.
        guard (b1 & 0x01) == 0 else { return nil }
        let blockSizeCode = Int(b2 >> 4)
        let sampleRateCode = Int(b2 & 0x0F)
        guard blockSizeCode >= 1, blockSizeCode <= 7 else { return nil }
        guard sampleRateCode != 15 else { return nil }
        let channelAssignment = Int(b3 >> 4)
        guard channelAssignment <= 10 else { return nil }
        let sampleSizeCode = Int((b3 >> 1) & 0x07)
        guard sampleSizeCode != 3, sampleSizeCode != 7 else { return nil }

        var cursor = offset + 4
        guard let numberInfo = decodeUTF8(bytes: bytes, at: cursor) else { return nil }
        cursor += numberInfo.length
        let frameNumber = numberInfo.value

        let blockSize: Int
        switch blockSizeCode {
        case 1: blockSize = 192
        case 2: blockSize = 576
        case 3: blockSize = 1_152
        case 4: blockSize = 2_304
        case 5: blockSize = 4_608
        case 6:
            guard cursor < bytes.count else { return nil }
            blockSize = Int(bytes[cursor]) + 1
            cursor += 1
        case 7:
            guard cursor + 2 <= bytes.count else { return nil }
            blockSize = (Int(bytes[cursor]) << 8 | Int(bytes[cursor + 1])) + 1
            cursor += 2
        default:
            return nil
        }

        let headerSampleRate: Int
        switch sampleRateCode {
        case 0: headerSampleRate = info.sampleRate
        case 1: headerSampleRate = 88_200
        case 2: headerSampleRate = 176_400
        case 3: headerSampleRate = 192_000
        case 4: headerSampleRate = 8_000
        case 5: headerSampleRate = 16_000
        case 6: headerSampleRate = 22_050
        case 7: headerSampleRate = 24_000
        case 8: headerSampleRate = 32_000
        case 9: headerSampleRate = 44_100
        case 10: headerSampleRate = 48_000
        case 11: headerSampleRate = 96_000
        case 12:
            guard cursor < bytes.count else { return nil }
            headerSampleRate = Int(bytes[cursor]) * 1_000
            cursor += 1
        case 13:
            guard cursor + 2 <= bytes.count else { return nil }
            headerSampleRate = Int(bytes[cursor]) << 8 | Int(bytes[cursor + 1])
            cursor += 2
        case 14:
            guard cursor + 2 <= bytes.count else { return nil }
            headerSampleRate = (Int(bytes[cursor]) << 8 | Int(bytes[cursor + 1])) * 10
            cursor += 2
        default:
            return nil
        }
        guard headerSampleRate == info.sampleRate else { return nil }

        let channels: Int
        if channelAssignment <= 7 {
            channels = channelAssignment + 1
        } else {
            channels = 2
        }
        guard channels == info.channels else { return nil }
        let sampleSize: Int
        switch sampleSizeCode {
        case 0: sampleSize = info.bitsPerSample
        case 1: sampleSize = 8
        case 2: sampleSize = 12
        case 4: sampleSize = 16
        case 5: sampleSize = 20
        case 6: sampleSize = 24
        default: return nil
        }
        guard sampleSize == info.bitsPerSample else { return nil }
        guard cursor < bytes.count else { return nil }
        let storedCRC = bytes[cursor]
        guard crc8(bytes, from: offset, to: cursor) == storedCRC else { return nil }
        let headerLength = cursor + 1 - offset

        let blockSize64 = Int64(info.blockSize)
        guard frameNumber >= 0,
              frameNumber <= Int64.max / blockSize64
        else {
            return nil
        }
        let sampleStart = frameNumber * blockSize64
        guard sampleStart >= 0, sampleStart < info.totalSamples,
              blockSize > 0, blockSize <= info.blockSize,
              sampleStart + Int64(blockSize) <= info.totalSamples
        else {
            return nil
        }
        if blockSize != info.blockSize {
            guard sampleStart + Int64(blockSize) == info.totalSamples else {
                return nil
            }
        }
        return FLACFrameHeader(
            sampleStart: sampleStart,
            blockSize: blockSize,
            headerLength: headerLength
        )
    }

    private static func decodeUTF8(
        bytes: [UInt8],
        at index: Int
    ) -> (value: Int64, length: Int)? {
        guard index >= 0, index < bytes.count else { return nil }
        let first = Int(bytes[index])
        if first < 0x80 {
            return (Int64(first), 1)
        }
        var ones = 0
        var mask = 0x80
        while mask != 0, (first & mask) != 0 {
            ones += 1
            mask >>= 1
        }
        guard ones >= 2, ones <= 7, index + ones <= bytes.count else { return nil }
        var value = Int64(first & (0xFF >> (ones + 1)))
        for offset in 1..<ones {
            let byte = Int(bytes[index + offset])
            guard (byte & 0xC0) == 0x80 else { return nil }
            value = (value << 6) | Int64(byte & 0x3F)
        }
        return (value, ones)
    }

    private static func crc8(_ bytes: [UInt8], from start: Int, to end: Int) -> UInt8 {
        var crc: UInt8 = 0
        var index = start
        while index < end {
            crc ^= bytes[index]
            var bit = 0
            while bit < 8 {
                if (crc & 0x80) != 0 {
                    crc = (crc << 1) ^ 0x07
                } else {
                    crc = crc << 1
                }
                bit += 1
            }
            index += 1
        }
        return crc
    }

    private static func makeHeaderPrefix(
        info: FLACStreamInfo,
        remainingSamples: Int64
    ) -> Data? {
        guard remainingSamples > 0, remainingSamples < (Int64(1) << 36) else {
            return nil
        }
        var bytes: [UInt8] = [
            0x66, 0x4C, 0x61, 0x43, // fLaC
            0x80, 0x00, 0x00, 0x22, // last metadata block, STREAMINFO, 34 bytes
        ]
        var body = info.streamInfoBytes
        let upper = body[13] & 0xF0
        body[13] = upper | UInt8((remainingSamples >> 32) & 0x0F)
        body[14] = UInt8((remainingSamples >> 24) & 0xFF)
        body[15] = UInt8((remainingSamples >> 16) & 0xFF)
        body[16] = UInt8((remainingSamples >> 8) & 0xFF)
        body[17] = UInt8(remainingSamples & 0xFF)
        bytes.append(contentsOf: body)
        return Data(bytes)
    }

    private static func read(
        _ source: any ByteSource,
        at offset: Int64,
        count: Int
    ) throws -> Data {
        do {
            return try source.read(at: offset, count: count)
        } catch {
            throw FLACSeekPlannerError.readFailed(String(describing: error))
        }
    }

    private static func integerRate(_ rate: Double) -> Int? {
        guard rate > 0, rate.isFinite else { return nil }
        let rounded = rate.rounded()
        guard abs(rate - rounded) < 1e-6, rounded <= Double(Int32.max) else { return nil }
        return Int(rounded)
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

    private static func multiplied(
        _ a: Int64,
        _ b: Int64
    ) -> (value: Int64, overflow: Bool) {
        guard a >= 0, b >= 0 else { return (0, true) }
        let (value, overflow) = a.multipliedReportingOverflow(by: b)
        return (value, overflow)
    }

    private static func readUInt64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 {
            value = (value << 8) | UInt64(bytes[offset + index])
        }
        return value
    }
}
