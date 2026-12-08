import SwiftUI
import WatchLink

/// The sleep timer's one menu, the same on every device and from every place (the reading strip, the Listen panel):
/// Turn Off while a timer runs, then 15 min, 30 min, End of chapter, the last custom choice, and "Custom…", which
/// opens a panel for any minutes or chapters. The watch offers the same list (`SleepSheet`).
struct SleepTimerMenu<MenuLabel: View>: View {
    let narrator: Narrator
    let label: MenuLabel
    @Environment(AppSettings.self) private var settings
    @State private var customOpen = false

    init(narrator: Narrator, @ViewBuilder label: () -> MenuLabel) {
        self.narrator = narrator
        self.label = label()
    }

    var body: some View {
        Menu {
            if narrator.sleep != nil {
                Button("Turn Off", systemImage: "moon.zzz") { narrator.setSleep(nil, settings: settings) }
            }
            Section("Sleep timer") {
                ForEach(SleepChoice.offered(custom: settings.sleepLast)) { choice in
                    Button {
                        // Chosen again, a timer starts over.
                        narrator.setSleep(choice, settings: settings)
                    } label: {
                        if narrator.sleep == choice {
                            Label(SleepNames.name(choice), systemImage: "checkmark")
                        } else {
                            Text(SleepNames.name(choice))
                        }
                    }
                }
                Button("Custom…") { customOpen = true }
            }
        } label: {
            label
        }
        .menuIndicator(.hidden)
        .accessibilityValue(Text(SleepNames.spoken(narrator)))
        .popover(isPresented: $customOpen) {
            SleepCustomPanel(narrator: narrator) { customOpen = false }
                // The system's own look, not the glass row's it hangs from, as every reader panel.
                .panelSurface()
                .environment(settings)
        }
    }
}

extension SleepTimerMenu where MenuLabel == Label<Text, Image> {
    /// The menu behind the moon button.
    init(narrator: Narrator) {
        self.init(narrator: narrator) {
            Label("Sleep timer", systemImage: narrator.sleep == nil ? "moon.zzz" : "moon.zzz.fill")
        }
    }
}

/// The sleep timer as a row of the Listen panel: what it does now (the time or chapters left, or Off), the whole row
/// opening the same menu as the strip's moon button.
struct SleepTimerRow: View {
    let narrator: Narrator

    var body: some View {
        SleepTimerMenu(narrator: narrator) {
            HStack {
                Label {
                    if let left = SleepLeft(narrator: narrator) {
                        left
                    } else {
                        Text(narrator.sleep.map(SleepNames.name) ?? String(localized: "Off"))
                    }
                } icon: {
                    Image(systemName: narrator.sleep == nil ? "moon.zzz" : "moon.zzz.fill")
                }
                .foregroundStyle(narrator.sleep == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
                .monospacedDigit()
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
    }
}

/// "Custom…": any minutes or chapters, typed or stepped, then Start. A reader panel like the others, hanging from
/// the button that opened it.
private struct SleepCustomPanel: View {
    let narrator: Narrator
    let done: () -> Void
    @Environment(AppSettings.self) private var settings
    @State private var minutes = ""
    @State private var chapters = ""

    var body: some View {
        PanelPage("Sleep timer") {
            PanelCard {
                AmountRow(title: String(localized: "Minutes"), text: $minutes, range: SleepChoice.minuteRange, step: 5) {
                    narrator.setSleep(.minutes($0), settings: settings)
                    done()
                }
                Divider()
                AmountRow(title: String(localized: "Chapters"), text: $chapters, range: SleepChoice.chapterRange, step: 1) {
                    narrator.setSleep(.chapters($0), settings: settings)
                    done()
                }
            }
        }
        .onAppear {
            if minutes.isEmpty { minutes = String(SleepChoice.initialMinutes(last: settings.sleepLast)) }
            if chapters.isEmpty { chapters = String(SleepChoice.initialChapters(last: settings.sleepLast)) }
        }
    }
}

/// Minutes or chapters to sleep after: typed, or stepped, then Start.
private struct AmountRow: View {
    let title: String
    @Binding var text: String
    let range: ClosedRange<Int>
    let step: Int
    let start: (Int) -> Void

    private var value: Int { min(max(Int(text) ?? range.lowerBound, range.lowerBound), range.upperBound) }
    /// The width of the longest amount the field can hold.
    @State private var amountWidth: CGFloat = 0

    var body: some View {
        // One line where the panel is wide enough; else the name and the amount above, the stepper and Start
        // under them. A word never breaks inside itself ("Mi/nu/te/s", "St/art").
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                name
                Spacer(minLength: 4)
                field
                stepper
                startButton
            }
            VStack(alignment: .trailing, spacing: 8) {
                HStack(spacing: 10) {
                    name
                    Spacer(minLength: 4)
                    field
                }
                HStack(spacing: 10) {
                    stepper
                    startButton
                }
            }
        }
    }

    private var name: some View {
        Text(title).lineLimit(1).fixedSize()
    }

    private var stepper: some View {
        Stepper(title, value: Binding(get: { value }, set: { text = String($0) }), in: range, step: step)
            .labelsHidden()
            .fixedSize()
    }

    private var startButton: some View {
        Button("Start") {
            text = String(value)
            start(value)
        }
        .buttonStyle(.borderless)
        .fontWeight(.semibold)
        .lineLimit(1)
        .fixedSize()
    }

    private var field: some View {
        TextField(title, text: $text)
            // The row's own title names it; a form would show the field's title beside it a second time.
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            // As wide as the longest amount, in the text's own size, so "60" is never cut.
            .frame(minWidth: amountWidth)
            .fixedSize()
            .background {
                Text(verbatim: String(repeating: "0", count: String(range.upperBound).count + 1)).monospacedDigit()
                    .hidden()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { amountWidth = $0 }
            }
            #if os(iOS) || os(visionOS)
            .keyboardType(.numberPad)
            #endif
            .onChange(of: text) { _, new in
                let digits = String(new.filter(\.isNumber).prefix(3))
                if digits != new { text = digits }
            }
            .accessibilityLabel(title)
    }
}
