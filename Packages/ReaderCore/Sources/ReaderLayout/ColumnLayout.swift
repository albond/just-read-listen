import CoreGraphics
import CoreText
import Foundation

/// The empty border around the text on every side, in points.
public struct TextMargins: Equatable, Hashable, Codable, Sendable {
    public var left: Double
    public var right: Double
    public var top: Double
    public var bottom: Double

    public init(left: Double = 22, right: Double = 22, top: Double = 18, bottom: Double = 18) {
        self.left = left
        self.right = right
        self.top = top
        self.bottom = bottom
    }

    public static let range: ClosedRange<Double> = 0...80

    /// The same border with every side kept inside `range`.
    public var clamped: TextMargins {
        func clamp(_ value: Double) -> Double { min(max(value, Self.range.lowerBound), Self.range.upperBound) }
        return TextMargins(left: clamp(left), right: clamp(right), top: clamp(top), bottom: clamp(bottom))
    }

    /// The border for one column across `width` whose lines are kept no longer than `maxTextWidth`: the left and
    /// right sides grow by the same amount, so the column stays where the chosen border puts its centre. Unchanged
    /// where the column is already narrow enough, or with no limit.
    public func capping(width: CGFloat, maxTextWidth: CGFloat?) -> TextMargins {
        guard let maxTextWidth, maxTextWidth > 0 else { return self }
        let text = width - CGFloat(left + right)
        guard text > maxTextWidth else { return self }
        let extra = Double((text - maxTextWidth) / 2)
        return TextMargins(left: left + extra, right: right + extra, top: top, bottom: bottom)
    }
}

/// How long a line of one column may run, in characters of the reader's font: on a wide screen the margins grow
/// so a line keeps to about this many. A setting of each situation (`LayoutProfile.lineLength`).
public enum LineLength {
    /// About seventy characters, the length a line reads best at.
    public static let standard = 70
    /// The lengths offered, and the step between them.
    public static let range: ClosedRange<Int> = 45...100
    public static let step = 5

    /// A line of ordinary prose, measured to find how wide a character of a font is on average.
    static let sample = "The quick brown fox jumps over the lazy dog, and the reader turns the page to see what happens next."

    /// The average width of a character of running text in `font`, spaces and punctuation included.
    public static func characterWidth(of font: CTFont) -> CGFloat {
        let text = NSAttributedString(string: sample, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        let line = CTLineCreateWithAttributedString(text)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) / CGFloat(sample.count)
    }

    /// The widest a line may be for `characters` (nil: the standard length; 0: no limit, which gives nil).
    public static func maxWidth(characters: Int?, characterWidth: CGFloat) -> CGFloat? {
        let count = characters ?? standard
        guard count > 0, characterWidth > 0 else { return nil }
        return CGFloat(min(max(count, range.lowerBound), range.upperBound)) * characterWidth
    }
}

/// The kind of screen the reader is on. iPad and Mac are judged by their window, never by the device.
public enum DeviceClass: String, CaseIterable, Codable, Sendable {
    case phone, pad, mac
    /// A phone that folds open into a larger inner screen.
    case duo
}

/// Which way the reading area is longer.
public enum ScreenOrientation: String, CaseIterable, Codable, Sendable {
    case portrait, landscape

    /// A reading area wider than tall is landscape; a square one is portrait.
    public init(area: CGSize) {
        self = area.width > area.height ? .landscape : .portrait
    }

    /// How much longer one side must be than the other before an area near square changes its orientation.
    public static let hysteresis: CGFloat = 1.08

    /// The orientation of an area, keeping `previous` while the area is near square: it turns landscape only once
    /// it is clearly wider than tall, and portrait only once clearly taller than wide. A window resized slowly
    /// through square, or a near-square screen whose height changes a little with the bars, does not flip the
    /// margins and columns back and forth.
    public init(area: CGSize, previous: ScreenOrientation?) {
        guard let previous else {
            self.init(area: area)
            return
        }
        switch previous {
        case .portrait: self = area.width > area.height * Self.hysteresis ? .landscape : .portrait
        case .landscape: self = area.height > area.width * Self.hysteresis ? .portrait : .landscape
        }
    }
}

/// How a foldable is held: shut, reading on its outer screen, open on its inner one, or half open (standing like a
/// tent or a book). Half open is a situation of its own for the reader's layout (`LayoutKey`).
public enum FoldPosture: String, CaseIterable, Codable, Sendable {
    case none, closed, open, half
}

/// One situation the reader keeps its own margins, columns and reading mode for: the kind of screen, the
/// orientation of the reading area and, on a foldable, how it is held. A foldable therefore has five sets: closed
/// and open, each upright and on its side, and half open, one situation whichever way it stands.
public struct LayoutKey: Hashable, Codable, Sendable, CustomStringConvertible {
    public let device: DeviceClass
    public let orientation: ScreenOrientation
    public let posture: FoldPosture

    /// A posture belongs to a foldable only; a foldable is always closed, open or half open.
    public init(device: DeviceClass, orientation: ScreenOrientation, posture: FoldPosture = .none) {
        self.device = device
        if device == .duo {
            self.posture = posture == .open || posture == .half ? posture : .closed
        } else {
            self.posture = .none
        }
        // Half open is one situation, whichever way the device stands.
        self.orientation = self.posture == .half ? .portrait : orientation
    }

    public init(device: DeviceClass, posture: FoldPosture = .none, area: CGSize) {
        self.init(device: device, orientation: ScreenOrientation(area: area), posture: posture)
    }

    /// The situation for an area, keeping the orientation of `previous` while the area is near square, when the
    /// device and the fold are the same.
    public init(device: DeviceClass, posture: FoldPosture = .none, area: CGSize, previous: LayoutKey?) {
        let same = previous.map {
            $0.device == device && ($0.device != .duo || $0.posture == LayoutKey(device: .duo, orientation: .portrait, posture: posture).posture)
        } ?? false
        self.init(device: device, orientation: ScreenOrientation(area: area, previous: same ? previous?.orientation : nil),
                  posture: posture)
    }

    /// The name the profile is stored under: "phone.portrait", "duo.open.landscape", "mac.landscape".
    public var storageKey: String {
        posture == .none ? "\(device.rawValue).\(orientation.rawValue)"
                         : "\(device.rawValue).\(posture.rawValue).\(orientation.rawValue)"
    }

    public var description: String { storageKey }

    public init?(storageKey: String) {
        let parts = storageKey.split(separator: ".").map(String.init)
        guard let device = parts.first.flatMap(DeviceClass.init(rawValue:)),
              let orientation = parts.last.flatMap(ScreenOrientation.init(rawValue:)) else { return nil }
        if device == .duo {
            guard parts.count == 3, let posture = FoldPosture(rawValue: parts[1]), posture != .none else { return nil }
            self.init(device: device, orientation: orientation, posture: posture)
        } else {
            guard parts.count == 2 else { return nil }
            self.init(device: device, orientation: orientation)
        }
    }

    /// Every situation a kind of screen can be in.
    public static func all(for device: DeviceClass) -> [LayoutKey] {
        let postures: [FoldPosture] = device == .duo ? [.closed, .open, .half] : [.none]
        return postures.flatMap { posture in
            (posture == .half ? [.portrait] : ScreenOrientation.allCases).map { LayoutKey(device: device, orientation: $0, posture: posture) }
        }
    }
}

/// What the reader chose for one situation: the border around the text, one or two columns, the reading mode
/// and how long a line may run.
public struct LayoutProfile: Hashable, Codable, Sendable {
    public var margins: TextMargins
    /// 1 or 2. Two columns are shown only where they fit (`ColumnPlan.fitsTwo`), and they only turn pages.
    public var columns: Int
    /// The reading mode of this situation in one column, by the app's raw name ("pages", "scroll"); nil until one
    /// is chosen or seen here, when the reader's general mode applies. Older builds neither read nor keep it; it is
    /// left out while nil, so a profile without it keeps its saved bytes.
    public var mode: String?
    /// The longest line of one column, in characters (`LineLength`): nil for the standard length, 0 for no limit.
    /// Older builds neither read nor keep it; left out while nil.
    public var lineLength: Int?

    public init(margins: TextMargins, columns: Int, mode: String? = nil, lineLength: Int? = nil) {
        self.margins = margins
        self.columns = columns == 2 ? 2 : 1
        self.mode = mode
        self.lineLength = lineLength.map { $0 <= 0 ? 0 : min(max($0, LineLength.range.lowerBound), LineLength.range.upperBound) }
    }

    /// Reads what was saved, keeping the default for anything a saved value does not have.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let margins = (try? values.decode(TextMargins.self, forKey: .margins)) ?? TextMargins()
        let columns = (try? values.decode(Int.self, forKey: .columns)) ?? 1
        let mode = (try? values.decodeIfPresent(String.self, forKey: .mode)) ?? nil
        let lineLength = (try? values.decodeIfPresent(Int.self, forKey: .lineLength)) ?? nil
        self.init(margins: margins.clamped, columns: columns, mode: mode, lineLength: lineLength)
    }

    /// The starting point for each situation: a narrow border on a phone held upright, wider sides where the
    /// lines would otherwise run long, two columns where a page is wide enough for a book's spread.
    public static func standard(for key: LayoutKey) -> LayoutProfile {
        let landscape = key.orientation == .landscape
        switch (key.device, key.posture) {
        case (.phone, _), (.duo, .closed), (.duo, .none):
            return landscape ? LayoutProfile(margins: TextMargins(left: 44, right: 44, top: 12, bottom: 12), columns: 1)
                             : LayoutProfile(margins: TextMargins(left: 22, right: 22, top: 18, bottom: 18), columns: 1)
        case (.duo, .open), (.duo, .half):
            return landscape ? LayoutProfile(margins: TextMargins(left: 48, right: 48, top: 20, bottom: 20), columns: 2)
                             : LayoutProfile(margins: TextMargins(left: 40, right: 40, top: 24, bottom: 24), columns: 2)
        case (.pad, _):
            return landscape ? LayoutProfile(margins: TextMargins(left: 64, right: 64, top: 24, bottom: 24), columns: 2)
                             : LayoutProfile(margins: TextMargins(left: 56, right: 56, top: 28, bottom: 28), columns: 1)
        case (.mac, _):
            return LayoutProfile(margins: TextMargins(left: 48, right: 48, top: 32, bottom: 32), columns: landscape ? 2 : 1)
        }
    }

    /// The profiles of a device that kept one border and one "two pages" switch for everything: the old border
    /// becomes the one for holding the device upright, and a switched-off "two pages" keeps every situation of
    /// this kind of screen in one column. Nothing to carry over gives no profiles: the defaults apply.
    public static func migrated(margins: TextMargins?, twoPages: Bool?, device: DeviceClass) -> [String: LayoutProfile] {
        var profiles: [String: LayoutProfile] = [:]
        // A phone may turn out to be a foldable; both carry the old values.
        let devices: [DeviceClass] = device == .phone ? [.phone, .duo] : [device]
        for device in devices {
            for key in LayoutKey.all(for: device) {
                var profile = standard(for: key)
                var changed = false
                if let margins, key.orientation == .portrait, key.posture != .open, key.posture != .half {
                    profile.margins = margins.clamped
                    changed = true
                }
                if twoPages == false, profile.columns == 2 {
                    profile.columns = 1
                    changed = true
                }
                if changed { profiles[key.storageKey] = profile }
            }
        }
        return profiles
    }

    /// Profiles from another device merged into these: the incoming one wins for every situation it has, and
    /// situations it does not know keep their own. An older build sends its profiles without a mode or a line
    /// length, and without the half-open situation, which it cannot hold: what it leaves out is kept here.
    public static func merged(_ own: [String: LayoutProfile], with incoming: [String: LayoutProfile]) -> [String: LayoutProfile] {
        var result = own
        for (name, profile) in incoming where LayoutKey(storageKey: name) != nil {
            let mine = own[name]
            result[name] = LayoutProfile(margins: profile.margins.clamped, columns: profile.columns,
                                         mode: profile.mode ?? mine?.mode, lineLength: profile.lineLength ?? mine?.lineLength)
        }
        return result
    }

    /// The profiles as builds from before the reading mode, the line length and the half-open situation hold them:
    /// only the margins and columns, of the situations those builds know. Such a build takes this whole, so it has
    /// nothing of its own to send back; the full profiles travel in a setting of their own, which it passes back as
    /// it came.
    public static func forOlderBuilds(_ profiles: [String: LayoutProfile]) -> [String: LayoutProfile] {
        var out: [String: LayoutProfile] = [:]
        for (name, profile) in profiles {
            guard let key = LayoutKey(storageKey: name), key.posture != .half else { continue }
            out[name] = LayoutProfile(margins: profile.margins.clamped, columns: profile.columns)
        }
        return out
    }

    /// Another device's profiles from the two settings: the full ones (missing from older builds), then the older
    /// ones over them, so the margins and columns an older build changed since win, while the mode, the line length
    /// and the half-open situation it cannot see stay.
    public static func merged(_ own: [String: LayoutProfile], withAll all: [String: LayoutProfile]?,
                              older: [String: LayoutProfile]?) -> [String: LayoutProfile] {
        var result = own
        if let all { result = merged(result, with: all) }
        if let older { result = merged(result, with: older) }
        return result
    }
}

/// The fold of an open foldable across the reading area: the band, in points from the area's left edge, that
/// text must stay clear of. Only a fold running from top to bottom divides a spread; a fold across the screen
/// (the inner screen turned upright) leaves the text as one tall page.
public struct Fold: Hashable, Sendable {
    /// Left and right edge of the band, from the left edge of the reading area.
    public let minX: CGFloat
    public let maxX: CGFloat

    public init(minX: CGFloat, maxX: CGFloat) {
        self.minX = min(minX, maxX)
        self.maxX = max(minX, maxX)
    }

    public var midX: CGFloat { (minX + maxX) / 2 }
    public var width: CGFloat { maxX - minX }

    /// The fold as it lies in an area of `width`, or nil when it does not cross the area well inside its edges: a
    /// spread is only split at a fold with room for a page on either side.
    public func within(width: CGFloat) -> Fold? {
        guard width > 0, midX > width * 0.25, midX < width * 0.75 else { return nil }
        return self
    }
}

/// Where the reader's own controls go: along the bottom edge, or as a column on the right edge.
///
/// A foldable held shut puts the system's bars on its right edge, and every other control joins them there, so
/// the short, wide screen keeps its full height for text. The choice is made from the posture and the shape of
/// the window, never from the device's name, so any window of that shape could use it.
public enum ControlPlacement: String, Hashable, Sendable {
    case bottom, side

    /// The narrowest and widest windows (width over height) that put the controls on the side: the outer screen of
    /// a shut foldable, upright, is far wider for its height than a phone's.
    public static let sideShape: ClosedRange<CGFloat> = 0.55...0.9

    /// What the reader chose for the shut foldable ("Controls: Right / Bottom"); the side unless they chose the
    /// bottom. Every other posture and shape keeps the controls at the bottom whatever was chosen.
    public static func choose(posture: FoldPosture, window: CGSize, preferred: ControlPlacement = .side) -> ControlPlacement {
        guard preferred == .side, posture == .closed, window.width > 0, window.height > 0 else { return .bottom }
        return sideShape.contains(window.width / window.height) ? .side : .bottom
    }
}

/// Where the text goes in the reading area: one column, or two side by side as the pages of a spread.
public struct ColumnPlan: Hashable, Sendable {
    public let columns: Int
    public let area: CGSize
    public let margins: TextMargins
    /// Space between the two columns of text; zero in one column.
    public let gutter: CGFloat
    /// Size of each column's text block.
    public let textSize: CGSize
    /// The fold the spread is split at; nil in one column and where nothing folds.
    public let fold: Fold?
    /// Where the first page starts, from the left edge of the area: zero unless a fold off the centre of the area
    /// moves the spread.
    public let pageOrigin: CGFloat
    /// What the width step (`WidthSnap`) took off each column's text, given to each of its side margins in halves:
    /// the column keeps its centre.
    public let snapInset: CGFloat

    /// The space kept clear on each side of a fold, beyond the band itself.
    public static let foldClearance: CGFloat = 12

    /// The narrowest column worth reading, for text of `fontSize`: about fifteen characters to the line.
    public static func minimumColumnWidth(fontSize: Double) -> CGFloat {
        max(120, CGFloat(fontSize) * 7)
    }

    /// The gap between two columns: the narrower side margin, never less than a comfortable minimum; across a
    /// fold at least the fold and its clearance.
    public static func gutter(for margins: TextMargins, fold: Fold? = nil) -> CGFloat {
        let plain = max(32, CGFloat(min(margins.left, margins.right)))
        guard let fold else { return plain }
        return max(plain, fold.width + 2 * foldClearance)
    }

    /// Width of each column's text when two share `width`.
    public static func twoColumnWidth(width: CGFloat, margins: TextMargins, fold: Fold? = nil) -> CGFloat {
        if let fold = fold?.within(width: width) {
            let half = gutter(for: margins, fold: fold) / 2
            let page = min(fold.midX, width - fold.midX)
            return min(page - half - CGFloat(margins.left), page - half - CGFloat(margins.right))
        }
        return (width - CGFloat(margins.left + margins.right) - gutter(for: margins)) / 2
    }

    /// Whether two columns of readable width fit across `width`.
    public static func fitsTwo(width: CGFloat, margins: TextMargins, fontSize: Double, fold: Fold? = nil) -> Bool {
        twoColumnWidth(width: width, margins: margins, fold: fold) >= minimumColumnWidth(fontSize: fontSize)
    }

    /// Plans the area for the wanted number of columns; two that do not fit become one.
    public init(area: CGSize, margins: TextMargins, columns wanted: Int, fontSize: Double, fold: Fold? = nil,
                widthStep: CGFloat = 1) {
        self.init(area: area, margins: margins,
                  exactly: wanted == 2 && Self.fitsTwo(width: area.width, margins: margins, fontSize: fontSize, fold: fold) ? 2 : 1,
                  fold: fold, widthStep: widthStep)
    }

    /// Plans the area for exactly `columns` columns, whether or not two are comfortable: for pages that were already
    /// cut in two columns and must be drawn so until they are cut again. Each column's text is as wide as the
    /// border leaves it, floored to `widthStep` (1: to the whole point, as always).
    public init(area: CGSize, margins: TextMargins, exactly columns: Int, fold: Fold? = nil, widthStep: CGFloat = 1) {
        self.area = area
        self.margins = margins
        let two = columns == 2
        self.columns = two ? 2 : 1
        let fold = two ? fold?.within(width: area.width) : nil
        self.fold = fold
        gutter = two ? Self.gutter(for: margins, fold: fold) : 0
        let width = two ? Self.twoColumnWidth(width: area.width, margins: margins, fold: fold)
                        : area.width - CGFloat(margins.left + margins.right)
        let whole = max(width, 40).rounded(.down)
        let snapped = WidthSnap.floor(whole, step: widthStep)
        snapInset = (whole - snapped) / 2
        textSize = CGSize(width: snapped, height: max(area.height - CGFloat(margins.top + margins.bottom), 40))
        if let fold {
            pageOrigin = fold.midX - min(fold.midX, area.width - fold.midX)
        } else {
            pageOrigin = 0
        }
    }

    /// Each column is drawn on a page of this size; the fold of a spread lies between the two pages.
    public var pageSize: CGSize {
        guard columns == 2 else { return area }
        if let fold { return CGSize(width: min(fold.midX, area.width - fold.midX), height: area.height) }
        return CGSize(width: area.width / 2, height: area.height)
    }

    /// The x of the line between the pages of a spread, from the left edge of the area.
    public var spine: CGFloat { pageOrigin + pageSize.width }

    /// The left edge of a column's text, from the left edge of the area.
    public func textX(column: Int) -> CGFloat {
        // The width the border leaves; what the width step took off lies on both sides of the text in halves.
        let whole = textSize.width + 2 * snapInset
        if fold != nil {
            // Both columns hug the fold: the gutter is centred on it.
            return (column == 1 ? spine + gutter / 2 : spine - gutter / 2 - whole) + snapInset
        }
        return CGFloat(margins.left) + snapInset + (column == 1 && columns == 2 ? whole + gutter : 0)
    }

    /// How far the centre of a column's text block lies from the centre of its page.
    public func shift(column: Int) -> CGSize {
        let page = pageSize.width
        let pageCentre = pageOrigin + (column == 1 && columns == 2 ? page * 1.5 : page / 2)
        return CGSize(width: textX(column: column) + textSize.width / 2 - pageCentre,
                      height: CGFloat(margins.top - margins.bottom) / 2)
    }

    /// The column a page of the chapter is drawn in: in a spread even pages lie on the left, odd ones on the right.
    public func column(ofPage index: Int) -> Int {
        columns == 2 ? ((index % 2) + 2) % 2 : 0
    }
}

/// The numbers under the columns of a spread: "15/17" under the left one, "16/17" under the right one.
public enum ColumnNumbers {
    /// The 1-based numbers of the pages at `index` and after it, out of the chapter's `count` pages; nil for a
    /// column that shows no page of the chapter (past its end, or the closing page of the book).
    public static func numbers(at index: Int, columns: Int, count: Int) -> [Int?] {
        (0..<max(columns, 1)).map { column in
            let page = index + column
            return page >= 0 && page < count ? page + 1 : nil
        }
    }
}
