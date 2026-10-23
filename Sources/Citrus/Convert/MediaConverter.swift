import AVFoundation
import ImageIO
import UniformTypeIdentifiers

struct MediaConverter: Converter {
    var kinds: Set<FileKind> { [.audio, .video] }

    enum Engine { case native, ffmpeg }

    static let audioFormats: [(Format, Engine)] = [
        (Format(id: "mp3", title: "MP3", ext: "mp3", symbol: "music.note"), .ffmpeg),
        (Format(id: "m4a", title: "M4A", ext: "m4a", symbol: "music.note.list"), .native),
        (Format(id: "wav", title: "WAV", ext: "wav", symbol: "waveform"), .native),
        (Format(id: "flac", title: "FLAC", ext: "flac", symbol: "waveform.badge.plus"), .ffmpeg),
        (Format(id: "ogg", title: "OGG", ext: "ogg", symbol: "circle.grid.cross"), .ffmpeg),
        (Format(id: "opus", title: "Opus", ext: "opus", symbol: "o.circle"), .ffmpeg),
        (Format(id: "aiff", title: "AIFF", ext: "aiff", symbol: "waveform.path"), .native),
        (Format(id: "wma", title: "WMA", ext: "wma", symbol: "w.circle"), .ffmpeg),
    ]
    static let videoFormats: [(Format, Engine)] = [
        (Format(id: "mp4", title: "MP4", ext: "mp4", symbol: "film"), .native),
        (Format(id: "mov", title: "MOV", ext: "mov", symbol: "video"), .native),
        (Format(id: "mkv", title: "MKV", ext: "mkv", symbol: "m.square"), .ffmpeg),
        (Format(id: "webm", title: "WebM", ext: "webm", symbol: "globe"), .ffmpeg),
        (Format(id: "avi", title: "AVI", ext: "avi", symbol: "a.square"), .ffmpeg),
        (Format(id: "wmv", title: "WMV", ext: "wmv", symbol: "w.square"), .ffmpeg),
        (Format(id: "gif", title: "GIF", ext: "gif", symbol: "photo.stack"), .native),
        (Format(id: "mp3", title: "MP3", ext: "mp3", symbol: "music.note"), .ffmpeg),
        (Format(id: "m4a", title: "M4A", ext: "m4a", symbol: "music.note.list"), .native),
    ]

    func targets(for url: URL) -> [Format] {
        let list = url.fileKind == .video ? Self.videoFormats : Self.audioFormats
        let ext = url.pathExtension.lowercased()
        return list.compactMap { f, engine in
            if f.ext == ext { return nil }
            var f = f
            if engine == .ffmpeg && ExternalTools.shared.ffmpeg == nil {
                f.disabledReason = "Needs ffmpeg. Install it with Homebrew (brew install ffmpeg) or set a path in Settings."
                f.subtitle = "ffmpeg"
            }
            return f
        }
    }

    func convert(_ url: URL, to format: Format, progress: @escaping Progress) async throws -> [URL] {
        let out = OutputLocation.url(for: url, ext: format.ext)
        let list = url.fileKind == .video ? Self.videoFormats : Self.audioFormats
        let engine = list.first { $0.0.id == format.id }?.1 ?? .ffmpeg
        switch (engine, format.id) {
        case (.native, "gif"):
            try await Media.videoToGIF(url, out: out, progress: progress)
        case (.native, "wav"):
            try await Media.transcodeAudio(url, out: out, fileType: .wav, settings: Media.pcmSettings(bigEndian: false), progress: progress)
        case (.native, "aiff"):
            try await Media.transcodeAudio(url, out: out, fileType: .aiff, settings: Media.pcmSettings(bigEndian: true), progress: progress)
        case (.native, "m4a"):
            try await Media.export(url, out: out, preset: AVAssetExportPresetAppleM4A, fileType: .m4a, progress: progress)
        case (.native, "mp4"):
            try await Media.export(url, out: out, preset: AVAssetExportPresetHighestQuality, fileType: .mp4, progress: progress)
        case (.native, "mov"):
            try await Media.export(url, out: out, preset: AVAssetExportPresetHighestQuality, fileType: .mov, progress: progress)
        default:
            try await Media.ffmpeg(url, out: out, extraArgs: [], progress: progress)
        }
        return [out]
    }
}

enum Media {
    static func pcmSettings(bigEndian: Bool) -> [String: Any] {
        [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2,
         AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: bigEndian, AVLinearPCMIsNonInterleaved: false]
    }

    static func duration(_ url: URL) async -> Double {
        let asset = AVURLAsset(url: url)
        return (try? await asset.load(.duration).seconds) ?? 0
    }

    static func export(_ url: URL, out: URL, preset: String, fileType: AVFileType, timeRange: CMTimeRange? = nil, audioOnly: Bool = false, progress: @escaping Progress) async throws {
        let asset = AVURLAsset(url: url)
        let presets = AVAssetExportSession.exportPresets(compatibleWith: asset)
        let chosen = presets.contains(preset) ? preset : (presets.contains(AVAssetExportPresetPassthrough) ? AVAssetExportPresetPassthrough : preset)
        guard let session = AVAssetExportSession(asset: asset, presetName: chosen) else { throw ConvertError("Cannot export \(url.lastPathComponent)") }
        session.outputURL = out
        session.outputFileType = fileType
        if let timeRange { session.timeRange = timeRange }
        session.shouldOptimizeForNetworkUse = true
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in progress(Double(session.progress)) }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        await session.export()
        if let e = session.error { throw e }
        if session.status != .completed { throw ConvertError("Export did not complete") }
        progress(1)
    }

    static func transcodeAudio(_ url: URL, out: URL, fileType: AVFileType, settings: [String: Any], progress: @escaping Progress) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw ConvertError("No audio track") }
        let total = try await asset.load(.duration).seconds
        let reader = try AVAssetReader(asset: asset)
        let readerOut = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: false, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
        reader.add(readerOut)
        let writer = try AVAssetWriter(outputURL: out, fileType: fileType)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        writer.add(input)
        guard reader.startReading(), writer.startWriting() else { throw writer.error ?? reader.error ?? ConvertError("Cannot start transcoding") }
        writer.startSession(atSourceTime: .zero)
        let q = DispatchQueue(label: "citrus.audio")
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            input.requestMediaDataWhenReady(on: q) {
                while input.isReadyForMoreMediaData {
                    if let buf = readerOut.copyNextSampleBuffer() {
                        input.append(buf)
                        if total > 0 { progress(CMSampleBufferGetPresentationTimeStamp(buf).seconds / total) }
                    } else {
                        input.markAsFinished()
                        writer.finishWriting {
                            if let e = writer.error { c.resume(throwing: e) } else { c.resume() }
                        }
                        return
                    }
                }
            }
        }
        progress(1)
    }

    /// Rotates a video 90° clockwise by adjusting the track transform, so no re-encoding is needed.
    static func rotate(_ url: URL, out: URL, progress: @escaping Progress) async throws {
        let asset = AVURLAsset(url: url)
        let comp = AVMutableComposition()
        guard let vt = try await asset.loadTracks(withMediaType: .video).first,
              let ct = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw ConvertError("No video track") }
        let dur = try await asset.load(.duration)
        try ct.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: vt, at: .zero)
        let (natural, existing) = try await vt.load(.naturalSize, .preferredTransform)
        let shown = natural.applying(existing)
        let quarterTurn = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: abs(shown.height), ty: 0)
        ct.preferredTransform = existing.concatenating(quarterTurn)
        if let at = try await asset.loadTracks(withMediaType: .audio).first,
           let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try ca.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: at, at: .zero)
        }
        guard let session = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else { throw ConvertError("Export failed") }
        session.outputURL = out; session.outputFileType = .mp4
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in progress(Double(session.progress)) }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        await session.export()
        if let e = session.error { throw e }
        progress(1)
    }

    /// Drops every metadata tag (title, artist, GPS, creation date…). ffmpeg keeps the container
    /// and codecs; without it the file is remuxed to MP4 / M4A through AVFoundation.
    static func stripMetadata(_ url: URL, out: URL, ffmpeg tool: URL? = ExternalTools.shared.ffmpeg, progress: @escaping Progress) async throws {
        if tool != nil {
            // Global tags, per-stream tags and chapters go; -fflags +bitexact keeps ffmpeg from adding its own encoder tag.
            try await ffmpeg(url, out: out, extraArgs: ["-map_metadata", "-1", "-map_metadata:s", "-1", "-map_chapters", "-1", "-fflags", "+bitexact", "-c", "copy"], progress: progress)
            return
        }
        let asset = AVURLAsset(url: url)
        let isVideo = url.fileKind == .video
        guard let session = AVAssetExportSession(asset: asset, presetName: isVideo ? AVAssetExportPresetPassthrough : AVAssetExportPresetAppleM4A) else { throw ConvertError("Export failed") }
        session.outputURL = out
        session.outputFileType = isVideo ? .mp4 : .m4a
        session.metadata = []
        session.metadataItemFilter = AVMetadataItemFilter.forSharing()
        await session.export()
        if let e = session.error { throw e }
        progress(1)
    }

    static func videoToGIF(_ url: URL, out: URL, progress: @escaping Progress) async throws {
        let asset = AVURLAsset(url: url)
        let dur = min(try await asset.load(.duration).seconds, 30)
        let fps = 10.0
        let count = max(1, Int(dur * fps))
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 480, height: 480)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = CMTime(seconds: 1 / fps, preferredTimescale: 600)
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.gif.identifier as CFString, count, nil) else { throw ConvertError("Cannot create GIF") }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let frameProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1 / fps]] as CFDictionary
        for i in 0..<count {
            let t = CMTime(seconds: Double(i) / fps, preferredTimescale: 600)
            let (img, _) = try await gen.image(at: t)
            CGImageDestinationAddImage(dest, img, frameProps)
            progress(Double(i) / Double(count))
        }
        guard CGImageDestinationFinalize(dest) else { throw ConvertError("GIF encoding failed") }
        progress(1)
    }

    static func ffmpeg(_ url: URL, out: URL, extraArgs: [String], progress: @escaping Progress) async throws {
        guard let ff = ExternalTools.shared.ffmpeg else {
            throw ConvertError("This format needs ffmpeg. Install it with: brew install ffmpeg")
        }
        let total = await duration(url)
        var args = ["-y", "-hide_banner", "-loglevel", "error", "-i", url.path, "-progress", "pipe:1", "-nostats"]
        args += extraArgs
        args.append(out.path)
        try await Shell.run(ff.path, args) { line in
            if line.hasPrefix("out_time_us="), let us = Double(line.dropFirst(12)), total > 0 {
                progress(min(1, us / 1_000_000 / total))
            }
        }
        progress(1)
    }
}
