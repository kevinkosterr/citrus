import AppKit
import PDFKit
import Testing
@testable import Citrus

extension Serial {
    @MainActor
    struct MarkdownTests {
        func font(_ a: NSAttributedString, containing s: String) -> NSFont? {
            let r = (a.string as NSString).range(of: s)
            guard r.location != NSNotFound else { return nil }
            return a.attribute(.font, at: r.location, effectiveRange: nil) as? NSFont
        }

        @Test func headingsAreLargeAndBold() throws {
            let a = try Documents.markdownToAttributed("# Title\n\nBody text\n\n## Sub\n")
            let h1 = try #require(font(a, containing: "Title"))
            let h2 = try #require(font(a, containing: "Sub"))
            let body = try #require(font(a, containing: "Body"))
            #expect(h1.fontDescriptor.symbolicTraits.contains(.bold))
            #expect(h1.pointSize > h2.pointSize)
            #expect(h2.pointSize > body.pointSize)
            #expect(a.string == "Title\nBody text\nSub")
        }

        @Test func inlineStylesAndLinks() throws {
            let a = try Documents.markdownToAttributed("Some **bold** and *italic* and `code` and [site](https://example.com).")
            #expect(try #require(font(a, containing: "bold")).fontDescriptor.symbolicTraits.contains(.bold))
            #expect(try #require(font(a, containing: "italic")).fontDescriptor.symbolicTraits.contains(.italic))
            #expect(try #require(font(a, containing: "code")).fontDescriptor.symbolicTraits.contains(.monoSpace))
            let r = (a.string as NSString).range(of: "site")
            #expect((a.attribute(.link, at: r.location, effectiveRange: nil) as? URL)?.absoluteString == "https://example.com")
        }

        @Test func listsGetVisibleMarkers() throws {
            let a = try Documents.markdownToAttributed("- apples\n- pears\n\n1. first\n2. second\n")
            #expect(a.string == "• apples\n• pears\n1. first\n2. second")
        }

        @Test func codeBlocksAreMonospaced() throws {
            let a = try Documents.markdownToAttributed("```\nlet x = 1\n```\n")
            #expect(try #require(font(a, containing: "let x")).fontDescriptor.symbolicTraits.contains(.monoSpace))
        }

        @Test func attributedToMarkdownWritesHeadingsStylesAndLinks() {
            let a = NSMutableAttributedString()
            a.append(NSAttributedString(string: "Title\n", attributes: [.font: NSFont.boldSystemFont(ofSize: 28)]))
            a.append(NSAttributedString(string: "Section\n", attributes: [.font: NSFont.boldSystemFont(ofSize: 22)]))
            a.append(NSAttributedString(string: "Small\n", attributes: [.font: NSFont.boldSystemFont(ofSize: 16)]))
            a.append(NSAttributedString(string: "plain ", attributes: [.font: NSFont.systemFont(ofSize: 12)]))
            a.append(NSAttributedString(string: "bold", attributes: [.font: NSFont.boldSystemFont(ofSize: 12)]))
            a.append(NSAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: 12)]))
            a.append(NSAttributedString(string: "link", attributes: [.font: NSFont.systemFont(ofSize: 12), .link: URL(string: "https://x.y")!]))
            a.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 12)]))
            let md = Documents.attributedToMarkdown(a)
            #expect(md.hasPrefix("# Title\n\n## Section\n\n### Small\n\n"))
            #expect(md.contains("plain **bold** [link](https://x.y)"))
        }

        @Test func markdownRoundTripKeepsStructure() throws {
            let src = "# Heading\n\nA **bold** word and *soft* one.\n\n## Second\n\nMore text.\n"
            let md = Documents.attributedToMarkdown(try Documents.markdownToAttributed(src))
            #expect(md.hasPrefix("# Heading\n\n"))
            #expect(md.contains("**bold**"))
            #expect(md.contains("*soft*"))
            #expect(md.contains("## Second"))
        }
    }

    final class DocumentsIOTests: CitrusTestCase {
        @Test func readsPlainTextMarkdownHTMLAndRTF() throws {
            #expect(try Documents.read(write("hi there", "a.txt")).string == "hi there")
            #expect(try Documents.read(write("# Hey\n\nyo", "a.md")).string == "Hey\nyo")
            #expect(try Documents.read(write("<html><body><p>Hello <b>web</b></p></body></html>", "a.html")).string.hasPrefix("Hello web"))
            let rtf = write("{\\rtf1\\ansi Hello RTF}", "a.rtf")
            #expect(try Documents.read(rtf).string.contains("Hello RTF"))
        }

        @Test func readsLatin1TextWhenNotUTF8() throws {
            let u = write("caf\u{E9}".data(using: .isoLatin1)!, "latin.txt")
            #expect(try Documents.read(u).string == "café")
        }

        @Test func readFailsClearlyForMissingFiles() {
            let e = #expect(throws: (any Error).self) { try Documents.read(file("x.docx")) }
            #expect(e?.localizedDescription.contains("x.docx") == true, "names the file: \(String(describing: e))")
            #expect(throws: (any Error).self) { try Documents.read(file("x.rtfd")) }
        }

        @Test func writeProducesReadableFilesInEveryFormat() throws {
            let attr = NSAttributedString(string: "Hello document", attributes: [.font: NSFont.systemFont(ofSize: 12)])
            for id in ["txt", "md", "rtf", "html", "docx", "odt", "pdf", "epub", "doc"] {
                let out = file("doc.\(id)")
                try Documents.write(attr, to: out, formatID: id, title: "doc")
                #expect(exists(out), Comment(rawValue: id))
                #expect(try Data(contentsOf: out).count > 0, Comment(rawValue: id))
            }
            #expect(try String(contentsOf: file("doc.txt"), encoding: .utf8) == "Hello document")
            #expect(try String(contentsOf: file("doc.html"), encoding: .utf8).contains("Hello document"))
            for id in ["rtf", "docx", "odt", "html", "doc"] {
                #expect(try Documents.read(file("doc.\(id)")).string.contains("Hello document"), "\(id) round trip")
            }
            #expect(PDFDocument(url: file("doc.pdf"))?.string?.trimmingCharacters(in: .whitespacesAndNewlines) == "Hello document")
            #expect(throws: (any Error).self) { try Documents.write(attr, to: file("x.bogus"), formatID: "bogus", title: "x") }
        }

        @Test func pdfWriterPaginatesLongText() throws {
            let long = NSAttributedString(string: (0..<400).map { "Paragraph \($0) of a fairly long document." }.joined(separator: "\n"), attributes: [.font: NSFont.systemFont(ofSize: 12)])
            let out = file("long.pdf")
            try PDFWriter.write(long, to: out)
            let doc = try #require(PDFDocument(url: out))
            #expect(doc.pageCount > 3)
            #expect(doc.page(at: 0)!.bounds(for: .mediaBox).size == CGSize(width: 612, height: 792), "US Letter")
            #expect(doc.page(at: 0)!.string!.contains("Paragraph 0"))
            #expect(doc.string!.contains("Paragraph 399"))
        }

        // MARK: EPUB

        @Test func epubWriterProducesAValidPackage() throws {
            let attr = NSAttributedString(string: "Chapter text here", attributes: [.font: NSFont.systemFont(ofSize: 12)])
            let out = file("book.epub")
            try EPUBWriter.write(attr, title: "My & <Book>", to: out)
            let entries = Self.zipEntries(out)
            #expect(entries.first == "mimetype", "mimetype must be the first entry and stored uncompressed")
            let names = Set(entries.map { $0.replacingOccurrences(of: "*", with: "") })
            #expect(names.isSuperset(of: ["META-INF/container.xml", "OEBPS/content.opf", "OEBPS/chapter1.xhtml", "OEBPS/nav.xhtml"]))
            let unpacked = try unzip(out)
            #expect(try String(contentsOf: unpacked.appendingPathComponent("mimetype"), encoding: .utf8) == "application/epub+zip")
            let opf = try String(contentsOf: unpacked.appendingPathComponent("OEBPS/content.opf"), encoding: .utf8)
            #expect(opf.contains("<dc:title>My &amp; &lt;Book></dc:title>"))
            #expect((try? XMLDocument(contentsOf: unpacked.appendingPathComponent("OEBPS/chapter1.xhtml"), options: [])) != nil, "chapter must be well-formed XHTML")
        }

        @Test func epubRoundTripsThroughTheNativeReader() throws {
            let attr = NSAttributedString(string: "First line of the book.\nSecond line.", attributes: [.font: NSFont.systemFont(ofSize: 12)])
            let out = file("rt.epub")
            try EPUBWriter.write(attr, title: "RT", to: out)
            let back = try EPUBReader.read(out).string
            #expect(back.contains("First line of the book."))
            #expect(back.contains("Second line."))
        }

        @Test func epubReaderFollowsSpineOrderAndSkipsNonLinearItems() throws {
            let root = file("epubsrc")
            let fm = FileManager.default
            try fm.createDirectory(at: root.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
            try fm.createDirectory(at: root.appendingPathComponent("Content/text"), withIntermediateDirectories: true)
            try "application/epub+zip".write(to: root.appendingPathComponent("mimetype"), atomically: true, encoding: .utf8)
            try """
            <?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
            <rootfiles><rootfile full-path="Content/book.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
            """.write(to: root.appendingPathComponent("META-INF/container.xml"), atomically: true, encoding: .utf8)
            try """
            <?xml version="1.0"?><opf:package xmlns:opf="http://www.idpf.org/2007/opf" version="2.0">
            <opf:manifest>
              <opf:item id="two" href="text/ch%202.xhtml" media-type="application/xhtml+xml"/>
              <opf:item id="one" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
              <opf:item id="skip" href="text/skip.xhtml" media-type="application/xhtml+xml"/>
              <opf:item id="css" href="style.css" media-type="text/css"/>
            </opf:manifest>
            <opf:spine><opf:itemref idref="one"/><opf:itemref idref="skip" linear="no"/><opf:itemref idref="two"/></opf:spine>
            </opf:package>
            """.write(to: root.appendingPathComponent("Content/book.opf"), atomically: true, encoding: .utf8)
            for (name, text) in [("ch1.xhtml", "ONE"), ("ch 2.xhtml", "TWO"), ("skip.xhtml", "SKIPPED")] {
                try "<html><body><p>\(text)</p></body></html>".write(to: root.appendingPathComponent("Content/text/\(name)"), atomically: true, encoding: .utf8)
            }
            let out = file("ordered.epub")
            try Zip.create(at: out, fromDirectory: root, storedFirst: "mimetype")
            let s = try EPUBReader.read(out).string
            #expect(s.contains("ONE"))
            #expect(s.contains("TWO"))
            #expect(!s.contains("SKIPPED"))
            #expect(s.range(of: "ONE")!.lowerBound < s.range(of: "TWO")!.lowerBound)
        }

        @Test func opfParserAndAttributeScanner() {
            let opf = Data("""
            <package xmlns="http://www.idpf.org/2007/opf"><manifest>
            <item id="a" href="a.xhtml" media-type="application/xhtml+xml"/>
            <item id="img" href="i.png" media-type="image/png"/>
            </manifest><spine><itemref idref="a"/><itemref idref="missing" linear="NO"/></spine></package>
            """.utf8)
            let p = OPFParser.parse(opf)
            #expect(p.manifest == ["a": "a.xhtml"])
            #expect(p.spine == ["a"])
            let c = Data("<c><rootfiles><ns:rootfile full-path=\"x/y.opf\"/></rootfiles></c>".utf8)
            #expect(AttributeScanner.first(in: c, element: "rootfile", attribute: "full-path") == "x/y.opf")
            #expect(AttributeScanner.first(in: c, element: "nothing", attribute: "x") == nil)
        }

        @Test func epubReaderRejectsNonEPUB() {
            #expect(throws: (any Error).self) { try EPUBReader.read(write("nope", "bad.epub")) }
        }
    }

    final class DocumentConverterTests: CitrusTestCase {
        let conv = DocumentConverter()

        @Test func targetsExcludeTheCurrentFormatAndItsAliases() {
            #expect(!conv.targets(for: URL(fileURLWithPath: "/a.md")).map(\.id).contains("md"))
            #expect(!conv.targets(for: URL(fileURLWithPath: "/a.markdown")).map(\.id).contains("md"))
            #expect(!conv.targets(for: URL(fileURLWithPath: "/a.htm")).map(\.id).contains("html"))
            #expect(!conv.targets(for: URL(fileURLWithPath: "/a.docx")).map(\.id).contains("docx"))
            #expect(conv.targets(for: URL(fileURLWithPath: "/a.txt")).map(\.id).contains("docx"))
            let pages = conv.targets(for: URL(fileURLWithPath: "/a.txt")).first { $0.id == "pages" }!
            #expect((pages.disabledReason == nil) == OfficeApp.pages.isInstalled)
        }

        @Test func pagesSourceIsBlockedWithoutPagesOrLibreOffice() {
            let reason = OfficeBridge.unavailableReason(for: URL(fileURLWithPath: "/a.pages"))
            for f in conv.targets(for: URL(fileURLWithPath: "/a.pages")) where f.id != "pages" {
                #expect(f.disabledReason == reason, Comment(rawValue: f.id))
            }
        }

        @Test func markdownToEveryFormat() async throws {
            let src = write("# Title\n\nSome **bold** text.\n", "notes.md")
            for id in ["txt", "rtf", "html", "docx", "odt", "pdf", "epub"] {
                let out = try await convert(src, to: id)
                #expect(out.map(\.lastPathComponent) == ["notes.\(id)"], Comment(rawValue: id))
            }
            #expect(try String(contentsOf: file("notes.txt"), encoding: .utf8) == "Title\nSome bold text.")
            #expect(try Documents.read(file("notes.docx")).string.contains("Some bold text."))
            #expect(try #require(PDFDocument(url: file("notes.pdf"))?.string).contains("Title"))
            #expect(try EPUBReader.read(file("notes.epub")).string.contains("Some bold text."))
        }

        @Test func docxToMarkdownKeepsHeadingsAndBold() async throws {
            let src = write("# Title\n\nSome **bold** text.\n", "src.md")
            let docx = try await convert(src, to: "docx")[0]
            let md = try String(contentsOf: try await convert(docx, to: "md")[0], encoding: .utf8)
            #expect(md.hasPrefix("# Title"), Comment(rawValue: md))
            #expect(md.contains("**bold**"), Comment(rawValue: md))
        }

        @Test func progressReportsCompletion() async throws {
            let src = write("plain", "p.txt")
            var seen: [Double] = []
            let f = conv.targets(for: src).first { $0.id == "html" }!
            _ = try await conv.convert(src, to: f) { seen.append($0) }
            #expect(seen.last == 1)
            #expect(seen == seen.sorted(), "progress never goes backwards")
        }
    }
}
