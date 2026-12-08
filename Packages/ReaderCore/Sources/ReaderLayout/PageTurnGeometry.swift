import CoreGraphics

/// The geometry of a sheet being turned, shared by every device: where the roll lies for a taken point, and where
/// a let-go sheet is carried to. Pure, so a turn can be checked frame by frame without drawing it.
public enum PageTurnGeometry {
    /// Where the roll lies and how big it is, in page coordinates (the page spans 0…`page.width`, its spine at 0).
    /// Nil when the sheet lies flat on its page.
    ///
    /// The sheet is taken at `corner`, a point of its outer edge, and that point follows `touch`. The roll lies
    /// across the direction the hand moved: pull straight and the fold is upright, pull up or down and it leans.
    public static func roll(corner: CGPoint, touch: CGPoint, page: CGSize, tight: Bool)
        -> (origin: CGPoint, normal: CGPoint, radius: CGFloat)? {
        let w = page.width, h = page.height
        let move = CGPoint(x: touch.x - corner.x, y: touch.y - corner.y)
        let travel = hypot(move.x, move.y)
        guard travel > 0.5 else { return nil }
        let unit = CGPoint(x: move.x / travel, y: move.y / travel)
        // The roll is half the page width on a tall page and a quarter on a wide one, tighter for a tap,
        // whatever the size of the screen.
        var radius = w * (tight ? 1.0 : 1.5) / (h >= w ? 3 : 6)
        var arc = radius * .pi
        // Near the end the roll flattens out, so the sheet lands flat on the other side.
        if travel > 2 * w - arc {
            arc = max(2 * w - travel, 0)
            radius = arc / .pi
        }
        // The line where the sheet leaves the page. Early in the pull it runs a little ahead of the finger and
        // the roll eases in; later it trails the finger by half the extra travel, which keeps the taken point
        // exactly under the finger.
        var line: CGPoint
        if travel >= arc {
            let back = (travel - arc) / 2
            line = CGPoint(x: touch.x - unit.x * back, y: touch.y - unit.y * back)
        } else {
            let ahead = sin((travel / arc).squareRoot() * .pi) * radius
            line = CGPoint(x: touch.x + unit.x * ahead, y: touch.y + unit.y * ahead)
        }
        guard line.x < w else { return nil }
        line.x = max(line.x, 0)
        // The lifted side faces the taken edge.
        var normal = CGPoint(x: -unit.x, y: -unit.y)
        // The sheet is bound at the spine, so no part of the spine may lift: the fold may cross the spine's
        // line only above or below the page. Where it would cross the spine itself, it turns about the spine's
        // corner instead. A pull straight across keeps an upright fold; a pull down or up leans it smoothly.
        if abs(unit.y) > 0.0001 {
            let atSpine = line.y + normal.x * line.x / normal.y
            var pivot: CGPoint?
            if unit.y > 0, atSpine > 0 { pivot = CGPoint(x: 0, y: 0) }
            if unit.y < 0, atSpine < h { pivot = CGPoint(x: 0, y: h) }
            if let pivot {
                let dx = line.x - pivot.x, dy = line.y - pivot.y
                let length = max(hypot(dx, dy), 0.0001)
                normal = CGPoint(x: dy / length, y: -dx / length)
                if normal.x < 0 { normal = CGPoint(x: -normal.x, y: -normal.y) }
            }
        }
        return (line, normal, radius)
    }

    /// Whether nothing of the sheet is left lifted at `touch`: it lies flat on its own page, or it lies wholly on
    /// the other side of the spine (the roll has no size left and stands on the spine).
    public static func isSettled(corner: CGPoint, touch: CGPoint, page: CGSize, tight: Bool) -> Bool {
        guard let roll = roll(corner: corner, touch: touch, page: page, tight: tight) else { return true }
        return roll.radius < 0.01 && roll.origin.x < 0.01
    }

    /// Whether the sheet lies wholly turned over on the other side of the spine at `touch`: none of it is left on
    /// its own page, and its back lies flat on the other page.
    public static func liesOver(corner: CGPoint, touch: CGPoint, page: CGSize, tight: Bool) -> Bool {
        guard let roll = roll(corner: corner, touch: touch, page: page, tight: tight) else { return false }
        return roll.radius < 0.01
    }

    /// The roll as the page-curl shader takes it. The shader draws a roll with no size as the sheet lying flat on
    /// its own page, so a sheet lying over on the other side is handed over with radius -1 ("over": its back flat
    /// on the other page, nothing on its own page, no shadow). Handing it over with radius 0 showed the page that
    /// had just been turned, whole, for as long as the landing lasted (filmed: five frames after every turn).
    public static func shaderRoll(corner: CGPoint, touch: CGPoint, page: CGSize, tight: Bool)
        -> (origin: CGPoint, normal: CGPoint, radius: CGFloat)? {
        guard let roll = roll(corner: corner, touch: touch, page: page, tight: tight) else { return nil }
        return roll.radius < 0.01 ? (roll.origin, roll.normal, -1) : roll
    }

    /// How far past its resting place a let-go sheet is carried: a tenth of the page, so the slow end of the spring
    /// that carries it happens where the sheet already lies flat. Without it the last points of the roll creep
    /// along the spine (or the outer edge) as a thin shaded strip for a third of a second (filmed frame by frame);
    /// with 3 % the strip still stood for four frames.
    public static func overshoot(page: CGSize) -> CGFloat { max(8, page.width * 0.1) }

    /// Where a let-go sheet is carried: over to the far side (`turned`), or back onto its page, a little past the
    /// point where it lies flat either way. `cornerY` is the height the sheet was taken at.
    public static func landing(turned: Bool, cornerY: CGFloat, page: CGSize) -> CGPoint {
        let past = overshoot(page: page)
        return turned ? CGPoint(x: -page.width - past, y: cornerY) : CGPoint(x: page.width + past, y: cornerY)
    }
}
