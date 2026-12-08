import Foundation

/// Size and motion of the reader's side panel (contents, bookmarks, pictures), which floats over the text from
/// the edge the reader chose (`PanelSide`). Every measure here is in the panel's own terms: "leading" is the edge
/// it opens from, and a negative translation moves it towards that edge. The text is never laid out again for it: the panel covers part of the page and the rest
/// stays in sight, dimmed.
public enum PanelGeometry {
    /// A window at least this wide is "wide" (iPad, an open foldable, a Mac window, a phone held sideways):
    /// the panel takes at most half of it.
    public static let wideWidth = 700.0
    /// The widest the panel gets in a wide window.
    public static let wideLimit = 440.0
    /// The narrowest it gets in a wide window.
    public static let wideMinimum = 320.0
    /// The widest it gets in a narrow window held sideways.
    public static let narrowLandscapeLimit = 420.0
    /// How much of the text always stays in sight beside the panel.
    public static let textKept = 88.0
    /// The gap between the panel and the safe edges of the window.
    public static let inset = 8.0

    /// The panel's width in a window of `width` × `height` points (the whole window, safe areas included), with
    /// `leading` points of safe area on the side it opens from.
    public static func width(window width: Double, height: Double, leading: Double = 0) -> Double {
        guard width > 0 else { return 0 }
        let wanted: Double
        if width >= wideWidth {
            wanted = max(min(width / 2, wideLimit), wideMinimum)
        } else if width > height {
            wanted = min(width / 2, narrowLandscapeLimit)
        } else {
            wanted = width * 2 / 3
        }
        // Never so wide that the text beside it goes out of sight.
        let room = width - max(leading, 0) - inset - textKept
        return max(min(wanted, room), 0).rounded(.down)
    }

    /// How far a drag by `translation` points moves the open panel: it follows the finger when pushed closed, and
    /// gives less and less when pulled further open.
    public static func offset(forDrag translation: Double) -> Double {
        guard translation > 0 else { return translation }
        let reach = 40.0
        return reach * (1 - 1 / (translation / reach * 0.55 + 1))
    }

    /// True when a drag that ended at `translation` with a predicted end at `predicted` closes the panel of
    /// `width` points: pushed back by more than a third of it, or flicked towards the edge.
    public static func closes(translation: Double, predicted: Double, width: Double) -> Bool {
        guard width > 0 else { return true }
        let velocityLike = predicted - translation
        return translation < -width * 0.3 || predicted < -width * 0.5 || (translation < -12 && velocityLike < -120)
    }

    /// How far the panel moves towards the leading edge to be out of sight: its width, the gap on both sides and a
    /// little more, plus the safe area it sits inside (a phone held sideways has one where its sensors are), so no
    /// strip of it is left on screen while it slides in or out.
    public static func closedOffset(width: Double, leadingInset: Double) -> Double {
        -(max(width, 0) + inset * 3 + max(leadingInset, 0))
    }

    /// How open the panel looks while dragged, 0...1, for dimming the text beside it.
    public static func openness(translation: Double, width: Double) -> Double {
        guard width > 0 else { return 0 }
        return min(max(1 + min(translation, 0) / (width + inset), 0), 1)
    }
}

/// The edge the side panel slides in from. Kept as leading or trailing, so a layout read from right to left
/// mirrors it; shown to the reader as Left or Right. Trailing by default: the side of the Contents and bookmark
/// buttons at the top of the reader on every device.
public enum PanelSide: String, CaseIterable, Codable, Sendable {
    case leading, trailing

    public static let standard: PanelSide = .trailing

    /// The side seen as Left on screen, in a layout read left to right or right to left.
    public init(left: Bool, rightToLeft: Bool) {
        self = left != rightToLeft ? .leading : .trailing
    }

    /// Whether the panel stands at the left edge of the screen.
    public func isLeft(rightToLeft: Bool) -> Bool {
        (self == .leading) != rightToLeft
    }

    /// Turns a drag across the screen (positive to the right) into the panel's own terms (`PanelGeometry`), where
    /// negative goes towards the edge it came from and closes it.
    public func across(_ translation: Double, rightToLeft: Bool) -> Double {
        isLeft(rightToLeft: rightToLeft) ? translation : -translation
    }

    /// Turns the panel's own offset (negative towards its edge) into one along the layout direction, which a
    /// layout read from right to left mirrors by itself.
    public func offset(_ value: Double) -> Double {
        self == .leading ? value : -value
    }
}

/// Moving through a list of the panel from a keyboard.
public enum PanelKeyboard {
    /// The row picked out after an arrow key: the first press picks out `start` (the reader's own row, or the first
    /// one), each one after moves by `step`, never past either end.
    public static func move(_ selection: Int?, start: Int?, by step: Int, count: Int) -> Int? {
        guard count > 0 else { return nil }
        guard let selection else { return min(max(start ?? 0, 0), count - 1) }
        return min(max(selection + step, 0), count - 1)
    }
}
