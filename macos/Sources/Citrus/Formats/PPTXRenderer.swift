import AppKit
import Foundation

/// Renders a PowerPoint (.pptx) deck to PDF with no help from any office app. Covers what most
/// decks are made of: text boxes and placeholders (with positions inherited from the layout and
/// master), pictures, simple shape fills, tables and solid backgrounds. Charts, SmartArt and
/// vector metafiles are skipped.
enum PPTXRenderer {
    static let emuPerPoint: CGFloat = 12700

    static func pdf(for url: URL, progress: Progress = { _ in }) throws -> URL {
        let tmp = try OutputLocation.tempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", url.path, tmp.path]
        unzip.standardError = FileHandle.nullDevice
        try unzip.run(); unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else { throw ConvertError("Could not unpack \(url.lastPathComponent)") }

        let deck = try Deck(root: tmp)
        let out = try OutputLocation.tempDir().appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".pdf")
        guard let consumer = CGDataConsumer(url: out as CFURL), let ctx = CGContext(consumer: consumer, mediaBox: nil, nil) else { throw ConvertError("Cannot create PDF") }
        let size = deck.slideSize
        for (i, slideURL) in deck.slides.enumerated() {
            var box = CGRect(origin: .zero, size: size)
            ctx.beginPage(mediaBox: &box)
            // PowerPoint's origin is top-left; flip once so every EMU coordinate maps directly.
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: 1, y: -1)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fill(box)
            let ns = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ns
            var painter = SlidePainter(deck: deck, ctx: ctx)
            painter.paint(slideURL)
            NSGraphicsContext.restoreGraphicsState()
            ctx.endPage()
            progress(Double(i + 1) / Double(deck.slides.count))
        }
        ctx.closePDF()
        return out
    }

    // MARK: Package

    final class Deck {
        let root: URL
        let slideSize: CGSize
        let slides: [URL]
        var theme: [String: NSColor] = [:]

        init(root: URL) throws {
            self.root = root
            let presURL = root.appendingPathComponent("ppt/presentation.xml")
            guard let pres = try? XMLDocument(contentsOf: presURL, options: []), let presRoot = pres.rootElement() else { throw ConvertError("Not a PowerPoint deck") }
            let sz = presRoot.first("p:sldSz")
            slideSize = CGSize(width: (sz?.emu("cx") ?? 9144000) / emuPerPoint, height: (sz?.emu("cy") ?? 6858000) / emuPerPoint)
            let rels = Deck.rels(for: presURL)
            slides = (presRoot.first("p:sldIdLst")?.elements(forName: "p:sldId") ?? []).compactMap { el in
                el.attribute(forName: "r:id")?.stringValue.flatMap { rels[$0] }
            }
            guard !slides.isEmpty else { throw ConvertError("The deck has no slides") }
            let themeURL = rels.values.first { $0.path.contains("/theme/") } ?? root.appendingPathComponent("ppt/theme/theme1.xml")
            if let t = try? XMLDocument(contentsOf: themeURL, options: []), let scheme = t.rootElement()?.first("a:themeElements")?.first("a:clrScheme") {
                for child in scheme.children ?? [] {
                    guard let el = child as? XMLElement, let name = el.name?.split(separator: ":").last.map(String.init) else { continue }
                    if let c = Deck.color(in: el, theme: [:]) { theme[name] = c }
                }
            }
            theme["bg1"] = theme["bg1"] ?? theme["lt1"]; theme["tx1"] = theme["tx1"] ?? theme["dk1"]
            theme["bg2"] = theme["bg2"] ?? theme["lt2"]; theme["tx2"] = theme["tx2"] ?? theme["dk2"]
        }

        /// Relationship id → absolute URL of the target part.
        static func rels(for part: URL) -> [String: URL] {
            let dir = part.deletingLastPathComponent()
            let relsURL = dir.appendingPathComponent("_rels").appendingPathComponent(part.lastPathComponent + ".rels")
            guard let doc = try? XMLDocument(contentsOf: relsURL, options: []), let root = doc.rootElement() else { return [:] }
            var map: [String: URL] = [:]
            for r in root.elements(forName: "Relationship") {
                guard let id = r.attribute(forName: "Id")?.stringValue, let target = r.attribute(forName: "Target")?.stringValue,
                      r.attribute(forName: "TargetMode")?.stringValue != "External" else { continue }
                map[id] = URL(fileURLWithPath: target, relativeTo: dir).standardizedFileURL
            }
            return map
        }

        /// First colour child of a fill-ish element: srgbClr, schemeClr, sysClr or prstClr.
        static func color(in el: XMLElement, theme: [String: NSColor]) -> NSColor? {
            for child in el.children ?? [] {
                guard let c = child as? XMLElement, let name = c.name else { continue }
                var base: NSColor?
                switch name {
                case "a:srgbClr": base = c.attribute(forName: "val")?.stringValue.flatMap(NSColor.hex)
                case "a:sysClr": base = c.attribute(forName: "lastClr")?.stringValue.flatMap(NSColor.hex)
                case "a:schemeClr": base = c.attribute(forName: "val")?.stringValue.flatMap { theme[$0] }
                case "a:prstClr": base = c.attribute(forName: "val")?.stringValue == "white" ? .white : .black
                default: continue
                }
                guard var col = base else { return nil }
                // lumMod / lumOff tints are common for theme colours; approximate them in HSB.
                let mod = c.first("a:lumMod")?.attribute(forName: "val")?.stringValue.flatMap(Double.init).map { $0 / 100000 } ?? 1
                let off = c.first("a:lumOff")?.attribute(forName: "val")?.stringValue.flatMap(Double.init).map { $0 / 100000 } ?? 0
                if mod != 1 || off != 0, let rgb = col.usingColorSpace(.deviceRGB) {
                    let b = min(1, max(0, rgb.brightnessComponent * mod + off))
                    col = NSColor(hue: rgb.hueComponent, saturation: rgb.saturationComponent * (off > 0 ? 1 - off : 1), brightness: b, alpha: 1)
                }
                if let a = c.first("a:alpha")?.attribute(forName: "val")?.stringValue.flatMap(Double.init) { col = col.withAlphaComponent(a / 100000) }
                return col
            }
            return nil
        }
    }

    // MARK: Painting one slide

    struct SlidePainter {
        let deck: Deck
        let ctx: CGContext
        /// Placeholder shapes of the layout and master, for position and style inheritance.
        private var inherited: [XMLElement] = []
        private var rels: [String: URL] = [:]

        init(deck: Deck, ctx: CGContext) { self.deck = deck; self.ctx = ctx }

        mutating func paint(_ slideURL: URL) {
            guard let doc = try? XMLDocument(contentsOf: slideURL, options: []), let root = doc.rootElement() else { return }
            rels = Deck.rels(for: slideURL)
            var layoutRoot: XMLElement?, masterRoot: XMLElement?, masterRels: [String: URL] = [:], layoutRels: [String: URL] = [:]
            if let layoutURL = rels.values.first(where: { $0.path.contains("/slideLayouts/") }), let l = try? XMLDocument(contentsOf: layoutURL, options: []) {
                layoutRoot = l.rootElement(); layoutRels = Deck.rels(for: layoutURL)
                if let masterURL = layoutRels.values.first(where: { $0.path.contains("/slideMasters/") }), let m = try? XMLDocument(contentsOf: masterURL, options: []) {
                    masterRoot = m.rootElement(); masterRels = Deck.rels(for: masterURL)
                }
            }
            inherited = (layoutRoot?.first("p:cSld")?.first("p:spTree")?.elements(forName: "p:sp") ?? []) + (masterRoot?.first("p:cSld")?.first("p:spTree")?.elements(forName: "p:sp") ?? [])

            // Background: slide's own, else layout's, else master's.
            let bgOwner = [root, layoutRoot, masterRoot].compactMap { $0?.first("p:cSld")?.first("p:bg") }.first
            if let fill = bgOwner?.first("p:bgPr")?.first("a:solidFill"), let c = Deck.color(in: fill, theme: deck.theme) {
                ctx.setFillColor(c.cgColor); ctx.fill(CGRect(origin: .zero, size: deck.slideSize))
            } else if let ref = bgOwner?.first("p:bgRef"), let c = Deck.color(in: ref, theme: deck.theme) {
                ctx.setFillColor(c.cgColor); ctx.fill(CGRect(origin: .zero, size: deck.slideSize))
            }
            // Master and layout decorations (logos, lines) unless the slide hides them.
            if root.attribute(forName: "showMasterSp")?.stringValue != "0" {
                if let tree = masterRoot?.first("p:cSld")?.first("p:spTree") { let saved = rels; rels = masterRels; paintTree(tree, transform: .identity, decorationsOnly: true); rels = saved }
                if let tree = layoutRoot?.first("p:cSld")?.first("p:spTree") { let saved = rels; rels = layoutRels; paintTree(tree, transform: .identity, decorationsOnly: true); rels = saved }
            }
            if let tree = root.first("p:cSld")?.first("p:spTree") { paintTree(tree, transform: .identity, decorationsOnly: false) }
        }

        /// - Parameter decorationsOnly: for layout/master trees, draw pictures and plain shapes but no placeholders.
        private func paintTree(_ tree: XMLElement, transform: CGAffineTransform, decorationsOnly: Bool) {
            for child in tree.children ?? [] {
                guard let el = child as? XMLElement else { continue }
                switch el.name {
                case "p:sp":
                    let isPlaceholder = el.first("p:nvSpPr")?.first("p:nvPr")?.first("p:ph") != nil
                    if decorationsOnly && isPlaceholder { continue }
                    paintShape(el, transform: transform)
                case "p:pic":
                    if decorationsOnly, el.first("p:nvPicPr")?.first("p:nvPr")?.first("p:ph") != nil { continue }
                    paintPicture(el, transform: transform)
                case "p:grpSp":
                    guard let xfrm = el.first("p:grpSpPr")?.first("a:xfrm") else { continue }
                    let off = xfrm.first("a:off"), ext = xfrm.first("a:ext"), chOff = xfrm.first("a:chOff"), chExt = xfrm.first("a:chExt")
                    let sx = (chExt?.emu("cx") ?? 1) > 0 ? (ext?.emu("cx") ?? 1) / (chExt?.emu("cx") ?? 1) : 1
                    let sy = (chExt?.emu("cy") ?? 1) > 0 ? (ext?.emu("cy") ?? 1) / (chExt?.emu("cy") ?? 1) : 1
                    var t = CGAffineTransform(translationX: off?.emu("x") ?? 0, y: off?.emu("y") ?? 0)
                    t = t.scaledBy(x: sx, y: sy).translatedBy(x: -(chOff?.emu("x") ?? 0), y: -(chOff?.emu("y") ?? 0))
                    paintTree(el, transform: t.concatenating(transform), decorationsOnly: decorationsOnly)
                case "p:graphicFrame":
                    if decorationsOnly { continue }
                    paintGraphicFrame(el, transform: transform)
                default: continue
                }
            }
        }

        // MARK: Shapes

        private func placeholder(of el: XMLElement) -> (type: String, idx: String?)? {
            guard let ph = el.first("p:nvSpPr")?.first("p:nvPr")?.first("p:ph") ?? el.first("p:nvPicPr")?.first("p:nvPr")?.first("p:ph") else { return nil }
            return (ph.attribute(forName: "type")?.stringValue ?? "body", ph.attribute(forName: "idx")?.stringValue)
        }

        /// The layout/master shape this placeholder inherits from, matched by idx first, then by type.
        private func template(for el: XMLElement) -> XMLElement? {
            guard let ph = placeholder(of: el) else { return nil }
            func matches(_ cand: XMLElement, byIdx: Bool) -> Bool {
                guard let c = placeholder(of: cand) else { return false }
                if byIdx { return ph.idx != nil && c.idx == ph.idx }
                let a = ph.type == "ctrTitle" ? "title" : ph.type, b = c.type == "ctrTitle" ? "title" : c.type
                return a == b
            }
            return inherited.first { matches($0, byIdx: true) } ?? inherited.first { matches($0, byIdx: false) }
        }

        private func frame(of el: XMLElement, transform: CGAffineTransform) -> (rect: CGRect, rotation: CGFloat)? {
            var xfrm = el.first("p:spPr")?.first("a:xfrm") ?? el.first("p:xfrm")
            if xfrm == nil, let t = template(for: el) { xfrm = t.first("p:spPr")?.first("a:xfrm") }
            guard let xfrm, let off = xfrm.first("a:off"), let ext = xfrm.first("a:ext") else { return nil }
            let r = CGRect(x: off.emu("x") ?? 0, y: off.emu("y") ?? 0, width: ext.emu("cx") ?? 0, height: ext.emu("cy") ?? 0).applying(transform)
            let rot = (xfrm.attribute(forName: "rot")?.stringValue.flatMap(Double.init) ?? 0) / 60000
            return (CGRect(x: r.minX / emuPerPoint, y: r.minY / emuPerPoint, width: r.width / emuPerPoint, height: r.height / emuPerPoint), CGFloat(rot))
        }

        private func withRotation(_ rot: CGFloat, around rect: CGRect, _ body: () -> Void) {
            guard rot != 0 else { body(); return }
            ctx.saveGState()
            ctx.translateBy(x: rect.midX, y: rect.midY)
            ctx.rotate(by: rot * .pi / 180)
            ctx.translateBy(x: -rect.midX, y: -rect.midY)
            body()
            ctx.restoreGState()
        }

        private func paintShape(_ el: XMLElement, transform: CGAffineTransform) {
            guard let (rect, rot) = frame(of: el, transform: transform) else { return }
            let spPr = el.first("p:spPr")
            let geom = spPr?.first("a:prstGeom")?.attribute(forName: "prst")?.stringValue ?? "rect"
            withRotation(rot, around: rect) {
                let path = CGMutablePath()
                switch geom {
                case "ellipse": path.addEllipse(in: rect)
                case "roundRect": path.addRoundedRect(in: rect, cornerWidth: min(rect.width, rect.height) * 0.17, cornerHeight: min(rect.width, rect.height) * 0.17)
                case "line", "straightConnector1":
                    path.move(to: CGPoint(x: rect.minX, y: rect.minY)); path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                default: path.addRect(rect)
                }
                if let fill = spPr?.first("a:solidFill"), let c = Deck.color(in: fill, theme: deck.theme) {
                    ctx.setFillColor(c.cgColor); ctx.addPath(path); ctx.fillPath()
                } else if let grad = spPr?.first("a:gradFill")?.first("a:gsLst")?.first("a:gs"), let c = Deck.color(in: grad, theme: deck.theme) {
                    ctx.setFillColor(c.cgColor); ctx.addPath(path); ctx.fillPath()
                }
                if let ln = spPr?.first("a:ln"), ln.first("a:noFill") == nil, let fill = ln.first("a:solidFill"), let c = Deck.color(in: fill, theme: deck.theme) {
                    ctx.setStrokeColor(c.cgColor)
                    ctx.setLineWidth((ln.emu("w") ?? 9525) / emuPerPoint)
                    ctx.addPath(path); ctx.strokePath()
                }
                if let body = el.first("p:txBody") { paintText(body, in: rect, shape: el) }
            }
        }

        private func paintPicture(_ el: XMLElement, transform: CGAffineTransform) {
            guard let (rect, rot) = frame(of: el, transform: transform),
                  let embed = el.first("p:blipFill")?.first("a:blip")?.attribute(forName: "r:embed")?.stringValue,
                  let url = rels[embed] else { return }
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
            withRotation(rot, around: rect) {
                ctx.saveGState()
                ctx.translateBy(x: 0, y: rect.midY * 2)
                ctx.scaleBy(x: 1, y: -1)
                ctx.draw(img, in: rect)
                ctx.restoreGState()
            }
        }

        private func paintGraphicFrame(_ el: XMLElement, transform: CGAffineTransform) {
            guard let (rect, _) = frame(of: el, transform: transform) else { return }
            guard let tbl = el.first("a:graphic")?.first("a:graphicData")?.first("a:tbl") else { return }
            let cols = (tbl.first("a:tblGrid")?.elements(forName: "a:gridCol") ?? []).map { ($0.emu("w") ?? 0) / emuPerPoint }
            var y = rect.minY
            for tr in tbl.elements(forName: "a:tr") {
                let h = (tr.emu("h") ?? 0) / emuPerPoint
                var x = rect.minX
                for (ci, tc) in tr.elements(forName: "a:tc").enumerated() {
                    let w = ci < cols.count ? cols[ci] : rect.width / CGFloat(max(1, cols.count))
                    let cell = CGRect(x: x, y: y, width: w, height: h)
                    if let fill = tc.first("a:tcPr")?.first("a:solidFill"), let c = Deck.color(in: fill, theme: deck.theme) {
                        ctx.setFillColor(c.cgColor); ctx.fill(cell)
                    }
                    ctx.setStrokeColor(NSColor.gray.withAlphaComponent(0.6).cgColor); ctx.setLineWidth(0.5); ctx.stroke(cell)
                    if let body = tc.first("a:txBody") { paintText(body, in: cell, shape: nil, defaultSize: 14) }
                    x += w
                }
                y += h
            }
        }

        // MARK: Text

        private func paintText(_ body: XMLElement, in rect: CGRect, shape: XMLElement?, defaultSize: CGFloat? = nil) {
            let ph = shape.flatMap(placeholder(of:))
            let isTitle = ["title", "ctrTitle"].contains(ph?.type ?? "")
            let baseSize: CGFloat = defaultSize ?? (isTitle ? 44 : ph?.type == "subTitle" ? 24 : 18)
            let bodyPr = body.first("a:bodyPr")
            let inheritedBodyPr = shape.flatMap(template(for:))?.first("p:txBody")?.first("a:bodyPr")
            let fontScale = (bodyPr?.first("a:normAutofit")?.attribute(forName: "fontScale")?.stringValue.flatMap(Double.init) ?? 100000) / 100000
            let bullets = ph != nil && !isTitle && ph?.type != "subTitle"

            let text = NSMutableAttributedString()
            for para in body.elements(forName: "a:p") {
                let pPr = para.first("a:pPr")
                let level = Int(pPr?.attribute(forName: "lvl")?.stringValue ?? "0") ?? 0
                let style = NSMutableParagraphStyle()
                switch pPr?.attribute(forName: "algn")?.stringValue ?? (isTitle ? inheritedAlign(shape) : "l") {
                case "ctr": style.alignment = .center
                case "r": style.alignment = .right
                case "just": style.alignment = .justified
                default: style.alignment = .left
                }
                style.paragraphSpacing = 4
                style.firstLineHeadIndent = CGFloat(level) * 24
                style.headIndent = CGFloat(level) * 24
                var line = NSMutableAttributedString()
                var runSize: CGFloat = baseSize
                for child in para.children ?? [] {
                    guard let r = child as? XMLElement else { continue }
                    switch r.name {
                    case "a:r", "a:fld":
                        let t = r.first("a:t")?.stringValue ?? ""
                        let rPr = r.first("a:rPr")
                        let sz = rPr?.attribute(forName: "sz")?.stringValue.flatMap(Double.init).map { CGFloat($0) / 100 } ?? baseSize
                        runSize = sz
                        var font = NSFont.systemFont(ofSize: sz * fontScale)
                        if let face = rPr?.first("a:latin")?.attribute(forName: "typeface")?.stringValue, !face.hasPrefix("+"), let f = NSFont(name: face, size: sz * fontScale) { font = f }
                        var traits: NSFontDescriptor.SymbolicTraits = []
                        if rPr?.attribute(forName: "b")?.stringValue == "1" { traits.insert(.bold) }
                        if rPr?.attribute(forName: "i")?.stringValue == "1" { traits.insert(.italic) }
                        if !traits.isEmpty, let f = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: font.pointSize) { font = f }
                        var attrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: style]
                        attrs[.foregroundColor] = rPr?.first("a:solidFill").flatMap { Deck.color(in: $0, theme: deck.theme) } ?? defaultTextColor(shape)
                        if rPr?.attribute(forName: "u")?.stringValue == "sng" { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                        line.append(NSAttributedString(string: t, attributes: attrs))
                    case "a:br":
                        line.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: style]))
                    default: continue
                    }
                }
                let hasBullet: Bool = {
                    if pPr?.first("a:buNone") != nil { return false }
                    if pPr?.first("a:buChar") != nil || pPr?.first("a:buAutoNum") != nil { return true }
                    return bullets && line.length > 0
                }()
                if hasBullet {
                    let ch = pPr?.first("a:buChar")?.attribute(forName: "char")?.stringValue ?? "•"
                    let bulletFont = NSFont.systemFont(ofSize: runSize * fontScale)
                    style.firstLineHeadIndent = CGFloat(level) * 24
                    style.headIndent = CGFloat(level) * 24 + 18
                    line.insert(NSAttributedString(string: ch + "  ", attributes: [.font: bulletFont, .paragraphStyle: style, .foregroundColor: defaultTextColor(shape)]), at: 0)
                    line = NSMutableAttributedString(attributedString: line)
                }
                if line.length == 0 { line.append(NSAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: baseSize * fontScale), .paragraphStyle: style])) }
                if text.length > 0 { text.append(NSAttributedString(string: "\n")) }
                text.append(line)
            }
            guard text.length > 0 else { return }

            let lIns = (bodyPr?.emu("lIns") ?? inheritedBodyPr?.emu("lIns") ?? 91440) / emuPerPoint
            let rIns = (bodyPr?.emu("rIns") ?? inheritedBodyPr?.emu("rIns") ?? 91440) / emuPerPoint
            let tIns = (bodyPr?.emu("tIns") ?? inheritedBodyPr?.emu("tIns") ?? 45720) / emuPerPoint
            let bIns = (bodyPr?.emu("bIns") ?? inheritedBodyPr?.emu("bIns") ?? 45720) / emuPerPoint
            var box = CGRect(x: rect.minX + lIns, y: rect.minY + tIns, width: max(1, rect.width - lIns - rIns), height: max(1, rect.height - tIns - bIns))
            let anchor = bodyPr?.attribute(forName: "anchor")?.stringValue ?? inheritedBodyPr?.attribute(forName: "anchor")?.stringValue ?? (isTitle ? "ctr" : "t")
            let needed = text.boundingRect(with: CGSize(width: box.width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading]).height
            if anchor == "ctr" { box.origin.y += max(0, (box.height - needed) / 2) }
            else if anchor == "b" { box.origin.y += max(0, box.height - needed) }
            box.size.height = max(box.height, needed)
            text.draw(with: box, options: [.usesLineFragmentOrigin, .usesFontLeading])
        }

        private func inheritedAlign(_ shape: XMLElement?) -> String {
            shape.flatMap(template(for:))?.first("p:txBody")?.first("a:lstStyle")?.first("a:lvl1pPr")?.attribute(forName: "algn")?.stringValue ?? "l"
        }

        /// Black unless the shape has a dark fill, in which case white reads better.
        private func defaultTextColor(_ shape: XMLElement?) -> NSColor {
            if let fill = shape?.first("p:spPr")?.first("a:solidFill"), let c = Deck.color(in: fill, theme: deck.theme)?.usingColorSpace(.deviceRGB), c.brightnessComponent < 0.5, c.alphaComponent > 0.5 { return .white }
            return deck.theme["tx1"] ?? .black
        }
    }
}

private extension XMLElement {
    func first(_ name: String) -> XMLElement? { elements(forName: name).first }
    func emu(_ attr: String) -> CGFloat? { attribute(forName: attr)?.stringValue.flatMap(Double.init).map { CGFloat($0) } }
}

private extension NSColor {
    static func hex(_ s: String) -> NSColor? {
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        return NSColor(red: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255, blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }
}
