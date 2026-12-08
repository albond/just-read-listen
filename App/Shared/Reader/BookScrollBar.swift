import ReaderLayout
import SwiftUI

/// What the book's scroll bar reads and moves: the place in the whole book as a share of it, and what is there. A
/// book of text (`ReaderModel`) and a book of pages (`PageReaderModel`) give the same.
@MainActor
protocol BookScrollPlace: AnyObject {
    /// Where the reader is in the whole book, 0...1.
    var progress: Double { get }
    /// Goes to a share of the whole book, as the scroll bar is let go there.
    func go(toFraction fraction: Double) async
    /// What is at a share of the book (the chapter), for the label shown while the scroll bar is dragged.
    func chapterTitle(atFraction fraction: Double) -> String
}

extension ReaderModel: BookScrollPlace {}

/// The scroll bar of the whole book in the scrolling mode: its thumb stands where the reader is in the book, not
/// in the few chapters laid out around them, so it neither jumps nor changes size as chapters come and go.
/// It shows while the text moves or the pointer is over it; dragging the thumb shows the place it would go to,
/// and letting go goes there. The same bar for a book of text and a column of pages.
struct BookScrollBar<Place: BookScrollPlace>: View {
    let model: Place
    let moving: Bool
    let ink: Color

    @State private var hovering = false
    @State private var dragged: Double?
    /// Where the thumb stood when the finger took it.
    @State private var grabbed: Double?
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var visible: Bool { shown || hovering || dragged != nil }

    private static var thumb: CGFloat { 44 }
    private static var inset: CGFloat { 10 }

    var body: some View {
        GeometryReader { proxy in
            let bar = ScrollThumb(height: proxy.size.height, inset: Self.inset, thumb: Self.thumb)
            let fraction = dragged ?? model.progress
            let y = bar.top(at: fraction)
            ZStack(alignment: .topTrailing) {
                Color.clear
                Group {
                    Capsule()
                        .fill(ink.opacity(dragged == nil ? 0.32 : 0.5))
                        .frame(width: hovering || dragged != nil ? 8 : 5, height: Self.thumb)
                        .padding(.trailing, 3)
                        .offset(y: y)
                    if let dragged {
                        label(dragged)
                            .offset(x: -22, y: min(max(y + Self.thumb / 2 - 22, 0), proxy.size.height - 44))
                    }
                }
                .opacity(visible ? 1 : 0)
            }
            .frame(width: 18)
            .contentShape(Rectangle())
            #if os(iOS) || os(visionOS)
            // A finger at the edge of the text turns pages; the bar takes it only while it is shown.
            .allowsHitTesting(visible)
            #endif
            // Apple TV has no finger to drag the thumb: there it only shows the place.
            #if !os(tvOS)
            .gesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { value in
                        // Only the thumb is dragged; a touch beside it is left alone. The thumb moves as far as
                        // the finger from where it was taken: a stray touch on it does not move the reader.
                        if grabbed == nil {
                            guard bar.takes(value.startLocation.y, at: model.progress) else { return }
                            grabbed = model.progress
                        }
                        guard let grabbed else { return }
                        dragged = bar.fraction(grabbedAt: grabbed, moved: value.translation.height)
                    }
                    .onEnded { _ in
                        defer { grabbed = nil }
                        guard let target = dragged else { return }
                        // Back where it was taken: nothing to go to.
                        guard target != grabbed else { dragged = nil; return }
                        Task {
                            await model.go(toFraction: target)
                            dragged = nil
                        }
                    }
            )
            #endif
            .onHover { hovering = $0 }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(width: 18)
        .padding(.vertical, 40)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: visible)
        .task(id: moving) {
            // It stays a little after the text stops, then fades.
            if moving { shown = true; return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { shown = false }
        }
        .accessibilityElement()
        .accessibilityLabel("Place in the book")
        .accessibilityValue(Text(model.progress, format: .percent.precision(.fractionLength(0))))
        .accessibilityAdjustableAction { direction in
            let step = 0.05
            let target = model.progress + (direction == .increment ? step : -step)
            Task { await model.go(toFraction: target) }
        }
    }

    /// Where the thumb would take the reader: the share of the book and the chapter there.
    private func label(_ fraction: Double) -> some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(fraction, format: .percent.precision(.fractionLength(0))).font(.callout.weight(.semibold)).monospacedDigit()
            Text(model.chapterTitle(atFraction: fraction)).font(.caption).lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: 220, alignment: .trailing)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .fixedSize()
        .alignmentGuide(.trailing) { $0[.trailing] }
    }
}
