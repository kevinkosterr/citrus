import AVFoundation
import ImageIO
import Testing
@testable import Citrus

extension Serial {
    final class MediaConverterTests: CitrusTestCase {
        let conv = MediaConverter()

        @Test func targetsSkipTheSourceAndGateFFmpegFormats() {
            let has = ExternalTools.shared.ffmpeg != nil
            let audio = conv.targets(for: URL(fileURLWithPath: "/a.wav"))
            #expect(!audio.map(\.id).contains("wav"))
            #expect(Set(audio.map(\.id)) == ["mp3", "m4a", "flac", "ogg", "opus", "aiff", "wma"])
            for f in audio {
                let native = ["m4a", "wav", "aiff"].contains(f.id)
                #expect((f.disabledReason == nil) == (native || has), Comment(rawValue: f.id))
                if !native { #expect((f.subtitle == "ffmpeg") == !has, Comment(rawValue: f.id)) }
            }
            let video = conv.targets(for: URL(fileURLWithPath: "/a.mp4"))
            #expect(!video.map(\.id).contains("mp4"))
            #expect(video.map(\.id).contains("gif"))
            #expect(video.map(\.id).contains("m4a"), "audio can be pulled out of a video")
            #expect(video.first { $0.id == "mov" }!.disabledReason == nil)
        }

        @Test func wavToM4AAndAIFF() async throws {
            let wav = writeWAV("tone.wav")
            let m4a = try await convert(wav, to: "m4a")
            #expect(m4a[0].lastPathComponent == "tone.m4a")
            #expect(abs(await Media.duration(m4a[0]) - 1) <= 0.1)
            #expect(try await trackCount(m4a[0], .audio) == 1)
            let aiff = try await convert(wav, to: "aiff")
            #expect(aiff[0].lastPathComponent == "tone.aiff")
            #expect(abs(await Media.duration(aiff[0]) - 1) <= 0.05)
            #expect(try await channelCount(aiff[0]) == 2)
        }

        @Test func m4aToWAVIsPCM() async throws {
            let wav = writeWAV("src.wav", seconds: 0.5)
            let m4a = try await convert(wav, to: "m4a")[0]
            let back = try await convert(m4a, to: "wav")
            #expect(back[0].lastPathComponent == "src 2.wav", "the original src.wav is not overwritten")
            let track = try await AVURLAsset(url: back[0]).loadTracks(withMediaType: .audio)[0]
            let desc = try await track.load(.formatDescriptions)[0]
            #expect(desc.audioStreamBasicDescription?.mFormatID == kAudioFormatLinearPCM)
            #expect(desc.audioStreamBasicDescription?.mBitsPerChannel == 16)
        }

        @Test func videoToMOVAndBackToMP4() async throws {
            let mp4 = try await writeVideo("clip.mp4", withAudio: true)
            let mov = try await convert(mp4, to: "mov")
            #expect(mov[0].lastPathComponent == "clip.mov")
            #expect(try await trackCount(mov[0], .video) == 1)
            #expect(try await trackCount(mov[0], .audio) == 1)
            let back = try await convert(mov[0], to: "mp4")
            #expect(back[0].lastPathComponent == "clip 2.mp4")
            #expect(abs(await Media.duration(back[0]) - 1) <= 0.15)
        }

        @Test func videoToGIFHasTenFramesPerSecondAndLoops() async throws {
            let mp4 = try await writeVideo("anim.mp4", seconds: 1)
            let gif = try await convert(mp4, to: "gif")
            #expect(gif[0].lastPathComponent == "anim.gif")
            let src = try #require(CGImageSourceCreateWithURL(gif[0] as CFURL, nil))
            #expect(CGImageSourceGetCount(src) == 10)
            let props = CGImageSourceCopyProperties(src, nil) as? [CFString: Any]
            let gifProps = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            #expect(gifProps?[kCGImagePropertyGIFLoopCount] as? Int == 0, "loops forever")
            let first = CGImageSourceCreateImageAtIndex(src, 0, nil)!
            #expect(max(first.width, first.height) <= 480)
            #expect(Self.isRed(Self.pixel(first, x: 5, y: 5)))
        }

        @Test func videoToM4AKeepsOnlyAudio() async throws {
            let mp4 = try await writeVideo("talk.mp4", withAudio: true)
            let m4a = try await convert(mp4, to: "m4a")
            #expect(try await trackCount(m4a[0], .audio) == 1)
            #expect(try await trackCount(m4a[0], .video) == 0)
        }

        @Test(.enabled("ffmpeg not installed") { ExternalTools.shared.scan(); return ExternalTools.shared.ffmpeg != nil })
        func ffmpegFormatsWhenAvailable() async throws {
            let wav = writeWAV("ff.wav", seconds: 0.5)
            var progress: [Double] = []
            let f = conv.targets(for: wav).first { $0.id == "mp3" }!
            let mp3 = try await conv.convert(wav, to: f) { progress.append($0) }
            #expect(mp3[0].lastPathComponent == "ff.mp3")
            #expect(abs(await Media.duration(mp3[0]) - 0.5) <= 0.1)
            #expect(progress.last == 1)
            let mp4 = try await writeVideo("ff.mp4")
            let webm = try await convert(mp4, to: "webm")
            #expect(try Data(contentsOf: webm[0]).count > 100)
        }

        @Test(.disabled(if: ExternalTools.shared.find("ffmpeg") != nil, "ffmpeg is on the search path; the missing-tool message cannot be exercised here"))
        func ffmpegPathFailsClearlyWhenMissing() async throws {
            do { try await Media.ffmpeg(file("a.wav"), out: file("a.mp3"), extraArgs: []) { _ in }; Issue.record() }
            catch { #expect(error.localizedDescription.contains("brew install ffmpeg")) }
        }

        @Test func durationOfMissingFileIsZero() async {
            #expect(await Media.duration(file("nothing.mp4")) == 0)
        }

        @Test func pcmSettings() {
            #expect(Media.pcmSettings(bigEndian: true)[AVLinearPCMIsBigEndianKey] as? Bool == true)
            #expect(Media.pcmSettings(bigEndian: false)[AVLinearPCMBitDepthKey] as? Int == 16)
        }
    }

    final class MediaToolsTests: CitrusTestCase {
        @Test func videoAndAudioToolLists() {
            #expect(ToolRegistry.wheelItems(for: [URL(fileURLWithPath: "/a.mp4")]).map(\.id) == ["trim", "compress", "audio", "mute", "frame", "rotate", "strip"])
            let audio = ToolRegistry.wheelItems(for: [URL(fileURLWithPath: "/a.mp3")])
            #expect(audio.map(\.id) == ["trim", "compress", "mono", "normalize", "strip"])
            #expect((audio.first { $0.id == "normalize" }!.disabledReason == nil) == (ExternalTools.shared.ffmpeg != nil))
        }

        @Test func muteRemovesTheAudioTrack() async throws {
            let mp4 = try await writeVideo("loud.mp4", withAudio: true)
            try await runTool("mute", [mp4])
            let out = file("loud muted.mp4")
            #expect(try await trackCount(out, .audio) == 0)
            #expect(try await trackCount(out, .video) == 1)
            #expect(abs(await Media.duration(out) - 1) <= 0.15)
        }

        @Test func thumbnailGrabsAFrame() async throws {
            let mp4 = try await writeVideo("thumb.mp4", width: 160, height: 120, seconds: 2)
            try await runTool("frame", [mp4])
            let img = try ImageIO.load(file("thumb frame.jpg"))
            #expect(img.width == 160); #expect(img.height == 120)
        }

        @Test func rotateSwapsTheDisplayedDimensions() async throws {
            let mp4 = try await writeVideo("rot.mp4", width: 320, height: 240, withAudio: true)
            try await runTool("rotate", [mp4])
            let track = try await AVURLAsset(url: file("rot rotated.mp4")).loadTracks(withMediaType: .video)[0]
            let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
            let shown = natural.applying(transform)
            #expect(abs(abs(shown.width) - 240) <= 1)
            #expect(abs(abs(shown.height) - 320) <= 1)
            #expect(try await trackCount(file("rot rotated.mp4"), .audio) == 1, "audio survives the rotation")
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: file("rot rotated.mp4")))
            gen.appliesPreferredTrackTransform = true
            let (img, _) = try await gen.image(at: .zero)
            #expect(img.width == 240); #expect(img.height == 320)
        }

        @Test func compressVideoProducesAnMP4() async throws {
            let mp4 = try await writeVideo("c.mp4", width: 640, height: 480, withAudio: true)
            try await runTool("compress", [mp4])
            let out = file("c compressed.mp4")
            #expect(try await trackCount(out, .video) == 1)
            #expect(abs(await Media.duration(out) - 1) <= 0.15)
        }

        @Test func extractAudioFromVideo() async throws {
            let mp4 = try await writeVideo("x.mp4", withAudio: true)
            try await runTool("audio", [mp4])
            #expect(try await trackCount(file("x.m4a"), .audio) == 1)
            #expect(try await trackCount(file("x.m4a"), .video) == 0)
        }

        @Test func audioCompressAndMono() async throws {
            let wav = writeWAV("stereo.wav", seconds: 0.5)
            try await runTool("mono", [wav])
            #expect(try await channelCount(file("stereo mono.m4a")) == 1)
            try await runTool("compress", [wav])
            #expect(try await channelCount(file("stereo compressed.m4a")) == 2)
            #expect(abs(await Media.duration(file("stereo compressed.m4a")) - 0.5) <= 0.1)
        }

        @Test func stripMetadataRemovesTags() async throws {
            let wav = writeWAV("tagged.wav", seconds: 0.5)
            // Make a tagged M4A first so there is something to strip.
            let asset = AVURLAsset(url: wav)
            let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A)!
            let title = AVMutableMetadataItem(); title.identifier = .commonIdentifierTitle; title.value = "Secret title" as NSString
            session.metadata = [title]
            session.outputURL = file("tagged.m4a"); session.outputFileType = .m4a
            await session.export()
            #expect(session.error == nil)
            let before = try await AVURLAsset(url: file("tagged.m4a")).load(.commonMetadata)
            #expect(before.contains { $0.commonKey == .commonKeyTitle }, "\(before)")
            try await runTool("strip", [file("tagged.m4a")])
            let out = file("tagged clean.m4a")
            #expect(exists(out))
            let after = try await AVURLAsset(url: out).load(.commonMetadata)
            #expect(!(after.contains { $0.commonKey == .commonKeyTitle }), "\(after)")
            // Both engines must give the same result: the AVFoundation fallback is used when ffmpeg is missing.
            try await Media.stripMetadata(file("tagged.m4a"), out: file("fallback.m4a"), ffmpeg: nil) { _ in }
            let fallback = try await AVURLAsset(url: file("fallback.m4a")).load(.commonMetadata)
            #expect(!(fallback.contains { $0.commonKey == .commonKeyTitle }), "\(fallback)")
            if let ff = ExternalTools.shared.ffmpeg {
                try await Media.stripMetadata(file("tagged.m4a"), out: file("ff.m4a"), ffmpeg: ff) { _ in }
                let probe = try await Shell.run("/bin/sh", ["-c", "strings \"$0\" | grep -c 'Secret title' || true", file("ff.m4a").path])
                #expect(probe.trimmingCharacters(in: .whitespacesAndNewlines) == "0", "no trace of the title left in the file")
            }
        }

        @Test func toolsFailClearlyOnNonMedia() async {
            let bad = write("nope", "bad.mp4")
            do { try await runTool("mute", [bad]); Issue.record() } catch { }
            do { try await runTool("frame", [bad]); Issue.record() } catch { }
        }
    }
}
