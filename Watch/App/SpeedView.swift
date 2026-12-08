import SwiftUI
import WatchLink

/// The reading speed alone, as the volume has its own screen: the crown's dial (`CrownDial`) with the speed's scale,
/// a ring in the key colour cut into ten quarter steps, a gauge and the speed under it. The crown turns the speed in
/// steps of 0.05 from 0.5× to 3×; every step is the crown's own detent, a quarter (0.75×, 1.25×…) adds a light tap,
/// 1× a firmer one and one extra detent, so the usual pace is easy to find. The speed goes to iPhone once the crown
/// rests, and when the screen closes.
struct SpeedView: View {
    /// The speed iPhone reports, or the watch's guess while a command is on its way.
    let speed: Double
    /// The speed in the last state iPhone itself sent, never the guess: a speed sent is on its way until it is here.
    var phoneSpeed: Double?
    let palette: WatchPalette

    var body: some View {
        CrownDial(scale: .speed, value: speed, phoneValue: phoneSpeed, palette: palette)
    }
}

/// The speed screen's steps and feel: 0.5× to 3× in steps of 0.05, with 1× held for extra detents.
nonisolated enum SpeedDial {
    /// How many extra detents 1× holds for.
    static let normalHold = 1
    /// How far the crown turns for one step.
    static let sensitivity = DigitalCrownRotationalSensitivity.medium
    /// A crown turning faster than this (rotations a second) skips the quarters' taps.
    static let fastVelocity = 1.2
    /// The least time between two taps.
    static let emphasisGap: TimeInterval = 0.12
    /// The ring's quarter steps.
    static let segments = 10

    /// The speed at each detent, in twentieths, so every value is exact on the grid (1.25, never 1.2500000000000002).
    static let slots: [Double] = (10...60).flatMap { twentieths -> [Double] in
        let value = Double(twentieths) / 20
        return twentieths == 20 ? Array(repeating: value, count: 1 + normalHold) : [value]
    }

    static func grid(_ speed: Double) -> Double {
        Speed.clamp(speed)
    }

    static func isQuarter(_ speed: Double) -> Bool {
        Int((speed * 20).rounded()) % 5 == 0
    }

    /// A gauge whose needle leans with the speed.
    static func symbol(_ speed: Double) -> String {
        switch grid(speed) {
        case ...Speed.range.lowerBound: "gauge.with.dots.needle.0percent"
        case ..<1: "gauge.with.dots.needle.33percent"
        case 1: "gauge.with.dots.needle.50percent"
        case ..<2: "gauge.with.dots.needle.67percent"
        default: "gauge.with.dots.needle.100percent"
        }
    }
}
