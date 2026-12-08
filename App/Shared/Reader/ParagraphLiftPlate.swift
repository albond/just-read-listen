import ReaderLayout
import SwiftUI

/// The paragraph a jump landed on, lifting off the page on a glass plate, hovering and settling back
/// (`ParagraphLift`); with Reduce Motion an accent tint fades in and out over it instead. Pages and the scrolling
/// column both draw it, over the paragraph where it stands: paper covers the paragraph on the page, and the plate
/// carries the same lines drawn again, so at rest it looks exactly like the page and nothing jumps when it goes.
struct ParagraphLiftPlate<Lines: View>: View {
    let lift: ParagraphLift
    /// The paragraph's lines, in the coordinates of the view it is laid over.
    let band: CGRect
    /// How far the plate reaches past the sides of the lines; its corners round by as much. Above and below it
    /// reaches a third of that, so the lines of the next paragraphs stay off it.
    let inset: CGFloat
    /// What the plate is kept inside: the part of the page or of the screen in sight, and the room between the
    /// paragraph and its neighbours. Its rounded corners then stand in sight, and nothing of another paragraph
    /// rides on it.
    var bounds: CGRect = .infinite
    let paper: Color
    let tint: Color
    let model: ReaderModel
    /// The lines drawn again on a clear ground, filling the plate (`band` grown by `inset`, kept in `bounds`).
    @ViewBuilder let lines: (CGRect) -> Lines

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @State private var raised = false
    @State private var tinted = false

    var body: some View {
        if let plate = ParagraphLift.plate(band: band, inset: inset, bounds: bounds, scale: displayScale) {
            let shape = RoundedRectangle(cornerRadius: inset, style: .continuous)
            ZStack {
                if reduceMotion {
                    shape.fill(tint.opacity(tinted ? 0.2 : 0))
                } else {
                    // Paper only under the plate's own shape: at its corners the page itself shows, as it is.
                    shape.fill(paper)
                    lines(plate)
                        .frame(width: plate.width, height: plate.height)
                        .glassEffect(raised ? .regular : .identity, in: shape)
                        .scaleEffect(raised ? ParagraphLift.scale : 1)
                        .shadow(color: .black.opacity(raised ? 0.18 : 0), radius: raised ? inset : 0, y: raised ? inset / 3 : 0)
                }
            }
            .frame(width: plate.width, height: plate.height)
            .offset(x: plate.minX, y: plate.minY)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: lift.number) { await play() }
        }
    }

    private func play() async {
        let number = lift.number
        model.liftStarted(number)
        // However it ends (played out, or the page turned or laid out again under it), it is not played again.
        defer { model.liftEnded(number) }
        if reduceMotion {
            withAnimation(.easeIn(duration: ParagraphLift.tintIn)) { tinted = true }
            try? await Task.sleep(for: .seconds(ParagraphLift.tintIn))
            withAnimation(.easeOut(duration: ParagraphLift.tintOut)) { tinted = false }
            try? await Task.sleep(for: .seconds(ParagraphLift.tintOut))
        } else {
            withAnimation(.easeOut(duration: ParagraphLift.rise)) { raised = true }
            try? await Task.sleep(for: .seconds(ParagraphLift.rise + ParagraphLift.hover))
            withAnimation(.easeInOut(duration: ParagraphLift.settle)) { raised = false }
            try? await Task.sleep(for: .seconds(ParagraphLift.settle))
        }
    }
}

extension ParagraphLift {
    /// How far the plate reaches past the lines: a share of the type size, so it grows with the text.
    static func inset(fontSize: Double) -> CGFloat { CGFloat(fontSize) * 0.6 }
}
