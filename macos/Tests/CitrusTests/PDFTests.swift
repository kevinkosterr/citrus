import AppKit
import PDFKit
import Testing
@testable import Citrus

extension Serial {
    final class PDFConverterTests: CitrusTestCase {
        /// A PDF with the given paragraphs, one per page.
        func makePDF(_ name: String, pages: [String], size: CGSize = CGSize(width: 300, height: 200)) -> URL {
            let u = file(name)
            let ctx = CGContext(consumer: CGDataConsumer(url: u as CFURL)!, mediaBox: nil, nil)!
            for text in pages {
                var box = CGRect(origin: .zero, size: size)
                ctx.beginPage(mediaBox: &box)
                ctx.setFillColor(.white); ctx.fill(box)
                let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ns
                NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.black]).draw(at: NSPoint(x: 20, y: size.height - 40))
                NSGraphicsContext.restoreGraphicsState()
                ctx.endPage()
            }
            ctx.closePDF()
            return u
        }

        @Test func targetsAlwaysOfferTheNativeFormats() {
            let ids = PDFConverter().targets(for: URL(fileURLWithPath: "/a.pdf")).map(\.id)
            #expect(ids == ["docx", "pages", "pptx", "xlsx", "jpg", "png", "txt", "md", "rtf", "html", "epub"])
            let pages = PDFConverter().targets(for: URL(fileURLWithPath: "/a.pdf")).first { $0.id == "pages" }!
            #expect((pages.disabledReason == nil) == OfficeApp.pages.isInstalled)
        }

        @Test func textMarkdownAndRichFormats() async throws {
            let src = makePDF("rep.pdf", pages: ["Alpha page", "Beta page"])
            let txt = try String(contentsOf: try await convert(src, to: "txt")[0], encoding: .utf8)
            #expect(txt.contains("Alpha page")); #expect(txt.contains("Beta page"))
            let md = try String(contentsOf: try await convert(src, to: "md")[0], encoding: .utf8)
            #expect(md.hasPrefix("# rep\n\n## Page 1\n\n"))
            #expect(md.contains("## Page 2\n\nBeta page"))
            for id in ["docx", "rtf", "html", "epub"] {
                let out = try await convert(src, to: id)
                #expect(out[0].lastPathComponent == "rep.\(id)")
                #expect(try Documents.read(out[0]).string.contains("Alpha page"), Comment(rawValue: id))
            }
        }

        @Test func singlePageRasterisesToOneFileAt300DPI() async throws {
            let src = makePDF("one.pdf", pages: ["x"], size: CGSize(width: 72, height: 144))
            let out = try await convert(src, to: "png")
            #expect(out.map(\.lastPathComponent) == ["one.png"])
            let img = try ImageIO.load(out[0])
            #expect(img.width == 300); #expect(img.height == 600)
            #expect(Self.isWhite(Self.pixel(img, x: 5, y: 5)), "pages are drawn on white, not transparent")
        }

        @Test func multiPageRasterisesIntoANumberedFolder() async throws {
            let src = makePDF("many.pdf", pages: ["1", "2", "3"], size: CGSize(width: 72, height: 72))
            let out = try await convert(src, to: "jpg")
            #expect(out.map(\.lastPathComponent) == ["many pages"])
            #expect(contents(of: out[0]) == ["many-001.jpg", "many-002.jpg", "many-003.jpg"])
            #expect(try ImageIO.load(out[0].appendingPathComponent("many-002.jpg")).width == 300)
        }

        @Test func toPPTXAndBack() async throws {
            let src = makePDF("deck.pdf", pages: ["Slide one", "Slide two"], size: CGSize(width: 720, height: 405))
            let out = try await convert(src, to: "pptx")
            #expect(out[0].lastPathComponent == "deck.pptx")
            let unpacked = try unzip(out[0])
            let pres = try String(contentsOf: unpacked.appendingPathComponent("ppt/presentation.xml"), encoding: .utf8)
            #expect(pres.contains("<p:sldSz cx=\"9144000\" cy=\"5143500\"/>"), "720×405 pt in EMU")
            #expect(contents(of: unpacked.appendingPathComponent("ppt/slides")).filter { $0.hasSuffix(".xml") } == ["slide1.xml", "slide2.xml"])
            #expect(contents(of: unpacked.appendingPathComponent("ppt/media")) == ["image1.jpeg", "image2.jpeg"])
            // The native renderer must be able to read what the writer produced.
            let pdf = try PPTXRenderer.pdf(for: out[0])
            let doc = try #require(PDFDocument(url: pdf))
            #expect(doc.pageCount == 2)
            #expect(doc.page(at: 0)!.bounds(for: .mediaBox).size == CGSize(width: 720, height: 405))
        }

        @Test func toXLSXSplitsLinesIntoCells() async throws {
            let src = makePDF("tab.pdf", pages: ["Item\tQty\nApples    3\nPears  12"])
            let out = try await convert(src, to: "xlsx")
            let rows = try XLSX.read(out[0])
            #expect(rows.count == 3, "one row per text line: \(rows)")
            #expect(rows[0].joined(separator: " ").contains("Item"), "\(rows)")
            #expect(rows[2].joined(separator: " ").contains("12"), "\(rows)")
        }

        @Test func lockedPDFIsRefused() async throws {
            let plain = makePDF("plain.pdf", pages: ["secret"])
            let locked = file("locked.pdf")
            #expect(PDFDocument(url: plain)!.write(to: locked, withOptions: [.userPasswordOption: "pw", .ownerPasswordOption: "pw"]))
            #expect(PDFDocument(url: locked)!.isLocked)
            do { _ = try await convert(locked, to: "txt"); Issue.record("must refuse") }
            catch { #expect(error.localizedDescription.contains("password"), Comment(rawValue: error.localizedDescription)) }
        }

        @Test func corruptPDFFails() async {
            let bad = write("not a pdf", "bad.pdf")
            do { _ = try await convert(bad, to: "txt"); Issue.record() } catch { }
        }

        @Test func pdfToolsRowsSplitOnTabsAndDoubleSpaces() {
            #expect(PDFTools.cells(from: "a\tb  c   d") == ["a", "b", "c", "d"])
            #expect(PDFTools.cells(from: "  single  ") == ["single"])
            #expect(PDFTools.cells(from: "one two") == ["one two"], "a single space is not a column break")
            #expect(PDFTools.cells(from: "   ") == [])
            let doc = PDFDocument(url: makePDF("r.pdf", pages: ["first line\nsecond line", "third"]))!
            var progress: [Double] = []
            let rows = PDFTools.rows(of: doc) { progress.append($0) }
            #expect(rows.count == 3, "\(rows)")
            #expect(progress == [0.5, 1])
        }

        @Test func renderScalesWithDPI() throws {
            let doc = PDFDocument(url: makePDF("s.pdf", pages: ["x"], size: CGSize(width: 144, height: 72)))!
            let img = try PDFTools.render(doc.page(at: 0)!, dpi: 36)
            #expect(img.width == 72); #expect(img.height == 36)
        }
    }

    final class PDFToolsTests: CitrusTestCase {
        func makePDF(_ name: String, pages: Int, size: CGSize = CGSize(width: 200, height: 100)) -> URL {
            let u = file(name)
            let ctx = CGContext(consumer: CGDataConsumer(url: u as CFURL)!, mediaBox: nil, nil)!
            for i in 0..<pages {
                var box = CGRect(origin: .zero, size: size)
                ctx.beginPage(mediaBox: &box)
                ctx.setFillColor(.white); ctx.fill(box)
                let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ns
                NSAttributedString(string: "Page \(i + 1) of \(name)", attributes: [.font: NSFont.systemFont(ofSize: 12)]).draw(at: NSPoint(x: 10, y: 50))
                NSGraphicsContext.restoreGraphicsState()
                ctx.endPage()
            }
            ctx.closePDF()
            return u
        }

        @Test func toolListAndGating() {
            let one = ToolRegistry.wheelItems(for: [file("a.pdf")])
            #expect(one.map(\.id) == ["merge", "split", "compress", "images", "rotate", "ocr", "password", "unlock", "strip"])
            #expect(one.first { $0.id == "merge" }!.disabledReason != nil)
            #expect(one.first { $0.id == "unlock" }!.disabledReason != nil, "nothing to unlock without a locked file")
            let two = ToolRegistry.wheelItems(for: [file("a.pdf"), file("b.pdf")])
            #expect(two.first { $0.id == "merge" }!.disabledReason == nil)
            #expect(two.first { $0.id == "merge" }!.subtitle == "2 files")
        }

        @Test func splitWritesOneFilePerPage() async throws {
            let src = makePDF("book.pdf", pages: 3)
            try await runTool("split", [src])
            let folder = file("book pages")
            #expect(contents(of: folder) == ["book-001.pdf", "book-002.pdf", "book-003.pdf"])
            #expect(PDFDocument(url: folder.appendingPathComponent("book-002.pdf"))?.pageCount == 1)
            #expect(PDFDocument(url: folder.appendingPathComponent("book-002.pdf"))!.string!.contains("Page 2"))
        }

        @Test func mergeSortsByNameAndKeepsEveryPage() async throws {
            let b = makePDF("b.pdf", pages: 2)
            let a10 = makePDF("a10.pdf", pages: 1)
            let a2 = makePDF("a2.pdf", pages: 1)
            try await runTool("merge", [b, a10, a2])
            let merged = try #require(PDFDocument(url: file("b merged.pdf")), "named after the first dragged file")
            #expect(merged.pageCount == 4)
            #expect(merged.page(at: 0)!.string!.contains("a2.pdf"))
            #expect(merged.page(at: 1)!.string!.contains("a10.pdf"))
            #expect(merged.page(at: 2)!.string!.contains("Page 1 of b.pdf"))
        }

        @Test func rotateTurnsEveryPage() async throws {
            let src = makePDF("r.pdf", pages: 2)
            try await runTool("rotate", [src])
            let doc = try #require(PDFDocument(url: file("r rotated.pdf")))
            #expect(doc.page(at: 0)!.rotation == 90)
            #expect(doc.page(at: 1)!.rotation == 90)
            #expect(PDFDocument(url: src)!.page(at: 0)!.rotation == 0, "the original is untouched")
        }

        @Test func extractTextAndOCRProduceText() async throws {
            let src = makePDF("t.pdf", pages: 2)
            try await runTool("images", [src])
            let txt = try String(contentsOf: file("t.txt"), encoding: .utf8)
            #expect(txt.contains("Page 1 of t.pdf")); #expect(txt.contains("Page 2"))
            try await runTool("ocr", [src])
            #expect(try String(contentsOf: file("t ocr.txt"), encoding: .utf8).contains("Page 1 of t.pdf"), "pages with a real text layer keep it")
        }

        @Test func ocrRecognisesScannedPages() async throws {
            let scan = file("scan.pdf")
            try ImageIO.writePDF([Self.textImage("SCANNED WORDS")], to: scan)
            #expect((PDFDocument(url: scan)!.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "an image-only page has no text layer")
            try await runTool("ocr", [scan])
            let txt = try String(contentsOf: file("scan ocr.txt"), encoding: .utf8)
            #expect(txt.uppercased().contains("SCANNED"), Comment(rawValue: txt))
        }

        @Test func stripMetadataClearsDocumentAttributes() async throws {
            let src = makePDF("m.pdf", pages: 1)
            let doc = PDFDocument(url: src)!
            doc.documentAttributes = [PDFDocumentAttribute.authorAttribute: "Someone", PDFDocumentAttribute.titleAttribute: "Private"]
            doc.write(to: src)
            #expect(PDFDocument(url: src)!.documentAttributes?[PDFDocumentAttribute.authorAttribute] as? String == "Someone")
            try await runTool("strip", [src])
            let clean = PDFDocument(url: file("m clean.pdf"))!
            #expect(clean.documentAttributes?[PDFDocumentAttribute.authorAttribute] == nil)
            #expect(clean.documentAttributes?[PDFDocumentAttribute.titleAttribute] == nil)
            #expect(clean.pageCount == 1)
        }

        @Test func compressKeepsPagesReadable() async throws {
            let src = file("img.pdf")
            try ImageIO.writePDF([Self.textImage("Compress me")], to: src)
            try await runTool("compress", [src])
            let out = try #require(PDFDocument(url: file("img compressed.pdf")))
            #expect(out.pageCount == 1)
            #expect(out.page(at: 0)!.bounds(for: .mediaBox).size == CGSize(width: 800, height: 200))
        }

        @Test func unlockIsOfferedForLockedFiles() throws {
            let plain = makePDF("p.pdf", pages: 1)
            let locked = file("l.pdf")
            #expect(PDFDocument(url: plain)!.write(to: locked, withOptions: [.userPasswordOption: "pw", .ownerPasswordOption: "pw"]))
            let items = ToolRegistry.wheelItems(for: [locked])
            #expect(items.first { $0.id == "unlock" }!.disabledReason == nil)
        }

        @Test func toolsFailClearlyOnCorruptPDF() async {
            let bad = write("nope", "bad.pdf")
            for id in ["split", "rotate", "images", "strip", "compress"] {
                do { try await runTool(id, [bad]); Issue.record(Comment(rawValue: id)) }
                catch { #expect(error.localizedDescription.contains("Cannot open"), "\(id): \(error)") }
            }
        }
    }

    final class PPTXRendererTests: CitrusTestCase {
        /// A hand-made deck with one text box per slide, no theme, no layout: the minimum a renderer must cope with.
        func makeDeck(_ name: String, slides: [String], fill: String? = nil) throws -> URL {
            let root = file("deck-\(UUID().uuidString)")
            let fm = FileManager.default
            for d in ["_rels", "ppt/_rels", "ppt/slides"] { try fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true) }
            func put(_ p: String, _ s: String) throws { try s.write(to: root.appendingPathComponent(p), atomically: true, encoding: .utf8) }
            try put("[Content_Types].xml", "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"/>")
            try put("_rels/.rels", "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"ppt/presentation.xml\"/></Relationships>")
            var ids = "", rels = ""
            for (i, text) in slides.enumerated() {
                let n = i + 1
                ids += "<p:sldId id=\"\(256 + n)\" r:id=\"rId\(n)\"/>"
                rels += "<Relationship Id=\"rId\(n)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide\" Target=\"slides/slide\(n).xml\"/>"
                let fillXML = fill.map { "<a:solidFill><a:srgbClr val=\"\($0)\"/></a:solidFill>" } ?? ""
                try put("ppt/slides/slide\(n).xml", """
                <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">
                <p:cSld><p:spTree>
                <p:sp><p:nvSpPr><p:cNvPr id="2" name="Box"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr>
                <p:spPr><a:xfrm><a:off x="914400" y="914400"/><a:ext cx="7315200" cy="2743200"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom>\(fillXML)</p:spPr>
                <p:txBody><a:bodyPr/><a:p><a:r><a:rPr lang="en" sz="2400" b="1"/><a:t>\(text)</a:t></a:r></a:p></p:txBody></p:sp>
                </p:spTree></p:cSld></p:sld>
                """)
            }
            try put("ppt/presentation.xml", """
            <p:presentation xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">
            <p:sldIdLst>\(ids)</p:sldIdLst><p:sldSz cx="9144000" cy="5143500"/></p:presentation>
            """)
            try put("ppt/_rels/presentation.xml.rels", "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">\(rels)</Relationships>")
            let out = file(name)
            try Zip.create(at: out, fromDirectory: root)
            return out
        }

        @Test func rendersTextAndSlideSize() throws {
            let deck = try makeDeck("text.pptx", slides: ["Hello renderer", "Second slide"])
            var progress: [Double] = []
            let pdf = try PPTXRenderer.pdf(for: deck) { progress.append($0) }
            let doc = try #require(PDFDocument(url: pdf))
            #expect(doc.pageCount == 2)
            #expect(doc.page(at: 0)!.bounds(for: .mediaBox).size == CGSize(width: 720, height: 405))
            #expect(doc.page(at: 0)!.string!.contains("Hello renderer"))
            #expect(doc.page(at: 1)!.string!.contains("Second slide"))
            #expect(progress == [0.5, 1])
        }

        @Test func shapeFillIsPainted() throws {
            let deck = try makeDeck("fill.pptx", slides: ["x"], fill: "FF0000")
            let doc = try #require(PDFDocument(url: try PPTXRenderer.pdf(for: deck)))
            let img = try PDFTools.render(doc.page(at: 0)!, dpi: 72)
            // The box spans 72…648 pt horizontally and 72…288 pt from the top.
            #expect(Self.isRed(Self.pixel(img, x: 100, y: 100)), "inside the box")
            #expect(Self.isWhite(Self.pixel(img, x: 10, y: 10)), "outside the box")
        }

        @Test func rejectsNonDecks() throws {
            #expect(throws: (any Error).self) { try PPTXRenderer.pdf(for: write("nope", "bad.pptx")) }
            let empty = try makeDeck("empty.pptx", slides: [])
            let e = #expect(throws: (any Error).self) { try PPTXRenderer.pdf(for: empty) }
            #expect(e?.localizedDescription.contains("no slides") == true)
        }

        @Test func slidesConverterRendersPPTXNativelyToPDFAndImages() async throws {
            let deck = try makeDeck("talk.pptx", slides: ["One", "Two"])
            let conv = SlidesConverter()
            let ids = conv.targets(for: deck).map(\.id)
            #expect(ids == ["pdf", "jpg", "png", "key"])
            #expect(conv.targets(for: deck).first { $0.id == "pdf" }!.disabledReason == nil, "PPTX never needs an office app")
            if !OfficeApp.powerpoint.isInstalled, !OfficeApp.keynote.isInstalled, ExternalTools.shared.soffice == nil {
                let pdf = try await convert(deck, to: "pdf")
                #expect(pdf[0].lastPathComponent == "talk.pdf")
                #expect(PDFDocument(url: pdf[0])?.pageCount == 2)
                let pngs = try await convert(deck, to: "png")
                #expect(contents(of: pngs[0]) == ["talk-001.png", "talk-002.png"])
                #expect(try ImageIO.load(pngs[0].appendingPathComponent("talk-001.png")).width == 1500, "150 DPI")
            }
        }

        @Test func slidesTargetsForKeynoteNeedAnApp() {
            let key = URL(fileURLWithPath: "/a.key")
            let reason = OfficeBridge.unavailableReason(for: key)
            let targets = SlidesConverter().targets(for: key)
            #expect(!targets.map(\.id).contains("key"))
            #expect(targets.map(\.id).contains("pptx"))
            for f in targets { #expect(f.disabledReason == reason, Comment(rawValue: f.id)) }
        }
    }

    @MainActor
    struct OfficeBridgeTests {
        @Test func unavailableReasonsMatchInstalledApps() {
            let libre = ExternalTools.shared.soffice != nil
            #expect(OfficeBridge.unavailableReason(for: URL(fileURLWithPath: "/a.pptx")) == nil)
            #expect((OfficeBridge.unavailableReason(for: URL(fileURLWithPath: "/a.pages")) == nil) == (OfficeApp.pages.isInstalled || libre))
            #expect((OfficeBridge.unavailableReason(for: URL(fileURLWithPath: "/a.xls")) == nil) == (OfficeApp.excel.isInstalled || OfficeApp.numbers.isInstalled || libre))
            #expect((OfficeBridge.unavailableReason(for: URL(fileURLWithPath: "/a.odt")) == nil) == libre)
            if !OfficeApp.keynote.isInstalled, !libre {
                #expect(OfficeBridge.unavailableReason(for: URL(fileURLWithPath: "/a.key")) == "Keynote decks need Keynote or LibreOffice installed.")
            }
        }

        @Test func officeAppNamesAndBundleIDs() {
            #expect(OfficeApp.pages.rawValue == "com.apple.iWork.Pages")
            #expect(OfficeApp.excel.name == "Microsoft Excel")
            #expect(OfficeApp.allCases.count == 5)
        }

        @Test func iWorkExportRejectsUnknownFormatsBeforeTouchingAnyApp() async {
            do {
                try await OfficeBridge.iWorkExport(.pages, URL(fileURLWithPath: "/a.pages"), URL(fileURLWithPath: "/a.pdf"), format: "Evil; do shell script")
                Issue.record()
            } catch { #expect(error.localizedDescription.contains("Unknown")) }
        }

        @Test func saveAsIWorkNeedsTheApp() async {
            for app in OfficeApp.allCases where !app.isInstalled {
                do { try await OfficeBridge.saveAsIWork(app, URL(fileURLWithPath: "/a"), URL(fileURLWithPath: "/b")); Issue.record() }
                catch { #expect(error.localizedDescription.contains(app.name)) }
            }
        }
    }
}
