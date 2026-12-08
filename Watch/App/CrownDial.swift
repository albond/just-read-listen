import SwiftUI
import WatchKit
import WatchLink

/// One value set with the crown, alone on its screen: a ring in the key colour cut into segments at its marks, a
/// symbol and the value under it. Every step is the crown's own detent; a mark adds a light tap, the home value a
/// firmer one. The value goes to iPhone once the crown rests, and when the screen closes; until iPhone's state
/// carries it, iPhone's own value does not move the dial back. The speed and the volume screens are this dial with
/// their own scale (`DialScale.speed`, `DialScale.volume`).
struct CrownDial: View {
    let scale: DialScale
    /// The value iPhone reports, or the watch's guess while a command is on its way; nil while iPhone reports none.
    let value: Double?
    /// The value in the last state iPhone itself sent, never the guess: a value sent is on its way until it is here.
    var phoneValue: Double?
    let palette: WatchPalette

    @Environment(WatchSession.self) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.scenePhase) private var scenePhase
    /// Where the crown is, in detents (`DialScale.slots`). The one state a detent changes, so each detent draws
    /// the screen once.
    @State private var position: Double
    /// The crown is turning; it rests once `onIdle` comes.
    @State private var turning = false
    /// The crown turns fast: the marks are not tapped and the number does not roll.
    @State private var fast = false
    /// The value last sent, so a rest at the same value sends nothing.
    @State private var sent: Double?
    /// A value sent and not yet seen back from iPhone: until then iPhone's own value does not replace it.
    @State private var awaiting: Double?
    @State private var pace = EmphasisPace()
    @FocusState private var crownFocused: Bool

    init(scale: DialScale, value: Double?, phoneValue: Double? = nil, palette: WatchPalette) {
        self.scale = scale
        self.value = value
        self.phoneValue = phoneValue
        self.palette = palette
        _position = State(initialValue: Double(scale.slot(for: scale.start)))
    }

    var body: some View {
        GeometryReader { box in
            let side = min(box.size.width, box.size.height)
            ZStack {
                ring(side: side)
                centre(side: side)
            }
            .frame(width: box.size.width, height: box.size.height)
        }
        .aspectRatio(1, contentMode: .fit)
        .padding(6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(scale.label)
        .accessibilityValue(unknown ? Text(verbatim: "") : scale.accessibilityValue(shown))
        .accessibilityIdentifier(scale.identifier)
        .accessibilityAdjustableAction { direction in
            let steps = direction == .increment ? 1 : direction == .decrement ? -1 : 0
            take(scale.stepped(shown, steps))
            commit()
        }
        .focusable()
        .focused($crownFocused)
        .digitalCrownRotation(detent: $position, from: 0, through: Double(scale.slots.count - 1), by: 1,
                              sensitivity: scale.sensitivity, isContinuous: false, isHapticFeedbackEnabled: true,
                              onChange: { event in
                                  let quick = abs(event.velocity) > scale.fastVelocity
                                  if quick != fast { fast = quick }
                                  if !turning { turning = true }
                              },
                              onIdle: {
                                  fast = false
                                  turning = false
                                  commit()
                              })
        // The ring is the crown's indicator; the system's bar at the edge would be a second one.
        .digitalCrownAccessory(.hidden)
        // One feedback for every value shown: a tap on a mark, a firmer one on the home value, nothing in between
        // (the crown's own detent is felt there).
        .sensoryFeedback(trigger: shown) { old, new in
            turning ? pace.feedback(from: old, to: new, fast: fast, on: scale) : nil
        }
        .containerBackground(for: .navigation) { FaceBackground(palette: palette) }
        .onAppear {
            if let value {
                take(value)
            } else {
                // Nothing to show yet: the crown starts at the scale's start, which is not sent unless turned.
                take(scale.start)
                sent = shown
            }
            crownFocused = true
        }
        // iPhone's value, changed there, while the crown rests and nothing sent is on its way. The watch's own guess
        // of the value sent, and a state iPhone sent before it had it, do not move the crown.
        .onChange(of: value) { _, now in
            guard awaiting == nil, !turning else { return }
            follow(now)
        }
        // The value sent is on its way until a state from iPhone carries it.
        .onChange(of: phoneValue) { _, phone in
            // iPhone may store a level a little off the one sent (the system rounds it): its step is what counts.
            guard let awaiting, let phone, abs(scale.grid(phone) - awaiting) < 0.001 else { return }
            self.awaiting = nil
        }
        // A state with the value sent may never come (iPhone took another, or could not set it): once the command's
        // window is over, what is shown is iPhone's own value again.
        .task(id: awaiting) {
            guard awaiting != nil else { return }
            try? await Task.sleep(for: .seconds(session.commandWindow + 1))
            guard !Task.isCancelled, awaiting != nil else { return }
            awaiting = nil
            // Read now: `value` is the value this task began with, and the guess has gone by now.
            if !turning, let now = session.reading().flatMap(scale.reading) { follow(now) }
        }
        // iPhone did not answer: what is shown is iPhone's own value again, with the line that says so.
        .onChange(of: session.commandStatus) { _, status in
            guard status == .unanswered else { return }
            awaiting = nil
            if !turning { follow(value) }
        }
        // The wrist raised, the app brought back: the crown is the dial's again.
        .onChange(of: dimmed) { crownFocused = true }
        .onChange(of: scenePhase) { _, phase in if phase == .active { crownFocused = true } }
        .onDisappear { commit() }
    }

    /// The track cut into the scale's segments by a dash, and the fill over it with the same dash trimmed to the
    /// value, so the fill's gaps fall on the track's. Only the trim changes with the value.
    private func ring(side: CGFloat) -> some View {
        let line = side * 0.065
        let segment = Double.pi * (side - line) / Double(scale.segments)
        let gap = max(0.28 * line, 2)
        // The gaps sit across the marks, one of them at the top.
        let style = StrokeStyle(lineWidth: line, lineCap: .butt, dash: [segment - gap, gap], dashPhase: segment - gap / 2)
        let fill = unknown ? 0 : scale.fraction(shown)
        return ZStack {
            Circle()
                .inset(by: line / 2)
                .stroke(palette.key.opacity(palette.isLight ? 0.22 : 0.3), style: style)
            Circle()
                .inset(by: line / 2)
                .trim(from: 0, to: fill)
                .stroke(palette.key, style: style)
                .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: fill)
        }
        // From the top, clockwise.
        .rotationEffect(.degrees(-90))
    }

    /// The symbol, the value and its unit, and a line when iPhone did not answer.
    private func centre(side: CGFloat) -> some View {
        let symbol = scale.symbol(unknown ? nil : shown)
        return VStack(spacing: side * 0.02) {
            Image(systemName: symbol)
                .font(.system(size: side * 0.17, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: symbol)
            if !unknown {
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    scale.number(shown)
                        .font(.system(size: side * 0.25, design: .rounded).weight(.semibold).monospacedDigit())
                        .contentTransition(fast ? .identity : reduceMotion ? .opacity : .numericText(value: shown))
                        .animation(fast ? nil : .snappy(duration: 0.18), value: shown)
                    Text(verbatim: scale.unit)
                        .font(.system(size: side * 0.15, design: .rounded).weight(.semibold))
                        .foregroundStyle(palette.key)
                }
                .lineLimit(1)
            }
            if session.commandStatus == .unanswered {
                Text("iPhone did not answer")
                    .font(.footnote)
                    .foregroundStyle(palette.key)
                    .lineLimit(1)
            }
        }
        .minimumScaleFactor(0.6)
        .frame(width: side * 0.62)
        .foregroundStyle(palette.foreground)
    }

    /// The value shown: the crown's while it turns, else iPhone's.
    private var shown: Double {
        scale.value(at: position)
    }

    /// iPhone reports no value, and none is being set: the ring is empty and the number left out.
    private var unknown: Bool {
        value == nil && !turning && awaiting == nil
    }

    /// Shows a value and puts the crown on it.
    private func take(_ value: Double) {
        position = Double(scale.slot(for: value))
    }

    /// Shows iPhone's own value: iPhone has it, so it is not sent back.
    private func follow(_ value: Double?) {
        guard let value else { return }
        take(value)
        sent = shown
    }

    /// Sends the value shown, if it differs from what was last sent. iPhone's value is compared on the grid: a level
    /// between two steps (iPhone's own buttons move in sixteenths) is not sent back only for opening the screen.
    private func commit() {
        let new = shown
        if let base = sent ?? value.map(scale.grid), abs(new - base) <= 0.001 { return }
        sent = new
        awaiting = new
        session.send(scale.command(new))
    }
}

/// When the last tap was felt, so taps come no closer than the scale's `emphasisGap`. A plain object: the feedback
/// closure notes the time without drawing the screen again.
final class EmphasisPace {
    private var last = Date.distantPast

    func feedback(from old: Double, to new: Double, fast: Bool, on scale: DialScale) -> SensoryFeedback? {
        guard old != new else { return nil }
        let feedback: SensoryFeedback? = if scale.isHome(new) {
            .impact(weight: .medium)
        } else if scale.isMark(new), !fast {
            .selection
        } else {
            nil
        }
        guard let feedback, Date.now.timeIntervalSince(last) >= scale.emphasisGap else { return nil }
        last = .now
        return feedback
    }
}

/// What a `CrownDial` sets and how it feels: its values, one per detent, the marks the ring is cut at and the
/// crown taps on, the symbol and the words for a value, and the command that sends it to iPhone.
struct DialScale {
    /// The value at each detent, low to high; a value held for extra detents is there more than once.
    let slots: [Double]
    /// The ring's segments: the gaps between them fall on the marks.
    let segments: Int
    /// How far the crown turns for one step.
    var sensitivity = DigitalCrownRotationalSensitivity.medium
    /// A crown turning faster than this (rotations a second) skips the marks' taps.
    var fastVelocity = 1.2
    /// The least time between two taps.
    var emphasisGap: TimeInterval = 0.12
    /// Where the crown stands before the value is known.
    let start: Double
    /// The value on the grid nearest to any value, inside the range.
    let grid: (Double) -> Double
    /// A number of steps up (positive) or down, for VoiceOver's swipe.
    let stepped: (Double, Int) -> Double
    /// A mark: the ring's gap and a light tap.
    let isMark: (Double) -> Bool
    /// The usual value: a firmer tap.
    let isHome: (Double) -> Bool
    /// The symbol over the number; nil while the value is unknown.
    let symbol: (Double?) -> String
    /// The number, without its unit.
    let number: (Double) -> Text
    /// The unit after the number, in the key colour.
    let unit: String
    let label: Text
    let accessibilityValue: (Double) -> Text
    let identifier: String
    /// The command that sets the value on iPhone.
    let command: (Double) -> RemoteCommand
    /// The value a reading from iPhone carries.
    let reading: (NowReading) -> Double?

    func slot(for value: Double) -> Int {
        slots.firstIndex(of: grid(value)) ?? 0
    }

    func value(at position: Double) -> Double {
        slots[min(max(Int(position.rounded()), 0), slots.count - 1)]
    }

    /// The part of the ring a value fills: the lowest empty, the highest full.
    func fraction(_ value: Double) -> Double {
        guard let low = slots.first, let high = slots.last, high > low else { return 0 }
        return (grid(value) - low) / (high - low)
    }
}

extension DialScale {
    /// The reading speed: 0.5× to 3× in steps of 0.05, a mark on every quarter, 1× tapped firmly and held for an
    /// extra detent, so the usual pace is easy to find.
    static let speed = DialScale(
        slots: SpeedDial.slots, segments: SpeedDial.segments, sensitivity: SpeedDial.sensitivity,
        fastVelocity: SpeedDial.fastVelocity, emphasisGap: SpeedDial.emphasisGap, start: 1,
        grid: SpeedDial.grid, stepped: Speed.stepped, isMark: SpeedDial.isQuarter, isHome: { $0 == 1 },
        symbol: { SpeedDial.symbol($0 ?? 1) },
        number: { Text($0, format: .number.precision(.fractionLength(2))) }, unit: "×",
        label: Text("Speed"), accessibilityValue: { Text("\(Speed.number($0)) times") }, identifier: "speedScreen",
        command: { .speed($0) }, reading: { $0.speed })

    /// iPhone's volume: 0 to 100% in steps of 5%, a mark on every quarter, the speaker's waves following the level.
    static let volume = DialScale(
        slots: VolumeDial.slots, segments: VolumeDial.segments, start: 0.5,
        grid: VolumeLevel.grid, stepped: VolumeLevel.stepped, isMark: VolumeDial.isQuarter, isHome: { _ in false },
        symbol: VolumeDial.symbol,
        number: { Text(Int(($0 * 100).rounded()), format: .number) }, unit: "%",
        label: Text("iPhone volume"),
        accessibilityValue: { Text($0, format: .percent.precision(.fractionLength(0))) }, identifier: "volumeScreen",
        command: { .volume($0) }, reading: { $0.volume })
}

/// The volume screen's steps: 0 to 1 in twentieths (5%), so every value is exact on the grid.
nonisolated enum VolumeDial {
    /// The ring's quarters.
    static let segments = 4

    static let slots: [Double] = (0...20).map { Double($0) / 20 }

    static func isQuarter(_ level: Double) -> Bool {
        Int((level * 20).rounded()) % 5 == 0
    }

    /// A speaker with as many waves as the level: struck through at 0, none up to a quarter, three past three
    /// quarters; two while the level is unknown.
    static func symbol(_ level: Double?) -> String {
        guard let level else { return "speaker.wave.2.fill" }
        return switch VolumeLevel.grid(level) {
        case ...0: "speaker.slash.fill"
        case ...0.25: "speaker.fill"
        case ...0.5: "speaker.wave.1.fill"
        case ...0.75: "speaker.wave.2.fill"
        default: "speaker.wave.3.fill"
        }
    }
}
