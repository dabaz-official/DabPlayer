import AudioToolbox
import Foundation

public enum CallbackAudioFileError: Error, CustomStringConvertible, Sendable {
    case openFailed(OSStatus)
    case wrapFailed(OSStatus)
    case formatPropertyFailed(OSStatus)
    case configureFailed(OSStatus)
    case seekFailed(OSStatus)
    case readFailed(OSStatus)
    case sourceReadFailed(String)

    public var description: String {
        switch self {
        case .openFailed(let status): return "AudioFileOpenWithCallbacks failed: \(status)"
        case .wrapFailed(let status): return "ExtAudioFileWrapAudioFileID failed: \(status)"
        case .formatPropertyFailed(let status): return "AudioFileGetProperty(DataFormat) failed: \(status)"
        case .configureFailed(let status): return "ExtAudioFileSetProperty failed: \(status)"
        case .seekFailed(let status): return "ExtAudioFileSeek failed: \(status)"
        case .readFailed(let status): return "ExtAudioFileRead failed: \(status)"
        case .sourceReadFailed(let message): return "byte source read failed: \(message)"
        }
    }
}

private final class AudioFileCallbackContext: @unchecked Sendable {
    let source: any RemoteByteSource
    private let lock = NSLock()
    private var errorDescription: String?

    init(source: any RemoteByteSource) {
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

private let audioFileReadProc: AudioFile_ReadProc = { clientData, position, requestCount, outData, outActualCount in
    let context = Unmanaged<AudioFileCallbackContext>.fromOpaque(clientData).takeUnretainedValue()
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

private let audioFileGetSizeProc: AudioFile_GetSizeProc = { clientData in
    let context = Unmanaged<AudioFileCallbackContext>.fromOpaque(clientData).takeUnretainedValue()
    return context.source.size
}

/// Wraps AudioToolbox's callback-based AudioFile parser and ExtAudioFile
/// decoder. AudioToolbox performs M4A atom/sample-table parsing and AAC
/// decoding; the byte source only provides random-access reads.
public final class CallbackAudioFile {
    private let context: AudioFileCallbackContext
    private let fileID: AudioFileID
    private let extFile: ExtAudioFileRef

    public init(source: any RemoteByteSource, fileTypeHint: AudioFileTypeID = 0) throws {
        let context = AudioFileCallbackContext(source: source)
        var fileID: AudioFileID?
        let openStatus = AudioFileOpenWithCallbacks(
            Unmanaged.passUnretained(context).toOpaque(),
            audioFileReadProc,
            nil,
            audioFileGetSizeProc,
            nil,
            fileTypeHint,
            &fileID
        )
        guard openStatus == noErr, let openedFile = fileID else {
            throw CallbackAudioFileError.openFailed(openStatus)
        }
        var extFile: ExtAudioFileRef?
        let wrapStatus = ExtAudioFileWrapAudioFileID(openedFile, false, &extFile)
        guard wrapStatus == noErr, let wrapped = extFile else {
            AudioFileClose(openedFile)
            throw CallbackAudioFileError.wrapFailed(wrapStatus)
        }
        self.context = context
        self.fileID = openedFile
        self.extFile = wrapped
    }

    deinit {
        ExtAudioFileDispose(extFile)
        AudioFileClose(fileID)
    }

    public var fileFormat: AudioStreamBasicDescription {
        get throws {
            var format = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            let status = AudioFileGetProperty(fileID, kAudioFilePropertyDataFormat, &size, &format)
            guard status == noErr else {
                throw CallbackAudioFileError.formatPropertyFailed(status)
            }
            return format
        }
    }

    public func configurePCMOutput(sampleRate: Double = 44_100, channels: UInt32 = 1) throws {
        // Float32 packed interleaved linear PCM.
        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: channels * 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: channels * 4,
            mChannelsPerFrame: channels,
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
            throw CallbackAudioFileError.configureFailed(status)
        }
    }

    public func seek(toFrame frame: Int64) throws {
        guard frame >= 0 else {
            throw CallbackAudioFileError.seekFailed(kAudioFileInvalidPacketOffsetError)
        }
        let status = ExtAudioFileSeek(extFile, frame)
        guard status == noErr else {
            throw CallbackAudioFileError.seekFailed(status)
        }
    }

    public func readPCM(maxFrames: Int) throws -> [Float] {
        guard maxFrames > 0 else { return [] }
        var pcm = [Float](repeating: 0, count: maxFrames)
        let bufferList = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(bufferList.unsafeMutablePointer) }
        var frames: UInt32 = 0
        var status: OSStatus = noErr
        pcm.withUnsafeMutableBytes { raw in
            bufferList[0] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: UInt32(maxFrames * MemoryLayout<Float>.size),
                mData: raw.baseAddress
            )
            frames = UInt32(maxFrames)
            status = ExtAudioFileRead(extFile, &frames, bufferList.unsafeMutablePointer)
        }
        if let sourceError = context.lastErrorDescription {
            throw CallbackAudioFileError.sourceReadFailed(sourceError)
        }
        guard status == noErr else {
            throw CallbackAudioFileError.readFailed(status)
        }
        if frames == 0 {
            return []
        }
        return Array(pcm.prefix(Int(frames)))
    }
}
