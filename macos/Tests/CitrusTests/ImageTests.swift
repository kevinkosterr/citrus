import AppKit
import PDFKit
import UniformTypeIdentifiers
import Testing
@testable import Citrus

extension Serial {
    final class ImageIOTests: CitrusTestCase {
        @Test func writeAndLoadRoundTripsCommonFormats() throws {
            let img = Self.redBlueImage(16, 8)
            for (type, ext) in [(UTType.png, "png"), (.jpeg, "jpg"), (.tiff, "tiff"), (.heic, "heic"), (.bmp, "bmp"), (.gif, "gif")] where ImageConverter.writable.contains(type.identifier) {
                let u = file("rt.\(ext)")
                try ImageIO.write(img, to: u, type: type, quality: 0.9)
                let back = try ImageIO.load(u)
                #expect(back.width == 16, Comment(rawValue: ext)); #expect(back.height == 8, Comment(rawValue: ext))
                #expect(Self.isRed(Self.pixel(back, x: 2, y: 4)), Comment(rawValue: ext))
                #expect(Self.isBlue(Self.pixel(back, x: 13, y: 4)), Comment(rawValue: ext))
            }
        }

        @Test func transparentPixelsAreFlattenedOntoWhiteForJPEG() throws {
            let img = Self.solidImage(4, 4, r: 0, g: 0, b: 0, alpha: 0)
            let u = file("clear.jpg")
            try ImageIO.write(img, to: u, type: .jpeg, quality: 0.9)
            #expect(Self.isWhite(Self.pixel(try ImageIO.load(u), x: 1, y: 1)), "fully transparent must not turn black")
            let p = file("clear.png")
            try ImageIO.write(img, to: p, type: .png, quality: 1)
            #expect(Self.pixel(try ImageIO.load(p), x: 1, y: 1).a == 0, "PNG keeps the alpha")
        }

        @Test func loadHonoursEXIFOrientation() throws {
            let u = file("rotated.jpg")
            try ImageIO.write(Self.redBlueImage(8, 4), to: u, type: .jpeg, quality: 1, metadata: [kCGImagePropertyOrientation: 6])
            let img = try ImageIO.load(u)
            #expect(img.width == 4); #expect(img.height == 8)
            #expect(Self.isRed(Self.pixel(img, x: 2, y: 1)), "orientation 6 turns the left edge into the top")
            #expect(Self.isBlue(Self.pixel(img, x: 2, y: 6)))
        }

        @Test func orientedCoversEveryEXIFCase() {
            let src = Self.redBlueImage(8, 4)
            for o: UInt32 in [1, 2, 3, 4] {
                let r = ImageIO.oriented(src, orientation: o)
                #expect(r.width == 8, "\(o)"); #expect(r.height == 4, "\(o)")
            }
            for o: UInt32 in [5, 6, 7, 8] {
                let r = ImageIO.oriented(src, orientation: o)
                #expect(r.width == 4, "\(o)"); #expect(r.height == 8, "\(o)")
            }
            #expect(Self.isBlue(Self.pixel(ImageIO.oriented(src, orientation: 3), x: 1, y: 1)), "180° puts blue on the left")
            #expect(Self.isBlue(Self.pixel(ImageIO.oriented(src, orientation: 2), x: 1, y: 1)), "mirror puts blue on the left")
            #expect(Self.isRed(Self.pixel(ImageIO.oriented(src, orientation: 8), x: 1, y: 6)), "orientation 8 puts red at the bottom")
        }

        @Test func transformResizesWithGivenSize() throws {
            let out = try ImageIO.transform(Self.redBlueImage(8, 4), size: CGSize(width: 4, height: 2)) { c, r in c.draw(Self.redBlueImage(8, 4), in: r) }
            #expect(out.width == 4); #expect(out.height == 2)
            #expect(Self.isRed(Self.pixel(out, x: 0, y: 0)))
            #expect(Self.isBlue(Self.pixel(out, x: 3, y: 0)))
        }

        @Test func writePDFMakesOnePageSizedToEachImage() throws {
            let u = file("imgs.pdf")
            try ImageIO.writePDF([Self.solidImage(100, 50, r: 1, g: 0, b: 0), Self.solidImage(30, 60, r: 0, g: 1, b: 0)], to: u)
            let doc = try #require(PDFDocument(url: u))
            #expect(doc.pageCount == 2)
            #expect(doc.page(at: 0)!.bounds(for: .mediaBox).size == CGSize(width: 100, height: 50))
            #expect(doc.page(at: 1)!.bounds(for: .mediaBox).size == CGSize(width: 30, height: 60))
        }

        @Test func loadRasterisesSVG() throws {
            let svg = write("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"50\"><rect width=\"100\" height=\"50\" fill=\"#ff0000\"/></svg>", "v.svg")
            let img = try ImageIO.load(svg)
            #expect(abs(Double(img.width) / Double(img.height) - 2) <= 0.01)
            #expect(img.width >= 1024, "small vectors are rasterised large enough to be useful")
            #expect(Self.isRed(Self.pixel(img, x: img.width / 2, y: img.height / 2)))
        }

        @Test func metadataIsReadBack() throws {
            let u = file("m.jpg")
            try ImageIO.write(Self.redBlueImage(), to: u, type: .jpeg, quality: 1, metadata: [kCGImagePropertyOrientation: 3])
            #expect(ImageIO.metadata(u)[kCGImagePropertyOrientation] as? UInt32 == 3)
            #expect(ImageIO.metadata(file("missing.jpg")).isEmpty)
        }

        @Test func loadFailsForMissingOrCorruptFiles() {
            #expect(throws: (any Error).self) { try ImageIO.load(file("none.png")) }
            #expect(throws: (any Error).self) { try ImageIO.load(write("not an image", "bad.png")) }
        }
    }

    final class ImageConverterTests: CitrusTestCase {
        let conv = ImageConverter()

        @Test func targetsSkipTheSourceFormatAndTreatJPEGAliases() {
            #expect(!conv.targets(for: URL(fileURLWithPath: "/a.jpeg")).map(\.id).contains("jpg"))
            #expect(!conv.targets(for: URL(fileURLWithPath: "/a.JPG")).map(\.id).contains("jpg"))
            #expect(!conv.targets(for: URL(fileURLWithPath: "/a.png")).map(\.id).contains("png"))
            let ids = conv.targets(for: URL(fileURLWithPath: "/a.svg")).map(\.id)
            #expect(ids == ["jpg", "png", "webp", "heic", "tiff", "avif", "bmp", "gif", "pdf"])
        }

        @Test func unencodableFormatsAreDisabledOrRoutedThroughAHelper() {
            for f in conv.targets(for: URL(fileURLWithPath: "/a.png")) {
                guard let ut = ImageConverter.catalogue.first(where: { $0.0.id == f.id })?.1 else { continue }
                if ImageConverter.writable.contains(ut.identifier) {
                    #expect(f.disabledReason == nil, Comment(rawValue: f.id))
                } else if f.id == "webp", ExternalTools.shared.cwebp != nil {
                    #expect(f.subtitle == "cwebp", Comment(rawValue: f.id))
                } else if ExternalTools.shared.ffmpeg != nil {
                    #expect(f.subtitle == "ffmpeg", Comment(rawValue: f.id))
                } else {
                    #expect(f.disabledReason != nil, Comment(rawValue: f.id))
                }
            }
        }

        @Test func convertsBetweenRasterFormatsAndToPDF() async throws {
            let src = writeImage(Self.redBlueImage(16, 8), "pic.png")
            for id in ["jpg", "tiff", "heic", "bmp", "gif", "webp"] {
                guard let f = conv.targets(for: src).first(where: { $0.id == id }), f.disabledReason == nil else { continue }
                let out = try await conv.convert(src, to: f) { _ in }
                #expect(out.map(\.lastPathComponent) == ["pic.\(f.ext)"], Comment(rawValue: id))
                let back = try ImageIO.load(out[0])
                #expect(back.width == 16, Comment(rawValue: id))
                #expect(Self.isRed(Self.pixel(back, x: 2, y: 4)), Comment(rawValue: id))
            }
            let pdf = try await convert(src, to: "pdf")
            #expect(PDFDocument(url: pdf[0])?.pageCount == 1)
            #expect(PDFDocument(url: pdf[0])?.page(at: 0)?.bounds(for: .mediaBox).size == CGSize(width: 16, height: 8))
        }

        @Test func outputRespectsQualityPreference() async throws {
            let noisy = try ImageIO.transform(Self.redBlueImage(), size: CGSize(width: 256, height: 256)) { c, r in
                for i in 0..<256 { c.setFillColor(CGColor(srgbRed: CGFloat(i % 7) / 7, green: CGFloat(i % 13) / 13, blue: CGFloat(i % 5) / 5, alpha: 1)); c.fill(CGRect(x: i, y: 0, width: 1, height: 256)) }
            }
            let src = writeImage(noisy, "q.png")
            Preferences.shared.imageQuality = 1
            let hi = try await convert(src, to: "jpg")[0]
            let hiSize = try Data(contentsOf: hi).count
            try FileManager.default.removeItem(at: hi)
            Preferences.shared.imageQuality = 0.2
            let lo = try await convert(src, to: "jpg")[0]
            #expect(try Data(contentsOf: lo).count < hiSize)
        }

        @Test func neverOverwritesExistingOutput() async throws {
            let src = writeImage(Self.redBlueImage(), "dup.png")
            write("keep me", "dup.jpg")
            let out = try await convert(src, to: "jpg")
            #expect(out[0].lastPathComponent == "dup 2.jpg")
            #expect(try String(contentsOf: file("dup.jpg"), encoding: .utf8) == "keep me")
        }
    }

    final class ImageToolsTests: CitrusTestCase {
        @Test func toolListForImagesAndGating() {
            let one = ToolRegistry.wheelItems(for: [URL(fileURLWithPath: "/a.png")])
            #expect(one.map(\.id) == ["crop", "compress", "resize", "rotate", "flip", "gray", "nobg", "background", "ocr", "combine", "strip"])
            #expect(one.first { $0.id == "combine" }!.disabledReason != nil, "combining needs two images")
            let two = ToolRegistry.wheelItems(for: [URL(fileURLWithPath: "/a.png"), URL(fileURLWithPath: "/b.jpg")])
            let combine = two.first { $0.id == "combine" }!
            #expect(combine.disabledReason == nil)
            #expect(combine.subtitle == "2 images")
        }

        @Test func noToolsForUnsupportedKinds() {
            let items = ToolRegistry.wheelItems(for: [URL(fileURLWithPath: "/a.zip")])
            #expect(items.count == 1)
            #expect(items[0].disabledReason != nil)
            #expect(items[0].disabledReason!.contains("archive"))
            #expect(ToolRegistry.wheelItems(for: []).count == 0)
        }

        @Test func outputTypeKeepsWritableFormatsAndFallsBackToPNG() {
            #expect(ToolRegistry.outputType(for: URL(fileURLWithPath: "/a.jpg")) == .jpeg)
            #expect(ToolRegistry.outputType(for: URL(fileURLWithPath: "/a.heic")) == .heic)
            #expect(ToolRegistry.outputType(for: URL(fileURLWithPath: "/a.svg")) == .png)
            #expect(ToolRegistry.outputType(for: URL(fileURLWithPath: "/a.zzz")) == .png)
        }

        @Test func resizeHalvesRotateSwapsFlipMirrors() async throws {
            let src = writeImage(Self.redBlueImage(8, 4), "t.png")
            try await runTool("resize", [src])
            let small = try ImageIO.load(file("t small.png"))
            #expect(small.width == 4); #expect(small.height == 2)

            try await runTool("rotate", [src])
            let rot = try ImageIO.load(file("t rotated.png"))
            #expect(rot.width == 4); #expect(rot.height == 8)
            #expect(Self.isRed(Self.pixel(rot, x: 2, y: 1)), "clockwise: the left edge becomes the top")
            #expect(Self.isBlue(Self.pixel(rot, x: 2, y: 6)))

            try await runTool("flip", [src])
            let flipped = try ImageIO.load(file("t flipped.png"))
            #expect(Self.isBlue(Self.pixel(flipped, x: 1, y: 1)))
            #expect(Self.isRed(Self.pixel(flipped, x: 6, y: 1)))
        }

        @Test func grayscaleRemovesColour() async throws {
            let src = writeImage(Self.redBlueImage(8, 4), "g.png")
            try await runTool("gray", [src])
            let p = Self.pixel(try ImageIO.load(file("g gray.png")), x: 1, y: 1)
            #expect(abs(p.r - p.g) < 12); #expect(abs(p.g - p.b) < 12)
        }

        @Test func toolsKeepTheSourceFormatAndNumberOutputs() async throws {
            let src = writeImage(Self.redBlueImage(8, 4), "k.jpg", type: .jpeg)
            try await runTool("resize", [src])
            try await runTool("resize", [src])
            #expect(exists(file("k small.jpg")))
            #expect(exists(file("k small 2.jpg")))
        }

        @Test func compressCapsAt2048AndUsesJPEGForOpaqueImages() async throws {
            let src = writeImage(Self.solidImage(4096, 1024, r: 0.2, g: 0.4, b: 0.6), "big.png")
            try await runTool("compress", [src])
            let out = file("big compressed.jpg")
            #expect(exists(out))
            let img = try ImageIO.load(out)
            #expect(img.width == 2048); #expect(img.height == 512)
            #expect(try Data(contentsOf: out).count < Data(contentsOf: src).count)
        }

        @Test func compressKeepsAlphaWhenPossible() async throws {
            let src = writeImage(Self.solidImage(64, 64, r: 1, g: 0, b: 0, alpha: 0.5), "half.png")
            try await runTool("compress", [src])
            let produced = contents(of: dir).filter { $0.hasPrefix("half compressed") }
            #expect(produced.count == 1)
            if ImageConverter.writable.contains(UTType.heic.identifier) {
                #expect(produced[0] == "half compressed.heic")
                #expect(Self.pixel(try ImageIO.load(file(produced[0])), x: 3, y: 3).a != 255, "HEIC keeps transparency")
            }
        }

        @Test func stripMetadataDropsEXIFAndGPS() async throws {
            let src = file("meta.jpg")
            try ImageIO.write(Self.redBlueImage(), to: src, type: .jpeg, quality: 1, metadata: [
                kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "secret"],
                kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 52.3, kCGImagePropertyGPSLatitudeRef: "N"],
            ])
            #expect(ImageIO.metadata(src)[kCGImagePropertyGPSDictionary] != nil)
            try await runTool("strip", [src])
            let m = ImageIO.metadata(file("meta clean.jpg"))
            #expect(m[kCGImagePropertyGPSDictionary] == nil)
            #expect((m[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifUserComment] == nil)
        }

        @Test func combineOrdersByNameAndWritesOnePDF() async throws {
            let b = writeImage(Self.solidImage(10, 20, r: 0, g: 0, b: 1), "b.png")
            let a = writeImage(Self.solidImage(30, 40, r: 1, g: 0, b: 0), "a.png")
            let c10 = writeImage(Self.solidImage(5, 5, r: 0, g: 1, b: 0), "a10.png")
            let a2 = writeImage(Self.solidImage(7, 7, r: 0, g: 1, b: 0), "a2.png")
            try await runTool("combine", [b, c10, a, a2])
            let doc = try #require(PDFDocument(url: file("a combined.pdf")))
            #expect(doc.pageCount == 4)
            #expect(doc.page(at: 0)!.bounds(for: .mediaBox).size == CGSize(width: 30, height: 40), "a before a2, a10, b (Finder order)")
            #expect(doc.page(at: 1)!.bounds(for: .mediaBox).size == CGSize(width: 7, height: 7))
            #expect(doc.page(at: 2)!.bounds(for: .mediaBox).size == CGSize(width: 5, height: 5))
            #expect(doc.page(at: 3)!.bounds(for: .mediaBox).size == CGSize(width: 10, height: 20))
        }

        @Test func ocrReadsRenderedText() async throws {
            let src = writeImage(Self.textImage("HELLO CITRUS 2026"), "ocr.png")
            try await runTool("ocr", [src])
            let text = try String(contentsOf: file("ocr.txt"), encoding: .utf8)
            #expect(text.uppercased().contains("HELLO"), Comment(rawValue: text))
            #expect(text.contains("2026"), Comment(rawValue: text))
            #expect(text.hasSuffix("\n"))
        }

        @Test func ocrFailsClearlyOnBlankImages() {
            let e = #expect(throws: (any Error).self) { try ToolRegistry.recogniseText(in: Self.solidImage(200, 200, r: 1, g: 1, b: 1)) }
            #expect(e?.localizedDescription.contains("No text") == true)
        }

        @Test func toolsSkipNonImagesInAMixedSelection() async throws {
            let img = writeImage(Self.redBlueImage(), "mix.png")
            let txt = write("x", "mix.txt")
            try await runTool("resize", [img, txt])
            #expect(exists(file("mix small.png")))
            #expect(contents(of: dir).filter { $0.hasPrefix("mix") }.count == 3)
        }
    }

    final class BackgroundComposerTests: CitrusTestCase {
        @Test func canvasSizeAddsPaddingAndHonoursRatios() {
            var s = BackgroundSettings()
            s.padding = 0.1
            #expect(BackgroundComposer.canvasSize(for: CGSize(width: 100, height: 50), settings: s) == CGSize(width: 120, height: 70))
            s.ratio = .square
            #expect(BackgroundComposer.canvasSize(for: CGSize(width: 100, height: 50), settings: s) == CGSize(width: 120, height: 120))
            s.ratio = .story
            let story = BackgroundComposer.canvasSize(for: CGSize(width: 100, height: 50), settings: s)
            #expect(abs(story.width / story.height - (9.0 / 16.0)) <= 0.01)
            #expect(story.width >= 120); #expect(story.height >= 70)
            s.ratio = .wide; s.padding = 0
            #expect(BackgroundComposer.canvasSize(for: CGSize(width: 160, height: 90), settings: s) == CGSize(width: 160, height: 90))
        }

        @Test func colourBackgroundSurroundsTheSubject() throws {
            var s = BackgroundSettings()
            s.padding = 0.25
            s.color = CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
            let subject = Self.solidImage(40, 40, r: 1, g: 0, b: 0)
            let out = try BackgroundComposer.render(subject: subject, original: subject, backdrop: nil, settings: s)
            #expect(out.width == 60); #expect(out.height == 60)
            let corner = Self.pixel(out, x: 2, y: 2), centre = Self.pixel(out, x: 30, y: 30)
            #expect(corner.g > 200); #expect(corner.r < 50)
            #expect(Self.isRed(centre))
            #expect(!s.hasTransparency)
        }

        @Test func clearBackgroundKeepsTransparency() throws {
            var s = BackgroundSettings.demoPreset("clear")
            s.shadow = false
            #expect(s.hasTransparency)
            let subject = Self.solidImage(40, 40, r: 1, g: 0, b: 0)
            let out = try BackgroundComposer.render(subject: subject, original: subject, backdrop: nil, settings: s)
            #expect(Self.pixel(out, x: 1, y: 1).a == 0)
            #expect(Self.pixel(out, x: out.width / 2, y: out.height / 2).a == 255)
        }

        @Test func gradientBlurAndImageStylesRender() throws {
            let subject = Self.solidImage(40, 20, r: 1, g: 0, b: 0)
            for name in ["gradient", "blur"] {
                let s = BackgroundSettings.demoPreset(name)
                let out = try BackgroundComposer.render(subject: subject, original: subject, backdrop: nil, settings: s)
                #expect(out.width > 40, Comment(rawValue: name))
                #expect(Self.isRed(Self.pixel(out, x: out.width / 2, y: out.height / 2)), Comment(rawValue: name))
            }
            var s = BackgroundSettings(); s.style = .image; s.padding = 0.5
            let backdrop = Self.solidImage(10, 10, r: 0, g: 0, b: 1)
            let out = try BackgroundComposer.render(subject: subject, original: subject, backdrop: backdrop, settings: s)
            #expect(Self.isBlue(Self.pixel(out, x: 1, y: 1)), "the picked image fills the canvas")
        }

        @Test func aspectFillCoversAndThumbnailShrinks() {
            let wide = Self.redBlueImage(200, 50)
            let filled = BackgroundComposer.aspectFill(wide, in: CGSize(width: 100, height: 100))
            #expect(filled.width == 100); #expect(filled.height == 100)
            #expect(Self.isRed(Self.pixel(filled, x: 10, y: 50)))
            #expect(Self.isBlue(Self.pixel(filled, x: 90, y: 50)))
            let big = Self.solidImage(3000, 1500, r: 1, g: 1, b: 1)
            let thumb = BackgroundComposer.thumbnail(big)
            #expect(thumb.width == 1200); #expect(thumb.height == 600)
            #expect(BackgroundComposer.thumbnail(wide) === wide, "small images are returned untouched")
        }

        @Test func demoPresetsAndRatios() {
            #expect(BackgroundSettings.demoPreset("gradient").style == .gradient)
            #expect(BackgroundSettings.demoPreset("cutout").cutout)
            #expect(BackgroundSettings.demoPreset("whatever").style == .color)
            #expect(BackgroundSettings.Ratio.original.value == nil)
            #expect(abs(BackgroundSettings.Ratio.portrait.value! - 0.8) <= 0.0001)
        }

        @Test func backgroundToolAppliesViaWindowAndPicksPNGForTransparency() async throws {
            let src = writeImage(Self.solidImage(40, 40, r: 1, g: 0, b: 0), "bg.jpg", type: .jpeg)
            let task = Task { @MainActor in try await BackgroundWindow.run([src]) }
            var editor: (window: NSWindow, model: BackgroundModel, apply: () -> Void)?
            for _ in 0..<100 {
                try await Task.sleep(nanoseconds: 50_000_000)
                editor = await MainActor.run { BackgroundWindow.current }
                if editor != nil { break }
            }
            let e = try #require(editor, "the editor window opens")
            await MainActor.run {
                e.model.settings = BackgroundSettings.demoPreset("clear")
                e.apply()
            }
            try await task.value
            #expect(exists(file("bg with background.png")), "transparent results are saved as PNG even for JPEG sources: \(contents(of: dir))")
            let out = try ImageIO.load(file("bg with background.png"))
            #expect(Self.pixel(out, x: 1, y: 1).a == 0)
        }

        /// Polls until the editor registers itself, the way `--demo-background` does.
        private func waitForEditor() async throws -> (window: NSWindow, model: BackgroundModel, apply: () -> Void) {
            for _ in 0..<100 {
                if let e = BackgroundWindow.current { return e }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            throw ConvertError("the editor window did not open")
        }

        @Test func closingTheEditorWindowCancelsWithoutWriting() async throws {
            let src = writeImage(Self.solidImage(40, 40, r: 1, g: 0, b: 0), "bg.png")
            let task = Task { @MainActor in try await BackgroundWindow.run([src]) }
            let e = try await waitForEditor()
            e.window.close()   // the red title-bar button, not the editor's own Cancel
            try await task.value
            #expect(BackgroundWindow.current == nil, "the editor forgets the closed window")
            #expect(contents(of: dir) == ["bg.png"], "nothing is written: \(contents(of: dir))")
        }

        @Test func addBackgroundOpensTheEditorFromTheWheelAndTheQueueMovesOnWhenItIsClosed() async throws {
            let src = writeImage(Self.solidImage(40, 40, r: 1, g: 0, b: 0), "bg.png")
            let item = try #require(ToolRegistry.wheelItems(for: [src]).first { $0.id == "background" })
            let center = JobCenter.shared
            center.dismissAll()
            defer { center.dismissAll() }
            // The same call the wheel makes when a slice is picked.
            center.run(title: item.title, urls: [src], work: item.perform)
            var ranNext = false
            center.run(title: "Next", urls: []) { _ in ranNext = true }
            let e = try await waitForEditor()
            #expect(e.window.isVisible)
            #expect(e.window.title == "Add background")
            #expect(e.model.fileName == "bg.png")
            #expect(ranNext == false, "the next job waits for the editor")
            e.window.close()
            for _ in 0..<100 where !ranNext { try await Task.sleep(nanoseconds: 50_000_000) }
            #expect(ranNext, "closing the editor finishes its job, so the queue is not stuck")
            #expect(center.jobs.map(\.title) == ["Add background", "Next"])
            #expect(center.jobs.allSatisfy { $0.state == .done })
            #expect(center.current == nil)
        }

        @Test func closingTheCropWindowCancelsWithoutWriting() async throws {
            let src = writeImage(Self.solidImage(40, 40, r: 1, g: 0, b: 0), "crop.png")
            let task = Task { @MainActor in try await CropWindow.run(src) }
            var window: NSWindow?
            for _ in 0..<100 where window == nil {
                window = NSApp.windows.first { $0.title == "Crop" && $0.isVisible }
                if window == nil { try await Task.sleep(nanoseconds: 50_000_000) }
            }
            try #require(window, "the crop window opens").close()
            try await task.value
            #expect(contents(of: dir) == ["crop.png"], "nothing is written: \(contents(of: dir))")
        }
    }
}
