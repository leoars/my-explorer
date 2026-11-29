// SPDX-License-Identifier: Apache-2.0
import Foundation
import AVFoundation
import CoreMedia

/// AVFoundation does not open the AVI container, though what is inside one usually plays on this
/// Mac: H.264 or HEVC (dashcams, phones), Motion JPEG (cameras), with PCM, AAC or MP3 sound. This
/// copies those streams, unchanged, into a QuickTime movie that the player opens. Nothing is
/// decoded or encoded again. The first video stream is kept (a dual dashcam records two) with the
/// first sound stream this Mac can play; a sound it cannot play is left out and the video plays alone.
/// Frames are taken in the file's order, so a stream with B-frames would show out of order.
public enum AVIRemuxer {
    public struct Failure: Error, Equatable, Sendable {
        public enum Reason: Sendable { case notAVI, unsupportedVideo, cancelled, writer }
        public let reason: Reason
        init(_ reason: Reason) { self.reason = reason }
    }

    /// "RIFF....AVI " at the start of the file, whatever its name says.
    public static func isAVI(_ url: URL) -> Bool {
        guard url.isFileURL, let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 12), head.count == 12 else { return false }
        return head.prefix(4) == Data("RIFF".utf8) && head.suffix(4) == Data("AVI ".utf8)
    }

    /// Writes `destination` (a new .mov file) from `source`.
    public static func remux(_ source: URL, to destination: URL,
                             isCancelled: @escaping @Sendable () -> Bool = { false }) async throws {
        let data = try Data(contentsOf: source, options: .alwaysMapped)
        let file = data.withUnsafeBytes { AVIFile.parse($0) }
        guard let file else { throw Failure(.notAVI) }
        guard let video = file.streams.indices.lazy.compactMap({ VideoTrack.make(file, stream: $0, data: data) }).first else {
            throw Failure(.unsupportedVideo)
        }
        let audio = file.streams.indices.lazy.compactMap { AudioTrack.make(file, stream: $0, data: data) }.first
        try await write(video: video, audio: audio, to: destination, isCancelled: isCancelled)
    }

    private static func write(video: VideoTrack, audio: AudioTrack?, to destination: URL,
                              isCancelled: @escaping @Sendable () -> Bool) async throws {
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mov)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: video.format)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else { throw Failure(.writer) }
        writer.add(videoInput)
        var audioInput: AVAssetWriterInput?
        if let audio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audio.format)
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) { writer.add(input); audioInput = input }
        }
        guard writer.startWriting() else { throw Failure(.writer) }
        writer.startSession(atSourceTime: .zero)
        do {
            var videoSamples = video.samples(), audioSamples = audioInput == nil ? nil : audio?.samples()
            var nextVideo = try videoSamples.next(), nextAudio = try audioSamples?.next()
            if nextAudio == nil { audioInput?.markAsFinished() }
            // The earlier sample goes first; when the writer holds that track back to interleave,
            // the other one, if it is ready, goes ahead.
            while nextVideo != nil || nextAudio != nil {
                if isCancelled() || Task.isCancelled { throw Failure(.cancelled) }
                guard writer.status == .writing else { throw Failure(.writer) }
                var preferVideo = nextAudio == nil
                if let v = nextVideo, let a = nextAudio {
                    preferVideo = CMSampleBufferGetPresentationTimeStamp(v) <= CMSampleBufferGetPresentationTimeStamp(a)
                }
                let videoReady = nextVideo != nil && videoInput.isReadyForMoreMediaData
                let audioReady = nextAudio != nil && audioInput?.isReadyForMoreMediaData == true
                let takeVideo: Bool
                if preferVideo ? videoReady : !audioReady && videoReady { takeVideo = true }
                else if audioReady { takeVideo = false }
                else { try? await Task.sleep(for: .milliseconds(2)); continue }
                if takeVideo {
                    guard videoInput.append(nextVideo!) else { throw Failure(.writer) }
                    nextVideo = try videoSamples.next()
                    // A track that has ended says so at once: the writer stops holding the other back for it.
                    if nextVideo == nil { videoInput.markAsFinished() }
                } else {
                    guard audioInput!.append(nextAudio!) else { throw Failure(.writer) }
                    nextAudio = try audioSamples?.next()
                    if nextAudio == nil { audioInput?.markAsFinished() }
                }
            }
            await writer.finishWriting()
            guard writer.status == .completed else { throw Failure(.writer) }
        } catch {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }
}

// MARK: - The container

struct AVIFile {
    struct Stream {
        var type = "", handler: UInt32 = 0, scale: UInt32 = 0, rate: UInt32 = 0, sampleSize: UInt32 = 0
        var format = Data()
    }
    var streams: [Stream] = []
    /// The data of each stream, in file order, as byte ranges of the file.
    var chunks: [[Range<Int>]] = []

    static func parse(_ bytes: UnsafeRawBufferPointer) -> AVIFile? {
        var file = AVIFile()
        func u32(_ offset: Int) -> UInt32 { bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian }
        func tag(_ offset: Int) -> String { String(decoding: bytes[offset..<offset + 4], as: UTF8.self) }
        func walk(_ start: Int, _ end: Int, depth: Int) {
            guard depth < 8 else { return }
            var offset = start
            while offset + 8 <= end {
                let id = tag(offset), size = Int(u32(offset + 4)), body = offset + 8
                // A recording cut short leaves a list size of 0 or beyond the end: read what is there.
                let bodyEnd = (id == "LIST" && (size == 0 || body + size > end)) ? end : body + size
                if id == "LIST", size >= 4 || size == 0, body + 4 <= end {
                    let kind = tag(body)
                    if kind == "strl" { file.streams.append(Stream()); file.chunks.append([]) }
                    if ["hdrl", "strl", "movi", "rec "].contains(kind) { walk(body + 4, min(bodyEnd, end), depth: depth + 1) }
                } else if bodyEnd > end {
                    return // The last chunk of a recording cut short.
                } else if id == "strh", let last = file.streams.indices.last, size >= 48 {
                    file.streams[last].type = tag(body)
                    file.streams[last].handler = u32(body + 4)
                    file.streams[last].scale = u32(body + 20)
                    file.streams[last].rate = u32(body + 24)
                    file.streams[last].sampleSize = u32(body + 44)
                } else if id == "strf", let last = file.streams.indices.last {
                    file.streams[last].format = Data(bytes[body..<bodyEnd])
                } else if let stream = Self.streamNumber(id), file.chunks.indices.contains(stream),
                          ["dc", "db", "wb"].contains(String(id.suffix(2))) {
                    file.chunks[stream].append(body..<bodyEnd)
                }
                offset = bodyEnd + (size & 1)
                if size == 0 && id == "LIST" { return }
            }
        }
        var offset = 0
        while offset + 12 <= bytes.count, tag(offset) == "RIFF", ["AVI ", "AVIX"].contains(tag(offset + 8)) {
            let size = Int(u32(offset + 4))
            let end = size == 0 || offset + 8 + size > bytes.count ? bytes.count : offset + 8 + size
            walk(offset + 12, end, depth: 0)
            offset = end + (size & 1)
        }
        return file.streams.isEmpty ? nil : file
    }

    private static func streamNumber(_ id: String) -> Int? {
        let digits = id.prefix(2)
        guard digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else { return nil }
        return Int(digits)
    }
}

private extension Data {
    func u16(_ offset: Int) -> Int { Int(self[startIndex + offset]) | Int(self[startIndex + offset + 1]) << 8 }
    func u32(_ offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(self[startIndex + offset + $1]) << (8 * $1) }
    }
    func fourCC(_ offset: Int) -> String {
        String(decoding: self[(startIndex + offset)..<(startIndex + offset + 4)], as: UTF8.self).uppercased()
    }
}

/// Runs a generator of sample buffers.
struct SampleSequence {
    let produce: () throws -> CMSampleBuffer?
    init(_ produce: @escaping () throws -> CMSampleBuffer?) { self.produce = produce }
    func next() throws -> CMSampleBuffer? { try produce() }
}

private func blockBuffer(_ data: Data) -> CMBlockBuffer? {
    var block: CMBlockBuffer?
    guard !data.isEmpty, CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: data.count,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block else { return nil }
    let copied = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count) }
    return copied == noErr ? block : nil
}

// MARK: - Video

struct VideoTrack {
    enum Codec { case h264, hevc, jpeg }
    let format: CMVideoFormatDescription
    let codec: Codec
    let frames: [Range<Int>]
    let data: Data
    let frameDuration: CMTime

    static func codec(_ names: [String]) -> Codec? {
        for name in names {
            if ["H264", "X264", "AVC1", "DAVC", "VSSH"].contains(name) { return .h264 }
            if ["HEVC", "H265", "HVC1", "HEV1", "X265"].contains(name) { return .hevc }
            if ["MJPG", "AVRN", "DMB1", "JPEG", "MJPA"].contains(name) { return .jpeg }
        }
        return nil
    }

    static func make(_ file: AVIFile, stream: Int, data: Data) -> VideoTrack? {
        let header = file.streams[stream]
        let bitmap = header.format
        guard header.type == "vids", bitmap.count >= 40, header.scale > 0, header.rate > 0, !file.chunks[stream].isEmpty else { return nil }
        let handler = withUnsafeBytes(of: header.handler.littleEndian) { String(decoding: $0, as: UTF8.self).uppercased() }
        guard let codec = codec([bitmap.fourCC(16), handler]) else { return nil }
        let width = Int32(truncatingIfNeeded: Int(bitmap.u32(4))), height = abs(Int32(truncatingIfNeeded: Int(bitmap.u32(8))))
        let extraStart = min(bitmap.count, max(40, Int(bitmap.u32(0))))
        let extra = bitmap.subdata(in: (bitmap.startIndex + extraStart)..<bitmap.endIndex)
        let frames = file.chunks[stream]
        let duration = Int64(header.rate) <= Int64(Int32.max)
            ? CMTime(value: CMTimeValue(header.scale), timescale: CMTimeScale(header.rate))
            : CMTime(seconds: Double(header.scale) / Double(header.rate), preferredTimescale: 90_000)
        var format: CMVideoFormatDescription?
        switch codec {
        case .jpeg:
            guard CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_JPEG,
                                                 width: width, height: height, extensions: nil, formatDescriptionOut: &format) == noErr else { return nil }
        case .h264, .hevc:
            // The parameter sets come in the format's extra bytes or, as with most cameras, in the first key frames.
            var sets: [UInt8: Data] = [:]
            let wanted: [UInt8] = codec == .h264 ? [7, 8] : [32, 33, 34]
            for unit in NAL.units(extra) + frames.prefix(300).flatMap({ NAL.units(data.subdata(in: $0)) }) {
                let type = NAL.type(unit, codec: codec)
                if wanted.contains(type), sets[type] == nil { sets[type] = unit }
                if wanted.allSatisfy({ sets[$0] != nil }) { break }
            }
            guard wanted.allSatisfy({ sets[$0] != nil }) else { return nil }
            let units = wanted.map { sets[$0]! }
            let status = withPointers(units) { pointers, sizes in
                codec == .h264
                    ? CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: units.count,
                        parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
                    : CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: units.count,
                        parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
            }
            guard status == noErr else { return nil }
        }
        guard let format else { return nil }
        return VideoTrack(format: format, codec: codec, frames: frames, data: data, frameDuration: duration)
    }

    private static func withPointers<T>(_ units: [Data], _ body: ([UnsafePointer<UInt8>], [Int]) -> T) -> T {
        let copies = units.map { unit -> UnsafeMutablePointer<UInt8> in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: unit.count)
            unit.copyBytes(to: pointer, count: unit.count)
            return pointer
        }
        defer { copies.forEach { $0.deallocate() } }
        return body(copies.map { UnsafePointer($0) }, units.map(\.count))
    }

    func samples() -> SampleSequence {
        var index = 0
        return SampleSequence {
            while index < frames.count {
                let position = index
                index += 1
                // An empty chunk is a dropped frame: the previous one stays on screen.
                let raw = data.subdata(in: frames[position])
                let payload: Data, sync: Bool
                switch codec {
                case .jpeg: payload = raw; sync = true
                case .h264, .hevc:
                    let units = NAL.units(raw)
                    let types = units.map { NAL.type($0, codec: codec) }
                    // Parameter sets and delimiters stay in the format description.
                    let skipped: Set<UInt8> = codec == .h264 ? [7, 8, 9] : [32, 33, 34, 35]
                    var body = Data()
                    for (unit, type) in zip(units, types) where !skipped.contains(type) {
                        var length = UInt32(unit.count).bigEndian
                        body.append(Data(bytes: &length, count: 4)); body.append(unit)
                    }
                    payload = body
                    sync = codec == .h264 ? types.contains(5) : types.contains { (16...21).contains($0) }
                }
                guard let block = blockBuffer(payload) else { continue }
                var timing = CMSampleTimingInfo(duration: frameDuration,
                    presentationTimeStamp: CMTimeMultiply(frameDuration, multiplier: Int32(clamping: position)), decodeTimeStamp: .invalid)
                var size = payload.count
                var buffer: CMSampleBuffer?
                guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &buffer) == noErr, let buffer else { continue }
                if !sync, let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true),
                   CFArrayGetCount(attachments) > 0 {
                    let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                    CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                         Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
                }
                return buffer
            }
            return nil
        }
    }
}

/// Annex B: NAL units after 00 00 01 or 00 00 00 01; a frame without start codes is taken as
/// already length-prefixed (four bytes each), as some recorders write it.
enum NAL {
    static func type(_ unit: Data, codec: VideoTrack.Codec) -> UInt8 {
        guard let first = unit.first else { return 0 }
        return codec == .h264 ? first & 0x1F : (first >> 1) & 0x3F
    }

    static func units(_ data: Data) -> [Data] {
        guard data.count >= 4 else { return [] }
        return data.withUnsafeBytes { raw -> [Data] in
            let bytes = raw.bindMemory(to: UInt8.self)
            var starts: [(code: Int, payload: Int)] = []
            var index = 0
            while index + 2 < bytes.count {
                if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                    starts.append((index > 0 && bytes[index - 1] == 0 ? index - 1 : index, index + 3))
                    index += 3
                } else { index += 1 }
            }
            guard !starts.isEmpty else { return lengthPrefixed(bytes) }
            return starts.indices.compactMap { position in
                let end = position + 1 < starts.count ? starts[position + 1].code : bytes.count
                let start = starts[position].payload
                return end > start ? Data(bytes[start..<end]) : nil
            }
        }
    }

    private static func lengthPrefixed(_ bytes: UnsafeBufferPointer<UInt8>) -> [Data] {
        var units: [Data] = [], offset = 0
        while offset + 4 <= bytes.count {
            let length = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            guard length > 0, offset + 4 + length <= bytes.count else { return [] }
            units.append(Data(bytes[(offset + 4)..<(offset + 4 + length)]))
            offset += 4 + length
        }
        return units
    }
}

// MARK: - Sound

struct AudioTrack {
    enum Kind { case pcm(frameBytes: Int), packets([Range<Int>], framesPerPacket: Int) }
    let format: CMAudioFormatDescription
    let kind: Kind
    let chunks: [Range<Int>]
    let data: Data
    let sampleRate: Int

    static func make(_ file: AVIFile, stream: Int, data: Data) -> AudioTrack? {
        let header = file.streams[stream], wave = header.format
        guard header.type == "auds", wave.count >= 16, !file.chunks[stream].isEmpty else { return nil }
        var tag = wave.u16(0)
        let channels = wave.u16(2), rate = Int(wave.u32(4)), align = wave.u16(12), bits = wave.u16(14)
        let extraSize = wave.count >= 18 ? min(wave.u16(16), wave.count - 18) : 0
        let extra = extraSize > 0 ? wave.subdata(in: (wave.startIndex + 18)..<(wave.startIndex + 18 + extraSize)) : Data()
        // WAVE_FORMAT_EXTENSIBLE names the real format in the first two bytes of its sub-format.
        if tag == 0xFFFE, extra.count >= 22 { tag = extra.u16(6) }
        guard channels > 0, channels <= 8, rate > 0 else { return nil }
        let chunks = file.chunks[stream]
        var description = AudioStreamBasicDescription()
        description.mSampleRate = Float64(rate)
        description.mChannelsPerFrame = UInt32(channels)
        var cookie = Data()
        let kind: Kind
        switch tag {
        case 1, 3: // PCM, float PCM
            guard bits > 0, bits % 8 == 0, align == channels * bits / 8 else { return nil }
            description.mFormatID = kAudioFormatLinearPCM
            description.mFormatFlags = (tag == 3 ? kLinearPCMFormatFlagIsFloat : (bits > 8 ? kLinearPCMFormatFlagIsSignedInteger : 0)) | kLinearPCMFormatFlagIsPacked
            description.mBytesPerPacket = UInt32(align); description.mFramesPerPacket = 1
            description.mBytesPerFrame = UInt32(align); description.mBitsPerChannel = UInt32(bits)
            kind = .pcm(frameBytes: align)
        case 0x55, 0x50: // MP3, MPEG layer 1/2
            let stream = chunks.lazy.map { data.subdata(in: $0) }.reduce(into: Data()) { $0.append($1) }
            guard let found = MPEGAudio.packets(stream, base: 0), !found.0.isEmpty else { return nil }
            description.mFormatID = found.layer == 3 ? kAudioFormatMPEGLayer3 : found.layer == 2 ? kAudioFormatMPEGLayer2 : kAudioFormatMPEGLayer1
            description.mFramesPerPacket = UInt32(found.samples)
            return AudioTrack.packets(description, cookie: nil, packets: found.0, framesPerPacket: found.samples, data: stream, rate: rate)
        case 0xFF, 0x1600, 0x1610, 0x706D: // AAC: raw (one frame per chunk) or ADTS
            description.mFormatID = kAudioFormatMPEG4AAC
            description.mFramesPerPacket = 1024
            let first = chunks.first.map { data.subdata(in: $0) } ?? Data()
            if first.count >= 7, first[first.startIndex] == 0xFF, first[first.startIndex + 1] & 0xF6 == 0xF0 {
                let stream = chunks.lazy.map { data.subdata(in: $0) }.reduce(into: Data()) { $0.append($1) }
                guard let found = ADTS.packets(stream), !found.0.isEmpty else { return nil }
                return AudioTrack.packets(description, cookie: ESDescriptor.aac(found.config), packets: found.0,
                                          framesPerPacket: 1024, data: stream, rate: rate)
            }
            guard !extra.isEmpty else { return nil }
            cookie = ESDescriptor.aac(extra)
            kind = .packets(chunks.filter { !$0.isEmpty }, framesPerPacket: 1024)
        default:
            return nil
        }
        guard let format = formatDescription(description, cookie: cookie) else { return nil }
        return AudioTrack(format: format, kind: kind, chunks: chunks, data: data, sampleRate: rate)
    }

    private static func packets(_ description: AudioStreamBasicDescription, cookie: Data?, packets: [Range<Int>],
                                framesPerPacket: Int, data: Data, rate: Int) -> AudioTrack? {
        guard let format = formatDescription(description, cookie: cookie ?? Data()) else { return nil }
        return AudioTrack(format: format, kind: .packets(packets, framesPerPacket: framesPerPacket), chunks: [], data: data, sampleRate: rate)
    }

    private static func formatDescription(_ description: AudioStreamBasicDescription, cookie: Data) -> CMAudioFormatDescription? {
        var description = description
        var layout = AudioChannelLayout()
        let channels = description.mChannelsPerFrame
        layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono
            : channels == 2 ? kAudioChannelLayoutTag_Stereo : kAudioChannelLayoutTag_DiscreteInOrder | channels
        var format: CMAudioFormatDescription?
        let status = cookie.withUnsafeBytes { bytes in
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &description,
                layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
                magicCookieSize: cookie.count, magicCookie: cookie.isEmpty ? nil : bytes.baseAddress,
                extensions: nil, formatDescriptionOut: &format)
        }
        return status == noErr ? format : nil
    }

    func samples() -> SampleSequence {
        var index = 0, frames: Int64 = 0
        let rate = CMTimeScale(clamping: sampleRate)
        return SampleSequence {
            switch kind {
            case .pcm(let frameBytes):
                while index < chunks.count {
                    let range = chunks[index]; index += 1
                    let count = range.count / frameBytes
                    guard count > 0, let block = blockBuffer(data.subdata(in: range.lowerBound..<(range.lowerBound + count * frameBytes))) else { continue }
                    var buffer: CMSampleBuffer?
                    let pts = CMTime(value: frames, timescale: rate)
                    frames += Int64(count)
                    guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block,
                            formatDescription: format, sampleCount: count, presentationTimeStamp: pts,
                            packetDescriptions: nil, sampleBufferOut: &buffer) == noErr else { continue }
                    return buffer
                }
                return nil
            case .packets(let packets, let framesPerPacket):
                // A few dozen packets per buffer: enough to keep the writer busy, small enough to interleave.
                while index < packets.count {
                    let group = packets[index..<min(packets.count, index + 32)]
                    index += group.count
                    var payload = Data(), descriptions: [AudioStreamPacketDescription] = []
                    for range in group {
                        descriptions.append(AudioStreamPacketDescription(mStartOffset: Int64(payload.count), mVariableFramesInPacket: 0,
                                                                          mDataByteSize: UInt32(range.count)))
                        payload.append(data.subdata(in: range))
                    }
                    guard let block = blockBuffer(payload) else { continue }
                    var buffer: CMSampleBuffer?
                    let pts = CMTime(value: frames, timescale: rate)
                    frames += Int64(group.count * framesPerPacket)
                    guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block,
                            formatDescription: format, sampleCount: group.count, presentationTimeStamp: pts,
                            packetDescriptions: descriptions, sampleBufferOut: &buffer) == noErr else { continue }
                    return buffer
                }
                return nil
            }
        }
    }
}

/// MPEG audio frames found by their headers in the joined sound chunks.
enum MPEGAudio {
    static func packets(_ data: Data, base: Int) -> ([Range<Int>], layer: Int, samples: Int)? {
        var packets: [Range<Int>] = [], layer = 0, samples = 0
        let bitrates: [[Int]] = [
            [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448], // V1 L1
            [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],    // V1 L2
            [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],     // V1 L3
            [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],    // V2 L1
            [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]          // V2 L2/L3
        ]
        let rates = [[44100, 48000, 32000], [22050, 24000, 16000], [11025, 12000, 8000]]
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var offset = 0
            while offset + 4 <= bytes.count {
                let b1 = bytes[offset + 1], b2 = bytes[offset + 2]
                guard bytes[offset] == 0xFF, b1 & 0xE0 == 0xE0 else { offset += 1; continue }
                let version = (b1 >> 3) & 3, layerBits = (b1 >> 1) & 3
                let bitrateIndex = Int(b2 >> 4), rateIndex = Int((b2 >> 2) & 3), padding = Int((b2 >> 1) & 1)
                guard version != 1, layerBits != 0, bitrateIndex != 0, bitrateIndex != 15, rateIndex != 3 else { offset += 1; continue }
                let frameLayer = 4 - Int(layerBits), v1 = version == 3
                let table = v1 ? frameLayer - 1 : (frameLayer == 1 ? 3 : 4)
                let bitrate = bitrates[table][bitrateIndex] * 1000
                let sampleRate = rates[version == 3 ? 0 : version == 2 ? 1 : 2][rateIndex]
                let frameSamples = frameLayer == 1 ? 384 : (frameLayer == 3 && !v1 ? 576 : 1152)
                let length = frameLayer == 1 ? (12 * bitrate / sampleRate + padding) * 4 : frameSamples / 8 * bitrate / sampleRate + padding
                guard length > 4, offset + length <= bytes.count else { break }
                if layer == 0 { layer = frameLayer; samples = frameSamples }
                if frameLayer == layer { packets.append((base + offset)..<(base + offset + length)) }
                offset += length
            }
        }
        return layer == 0 ? nil : (packets, layer, samples)
    }
}

/// AAC in ADTS frames: the packets without their headers, and the configuration they describe.
enum ADTS {
    static func packets(_ data: Data) -> ([Range<Int>], config: Data)? {
        var packets: [Range<Int>] = [], config: Data?
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var offset = 0
            while offset + 7 <= bytes.count {
                guard bytes[offset] == 0xFF, bytes[offset + 1] & 0xF6 == 0xF0 else { offset += 1; continue }
                let headerLength = bytes[offset + 1] & 1 == 1 ? 7 : 9
                let length = (Int(bytes[offset + 3]) & 3) << 11 | Int(bytes[offset + 4]) << 3 | Int(bytes[offset + 5]) >> 5
                guard length > headerLength, offset + length <= bytes.count else { break }
                if config == nil {
                    let profile = Int(bytes[offset + 2] >> 6) + 1, rateIndex = Int((bytes[offset + 2] >> 2) & 0xF)
                    let channels = Int(bytes[offset + 2] & 1) << 2 | Int(bytes[offset + 3] >> 6)
                    config = Data([UInt8(profile << 3 | rateIndex >> 1), UInt8((rateIndex & 1) << 7 | channels << 3)])
                }
                packets.append((offset + headerLength)..<(offset + length))
                offset += length
            }
        }
        return config.map { (packets, $0) }
    }
}

/// The MPEG-4 elementary stream descriptor Core Audio takes as the AAC magic cookie.
enum ESDescriptor {
    static func aac(_ config: Data) -> Data {
        func descriptor(_ tag: UInt8, _ body: Data) -> Data {
            var result = Data([tag])
            var length = body.count
            var encoded: [UInt8] = [UInt8(length & 0x7F)]
            length >>= 7
            while length > 0 { encoded.insert(UInt8(length & 0x7F) | 0x80, at: 0); length >>= 7 }
            result.append(contentsOf: encoded); result.append(body)
            return result
        }
        let specific = descriptor(0x05, config)
        let decoderConfig = descriptor(0x04, Data([0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]) + specific)
        let sync = descriptor(0x06, Data([0x02]))
        return descriptor(0x03, Data([0, 0, 0]) + decoderConfig + sync)
    }
}
