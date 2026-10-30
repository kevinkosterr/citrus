import AppKit

/// Paginates rich text onto US Letter pages.
enum PDFWriter {
    static func write(_ attr: NSAttributedString, to url: URL) throws {
        let page = CGRect(x: 0, y: 0, width: 612, height: 792)
        let inset: CGFloat = 54
        let textRect = page.insetBy(dx: inset, dy: inset)
        let storage = NSTextStorage(attributedString: attr)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        guard let consumer = CGDataConsumer(url: url as CFURL), let ctx = CGContext(consumer: consumer, mediaBox: nil, nil) else { throw ConvertError("Cannot create PDF") }
        var glyphIndex = 0
        var containers: [NSTextContainer] = []
        repeat {
            let tc = NSTextContainer(size: textRect.size)
            layout.addTextContainer(tc)
            containers.append(tc)
            glyphIndex = NSMaxRange(layout.glyphRange(for: tc))
        } while glyphIndex < layout.numberOfGlyphs && containers.count < 2000
        for tc in containers {
            var box = page
            ctx.beginPage(mediaBox: &box)
            let ns = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ns
            // Flip so text draws top-down.
            ctx.translateBy(x: 0, y: page.height)
            ctx.scaleBy(x: 1, y: -1)
            let range = layout.glyphRange(for: tc)
            layout.drawBackground(forGlyphRange: range, at: textRect.origin)
            layout.drawGlyphs(forGlyphRange: range, at: textRect.origin)
            NSGraphicsContext.restoreGraphicsState()
            ctx.endPage()
        }
        ctx.closePDF()
    }
}
