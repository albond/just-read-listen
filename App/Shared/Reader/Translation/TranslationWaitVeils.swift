import ReaderCore
import SwiftUI

/// The paragraphs near the screen whose translation is on its way: each shows its original under a faint
/// violet veil that breathes slowly, the colour of the mist over a comic's text being translated, and the veil
/// goes as the translation comes in. With Reduce Motion it stands still.
struct TranslationWaitVeils: View {
    let model: ReaderModel
    let column: FlowColumn
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathe = false

    /// The violet of the comics' mist (`TranslationFog`).
    private static let violet = Color(red: 0.55, green: 0.42, blue: 1)

    private struct Band: Identifiable {
        let id: Int
        let top: CGFloat
        let height: CGFloat
    }

    var body: some View {
        let bands = waiting
        // With nothing waiting there is no veil, and nothing breathes: an animation that repeats for ever would keep
        // redrawing an empty layer for as long as the book is read in translation.
        if !bands.isEmpty {
            ZStack(alignment: .topLeading) {
                ForEach(bands) { band in
                    let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                    shape.fill(Self.violet.opacity(0.09))
                        .overlay { shape.strokeBorder(Self.violet.opacity(0.32), lineWidth: 1) }
                        .frame(width: column.width + 12, height: band.height + 6)
                        .offset(x: -6, y: band.top - 3)
                }
            }
            .frame(width: column.width, alignment: .topLeading)
            .opacity(reduceMotion || breathe ? 1 : 0.45)
            .animation(reduceMotion ? nil : .easeInOut(duration: 1.2).repeatForever(autoreverses: true), value: breathe)
            .onAppear { breathe = true }
            .onDisappear { breathe = false }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// The paragraphs around the place still waiting, as bands of the column. Only a screen or two around the place
    /// is looked at, so it costs the same however long the chapter is.
    private var waiting: [Band] {
        let top = model.currentBlock, current = model.chapter
        var bands: [Band] = []
        for section in column.sections where abs(section.chapter - current) <= 1 {
            let count = section.blocks.count
            let range: Range<Int> = if section.chapter == current {
                max(0, top - 8)..<min(count, top + 40)
            } else if section.chapter < current {
                max(0, count - 20)..<count
            } else {
                0..<min(count, 30)
            }
            for block in range where model.waitsForTranslation(chapter: section.chapter, block: block) {
                guard let band = column.band(chapter: section.chapter, block: block) else { continue }
                bands.append(Band(id: section.chapter << 20 | block, top: band.lines.lowerBound,
                                  height: band.lines.upperBound - band.lines.lowerBound))
            }
        }
        return bands
    }
}
