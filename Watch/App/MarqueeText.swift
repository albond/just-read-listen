import SwiftUI
import WatchLink

/// A line of text that, when longer than its width, stops at its start, slides to its end, stops and slides back
/// (see `Marquee`), `Marquee.rounds` times, then rests. It slides the way the text reads: right-to-left scripts the
/// other way. With Reduce Motion, the wrist down or `moving` off, it stays still and is cut short at the end, as it
/// is once it rests.
struct MarqueeText: View {
    let text: String
    /// False while the line is not on screen to be read, such as under a sheet.
    var moving = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.scenePhase) private var scenePhase
    @State private var fullWidth: CGFloat = 0
    @State private var width: CGFloat = 0
    @State private var offset: CGFloat = 0
    /// The slides are over until the text, the app's phase or the wrist changes.
    @State private var rested = false

    private var overflow: Double { Marquee.overflow(text: fullWidth, available: width) }
    private var moves: Bool { moving && Marquee.moves(overflow: overflow, reduceMotion: reduceMotion, dimmed: dimmed) }
    private var sliding: Bool { moves && !rested }
    private var rightToLeft: Bool { Marquee.isRightToLeft(text) }

    private struct Run: Hashable {
        var text: String
        var overflow: Double
        var moves: Bool
        var active: Bool
    }

    var body: some View {
        Text(text)
            .lineLimit(1)
            .truncationMode(.tail)
            .opacity(sliding ? 0 : 1)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .background {
                // The whole line at its own width, to know how far it has to slide.
                Text(text)
                    .lineLimit(1)
                    .fixedSize()
                    .hidden()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { fullWidth = $0 }
            }
            .overlay {
                if sliding {
                    Text(text)
                        .lineLimit(1)
                        .fixedSize()
                        .offset(x: offset)
                        // The start of the text at its own side, whatever the interface's direction.
                        .frame(width: width, alignment: rightToLeft ? .trailing : .leading)
                        .clipped()
                        .environment(\.layoutDirection, .leftToRight)
                        .accessibilityHidden(true)
                }
            }
            .task(id: Run(text: text, overflow: overflow, moves: moves, active: scenePhase == .active)) { await slide() }
            // One element with the whole line, whichever copy is drawn.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: text))
    }

    private func slide() async {
        withAnimation(nil) { offset = 0 }
        rested = false
        // In the background nothing is seen: the line rests until the app comes forward.
        guard moves, scenePhase == .active else { rested = true; return }
        let end = CGFloat(overflow) * (rightToLeft ? 1 : -1)
        let duration = Marquee.slide(overflow: overflow)
        for _ in 0..<Marquee.rounds {
            try? await Task.sleep(for: .seconds(Marquee.pause))
            guard !Task.isCancelled else { return }
            withAnimation(.linear(duration: duration)) { offset = end }
            try? await Task.sleep(for: .seconds(duration + Marquee.pause))
            guard !Task.isCancelled else { return }
            withAnimation(.linear(duration: duration)) { offset = 0 }
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
        }
        rested = true
    }
}
