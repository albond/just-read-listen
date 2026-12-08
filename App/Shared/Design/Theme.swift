import ReaderCore
import SwiftUI

extension Color {
    nonisolated init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    /// A colour that follows the light or dark appearance. The system resolves it on any thread (SwiftUI renders
    /// animations off the main thread), so the two colours are made beforehand and the resolving closure is
    /// nonisolated and only picks one.
    nonisolated init(light: Color, dark: Color) {
        #if os(macOS)
        let lightColor = NSColor(light), darkColor = NSColor(dark)
        self.init(nsColor: NSColor(name: nil) { @Sendable appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? darkColor : lightColor
        })
        #else
        let lightColor = UIColor(light), darkColor = UIColor(dark)
        self.init(uiColor: UIColor { @Sendable traits in traits.userInterfaceStyle == .dark ? darkColor : lightColor })
        #endif
    }

    nonisolated init(light: UInt32, dark: UInt32) {
        self.init(light: Color(hex: light), dark: Color(hex: dark))
    }
}

/// Paper below, glass above: the only colours are covers, the status ribbon and one accent the reader picks.
enum Palette {
    static let paper = Color(light: 0xF1F2F4, dark: 0x000000)
    static let surface = Color(light: 0xFFFFFF, dark: 0x1C1C1E)
    #if os(visionOS)
    // On visionOS the words stand on the window's glass, which takes the light of the room: the system's label
    // colours stay readable on it where greys made for paper fade.
    static let ink = Color.primary
    static let ink2 = Color.secondary
    static let ink3 = Color.secondary
    #else
    static let ink = Color(light: 0x15171A, dark: 0xF2F2F3)
    static let ink2 = Color(light: 0x5B616B, dark: 0xA4A8B0)
    static let ink3 = Color(light: 0x8E949D, dark: 0x6E737B)
    #endif
    static let line = Color(light: Color(hex: 0x15171A).opacity(0.10), dark: Color.white.opacity(0.13))
}

/// The accent the reader chose. Presets carry a light and a dark tone; a custom colour is used as is.
enum Accent: Hashable {
    case peach, petrol, cobalt, violet, orange, carmine, ink
    case custom(UInt32)

    /// The colour the app starts with: a soft peach.
    static let standard: Accent = .peach
    static let presets: [Accent] = [.peach, .petrol, .cobalt, .violet, .orange, .carmine, .ink]

    var key: String {
        switch self {
        case .peach: "peach"
        case .petrol: "petrol"
        case .cobalt: "cobalt"
        case .violet: "violet"
        case .orange: "orange"
        case .carmine: "carmine"
        case .ink: "ink"
        case .custom: "custom"
        }
    }

    var name: String {
        switch self {
        case .peach: String(localized: "Peach")
        case .petrol: String(localized: "Petrol")
        case .cobalt: String(localized: "Cobalt")
        case .violet: String(localized: "Violet")
        case .orange: String(localized: "Orange")
        case .carmine: String(localized: "Carmine")
        case .ink: String(localized: "Ink")
        case .custom: String(localized: "Custom")
        }
    }

    /// The accent's own light and dark tones.
    private var tones: (light: UInt32, dark: UInt32) {
        switch self {
        case .peach: (0xEC8D64, 0xF7A982)
        case .petrol: (0x0B7A85, 0x3CC6D3)
        case .cobalt: (0x2F5FE0, 0x7C9BFF)
        case .violet: (0x6A4BD6, 0xA792FF)
        case .orange: (0xD9601A, 0xFF9A4D)
        case .carmine: (0xC4213F, 0xFF5A76)
        case .ink: (0x15171A, 0xF2F2F3)
        case .custom(let hex): (hex, hex)
        }
    }

    /// The accent as it fills things: ribbons, status marks, the sentence being read, covers.
    var color: Color {
        if case .custom(let hex) = self { return Color(hex: hex) }
        return Color(light: tones.light, dark: tones.dark)
    }

    /// The darkest light background words in the accent sit on: the shelf's paper. Grouped forms (0xF2F2F7) and
    /// white are lighter, so a tint that reads here reads there too.
    static let darkestLightBackground: UInt32 = 0xF1F2F4
    /// The lightest dark background words in the accent sit on: sheets and grouped forms.
    static let lightestDarkBackground: UInt32 = 0x1C1C1E

    /// The accent for links, ticks, icons and words: deep enough on a light background, and light enough on a
    /// dark one, to be read easily (a contrast of at least 4.5 to 1). The soft peach of the fills is too pale for
    /// words on paper, so on light backgrounds it turns a burnt peach.
    var tint: Color { Color(light: tintTones.light, dark: tintTones.dark) }

    var tintTones: (light: UInt32, dark: UInt32) {
        let light = self == .peach ? 0xA34E27 : Contrast.readable(tones.light, on: Self.darkestLightBackground)
        return (light, Contrast.readable(tones.dark, on: Self.lightestDarkBackground))
    }

    /// The fill of prominent buttons: deep enough in both appearances for the white label on it (`onFill`) to
    /// read at 4.5 to 1. The pale tones that words use on dark backgrounds would wash a white label out.
    var fill: Color { Color(light: fillTones.light, dark: fillTones.dark) }

    var fillTones: (light: UInt32, dark: UInt32) {
        switch self {
        case .peach: return (0xA34E27, 0xA34E27)
        // Near-black ink would vanish on a dark background, so there the button is a dark grey.
        case .ink: return (tones.light, 0x55585E)
        default:
            let deep = Contrast.readable(tones.light, on: Self.onFillTone)
            return (deep, deep)
        }
    }

    static let onFillTone: UInt32 = 0xFFFFFF
    /// The label on `fill`.
    var onFill: Color { Color(hex: Self.onFillTone) }

    /// Text and icons drawn on top of the accent.
    var onColor: Color {
        // Peach is light: dark text reads on it in both appearances.
        if case .peach = self { return Color(hex: 0x1F1D1C) }
        if case .custom(let hex) = self {
            let r = Double((hex >> 16) & 0xFF), g = Double((hex >> 8) & 0xFF), b = Double(hex & 0xFF)
            return (0.299 * r + 0.587 * g + 0.114 * b) > 160 ? Color(hex: 0x0A0A0A) : .white
        }
        return Color(light: 0xFFFFFF, dark: 0x0A0A0A)
    }

    var storageValue: String {
        if case .custom(let hex) = self { return String(format: "#%06X", hex) }
        return key
    }

    init(storageValue: String) {
        if storageValue.hasPrefix("#"), let hex = UInt32(storageValue.dropFirst(), radix: 16) {
            self = .custom(hex)
        } else {
            self = Accent.presets.first { $0.key == storageValue } ?? .standard
        }
    }
}

extension ReadingStatus {
    var label: String {
        switch self {
        case .reading: String(localized: "Reading")
        case .toRead: String(localized: "To read")
        case .paused: String(localized: "Paused")
        case .finished: String(localized: "Finished")
        case .dropped: String(localized: "Dropped")
        }
    }

    var symbol: String {
        switch self {
        case .reading: "book"
        case .toRead: "bookmark"
        case .paused: "pause.circle"
        case .finished: "checkmark.circle"
        case .dropped: "xmark.circle"
        }
    }

    /// Reading takes the accent; the other statuses have fixed colours.
    func color(accent: Color) -> Color {
        switch self {
        case .reading: accent
        case .toRead: Color(light: 0x5F7896, dark: 0x8FA6C2)
        case .paused: Color(light: 0xC98A00, dark: 0xF2B93B)
        case .finished: Color(light: 0x2E8B57, dark: 0x5BD08C)
        case .dropped: Color(hex: 0x8B9098)
        }
    }
}

/// A status's colour as a dot before its name in a menu. A menu draws a symbol (a palette one too) in its own text
/// colour whatever colour the view gives it, so the dot is a small picture drawn in the colour, which a menu shows
/// as it is.
struct StatusDot: View {
    let color: Color
    @Environment(\.colorScheme) private var scheme
    /// The dot's side: a menu's small symbol, following the text size.
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 11

    var body: some View {
        let size = CGSize(width: side, height: side)
        #if os(macOS)
        // Drawn each time the menu draws it, so the colour follows the appearance there.
        let fill = NSColor(color)
        Image(nsImage: NSImage(size: size, flipped: false) { rect in
            fill.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        })
        #else
        let fill = UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light))
        Image(uiImage: UIGraphicsImageRenderer(size: size).image { context in
            fill.setFill()
            context.cgContext.fillEllipse(in: CGRect(origin: .zero, size: size))
        }.withRenderingMode(.alwaysOriginal))
        #endif
    }
}

extension View {
    /// Liquid Glass for a custom floating control. One that is touched (it holds a button: Undo, Cancel) is
    /// interactive glass, which answers the finger as the system's glass does; at rest the two look the same.
    func floatingGlass(in shape: some Shape = Capsule(), interactive: Bool = false) -> some View {
        glassEffect(.regular.interactive(interactive), in: shape)
    }

    /// A button or menu of a window's bar (toolbar, navigation bar): its symbol in the accent, as the controls on the
    /// glass row and the bar of a phone show theirs. The Mac draws bar items in the label colour unless told.
    /// visionOS draws a bar's items in white on its glass and fills a tinted menu with the tint, so it keeps its own.
    @ViewBuilder
    func barTint() -> some View {
        #if os(visionOS)
        tint(nil)
        #else
        foregroundStyle(.tint)
        #endif
    }

    /// A button of a sheet's bar (Done, Save, Cancel): a capsule of glass, as the bar of a phone's sheet draws it. The
    /// Mac would set it in the sheet's footer as an opaque bezel. There the button that confirms (`confirms`) is the
    /// sheet's default button, which the system always fills: it takes the primary action's look (the accent's deep
    /// fill, a label that reads on it); the others are clear glass with their word in the accent.
    func sheetBarButton(confirms: Bool = false) -> some View {
        #if os(macOS)
        modifier(SheetBarButton(confirms: confirms))
        #else
        self
        #endif
    }

    /// The primary action button: prominent glass in the accent's fill, with a label that reads on it.
    func primaryActionStyle() -> some View {
        modifier(PrimaryAction())
    }

    /// A toolbar or bar switch that is on, with the selected accessibility trait: on the glass of `GlassControls`
    /// its circle is filled with the accent; in a system bar a soft disc of the accent is behind it.
    func switchedOn(_ on: Bool) -> some View {
        modifier(SwitchedOnModifier(on: on))
    }
}

private struct SwitchedOnModifier: ViewModifier {
    let on: Bool
    @Environment(\.inGlassControls) private var onGlass

    func body(content: Content) -> some View {
        Group {
            if onGlass {
                // The control's own style draws the fill (`GlassControlStyle`).
                content.environment(\.controlSwitchedOn, on)
            } else {
                content
                    .background { Circle().fill(.tint.opacity(on ? 0.18 : 0)).scaledFrame(width: 40, height: 40, relativeTo: .title3) }
            }
        }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// A bar of progress the same on every device: the share done in the tint over a track that shows on any
/// background (the Mac's own bar has no track on a grouped form's grey).
struct TrackedBarStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        let done = min(max(configuration.fractionCompleted ?? 0, 0), 1)
        Capsule()
            .fill(.fill.secondary)
            .overlay {
                Rectangle().fill(.tint).scaleEffect(x: done, y: 1, anchor: .leading)
            }
            .clipShape(Capsule())
            .scaledFrame(height: 5, relativeTo: .footnote)
            .frame(maxWidth: .infinity)
            .accessibilityElement()
            .accessibilityAddTraits(.updatesFrequently)
            .accessibilityValue(Text(done, format: .percent.precision(.fractionLength(0))))
    }
}

extension ProgressViewStyle where Self == TrackedBarStyle {
    static var tracked: TrackedBarStyle { TrackedBarStyle() }
}

#if !os(tvOS)
/// Shared toolbar item visibility ranking: step 0 sits just below `.high`, and each higher step drops one level lower.
enum ToolbarRank {
    @available(iOS 27.0, macOS 27.0, *)
    @available(visionOS, unavailable)
    static func priority(_ step: Int) -> ToolbarItemVisibilityPriority {
        var rank = ToolbarItemVisibilityPriority(lowerThan: .high)
        for _ in 0..<max(step, 0) { rank = ToolbarItemVisibilityPriority(lowerThan: rank) }
        return rank
    }
}
#endif

/// A bookmark or status ribbon with a V-notch at its bottom edge.
nonisolated struct Ribbon: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let notch = min(rect.width * 0.45, rect.height / 2)
        path.move(to: rect.origin)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY - notch))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

#if os(macOS)
private struct SheetBarButton: ViewModifier {
    let confirms: Bool

    func body(content: Content) -> some View {
        if confirms {
            // As a sheet's Done on iPhone: clear glass with the accent's word, a little heavier than Cancel.
            content.buttonStyle(.glass).buttonBorderShape(.capsule).foregroundStyle(.tint).fontWeight(.semibold)
        } else {
            content.buttonStyle(.glass).buttonBorderShape(.capsule).foregroundStyle(.tint)
        }
    }
}
#endif

private struct PrimaryAction: ViewModifier {
    @Environment(AppSettings.self) private var settings: AppSettings?

    func body(content: Content) -> some View {
        let accent = settings?.accent ?? .standard
        content.buttonStyle(.glassProminent).tint(accent.fill).foregroundStyle(accent.onFill)
    }
}

/// Contrast between colours as screens are read, and the nearest tone of a colour that reads on a background.
enum Contrast {
    static func luminance(_ hex: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let value = Double((hex >> shift) & 0xFF) / 255
            return value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    static func ratio(_ a: UInt32, _ b: UInt32) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// `hex` itself when it already reads on `background`, otherwise it moved step by step towards black (on a
    /// light background) or white (on a dark one) until it does.
    static func readable(_ hex: UInt32, on background: UInt32, target: Double = 4.5) -> UInt32 {
        let towards: UInt32 = luminance(background) > 0.5 ? 0x000000 : 0xFFFFFF
        var current = hex
        var step = 0.0
        while ratio(current, background) < target, step < 1 {
            step += 0.04
            current = mix(hex, towards, step)
        }
        return current
    }

    private static func mix(_ a: UInt32, _ b: UInt32, _ amount: Double) -> UInt32 {
        func channel(_ shift: UInt32) -> UInt32 {
            let x = Double((a >> shift) & 0xFF), y = Double((b >> shift) & 0xFF)
            return UInt32((x + (y - x) * amount).rounded()) << shift
        }
        return channel(16) | channel(8) | channel(0)
    }
}
