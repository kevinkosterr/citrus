import AppKit
import Testing
@testable import Citrus

extension Serial {
    final class ConverterRegistryTests: CitrusTestCase {
        @Test func everyKindButFolderAndOtherHasADedicatedConverter() {
            let expected: [FileKind: Any.Type] = [
                .image: ImageConverter.self, .audio: MediaConverter.self, .video: MediaConverter.self, .pdf: PDFConverter.self,
                .document: DocumentConverter.self, .slides: SlidesConverter.self, .spreadsheet: SpreadsheetConverter.self,
                .subtitle: SubtitleConverter.self, .archive: ArchiveConverter.self, .folder: ArchiveConverter.self, .other: ArchiveConverter.self,
            ]
            for (kind, type) in expected {
                let c = ConverterRegistry.all.first { $0.kinds.contains(kind) }
                #expect(c != nil, "\(kind)")
                #expect(Swift.type(of: c!) == type, "\(kind) → \(Swift.type(of: c!))")
            }
        }

        @Test func wheelItemsForOneFileMirrorTheConverterTargets() {
            let u = URL(fileURLWithPath: "/a.srt")
            #expect(ConverterRegistry.wheelItems(for: [u]).map(\.id) == ["vtt", "txt"])
            #expect(ConverterRegistry.wheelItems(for: [u]).map(\.title) == ["VTT", "TXT"])
            #expect(ConverterRegistry.wheelItems(for: [u])[1].subtitle == "text only")
        }

        @Test func wheelItemsForSeveralFilesOfferOnlySharedTargets() {
            let ids = ConverterRegistry.wheelItems(for: [URL(fileURLWithPath: "/a.jpg"), URL(fileURLWithPath: "/b.png")]).map(\.id)
            #expect(!ids.contains("jpg")); #expect(!ids.contains("png"))
            #expect(ids.contains("webp")); #expect(ids.contains("pdf"))
        }

        @Test func wheelItemsForEmptySelection() {
            let items = ConverterRegistry.wheelItems(for: [])
            #expect(items.count == 1)
            #expect(items[0].id == "none")
            #expect(items[0].disabledReason != nil)
        }

        @Test func wheelItemConvertsEveryFileOfTheFirstKindAndSkipsTheRest() async throws {
            let a = write("1\n00:00:01,000 --> 00:00:02,000\nA\n", "a.srt")
            let b = write("1\n00:00:01,000 --> 00:00:02,000\nB\n", "b.srt")
            let other = write("x", "c.txt")
            let item = ConverterRegistry.wheelItems(for: [a, b, other]).first { $0.id == "vtt" }!
            try await item.perform([a, b, other])
            #expect(exists(file("a.vtt"))); #expect(exists(file("b.vtt")))
            #expect(!exists(file("c.vtt")))
        }

        @Test func wheelBuilderDispatchesToTheRightRegistry() {
            let u = URL(fileURLWithPath: "/a.png")
            #expect(WheelBuilder.build(kind: .convert, urls: [u]).items.map(\.id) == ConverterRegistry.wheelItems(for: [u]).map(\.id))
            #expect(WheelBuilder.build(kind: .tools, urls: [u]).items.map(\.id) == ToolRegistry.wheelItems(for: [u]).map(\.id))
            #expect(WheelBuilder.build(kind: .actions, urls: [u]).items.map(\.id) == ActionRegistry.wheelItems(for: [u]).map(\.id))
            #expect(WheelBuilder.build(kind: .actions, urls: [u]).kind == .actions)
            #expect(WheelBuilder.build(kind: .actions, urls: [u]).urls == [u])
        }

        @Test func wheelKindsHaveTitlesAndSymbols() {
            #expect(WheelKind.convert.title == "Convert")
            #expect(WheelKind(rawValue: "tools") == .tools)
            for k in [WheelKind.convert, .tools, .actions, .devices] { #expect(!k.symbol.isEmpty) }
            #expect(WheelBuilder.build(kind: .devices, urls: [URL(fileURLWithPath: "/a")]).items.isEmpty)
        }
    }

    final class ActionRegistryTests: CitrusTestCase {
        @Test func actionsAreAlwaysAvailableWhateverIsDragged() {
            for u in [URL(fileURLWithPath: "/a.png"), dir, URL(fileURLWithPath: "/a.unknownthing")] {
                let items = ActionRegistry.wheelItems(for: [u])
                #expect(items.map(\.id) == ["airdrop", "localsend", "float", "copy", "move", "path", "terminal", "reveal", "trash"])
                #expect(items.allSatisfy { $0.disabledReason == nil })
            }
        }

        @Test func trashMovesFilesOutOfTheFolder() async throws {
            let a = write("bye", "bye.txt")
            try await ActionRegistry.wheelItems(for: [a]).first { $0.id == "trash" }!.perform([a])
            #expect(!exists(a))
        }

        @Test func copyPathPutsNewlineSeparatedPathsOnThePasteboard() async throws {
            let pb = NSPasteboard.general
            let saved = pb.string(forType: .string)
            defer { pb.clearContents(); if let saved { pb.setString(saved, forType: .string) } }
            let a = write("1", "one.txt"), b = write("2", "two.txt")
            try await ActionRegistry.wheelItems(for: [a, b]).first { $0.id == "path" }!.perform([a, b])
            #expect(pb.string(forType: .string) == a.path + "\n" + b.path)
        }
    }

    @MainActor
    struct WheelGeometryTests {
        func view(_ n: Int) -> WheelDropView {
            let model = WheelViewModel()
            model.load(WheelSpec(kind: .convert, items: (0..<n).map { i in WheelItem(id: "\(i)", title: "\(i)", symbol: "x") { _ in } }, urls: []))
            return WheelDropView(frame: NSRect(x: 0, y: 0, width: WheelPanel.size, height: WheelPanel.size), model: model)
        }

        @Test func sliceZeroIsAtTwelveOClockGoingClockwise() {
            let v = view(4)
            let c = WheelPanel.size / 2, r = (WheelGeometry.innerRadius + WheelGeometry.outerRadius) / 2
            #expect(v.sliceIndex(at: NSPoint(x: c, y: c - r)) == 0, "top (flipped view: y grows downwards)")
            #expect(v.sliceIndex(at: NSPoint(x: c + r, y: c)) == 1, "right")
            #expect(v.sliceIndex(at: NSPoint(x: c, y: c + r)) == 2, "bottom")
            #expect(v.sliceIndex(at: NSPoint(x: c - r, y: c)) == 3, "left")
        }

        @Test func hubAndOutsideAreNotSlices() {
            let v = view(6)
            let c = WheelPanel.size / 2
            #expect(v.sliceIndex(at: NSPoint(x: c, y: c)) == nil, "the hub cancels")
            #expect(v.sliceIndex(at: NSPoint(x: c, y: c - WheelGeometry.innerRadius + 1)) == nil)
            #expect(v.sliceIndex(at: NSPoint(x: c, y: c - WheelGeometry.outerRadius - 1)) == nil)
            #expect(v.sliceIndex(at: NSPoint(x: 1, y: 1)) == nil)
            #expect(view(0).sliceIndex(at: NSPoint(x: c, y: c - 100)) == nil)
        }

        @Test func sliceBoundariesAreHalfAStepEitherSideOfTheCentre() {
            let v = view(8)
            let c = WheelPanel.size / 2, r: CGFloat = 130
            func at(_ deg: Double) -> Int? {
                let a = (deg - 90) * .pi / 180
                return v.sliceIndex(at: NSPoint(x: c + cos(a) * r, y: c + sin(a) * r))
            }
            #expect(at(0) == 0); #expect(at(22) == 0); #expect(at(23) == 1)
            #expect(at(-22) == 0); #expect(at(-23) == 7)
            #expect(at(180) == 4); #expect(at(359) == 0)
        }

        @Test func pickRunsTheSliceOnceAndReportsDisabledOnes() {
            let model = WheelViewModel()
            var ran: [String] = []
            model.load(WheelSpec(kind: .tools, items: [
                WheelItem(id: "ok", title: "OK", symbol: "x") { _ in },
                WheelItem(id: "off", title: "Off", symbol: "x", disabledReason: "nope") { _ in },
            ], urls: []))
            let v = WheelDropView(frame: NSRect(x: 0, y: 0, width: WheelPanel.size, height: WheelPanel.size), model: model)
            v.onPick = { ran.append($0.id) }
            let c = WheelPanel.size / 2, r: CGFloat = 130
            #expect(v.pick(at: NSPoint(x: c, y: c - r)))
            #expect(ran == ["ok"])
            #expect(v.didHandleDrop)
            v.reset()
            #expect(!v.didHandleDrop)
            #expect(!v.pick(at: NSPoint(x: c, y: c + r)), "a disabled slice does nothing")
            #expect(ran == ["ok"])
            #expect(!v.pick(at: NSPoint(x: c, y: c)), "the hub does nothing")
        }

        @MainActor
        @Test func keyboardModeStepsWrapsAndPicksWithReturn() {
            let panel = WheelPanel()
            var picked: [String] = []
            let items = [
                WheelItem(id: "off", title: "Off", symbol: "x", disabledReason: "no") { _ in },
                WheelItem(id: "a", title: "A", symbol: "x") { _ in },
                WheelItem(id: "b", title: "B", symbol: "x") { _ in },
            ]
            panel.present(spec: WheelSpec(kind: .convert, items: items, urls: []), at: NSPoint(x: 500, y: 500), keyboard: true) { picked.append($0.id) }
            defer { panel.orderOut(nil) }
            #expect(panel.model.highlighted == 1, "starts on the first enabled slice")
            func key(_ code: UInt16, shift: Bool = false) {
                let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
                panel.keyDown(with: e)
            }
            key(124); #expect(panel.model.highlighted == 2)       // →
            key(124); #expect(panel.model.highlighted == 0)       // wraps
            key(123); #expect(panel.model.highlighted == 2)       // ← wraps back
            key(126); #expect(panel.model.highlighted == 1)       // ↑ = previous
            key(125); #expect(panel.model.highlighted == 2)       // ↓ = next
            key(36); #expect(picked == ["b"])                     // Return
            key(123); key(123); #expect(panel.model.highlighted == 0)
            key(36); #expect(picked == ["b"], "a disabled slice is not picked")
            var switched: [WheelKind] = []
            panel.onSwitch = { switched.append($0) }
            key(48); #expect(switched == [.tools])                // Tab
            key(48, shift: true); #expect(switched == [.tools, .actions], "Shift-Tab goes backwards")
            key(53); #expect(!panel.isVisible)                   // Escape
        }

        @MainActor
        @Test func nestedWheelSwapsItemsKeepsHighlightAndClosesOnce() async throws {
            let panel = WheelPanel()
            var picked: [String] = []
            var closed = 0
            var terminated = false
            let (stream, cont) = AsyncStream<[WheelItem]>.makeStream()
            cont.onTermination = { _ in terminated = true }
            panel.onClose = { closed += 1 }
            panel.present(spec: WheelSpec(kind: .actions, items: [WheelItem(id: "x", title: "X", symbol: "s") { _ in }], urls: []), at: NSPoint(x: 500, y: 500)) { _ in }
            // What WheelController.openNested does to the panel.
            panel.swap(spec: WheelSpec(kind: .devices, items: [], urls: [])) { picked.append($0.id) }
            panel.model.clickMode = true; panel.model.keyboardMode = true; panel.model.hubStatus = "Searching…"
            panel.makeKeyAndOrderFront(nil)
            #expect(panel.model.kind == .devices); #expect(panel.isVisible); #expect(panel.model.items.isEmpty)
            func dev(_ id: String) -> WheelItem { WheelItem(id: id, title: id, symbol: "iphone") { _ in } }
            panel.model.replaceItems([dev("a"), dev("b")])
            #expect(panel.model.items.map(\.id) == ["a", "b"])
            panel.model.highlighted = 1
            panel.model.replaceItems([dev("c"), dev("b"), dev("a")])
            #expect(panel.model.highlighted == 1, "still on b")
            panel.model.highlighted = 0
            panel.model.replaceItems([dev("b")])
            #expect(panel.model.highlighted == nil, "c went away")
            // A click on slice 0 picks it.
            let drop = panel.contentView as! WheelDropView
            let c = WheelPanel.size / 2, r: CGFloat = 130
            let p = drop.convert(NSPoint(x: c, y: c - r), to: nil)
            let up = NSEvent.mouseEvent(with: .leftMouseUp, location: p, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!
            drop.mouseUp(with: up)
            #expect(picked == ["b"])
            // Tab and modifiers do not switch wheels here.
            var switched = 0
            panel.onSwitch = { _ in switched += 1 }
            let tab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 48)!
            panel.keyDown(with: tab)
            #expect(switched == 0)
            // Escape closes once.
            let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53)!
            panel.keyDown(with: esc)
            #expect(!panel.isVisible); #expect(closed == 1)
            cont.finish()
            _ = stream
            #expect(terminated)
        }

        @MainActor
        @Test func controllerOpensNestedWheelsAndClosesThem() async throws {
            var closed = 0
            let (stream, cont) = AsyncStream<[WheelItem]>.makeStream()
            let item = WheelItem(id: "n", title: "N", symbol: "wifi", nested: { _ in stream }, onClose: { closed += 1 }) { _ in }
            let ctl = WheelController.shared
            ctl.showDevicesForDemo(urls: [], items: [], at: NSPoint(x: 400, y: 400))   // exercises the same path
            ctl.dismiss()
            ctl.show(kind: .actions, urls: [], at: NSPoint(x: 400, y: 400), keyboard: true)
            ctl.openNestedForTesting(item, urls: [])
            cont.yield([WheelItem(id: "d", title: "D", symbol: "iphone") { _ in }])
            for _ in 0..<100 where ctl.demoNestedItemIDs != ["d"] { try await Task.sleep(for: .milliseconds(20)) }
            #expect(ctl.demoNestedItemIDs == ["d"])
            ctl.dismiss()
            for _ in 0..<100 where closed != 1 { try await Task.sleep(for: .milliseconds(20)) }
            #expect(closed == 1)
            #expect(ctl.demoNestedItemIDs == nil, "nothing nested after dismiss")
            ctl.dismiss()
            #expect(closed == 1, "closing again does nothing")
        }

        @MainActor
        @Test func panelStaysOnScreen() {
            let panel = WheelPanel()
            panel.present(spec: WheelSpec(kind: .convert, items: [], urls: []), at: NSPoint(x: -1000, y: -1000)) { _ in }
            defer { panel.orderOut(nil) }
            let screen = NSScreen.screens.first { NSMouseInRect(NSPoint(x: -1000, y: -1000), $0.frame, false) } ?? NSScreen.main!
            #expect(screen.visibleFrame.contains(panel.frame), "\(panel.frame) within \(screen.visibleFrame)")
            #expect(panel.frame.size == NSSize(width: WheelPanel.size, height: WheelPanel.size))
        }
    }

    @MainActor
    struct WheelViewModelTests {
        @Test func loadReplacesEverythingAndClearsHighlight() {
            let m = WheelViewModel()
            m.highlighted = 3
            let u = URL(fileURLWithPath: "/a")
            m.load(WheelSpec(kind: .actions, items: [WheelItem(id: "x", title: "X", symbol: "s") { _ in }], urls: [u]))
            #expect(m.kind == .actions)
            #expect(m.items.map(\.id) == ["x"])
            #expect(m.urls == [u])
            #expect(m.highlighted == nil)
        }

        @Test func wheelItemDefaults() {
            let i = WheelItem(id: "a", title: "A", symbol: "s") { _ in }
            #expect(i.subtitle == nil); #expect(i.disabledReason == nil)
        }
    }

    @MainActor
    struct MenuBarIconTests {
        @Test func iconIsATemplateImageWithContent() {
            let img = MenuBarIcon.image
            #expect(img.isTemplate)
            #expect(img.size == NSSize(width: 22, height: 18))
            #expect(img.accessibilityDescription == "Citrus")
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 44, pixelsHigh: 36, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            img.draw(in: NSRect(x: 0, y: 0, width: 44, height: 36))
            NSGraphicsContext.restoreGraphicsState()
            var opaque = 0
            for y in 0..<36 { for x in 0..<44 where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 { opaque += 1 } }
            #expect(opaque > 100, "the wedge is drawn")
            #expect(opaque < 44 * 36 / 2, "and is not a filled square")
        }
    }
}
