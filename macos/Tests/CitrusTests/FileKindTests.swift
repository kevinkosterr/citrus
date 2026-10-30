import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Citrus

extension Serial {
    final class FileKindTests: CitrusTestCase {
        private func kind(_ name: String) -> FileKind { URL(fileURLWithPath: "/nowhere/\(name)").fileKind }

        @Test func everyDocumentedExtensionMapsToItsKind() {
            let expected: [String: FileKind] = [
                "srt": .subtitle, "vtt": .subtitle,
                "pdf": .pdf,
                "zip": .archive, "tar": .archive, "gz": .archive, "tgz": .archive, "rar": .archive, "7z": .archive, "bz2": .archive, "xz": .archive,
                "csv": .spreadsheet, "tsv": .spreadsheet, "xlsx": .spreadsheet, "xls": .spreadsheet, "ods": .spreadsheet, "numbers": .spreadsheet,
                "pptx": .slides, "ppt": .slides, "key": .slides, "odp": .slides,
                "docx": .document, "doc": .document, "pages": .document, "rtf": .document, "rtfd": .document, "txt": .document,
                "md": .document, "markdown": .document, "html": .document, "htm": .document, "epub": .document, "odt": .document,
                "textclipping": .document, "webarchive": .document,
                "jpg": .image, "jpeg": .image, "png": .image, "heic": .image, "webp": .image, "tiff": .image, "gif": .image, "bmp": .image, "svg": .image,
                "mp4": .video, "mov": .video, "m4v": .video,
                "mp3": .audio, "m4a": .audio, "wav": .audio, "aiff": .audio,
            ]
            for (ext, k) in expected {
                #expect(kind("file.\(ext)") == k, "\(ext)")
            }
        }

        @Test func extensionMatchingIgnoresCase() {
            #expect(kind("PHOTO.JPG") == .image)
            #expect(kind("Deck.PPTX") == .slides)
            #expect(kind("Notes.MD") == .document)
        }

        @Test func unknownExtensionIsOther() {
            #expect(kind("thing.citrusunknown") == .other)
            #expect(kind("noextension") == .other)
        }

        @Test func realFolderIsFolder() {
            let f = dir.appendingPathComponent("sub", isDirectory: true)
            try! FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
            #expect(f.fileKind == .folder)
            #expect(f.isDirectory)
            #expect(!write("x", "a.txt").isDirectory)
        }

        @Test func packagesAreNotTreatedAsFolders() {
            // A .app bundle is a directory, but dragging it should not offer folder conversions.
            let app = URL(fileURLWithPath: "/System/Applications/Calculator.app")
            #expect(app.isDirectory)
            #expect(app.fileKind != .folder)
        }

        @Test func titlesAreHumanReadable() {
            #expect(FileKind.subtitle.title == "Subtitles")
            #expect(FileKind.other.title == "File")
            #expect(FileKind.folder.title == "Folder")
            for k in [FileKind.image, .audio, .video, .pdf, .document, .slides, .spreadsheet, .subtitle, .archive, .folder, .other] {
                #expect(!k.title.isEmpty)
            }
        }

        @Test func utTypeFallsBackToExtensionForMissingFiles() {
            #expect(URL(fileURLWithPath: "/nowhere/x.png").utType == .png)
            #expect(URL(fileURLWithPath: "/nowhere/x.no-such-ext-ever").utType?.isDynamic == true, "unknown extensions only get a dynamic type")
        }
    }

    final class OutputLocationTests: CitrusTestCase {
        @Test func uniqueUsesPlainNameWhenFree() {
            let u = OutputLocation.unique(in: dir, base: "photo", ext: "png")
            #expect(u.lastPathComponent == "photo.png")
        }

        @Test func uniqueNeverOverwritesAndCountsUp() {
            write("a", "photo.png")
            write("b", "photo 2.png")
            let u = OutputLocation.unique(in: dir, base: "photo", ext: "png")
            #expect(u.lastPathComponent == "photo 3.png")
        }

        @Test func uniqueWithEmptyExtensionHasNoTrailingDot() {
            #expect(OutputLocation.unique(in: dir, base: "photos", ext: "").lastPathComponent == "photos")
            try! FileManager.default.createDirectory(at: dir.appendingPathComponent("photos"), withIntermediateDirectories: true)
            #expect(OutputLocation.unique(in: dir, base: "photos", ext: "").lastPathComponent == "photos 2")
        }

        @Test func compoundExtensionsSurvive() {
            #expect(OutputLocation.unique(in: dir, base: "site", ext: "tar.gz").lastPathComponent == "site.tar.gz")
        }

        @Test func urlBesideOriginalSwapsExtensionAndAddsSuffix() {
            let src = write("x", "report.final.docx")
            let u = OutputLocation.url(for: src, ext: "pdf")
            #expect(u.deletingLastPathComponent().path == dir.path)
            #expect(u.lastPathComponent == "report.final.pdf")
            #expect(OutputLocation.url(for: src, ext: "pdf", suffix: " compressed").lastPathComponent == "report.final compressed.pdf")
        }

        @Test func urlHonoursOutputFolderPreference() {
            let out = dir.appendingPathComponent("Converted", isDirectory: true)
            try! FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            Preferences.shared.outputMode = .folder
            Preferences.shared.outputFolder = out.path
            let src = write("x", "a.txt")
            let u = OutputLocation.url(for: src, ext: "pdf")
            #expect(u.deletingLastPathComponent().standardizedFileURL.path == out.standardizedFileURL.path)
            #expect(u.lastPathComponent == "a.pdf")
        }

        @Test func uniqueFolderCreatesTheDirectory() {
            let src = write("x", "deck.pdf")
            let f = OutputLocation.uniqueFolder(for: src, suffix: " pages")
            #expect(f.isDirectory)
            #expect(f.lastPathComponent == "deck pages")
            let again = OutputLocation.uniqueFolder(for: src, suffix: " pages")
            #expect(again.lastPathComponent == "deck pages 2")
            #expect(again.isDirectory)
        }

        @Test func tempDirsAreFreshAndExist() throws {
            let a = try OutputLocation.tempDir(), b = try OutputLocation.tempDir()
            #expect(a != b)
            #expect(a.isDirectory); #expect(b.isDirectory)
            #expect(a.lastPathComponent.hasPrefix("Citrus-"))
            try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b)
        }
    }
}
