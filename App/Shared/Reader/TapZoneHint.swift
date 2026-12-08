import ReaderLayout
import SwiftUI

/// Where to tap: shown once, the first time a book opens on a touch screen, and again from Settings, Reading. The
/// zones come from the reader's own tap map (`TapZones`), the same one a tap goes through, so the picture never
/// differs from what a tap does. Neighbouring zones with the same action read as one area.
struct TapZoneHint: View {
    let zones: TapZones
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    /// Whether the hint was seen and closed; set only when the reader closes it, so a hint cut short comes back.
    static let seenKey = "reader.tapHintSeen"

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let areas = TapZoneAreas(actions: displayed)
            ZStack {
                Color.black.opacity(0.45)
                // Lines only between zones that do different things.
                Path { path in
                    for line in areas.borders(in: size) {
                        path.move(to: line.from)
                        path.addLine(to: line.to)
                    }
                }
                .stroke(.white.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [6, 5]))
                ForEach(areas.areas, id: \.self) { area in
                    let action = displayed[area.first!]
                    if action != .none {
                        // No wider than a zone, so labels of zones side by side never meet.
                        ZoneLabel(action: action)
                            .frame(maxWidth: max(size.width / 3 - 12, 60))
                            .position(areas.centre(of: area, in: size))
                            .accessibilityElement(children: .combine)
                    }
                }
                VStack {
                    Spacer()
                    Button("Got It") { close() }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .padding(.bottom, 24)
                }
            }
            .frame(width: size.width, height: size.height)
        }
        .contentShape(Rectangle())
        // Any tap closes the hint and goes no further: it never turns a page.
        .onTapGesture { close() }
        .opacity(shown ? 1 : 0)
        .onAppear {
            if reduceMotion { shown = true } else { withAnimation(.easeOut(duration: 0.25)) { shown = true } }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tap zones")
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { close() }
    }

    /// The actions as a tap meets them: the centre shows the controls when no zone does.
    private var displayed: [TapAction] {
        var actions = zones.actions
        if !actions.contains(.controls), actions.indices.contains(TapGrid.centre) { actions[TapGrid.centre] = .controls }
        return actions
    }

    private func close() {
        UserDefaults.standard.set(true, forKey: Self.seenKey)
        if reduceMotion {
            dismiss()
        } else {
            withAnimation(.easeIn(duration: 0.2)) { shown = false } completion: { dismiss() }
        }
    }
}

/// One action's name and symbol on glass, the size of the text.
private struct ZoneLabel: View {
    let action: TapAction

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: action.systemImage)
                .font(.title2.weight(.semibold))
                .accessibilityHidden(true)
            Text(action.label)
                .font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .minimumScaleFactor(0.8)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// The nine zones grouped into areas of the same action that touch side by side, for drawing.
struct TapZoneAreas {
    let actions: [TapAction]
    /// Each area as the zone indices it covers, in reading order.
    let areas: [[Int]]

    init(actions: [TapAction]) {
        self.actions = actions
        var seen = Set<Int>()
        var found: [[Int]] = []
        for start in actions.indices where !seen.contains(start) {
            var area: [Int] = []
            var queue = [start]
            seen.insert(start)
            while let zone = queue.popLast() {
                area.append(zone)
                for next in Self.neighbours(of: zone) where !seen.contains(next) && actions[next] == actions[start] {
                    seen.insert(next)
                    queue.append(next)
                }
            }
            found.append(area.sorted())
        }
        areas = found
    }

    static func neighbours(of zone: Int) -> [Int] {
        let row = zone / 3, column = zone % 3
        var out: [Int] = []
        if column > 0 { out.append(zone - 1) }
        if column < 2 { out.append(zone + 1) }
        if row > 0 { out.append(zone - 3) }
        if row < 2 { out.append(zone + 3) }
        return out
    }

    /// Where an area's label goes: the middle of the area's widest run of zones, so an L-shaped area labels its
    /// longest arm rather than a corner outside it.
    func centre(of area: [Int], in size: CGSize) -> CGPoint {
        let cell = CGSize(width: size.width / 3, height: size.height / 3)
        let columns = Dictionary(grouping: area) { $0 % 3 }
        let rows = Dictionary(grouping: area) { $0 / 3 }
        let longestColumn = columns.max { $0.value.count < $1.value.count }
        let longestRow = rows.max { $0.value.count < $1.value.count }
        let zones: [Int]
        if let column = longestColumn, let row = longestRow {
            zones = column.value.count >= row.value.count ? column.value : row.value
        } else {
            zones = area
        }
        let x = zones.map { CGFloat($0 % 3) + 0.5 }.reduce(0, +) / CGFloat(zones.count) * cell.width
        let y = zones.map { CGFloat($0 / 3) + 0.5 }.reduce(0, +) / CGFloat(zones.count) * cell.height
        return CGPoint(x: x, y: y)
    }

    struct Line { var from: CGPoint; var to: CGPoint }

    /// The edges between zones of different actions.
    func borders(in size: CGSize) -> [Line] {
        let w = size.width / 3, h = size.height / 3
        var lines: [Line] = []
        for zone in actions.indices {
            let row = zone / 3, column = zone % 3
            if column < 2, actions[zone] != actions[zone + 1] {
                let x = CGFloat(column + 1) * w
                lines.append(Line(from: CGPoint(x: x, y: CGFloat(row) * h), to: CGPoint(x: x, y: CGFloat(row + 1) * h)))
            }
            if row < 2, actions[zone] != actions[zone + 3] {
                let y = CGFloat(row + 1) * h
                lines.append(Line(from: CGPoint(x: CGFloat(column) * w, y: y), to: CGPoint(x: CGFloat(column + 1) * w, y: y)))
            }
        }
        return lines
    }
}
