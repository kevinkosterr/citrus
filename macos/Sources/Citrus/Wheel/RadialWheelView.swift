import SwiftUI
import Combine

final class WheelViewModel: ObservableObject {
    @Published var items: [WheelItem] = []
    @Published var kind: WheelKind = .convert
    @Published var highlighted: Int?
    @Published var urls: [URL] = []
    @Published var keyboardMode = false
    /// Set while `--demo` renders to a PNG: Liquid Glass samples the screen behind the window,
    /// so an offscreen render of it comes out empty and the frosted material is drawn instead.
    @Published var snapshotting = false
    /// A nested wheel is picked by clicking: the drag that opened the first wheel has ended.
    @Published var clickMode = false
    /// Shown in the hub while a nested wheel has no slices yet ("Searching…").
    @Published var hubStatus: String?
    /// False for the moment before the wheel grows in; WheelPanel animates it to true.
    @Published var revealed = true

    func load(_ spec: WheelSpec) {
        items = spec.items
        kind = spec.kind
        urls = spec.urls
        highlighted = nil
    }

    /// Swaps the slices and keeps the highlight on the same item, wherever it moved to.
    func replaceItems(_ new: [WheelItem]) {
        let id = highlighted.flatMap { $0 < items.count ? items[$0].id : nil }
        items = new
        highlighted = id.flatMap { id in new.firstIndex { $0.id == id } }
    }
}

struct RadialWheelView: View {
    @ObservedObject var model: WheelViewModel

    var body: some View {
        GeometryReader { geo in
            let c = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let n = max(model.items.count, 1)
            let step = 360.0 / Double(n)
            ZStack {
                backdrop
                    .frame(width: WheelGeometry.outerRadius * 2, height: WheelGeometry.outerRadius * 2)

                ForEach(Array(model.items.enumerated()), id: \.element.id) { i, item in
                    let start = Angle(degrees: -90 - step / 2 + Double(i) * step)
                    let end = Angle(degrees: start.degrees + step)
                    let isOn = model.highlighted == i
                    slice(start: start, end: end, c: c)
                        .fill(isOn ? Color(model.kind.tint) : Color.primary.opacity(0.001))
                        .overlay(slice(start: start, end: end, c: c).stroke(Color.primary.opacity(0.08), lineWidth: 1))
                        .animation(.easeOut(duration: 0.12), value: isOn)
                    let mid = Angle(degrees: start.degrees + step / 2)
                    let r = (WheelGeometry.innerRadius + WheelGeometry.outerRadius) / 2
                    let pos = CGPoint(x: c.x + cos(mid.radians) * r, y: c.y + sin(mid.radians) * r)
                    VStack(spacing: 3) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 20, weight: .medium))
                        Text(item.title)
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                        if let s = item.subtitle {
                            Text(s).font(.system(size: 9)).opacity(0.7)
                        }
                    }
                    .foregroundStyle(isOn ? Color(CitrusColor.onAccent) : (item.disabledReason == nil ? Color.primary : Color.secondary.opacity(0.5)))
                    .multilineTextAlignment(.center)
                    .frame(width: 84)
                    .opacity(model.revealed ? 1 : 0)
                    .scaleEffect(model.revealed || !grows ? 1 : 0.6)
                    // The labels follow the ring in one at a time, clockwise from the top.
                    .animation(model.revealed ? .spring(duration: 0.4, bounce: 0.35).delay(0.07 + Double(i) * 0.025) : nil, value: model.revealed)
                    .position(pos)
                    .allowsHitTesting(false)
                }

                // hub
                Circle()
                    .fill(Color(model.kind.tint))
                    .frame(width: WheelGeometry.innerRadius * 2 - 8, height: WheelGeometry.innerRadius * 2 - 8)
                    .overlay(hub)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            // Grows out of the cursor and untwists from the logo's 12° tilt. Hiding is instant,
            // so the next wheel starts small again.
            .scaleEffect(model.revealed || !grows ? 1 : 0.4)
            .rotationEffect(.degrees(model.revealed || !grows ? 0 : -12))
            .opacity(model.revealed ? 1 : 0)
            .animation(model.revealed ? .spring(duration: 0.38, bounce: 0.3) : nil, value: model.revealed)
        }
        .allowsHitTesting(false)
    }

    /// With Reduce Motion on, the wheel only fades in.
    private var grows: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Liquid Glass ring on macOS 26 and later; the frosted material it replaced on older systems.
    /// No SwiftUI shadow here: it renders the backdrop offscreen, which samples the whole square
    /// frame instead of the circle. WheelPanel casts the window shadow, which follows the alpha.
    @ViewBuilder private var backdrop: some View {
        if #available(macOS 26.0, *), !model.snapshotting {
            Color.clear
                .glassEffect(.regular, in: Circle())
                .clipShape(Circle())
        } else {
            Circle()
                .fill(.ultraThinMaterial)
        }
    }

    private var hub: some View {
        VStack(spacing: 2) {
            if let first = model.urls.first {
                Image(nsImage: NSWorkspace.shared.icon(forFile: first.path))
                    .resizable().frame(width: 36, height: 36)
                Text(model.urls.count > 1 ? "\(model.urls.count) items" : first.lastPathComponent)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1).truncationMode(.middle)
                    .frame(width: 100)
            }
            HStack(spacing: 3) {
                Image(systemName: model.kind.symbol).font(.system(size: 8, weight: .bold))
                Text(model.kind.title.uppercased())
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .tracking(1.5)
            }
            .opacity(0.85)
            if model.items.isEmpty, let status = model.hubStatus {
                HStack(spacing: 4) {
                    if status.hasSuffix("…") { ProgressView().controlSize(.mini) }
                    Text(status).font(.system(size: 9, weight: .medium))
                }
                .padding(.top, 2)
            } else if model.clickMode {
                Text("click a device · esc cancel")
                    .font(.system(size: 8, weight: .medium))
                    .opacity(0.7)
            } else if model.keyboardMode {
                Text("← → choose · ⏎ apply")
                    .font(.system(size: 8, weight: .medium))
                    .opacity(0.7)
            }
        }
        .foregroundStyle(Color(CitrusColor.onAccent))
        .padding(.horizontal, 6)
    }

    private func slice(start: Angle, end: Angle, c: CGPoint) -> Path {
        var p = Path()
        p.addArc(center: c, radius: WheelGeometry.outerRadius - 2, startAngle: start, endAngle: end, clockwise: false)
        p.addArc(center: c, radius: WheelGeometry.innerRadius, startAngle: end, endAngle: start, clockwise: true)
        p.closeSubpath()
        return p
    }
}
