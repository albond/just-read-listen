import LivingShelf
import SwiftUI

/// Draws the living shelf: one Canvas, redrawn every frame only while letters are out.
struct LivingShelfLayer: View {
    let director: LivingShelfDirector

    var body: some View {
        // A clear base, so the layer has a frame to measure even while nothing is drawn (a Group with no
        // content would carry the geometry reader on no view at all, and the letters would never start).
        Color.clear.overlay {
            if director.running {
                TimelineView(.animation) { timeline in
                    let frame = director.frame(at: timeline.date)
                    Canvas { context, _ in
                        draw(frame.sprites, frame.puffs, unit: frame.unit, time: timeline.date.timeIntervalSinceReferenceDate, in: &context)
                    } symbols: {
                        ForEach(director.alphabet, id: \.self) { glyph in
                            Text(String(glyph))
                                .font(.system(size: frame.unit, weight: .heavy, design: .serif))
                                .foregroundStyle(Palette.ink)
                                .shadow(color: Palette.paper, radius: frame.unit * 0.08)
                                .tag(String(glyph))
                        }
                    }
                }
                .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { director.layer = $0 }
    }

    private func draw(_ sprites: [ShelfSprite], _ puffs: [ShelfPuff], unit: Double, time: Double, in context: inout GraphicsContext) {
        for puff in puffs {
            let r = puff.radius
            let circle = Path(ellipseIn: CGRect(x: puff.position.x - r, y: puff.position.y - r, width: 2 * r, height: 2 * r))
            context.fill(circle, with: .color(Palette.ink3.opacity(puff.opacity)))
        }
        for sprite in sprites {
            guard let symbol = context.resolveSymbol(id: String(sprite.glyph)) else { continue }
            var letter = context
            letter.translateBy(x: sprite.position.x, y: sprite.position.y)
            letter.rotate(by: .radians(sprite.tilt))
            letter.scaleBy(x: sprite.scale, y: sprite.scale)
            if sprite.marked {
                // "It" in a game of tag glows in the accent colour.
                letter.fill(Path(ellipseIn: CGRect(x: -unit * 0.55, y: -unit * 0.55, width: unit * 1.1, height: unit * 1.1)),
                            with: .style(.tint.opacity(0.35)))
            }
            letter.draw(symbol, at: .zero, anchor: .center)
            if sprite.dozing, let z = context.resolveSymbol(id: "z") {
                // Little z's float up from a sleeper and fade.
                for k in 0..<2 {
                    let t = (time * 0.6 + Double(k) * 0.5 + Double(sprite.id) * 0.13).truncatingRemainder(dividingBy: 1)
                    var snore = context
                    snore.opacity = 1 - t
                    snore.translateBy(x: sprite.position.x + unit * (0.4 + t * 0.5), y: sprite.position.y - unit * (0.5 + t * 1.2))
                    snore.scaleBy(x: 0.45 + t * 0.2, y: 0.45 + t * 0.2)
                    snore.draw(z, at: .zero, anchor: .center)
                }
            }
        }
    }
}
