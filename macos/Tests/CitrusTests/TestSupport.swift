import AppKit
import AVFoundation
import Testing
@testable import Citrus

/// Every suite lives in here. They share `Preferences.shared`, `JobCenter.shared` and the tool scan,
/// so they run one at a time, the way they did under XCTest.
@Suite(.serialized) enum Serial {}

/// Base class: every test gets a private temp folder and output goes beside the originals.
/// Swift Testing makes a fresh instance per test, so `init` and `deinit` are the setup and teardown.
@MainActor
class CitrusTestCase {
    let dir: URL
    private let savedMode: OutputMode
    private let savedFolder: String
    private let savedQuality: Double

    init() {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CitrusTests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        savedMode = Preferences.shared.outputMode
        savedFolder = Preferences.shared.outputFolder
        savedQuality = Preferences.shared.imageQuality
        Preferences.shared.outputMode = .besideOriginal
        Preferences.shared.imageQuality = 0.85
        ExternalTools.shared.scan()   // the app does this at launch; tests see the same machine
    }

    isolated deinit {
        Preferences.shared.outputMode = savedMode
        Preferences.shared.outputFolder = savedFolder
        Preferences.shared.imageQuality = savedQuality
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Files

    @discardableResult
    func write(_ text: String, _ name: String) -> URL {
        let u = dir.appendingPathComponent(name)
        try! text.write(to: u, atomically: true, encoding: .utf8)
        return u
    }

    @discardableResult
    func write(_ data: Data, _ name: String) -> URL {
        let u = dir.appendingPathComponent(name)
        try! data.write(to: u)
        return u
    }

    func file(_ name: String) -> URL { dir.appendingPathComponent(name) }

    func exists(_ u: URL) -> Bool { FileManager.default.fileExists(atPath: u.path) }

    func contents(of folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    /// Runs a converter end to end and returns its products.
    func convert(_ url: URL, to id: String, with conv: Converter? = nil) async throws -> [URL] {
        let c = conv ?? ConverterRegistry.converter(for: url)!
        guard let f = c.targets(for: url).first(where: { $0.id == id }) else {
            throw ConvertError("no target \(id) for \(url.lastPathComponent)")
        }
        return try await c.convert(url, to: f) { _ in }
    }

    /// Runs a Tools wheel slice by id against the given files.
    func runTool(_ id: String, _ urls: [URL]) async throws {
        let items = ToolRegistry.wheelItems(for: urls)
        guard let item = items.first(where: { $0.id == id }) else { throw ConvertError("no tool \(id)") }
        if let r = item.disabledReason { throw ConvertError("tool \(id) disabled: \(r)") }
        try await item.perform(urls)
    }

    // MARK: Images

    /// A solid image; `alpha` < 1 gives it a real alpha channel.
    static func solidImage(_ w: Int, _ h: Int, r: CGFloat, g: CGFloat, b: CGFloat, alpha: CGFloat = 1) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: (alpha < 1 ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)!
        ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: alpha))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()!
    }

    /// Left half red, right half blue: tells orientation changes apart.
    static func redBlueImage(_ w: Int = 8, _ h: Int = 4) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)); ctx.fill(CGRect(x: w / 2, y: 0, width: w / 2, height: h))
        return ctx.makeImage()!
    }

    /// Black text on white, big enough for Vision to read.
    static func textImage(_ text: String, size: CGSize = CGSize(width: 800, height: 200)) -> CGImage {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 64, weight: .bold), .foregroundColor: NSColor.black]
        NSAttributedString(string: text, attributes: attrs).draw(at: NSPoint(x: 40, y: 60))
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage!
    }

    /// RGBA of one pixel, 0…255 each. Row 0 is the top of the image.
    static func pixel(_ img: CGImage, x: Int, y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
        let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: img.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        let p = ctx.data!.assumingMemoryBound(to: UInt8.self)
        let i = (y * img.width + x) * 4   // bitmap memory starts at the top row
        return (Int(p[i]), Int(p[i + 1]), Int(p[i + 2]), Int(p[i + 3]))
    }

    static func isRed(_ p: (r: Int, g: Int, b: Int, a: Int)) -> Bool { p.r > 200 && p.g < 60 && p.b < 60 }
    static func isBlue(_ p: (r: Int, g: Int, b: Int, a: Int)) -> Bool { p.b > 200 && p.r < 60 && p.g < 60 }
    static func isWhite(_ p: (r: Int, g: Int, b: Int, a: Int)) -> Bool { p.r > 240 && p.g > 240 && p.b > 240 }

    func writeImage(_ img: CGImage, _ name: String, type: UTType = .png) -> URL {
        let u = file(name)
        try! ImageIO.write(img, to: u, type: type, quality: 0.9)
        return u
    }

    // MARK: Audio / video fixtures

    /// A 16-bit stereo WAV with a 440 Hz tone, written by hand so nothing in the app is trusted to make it.
    func writeWAV(_ name: String, seconds: Double = 1, channels: Int = 2, rate: Int = 44100) -> URL {
        let frames = Int(Double(rate) * seconds)
        var pcm = Data(capacity: frames * channels * 2)
        for i in 0..<frames {
            let v = Int16(sin(2 * .pi * 440 * Double(i) / Double(rate)) * 12000)
            for _ in 0..<channels { withUnsafeBytes(of: v.littleEndian) { pcm.append(contentsOf: $0) } }
        }
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + pcm.count)); d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(UInt16(channels)); u32(UInt32(rate))
        u32(UInt32(rate * channels * 2)); u16(UInt16(channels * 2)); u16(16)
        d.append("data".data(using: .ascii)!); u32(UInt32(pcm.count)); d.append(pcm)
        return write(d, name)
    }

    /// A short H.264 MP4 (red→blue frames), optionally muxed with a tone, made with AVFoundation.
    func writeVideo(_ name: String, width: Int = 320, height: Int = 240, seconds: Double = 1, fps: Int = 10, withAudio: Bool = false) async throws -> URL {
        let silent = file("silent-\(UUID().uuidString).mp4")
        let writer = try AVAssetWriter(outputURL: silent, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? ConvertError("writer") }
        writer.startSession(atSourceTime: .zero)
        let count = Int(seconds * Double(fps))
        for i in 0..<count {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            let buf = pb!
            CVPixelBufferLockBaseAddress(buf, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buf), width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(buf), space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            let t = CGFloat(i) / CGFloat(max(1, count - 1))
            ctx.setFillColor(CGColor(srgbRed: 1 - t, green: 0, blue: t, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            CVPixelBufferUnlockBaseAddress(buf, [])
            adaptor.append(buf, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(count), timescale: CMTimeScale(fps)))
        await writer.finishWriting()
        if let e = writer.error { throw e }
        guard withAudio else {
            try FileManager.default.moveItem(at: silent, to: file(name))
            return file(name)
        }
        // Mux the tone in through a composition and a passthrough export.
        let wav = writeWAV("tone-\(UUID().uuidString).wav", seconds: seconds)
        let comp = AVMutableComposition()
        let v = AVURLAsset(url: silent), a = AVURLAsset(url: wav)
        let vt = try await v.loadTracks(withMediaType: .video)[0]
        let at = try await a.loadTracks(withMediaType: .audio)[0]
        let dur = try await v.load(.duration)
        try comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: vt, at: .zero)
        try comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: at, at: .zero)
        let session = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality)!
        session.outputURL = file(name); session.outputFileType = .mp4
        await session.export()
        if let e = session.error { throw e }
        try? FileManager.default.removeItem(at: silent); try? FileManager.default.removeItem(at: wav)
        return file(name)
    }

    func trackCount(_ url: URL, _ type: AVMediaType) async throws -> Int {
        try await AVURLAsset(url: url).loadTracks(withMediaType: type).count
    }

    func channelCount(_ url: URL) async throws -> Int {
        let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)[0]
        let desc = try await track.load(.formatDescriptions)[0]
        return Int(desc.audioStreamBasicDescription?.mChannelsPerFrame ?? 0)
    }

    // MARK: Zip helpers

    /// Names inside a zip, in archive order, read straight from the local file headers.
    static func zipEntries(_ url: URL) -> [String] {
        guard let d = try? Data(contentsOf: url) else { return [] }
        var names: [String] = []
        var i = 0
        let bytes = [UInt8](d)
        while i + 30 <= bytes.count, bytes[i] == 0x50, bytes[i + 1] == 0x4b, bytes[i + 2] == 0x03, bytes[i + 3] == 0x04 {
            let method = Int(bytes[i + 8]) | Int(bytes[i + 9]) << 8
            let compressed = Int(bytes[i + 18]) | Int(bytes[i + 19]) << 8 | Int(bytes[i + 20]) << 16 | Int(bytes[i + 21]) << 24
            let nameLen = Int(bytes[i + 26]) | Int(bytes[i + 27]) << 8
            let extraLen = Int(bytes[i + 28]) | Int(bytes[i + 29]) << 8
            let name = String(decoding: bytes[(i + 30)..<(i + 30 + nameLen)], as: UTF8.self)
            names.append(name + (method == 0 ? "" : "*"))
            let flags = Int(bytes[i + 6])
            if flags & 0x8 != 0 { break }   // data descriptor: sizes unknown up front, stop here
            i += 30 + nameLen + extraLen + compressed
        }
        return names
    }

    func unzip(_ url: URL) throws -> URL {
        let out = file("unzipped-\(UUID().uuidString)")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto"); p.arguments = ["-x", "-k", url.path, out.path]
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw ConvertError("unzip failed") }
        return out
    }
}
