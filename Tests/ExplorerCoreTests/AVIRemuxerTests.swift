// SPDX-License-Identifier: Apache-2.0
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ExplorerCore

final class AVIRemuxerTests: XCTestCase {
    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("avi-tests-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func jpeg(gray: CGFloat) throws -> Data {
        let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: gray, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func chunk(_ id: String, _ body: Data) -> Data {
        var data = Data(id.utf8)
        withUnsafeBytes(of: UInt32(body.count).littleEndian) { data.append(contentsOf: $0) }
        data.append(body)
        if body.count % 2 == 1 { data.append(0) }
        return data
    }
    private func list(_ kind: String, _ body: Data) -> Data { chunk("LIST", Data(kind.utf8) + body) }
    private func le32(_ values: [UInt32]) -> Data { values.reduce(into: Data()) { data, value in withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } } }
    private func le16(_ values: [UInt16]) -> Data { values.reduce(into: Data()) { data, value in withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } } }

    /// Motion JPEG at 10 frames a second with a second of 8 kHz mono PCM per 10 frames.
    private func avi(frames: Int) throws -> Data {
        func streamHeader(_ type: String, _ handler: String, scale: UInt32, rate: UInt32, sampleSize: UInt32) -> Data {
            Data(type.utf8) + Data(handler.utf8) + le32([0]) + le16([0, 0]) + le32([0, scale, rate, 0, 0, 0, 0, sampleSize]) + le16([0, 0, 0, 0])
        }
        let bitmap = le32([40, 64, 48]) + le16([1, 24]) + Data("MJPG".utf8) + le32([64 * 48 * 3, 0, 0, 0, 0])
        let wave = le16([1, 1]) + le32([8000, 16000]) + le16([2, 16, 0])
        let header = list("hdrl", chunk("avih", Data(count: 56))
            + list("strl", chunk("strh", streamHeader("vids", "MJPG", scale: 1, rate: 10, sampleSize: 0)) + chunk("strf", bitmap))
            + list("strl", chunk("strh", streamHeader("auds", "\0\0\0\0", scale: 1, rate: 8000, sampleSize: 2)) + chunk("strf", wave)))
        var movi = Data()
        for index in 0..<frames {
            movi += chunk("00dc", try jpeg(gray: CGFloat(index % 2)))
            movi += chunk("01wb", Data(count: 1600)) // 800 samples: a tenth of a second
        }
        let body = Data("AVI ".utf8) + header + list("movi", movi)
        return chunk("RIFF", body)
    }

    private func decodedFrames(_ url: URL) async throws -> (duration: Double, video: Int, audio: Int) {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        var counts: [AVMediaType: Int] = [:]
        for track in try await asset.load(.tracks) {
            let reader = try AVAssetReader(asset: asset)
            let settings: [String: Any] = track.mediaType == .video
                ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA] : [AVFormatIDKey: kAudioFormatLinearPCM]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            reader.add(output)
            XCTAssertTrue(reader.startReading())
            var count = 0
            while let buffer = output.copyNextSampleBuffer() {
                count += track.mediaType == .video ? 1 : CMSampleBufferGetNumSamples(buffer)
            }
            XCTAssertEqual(reader.status, .completed)
            counts[track.mediaType] = count
        }
        return (duration, counts[.video] ?? 0, counts[.audio] ?? 0)
    }

    func testMotionJPEGWithPCMBecomesAPlayableMovie() async throws {
        let root = try fixture()
        let source = root.appendingPathComponent("camera.avi"), movie = root.appendingPathComponent("camera.mov")
        try avi(frames: 20).write(to: source)
        XCTAssertTrue(AVIRemuxer.isAVI(source))
        try await AVIRemuxer.remux(source, to: movie)
        let result = try await decodedFrames(movie)
        XCTAssertEqual(result.duration, 2, accuracy: 0.05)
        XCTAssertEqual(result.video, 20)
        XCTAssertEqual(result.audio, 16_000)
    }

    func testRecordingCutShortKeepsWhatWasWritten() async throws {
        let root = try fixture()
        let source = root.appendingPathComponent("cut.avi"), movie = root.appendingPathComponent("cut.mov")
        var data = try avi(frames: 10)
        data.removeLast(500) // inside the last sound chunk
        try data.write(to: source)
        try await AVIRemuxer.remux(source, to: movie)
        let result = try await decodedFrames(movie)
        XCTAssertEqual(result.video, 10)
        XCTAssertEqual(result.audio, 9 * 800)
    }

    func testOtherFilesAreNotTakenForAVI() async throws {
        let root = try fixture()
        let wave = root.appendingPathComponent("sound.avi")
        try chunk("RIFF", Data("WAVE".utf8) + chunk("fmt ", Data(count: 16))).write(to: wave)
        XCTAssertFalse(AVIRemuxer.isAVI(wave))
        do { try await AVIRemuxer.remux(wave, to: root.appendingPathComponent("sound.mov")); XCTFail("Expected notAVI") }
        catch let failure as AVIRemuxer.Failure { XCTAssertEqual(failure.reason, .notAVI) }
    }

    func testSoundFramesAreFoundByTheirHeaders() {
        // ADTS, AAC-LC, 44.1 kHz, stereo: two frames of 20 bytes.
        let header: [UInt8] = [0xFF, 0xF1, 0x50, 0x80, 0x02, 0x9F, 0xFC]
        let frame = Data(header) + Data(count: 13)
        let adts = ADTS.packets(frame + frame)
        XCTAssertEqual(adts?.0, [7..<20, 27..<40])
        XCTAssertEqual(adts?.config, Data([0x12, 0x10]))
        XCTAssertEqual(ESDescriptor.aac(Data([0x12, 0x10])).first, 0x03)
        // MPEG-1 layer 3, 128 kbit/s, 44.1 kHz, no padding: 417 bytes a frame.
        let mp3 = (Data([0xFF, 0xFB, 0x90, 0x00]) + Data(count: 413))
        let found = MPEGAudio.packets(Data([0x00, 0x11]) + mp3 + mp3, base: 0)
        XCTAssertEqual(found?.layer, 3); XCTAssertEqual(found?.samples, 1152)
        XCTAssertEqual(found?.0, [2..<419, 419..<836])
    }
}
