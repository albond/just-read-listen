import Foundation

/// The colours of the reader's theme a page is shown in ("Match theme"): paper and ink are mapped to the theme's colours.
/// `map(_:)` applies the same mapping to one colour.
public struct PageTone: Sendable, Hashable {
    /// A colour in sRGB, 8 bits a channel.
    public struct RGB: Sendable, Hashable {
        public var red: UInt8
        public var green: UInt8
        public var blue: UInt8

        public init(red: UInt8, green: UInt8, blue: UInt8) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        /// From a 0xRRGGBB number.
        public init(hex: UInt32) {
            self.init(red: UInt8((hex >> 16) & 0xFF), green: UInt8((hex >> 8) & 0xFF), blue: UInt8(hex & 0xFF))
        }

        /// From components 0...1, as a colour resolved by the app gives them; values outside are clamped.
        public init(components red: Double, green: Double, blue: Double) {
            func byte(_ value: Double) -> UInt8 { UInt8((min(max(value.isFinite ? value : 0, 0), 1) * 255).rounded()) }
            self.init(red: byte(red), green: byte(green), blue: byte(blue))
        }

        /// The channels as 0...1.
        public var components: (red: Double, green: Double, blue: Double) {
            (Double(red) / 255, Double(green) / 255, Double(blue) / 255)
        }

        /// Relative luminance of the encoded values, 0...1, with the weights the system's hue rotation uses.
        var luminance: Double {
            let c = components
            return PageTone.weights.red * c.red + PageTone.weights.green * c.green + PageTone.weights.blue * c.blue
        }
    }

    /// What white paper becomes.
    public var paper: RGB
    /// What black print becomes.
    public var ink: RGB

    public init(paper: RGB, ink: RGB) {
        self.paper = paper
        self.ink = ink
    }

    /// The paper is darker than the print: a night theme, where lightness turns round.
    public var isDark: Bool { paper.luminance < ink.luminance }

    /// The colour that black becomes after the lightness turn (the paper on a dark theme, else the ink), and the one
    /// white becomes: the two ends of the straight line every channel is mapped along.
    public var ends: (low: RGB, high: RGB) { isDark ? (paper, ink) : (ink, paper) }

    /// The luminance weights of a hue rotation (Rec. 709 rounded, as SwiftUI's `hueRotation` and CSS use them).
    static let weights = (red: 0.213, green: 0.715, blue: 0.072)

    /// The colour one colour of a page becomes.
    public func map(_ colour: RGB) -> RGB {
        var (r, g, b) = colour.components
        if isDark {
            let shift = 1 - 2 * colour.luminance
            (r, g, b) = (min(max(r + shift, 0), 1), min(max(g + shift, 0), 1), min(max(b + shift, 0), 1))
        }
        let (low, high) = ends
        func line(_ value: Double, _ from: UInt8, _ to: UInt8) -> Double { (Double(from) + (Double(to) - Double(from)) * value) / 255 }
        return RGB(components: line(r, low.red, high.red), green: line(g, low.green, high.green), blue: line(b, low.blue, high.blue))
    }
}
