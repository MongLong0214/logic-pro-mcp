import AudioToolbox
import Foundation

/// PCM properties read from an audio file's own header (#1695).
///
/// A bounce result reports these, never the values the caller asked for: the
/// request says what Logic was told, the header says what Logic wrote.
struct PCMFileHeader: Codable, Equatable, Sendable {
    /// `wav`, `aiff` or `caf`, from the container the parser recognised.
    let fileType: String
    /// `16`, `24` or `32f` (also `8`, `32`, `64f` when a file carries them).
    let bitDepth: String
    let sampleRate: Double
    let channelCount: Int
    let frameCount: Int64
    let durationSeconds: Double
    /// Bytes the header declares for audio data, and where that data starts.
    let audioDataByteCount: Int64
    let audioDataOffset: Int64

    enum CodingKeys: String, CodingKey {
        case fileType = "file_type"
        case bitDepth = "bit_depth"
        case sampleRate = "sample_rate"
        case channelCount = "channel_count"
        case frameCount = "frame_count"
        case durationSeconds = "duration_seconds"
        case audioDataByteCount = "audio_data_byte_count"
        case audioDataOffset = "audio_data_offset"
    }

    enum ReadError: Error, Equatable, CustomStringConvertible {
        case unreadable(OSStatus)
        case notLinearPCM(formatID: UInt32)
        case unsupportedContainer(UInt32)
        case missingProperty(String, OSStatus)
        /// The header declares more audio bytes than the file holds: a write still in progress or cut short.
        case truncated(declaredEnd: Int64, fileSize: Int64)

        var description: String {
            switch self {
            case .unreadable(let status): return "header_unreadable(\(status))"
            case .notLinearPCM(let id): return "not_linear_pcm(\(fourCC(id)))"
            case .unsupportedContainer(let id): return "unsupported_container(\(fourCC(id)))"
            case .missingProperty(let name, let status): return "header_property_unreadable(\(name),\(status))"
            case .truncated(let end, let size): return "header_declares_\(end)_bytes_file_has_\(size)"
            }
        }
    }

    static func read(path: String) -> Result<PCMFileHeader, ReadError> {
        var fileID: AudioFileID?
        let url = URL(fileURLWithPath: path) as CFURL
        let openStatus = AudioFileOpenURL(url, .readPermission, 0, &fileID)
        guard openStatus == noErr, let file = fileID else { return .failure(.unreadable(openStatus)) }
        defer { AudioFileClose(file) }

        var typeID: AudioFileTypeID = 0
        var size = UInt32(MemoryLayout<AudioFileTypeID>.size)
        var status = AudioFileGetProperty(file, kAudioFilePropertyFileFormat, &size, &typeID)
        guard status == noErr else { return .failure(.missingProperty("file_format", status)) }
        let fileType: String
        switch typeID {
        case kAudioFileWAVEType, kAudioFileRF64Type, kAudioFileWave64Type, kAudioFileBW64Type: fileType = "wav"
        case kAudioFileAIFFType, kAudioFileAIFCType: fileType = "aiff"
        case kAudioFileCAFType: fileType = "caf"
        default: return .failure(.unsupportedContainer(typeID))
        }

        var asbd = AudioStreamBasicDescription()
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioFileGetProperty(file, kAudioFilePropertyDataFormat, &size, &asbd)
        guard status == noErr else { return .failure(.missingProperty("data_format", status)) }
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return .failure(.notLinearPCM(formatID: asbd.mFormatID)) }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let bitDepth = "\(asbd.mBitsPerChannel)\(isFloat ? "f" : "")"

        var packets: UInt64 = 0
        size = UInt32(MemoryLayout<UInt64>.size)
        status = AudioFileGetProperty(file, kAudioFilePropertyAudioDataPacketCount, &size, &packets)
        guard status == noErr else { return .failure(.missingProperty("audio_data_packet_count", status)) }

        var byteCount: UInt64 = 0
        size = UInt32(MemoryLayout<UInt64>.size)
        status = AudioFileGetProperty(file, kAudioFilePropertyAudioDataByteCount, &size, &byteCount)
        guard status == noErr else { return .failure(.missingProperty("audio_data_byte_count", status)) }

        var offset: Int64 = 0
        size = UInt32(MemoryLayout<Int64>.size)
        status = AudioFileGetProperty(file, kAudioFilePropertyDataOffset, &size, &offset)
        guard status == noErr else { return .failure(.missingProperty("data_offset", status)) }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? -1
        let declaredEnd = offset + Int64(byteCount)
        guard fileSize >= declaredEnd else { return .failure(.truncated(declaredEnd: declaredEnd, fileSize: fileSize)) }

        let frames = Int64(packets) * Int64(max(asbd.mFramesPerPacket, 1))
        return .success(PCMFileHeader(
            fileType: fileType,
            bitDepth: bitDepth,
            sampleRate: asbd.mSampleRate,
            channelCount: Int(asbd.mChannelsPerFrame),
            frameCount: frames,
            durationSeconds: asbd.mSampleRate > 0 ? Double(frames) / asbd.mSampleRate : 0,
            audioDataByteCount: Int64(byteCount),
            audioDataOffset: offset
        ))
    }

    private static func fourCC(_ value: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xFF) }
        return String(bytes: bytes, encoding: .ascii) ?? "\(value)"
    }
}
