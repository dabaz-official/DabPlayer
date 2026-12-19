import AudioToolbox
import Foundation

struct PCMDecoderInfo: Sendable {
    let duration: TimeInterval
    let isSeekable: Bool
}

enum PCMDecoderError: Error, CustomStringConvertible, Sendable {
    case openFailed(OSStatus)
    case wrapFailed(OSStatus)
    case configureFailed(OSStatus)
    case propertyFailed(OSStatus)
    case seekFailed(OSStatus)
    case readFailed(OSStatus)
    case sourceReadFailed(String)
    case invalidSampleRate

    var description: String {
        switch self {
        case .openFailed(let status): return "AudioFileOpenWithCallbacks failed: \(status)"
        case .wrapFailed(let status): return "ExtAudioFileWrapAudioFileID failed: \(status)"
        case .configureFailed(let status): return "ExtAudioFileSetProperty failed: \(status)"
        case .propertyFailed(let status): return "ExtAudioFileGetProperty failed: \(status)"
        case .seekFailed(let status): return "ExtAudioFileSeek failed: \(status)"
        case .readFailed(let status): return "ExtAudioFileRead failed: \(status)"
        case .sourceReadFailed(let message): return "byte source read failed: \(message)"
        case .invalidSampleRate: return "invalid output sample rate"
        }
    }
}

private final class DecoderCallbackContext: @unchecked Sendable {
    let source: any ByteSource
    private let lock = NSLock()
    private var errorDescription: String?

    init(source: any ByteSource) {
        self.source = source
    }

    func read(at position: Int64, count: UInt32) throws -> Data {
        try source.read(at: position, count: Int(count))
    }

    func record(_ error: Error) {
        lock.lock()
        errorDescription = String(describing: error)
        lock.unlock()
    }

    var lastErrorDescription: String? {
        lock.lock()
        defer { lock.unlock() }
        return errorDescription
    }
}

private let decoderReadProc: AudioFile_ReadProc = { clientData, position, requestCount, outData, outActualCount in
    let context = Unmanaged<DecoderCallbackContext>.fromOpaque(clientData).takeUnretainedValue()
    do {
        let data = try context.read(at: position, count: requestCount)
        if !data.isEmpty {
            data.copyBytes(to: outData.assumingMemoryBound(to: UInt8.self), count: data.count)
        }
        outActualCount.pointee = UInt32(data.count)
        return noErr
    } catch {
        context.record(error)
        outActualCount.pointee = 0
        return -1
    }
}

private let decoderGetSizeProc: AudioFile_GetSizeProc = { clientData in
    let context = Unmanaged<DecoderCallbackContext>.fromOpaque(clientData).takeUnretainedValue()
    return context.source.size
}

/// AudioToolbox callback parser plus ExtAudioFile decoder producing planar
/// Float32 stereo PCM at a fixed output sample rate.
final class PCMDecoder {
    private let context: DecoderCallbackContext
    private let fileID: AudioFileID
    private let extFile: ExtAudioFileRef
    private var isSeekableStorage = true
    private var fileSampleRate: Double = 0
    private var clientSampleRate: Double = 0

    init(source: any ByteSource, preferredFileTypeHint: AudioFileTypeID? = nil) throws {
        var openedFile: AudioFileID?
        var openStatus: OSStatus = noErr
        var usedContext: DecoderCallbackContext?
        // Let AudioFile detect the container from the bytes; fall back to common
        // container hints if the generic path fails.
        let hints = preferredFileTypeHint.map { [$0] }
            ?? [AudioFileTypeID(0), kAudioFileMPEG4Type, kAudioFileMP3Type, kAudioFileFLACType]
        for hint in hints {
            let candidateContext = DecoderCallbackContext(source: source)
            var candidateFile: AudioFileID?
            let status = AudioFileOpenWithCallbacks(
                Unmanaged.passUnretained(candidateContext).toOpaque(),
                decoderReadProc,
                nil,
                decoderGetSizeProc,
                nil,
                hint,
                &candidateFile
            )
            if status == noErr, let file = candidateFile {
                openedFile = file
                openStatus = noErr
                usedContext = candidateContext
                break
            }
            openStatus = status
        }
        guard openStatus == noErr, let file = openedFile, let context = usedContext else {
            throw PCMDecoderError.openFailed(openStatus)
        }
        var wrapped: ExtAudioFileRef?
        let wrapStatus = ExtAudioFileWrapAudioFileID(file, false, &wrapped)
        guard wrapStatus == noErr, let ext = wrapped else {
            AudioFileClose(file)
            throw PCMDecoderError.wrapFailed(wrapStatus)
        }
        self.context = context
        self.fileID = file
        self.extFile = ext
        self.isSeekableStorage = source.isSeekable
    }

    deinit {
        ExtAudioFileDispose(extFile)
        AudioFileClose(fileID)
    }

    var isSeekable: Bool {
        isSeekableStorage
    }

    func configure(sampleRate: Double, queryDuration: Bool = true) throws -> PCMDecoderInfo {
        guard sampleRate > 0 else {
            throw PCMDecoderError.invalidSampleRate
        }
        clientSampleRate = sampleRate
        var fileFormat = AudioStreamBasicDescription()
        var fileFormatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        if AudioFileGetProperty(
            fileID,
            kAudioFilePropertyDataFormat,
            &fileFormatSize,
            &fileFormat
        ) == noErr, fileFormat.mSampleRate > 0 {
            fileSampleRate = fileFormat.mSampleRate
        }
        // Non-interleaved Float32 stereo: one buffer per channel.
        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat
                | kAudioFormatFlagIsPacked
                | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let status = ExtAudioFileSetProperty(
            extFile,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientFormat
        )
        guard status == noErr else {
            throw PCMDecoderError.configureFailed(status)
        }
        guard queryDuration else {
            return PCMDecoderInfo(duration: 0, isSeekable: isSeekableStorage)
        }

        if isSeekableStorage,
           let mp3Info = try? MP3SeekPlanner.probe(context.source),
           mp3Info.tagKind == nil,
           let timeline = MP3SeekPlanner.untaggedCBRTimeline(
               source: context.source,
               info: mp3Info,
               outputSampleRate: sampleRate
           ) {
            return PCMDecoderInfo(
                duration: timeline.duration,
                isSeekable: isSeekableStorage
            )
        }

        var lengthFrames: Int64 = 0
        var lengthSize = UInt32(MemoryLayout<Int64>.size)
        let lengthStatus = ExtAudioFileGetProperty(
            extFile,
            kExtAudioFileProperty_FileLengthFrames,
            &lengthSize,
            &lengthFrames
        )
        var duration: TimeInterval = 0
        if !isSeekableStorage {
            // Live/sequential streams have no known fixed length.
            duration = 0
        } else if lengthStatus == noErr, lengthFrames > 0 {
            // FileLengthFrames is reported in the file's native sample rate;
            // scale it onto the client output timeline when resampling.
            var outputFrames = lengthFrames
            if fileSampleRate > 0,
               abs(fileSampleRate - sampleRate) > 1e-6 {
                outputFrames = Int64(
                    (Double(lengthFrames) * sampleRate / fileSampleRate).rounded()
                )
            }
            duration = Double(outputFrames) / sampleRate
        } else {
            // Fallback: AudioFile estimated duration in seconds.
            var estimated: Float64 = 0
            var estimatedSize = UInt32(MemoryLayout<Float64>.size)
            if AudioFileGetProperty(
                fileID,
                kAudioFilePropertyEstimatedDuration,
                &estimatedSize,
                &estimated
            ) == noErr, estimated > 0 {
                duration = estimated
            }
        }
        return PCMDecoderInfo(duration: duration, isSeekable: isSeekableStorage)
    }

    func seek(toFrame frame: Int64) throws {
        guard frame >= 0 else {
            throw PCMDecoderError.seekFailed(kAudioFileInvalidPacketOffsetError)
        }
        // ExtAudioFileSeek takes a position in the file's native sample-rate
        // frames even when the client format is resampled.
        let nativeFrame: Int64
        if fileSampleRate > 0,
           clientSampleRate > 0,
           abs(fileSampleRate - clientSampleRate) > 1e-6 {
            nativeFrame = Int64(
                (Double(frame) * fileSampleRate / clientSampleRate).rounded()
            )
        } else {
            nativeFrame = frame
        }
        let status = ExtAudioFileSeek(extFile, nativeFrame)
        guard status == noErr else {
            isSeekableStorage = false
            throw PCMDecoderError.seekFailed(status)
        }
    }

    func readPlanar(
        maxFrames: Int,
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>
    ) throws -> Int {
        guard maxFrames > 0 else { return 0 }
        let bufferList = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(bufferList.unsafeMutablePointer) }
        bufferList[0] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: UInt32(maxFrames * MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(left)
        )
        bufferList[1] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: UInt32(maxFrames * MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(right)
        )
        let listPointer = bufferList.unsafeMutablePointer
        listPointer.pointee.mNumberBuffers = 2
        var frames = UInt32(maxFrames)
        let status = ExtAudioFileRead(extFile, &frames, listPointer)
        if let sourceError = context.lastErrorDescription {
            throw PCMDecoderError.sourceReadFailed(sourceError)
        }
        guard status == noErr else {
            throw PCMDecoderError.readFailed(status)
        }
        return Int(frames)
    }
}
