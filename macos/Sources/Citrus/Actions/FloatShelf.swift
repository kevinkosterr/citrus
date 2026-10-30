import AppKit
import SwiftUI
import Combine

/// A floating shelf that holds files so you can drag them somewhere else later.
@MainActor
final class FloatShelf {
    static let shared = FloatShelf()
    private var panel: NSPanel?
    private let model = ShelfModel()

    func show(urls: [URL]) {
        for u in urls where !model.urls.contains(u) { model.urls.append(u) }
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 260, height: 200),
                            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel, .resizable, .fullSizeContentView],
                            backing: .buffered, defer: false)
            p.title = "Citrus Shelf"
            p.titlebarAppearsTransparent = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.isReleasedWhenClosed = false
            p.contentView = NSHostingView(rootView: ShelfView(model: model))
            if let screen = NSScreen.main {
                p.setFrameOrigin(NSPoint(x: screen.visibleFrame.maxX - 280, y: screen.visibleFrame.maxY - 240))
            }
            panel = p
        }
        panel?.orderFront(nil)
    }
}

final class ShelfModel: ObservableObject {
    @Published var urls: [URL] = []
}

struct ShelfView: View {
    @ObservedObject var model: ShelfModel

    var body: some View {
        VStack(spacing: 0) {
            if model.urls.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray.and.arrow.down").font(.title)
                    Text("Drop files here").font(.callout)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(model.urls, id: \.self) { u in
                            HStack(spacing: 8) {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable().frame(width: 22, height: 22)
                                Text(u.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Button { model.urls.removeAll { $0 == u } } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary)
                            }
                            .padding(6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                            .onDrag { NSItemProvider(contentsOf: u) ?? NSItemProvider() }
                        }
                    }
                    .padding(8)
                }
                HStack {
                    Button("Drag all") {}
                        .onDrag { NSItemProvider(contentsOf: model.urls[0]) ?? NSItemProvider() }
                        .hidden()
                    Spacer()
                    Button("Clear") { model.urls.removeAll() }.controlSize(.small)
                }
                .padding(8)
            }
        }
        .frame(minWidth: 220, minHeight: 140)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for p in providers {
                p.loadItem(forTypeIdentifier: "public.file-url") { item, _ in
                    guard let data = item as? Data, let u = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    DispatchQueue.main.async { if !model.urls.contains(u) { model.urls.append(u) } }
                }
            }
            return true
        }
    }
}
