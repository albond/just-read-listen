import ReaderLayout
import SwiftUI

/// "Text and layout": the face, size, spacing, margins and paragraph rules of the page, what is taken from
/// the book, and how pages turn. Every change shows on the page behind at once.
struct TextSheet: View {
    /// The book is read in translation: it scrolls in one column, so columns and page turning wait.
    var translating = false
    /// Why they wait; More's mode choice says the same.
    static let translationNote: LocalizedStringKey = "A translation is read by scrolling. To turn pages, turn the translation off."

    @Environment(AppSettings.self) private var settings
    /// The window the sheet was opened from: the reading mode is that window's situation's own.
    @Environment(\.windowGeometry) private var geometry
    @Environment(\.dismiss) private var dismiss
    @Environment(\.panelTallest) private var tallest
    #if os(iOS) || os(visionOS)
    /// Compact width: the panel is a sheet (`presentationCompactAdaptation(.sheet)`), else a popover.
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    @ScaledMetric(relativeTo: .body) private var faceSize: CGFloat = 17

    var body: some View {
        #if os(iOS) || os(visionOS)
        if asSheet {
            // A sheet has the bar every panel sheet has: the title in the middle, Close at the leading edge.
            NavigationStack {
                panel.panelSheetBar("Text and layout") { dismiss() }
            }
            // The popover becomes a sheet as wide as it asks for (an iPhone held sideways): the stack asks for the
            // panel's width, else it asks only for its bar's and the sheet is a narrow strip that taps miss.
            .panelWidth()
        } else {
            panel
        }
        #else
        panel
        #endif
    }

    private var panel: some View {
        let fit = PanelFit(cap: tallest, fills: asSheet)
        return fit {
            ScrollView {
                page
            }
            // No standing scroller on the glass (a Mac with a mouse draws one for `.automatic`).
            .scrollIndicators(asSheet ? .automatic : .never)
        }
        // A popover is as tall as the content until it has to scroll (`PanelFit`); a sheet gives the content its own
        // width and height, whatever the screen. The width numbers are only clamps.
        .panelWidth()
        .tint(settings.accent.tint)
    }

    private var page: some View {
        @Bindable var settings = settings
        return VStack(alignment: .leading, spacing: 18) {
                if !asSheet {
                    // A popover has no bar: the title is on the panel, as on every other panel.
                    PanelTitle(Text("Text and layout"))
                }

                fontRow

                TextSection("Size and spacing") {
                    ValueSlider(label: "Size", value: $settings.fontSize, range: TextStyle.fontSizeRange, step: 1,
                                shown: "\(Int(settings.fontSize.rounded())) pt",
                                spoken: "\(Int(settings.fontSize.rounded())) points")
                    Divider()
                    ValueSlider(label: "Line spacing", value: $settings.text.lineHeight, range: TextStyle.lineHeightRange,
                                step: TextStyle.lineHeightStep, shown: lineHeightText, spoken: lineHeightText)
                }

                VStack(spacing: 0) {
                TextSection("Margins", collapsible: true) {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
                        MarginRow(label: "Left", symbol: "arrow.right.to.line", value: $settings.margins.left)
                        MarginRow(label: "Right", symbol: "arrow.left.to.line", value: $settings.margins.right)
                        MarginRow(label: "Top", symbol: "arrow.down.to.line", value: $settings.margins.top)
                        MarginRow(label: "Bottom", symbol: "arrow.up.to.line", value: $settings.margins.bottom)
                    }
                    Divider()
                    // On a wide screen one column's lines are kept to about this many characters: the side
                    // margins grow evenly. Two columns keep the margins above.
                    Toggle("Limit line length", isOn: Binding(get: { settings.lineLength > 0 },
                                                              set: { settings.lineLength = $0 ? LineLength.standard : 0 }))
                    if settings.lineLength > 0 {
                        let characters = String(localized: "About \(settings.lineLength) characters")
                        ValueSlider(label: "Line length",
                                    value: Binding(get: { Double(settings.lineLength) }, set: { settings.lineLength = Int($0.rounded()) }),
                                    range: Double(LineLength.range.lowerBound)...Double(LineLength.range.upperBound),
                                    step: Double(LineLength.step), shown: characters, spoken: characters)
                    }
                    Divider()
                    // The width of the text moves in steps of a few points: a window resized a little keeps its
                    // lines, the difference going to the side margins.
                    Toggle(isOn: $settings.widthSnap) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Steady text width")
                            Text("Small changes of the window's width go to the margins, so the lines stay as they are.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("reader.widthSnap")
                    Group {
                        if settings.layoutKey.device == .duo {
                            Text("For \(settings.layoutKey.situationName). Each orientation, open and closed, keeps its own margins.")
                        } else {
                            Text("For \(settings.layoutKey.situationName). Each orientation keeps its own margins.")
                        }
                    }
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } accessory: {
                    let standard = LayoutProfile.standard(for: settings.layoutKey).margins
                    if settings.margins != standard {
                        Button("Reset") { settings.margins = standard }
                            .font(.subheadline)
                            .accessibilityLabel("Reset margins")
                    }
                }
                .accessibilityIdentifier("reader.marginOptions")
                Divider()
                TextSection("Paragraphs", collapsible: true) {
                    Toggle("Justify", isOn: $settings.text.justify)
                    Divider()
                    Toggle("Hyphenate", isOn: $settings.text.hyphenate)
                    Divider()
                    Toggle("Indent the first line", isOn: $settings.text.indent)
                }
                Divider()
                TextSection("The book's own look", collapsible: true) {
                    Toggle("Use the book's fonts", isOn: $settings.text.bookFonts)
                    Divider()
                    Toggle(isOn: $settings.text.bookStyles) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Use the book's styles")
                            Text("Turn off for badly formatted files").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    Toggle("Remove blank lines and extra spaces", isOn: $settings.text.trim)
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Join wrapped lines")
                        Picker("Join wrapped lines", selection: $settings.text.joinLines) {
                            Text("Automatic").tag(JoinLines.automatic)
                            Text("Always").tag(JoinLines.always)
                            Text("Never").tag(JoinLines.never)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .accessibilityIdentifier("reader.joinLines")
                        Text("Sets the short lines of a plain text file as paragraphs")
                            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Divider()
                TextSection("Columns and page turning", collapsible: true) {
                    // Where the controls sit on a closed foldable; shown only there.
                    DuoControlsPicker()
                    Picker("Columns", selection: $settings.columns) {
                        Text("One column").tag(1)
                        Text("Two columns").tag(2)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(translating)
                    if settings.showsTwoColumns, !translating {
                        Text("Two columns are read by turning pages, with a page number under each. To scroll, choose one column.")
                            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else {
                        if settings.columns == 2, !translating {
                            Text("Two columns don't fit at this size. One is shown until they do.")
                                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Divider()
                        Picker("Page turning", selection: modeChoice) {
                            ForEach(ReaderMode.allCases) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .disabled(translating)
                        Text(translating ? Self.translationNote : modeNote)
                            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityIdentifier("reader.columnOptions")
                }

                if asSheet {
                    Text("Move a slider and the book behind this panel shows the change at once.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12)
                }
            }
            .toggleStyle(.switch)
            .padding(16)
    }

    /// Shown as a sheet (a phone's compact width) rather than a popover hanging from its button.
    private var asSheet: Bool {
        #if os(iOS) || os(visionOS)
        sizeClass == .compact
        #else
        false
        #endif
    }

    /// The face, written in itself, picked from a menu: one row above the rest, as it changes most.
    private var fontRow: some View {
        let face = settings.text.font.usable
        return Menu {
            Picker("Font", selection: Binding(get: { settings.text.font.usable }, set: { settings.text.font = $0 })) {
                ForEach(ReaderFont.available) { font in
                    Text(font.label).font(font.swiftUIFont(size: faceSize)).tag(font)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 8) {
                Text("Font").foregroundStyle(.primary)
                Spacer(minLength: 8)
                Text(face.label)
                    .font(face.swiftUIFont(size: faceSize))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.pressable)
        .menuIndicator(.hidden)
        .accessibilityLabel("Font")
        .accessibilityValue(Text(face.label))
    }

    private var lineHeightText: String {
        settings.text.lineHeight.formatted(.number.precision(.fractionLength(2)))
    }

    private var mode: ReaderMode {
        geometry?.readerMode(settings) ?? settings.readerMode
    }

    private var modeChoice: Binding<ReaderMode> {
        Binding(get: { mode }, set: { mode in
            if let geometry { geometry.choose(mode, in: settings) } else { settings.readerMode = mode }
        })
    }

    private var modeNote: LocalizedStringKey {
        switch mode {
        case .pages: "Whole pages. Pull a page by its corner, tap an edge or press an arrow key to turn it."
        case .scroll: "The book scrolls on from one chapter to the next as one column."
        }
    }
}

/// A group of settings. The frequent ones show at once: a headline over rows on a quiet rounded card. The detailed
/// ones are a row with a chevron that opens the same card in place, so the sheet stays short.
private struct TextSection<Content: View, Accessory: View>: View {
    let title: LocalizedStringKey
    let collapsible: Bool
    let content: Content
    let accessory: Accessory
    @State private var open = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ title: LocalizedStringKey, collapsible: Bool = false, @ViewBuilder content: () -> Content,
         @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.collapsible = collapsible
        self.content = content()
        self.accessory = accessory()
    }

    var body: some View {
        if collapsible {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy) { open.toggle() }
                } label: {
                    HStack {
                        Text(title).font(.headline).foregroundStyle(.primary)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(open ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityAddTraits(.isHeader)
                .accessibilityValue(open ? Text("Expanded") : Text("Collapsed"))
                if open {
                    card {
                        accessory
                        content
                    }
                    .padding(.bottom, 8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    accessory
                }
                .padding(.horizontal, 12)
                card { content }
            }
        }
    }

    /// Rows on a quiet rounded background, the full width of the sheet.
    private func card(@ViewBuilder _ rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) { rows() }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

extension TextSection where Accessory == EmptyView {
    init(_ title: LocalizedStringKey, collapsible: Bool = false, @ViewBuilder content: () -> Content) {
        self.init(title, collapsible: collapsible, content: content) { EmptyView() }
    }
}

/// A named slider with its value written beside the name.
private struct ValueSlider: View {
    let label: LocalizedStringKey
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    /// The value as written on screen and as read aloud.
    let shown: String
    let spoken: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                Spacer()
                Text(shown).monospacedDigit().foregroundStyle(.secondary)
            }
            .accessibilityHidden(true)
            SteppedSlider(value: $value, range: range, step: step)
                .accessibilityLabel(Text(label))
                .accessibilityValue(Text(spoken))
        }
    }
}

/// A slider that keeps to whole steps and looks the same everywhere: a plain track with no tick marks (the Mac draws
/// a tick for every step of a slider given one, so there the value is rounded to the step instead).
struct SteppedSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double

    init(value: Binding<Double>, range: ClosedRange<Double>, step: Double) {
        _value = value
        self.range = range
        self.step = step
    }

    /// For a whole-number setting.
    init(value: Binding<Int>, range: ClosedRange<Double>, step: Double) {
        _value = Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Int($0.rounded()) })
        self.range = range
        self.step = step
    }

    /// The side of each step button, and the least height of the row: a finger's width.
    @ScaledMetric(relativeTo: .body) private var target: CGFloat = 44

    var body: some View {
        // A button a step down and one a step up on either side of the track, each a whole finger wide, so a value
        // is set without having to hit the thumb; the track itself is a finger tall.
        HStack(spacing: 4) {
            stepButton(-1, symbol: "minus")
            slider.frame(minHeight: target)
            stepButton(1, symbol: "plus")
        }
        // One adjustable element for VoiceOver: the buttons do what swiping up and down does.
        .accessibilityElement(children: .ignore)
        .accessibilityValue(Text(value, format: .number.precision(.fractionLength(step < 1 ? 1 : 0))))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = SliderStep.moved(value, by: 1, step: step, in: range)
            case .decrement: value = SliderStep.moved(value, by: -1, step: step, in: range)
            @unknown default: break
            }
        }
    }

    @ViewBuilder
    private var slider: some View {
        #if os(macOS)
        Slider(value: Binding(get: { value }, set: { new in
            let steps = ((new - range.lowerBound) / step).rounded()
            value = min(max(range.lowerBound + steps * step, range.lowerBound), range.upperBound)
        }), in: range)
        #else
        Slider(value: $value, in: range, step: step)
        #endif
    }

    private func stepButton(_ steps: Int, symbol: String) -> some View {
        let moved = SliderStep.moved(value, by: steps, step: step, in: range)
        return Button {
            value = moved
        } label: {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: target, height: target)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .buttonRepeatBehavior(.enabled)
        .disabled(moved == value)
    }
}

/// One side of the text border: a slider with the value in points.
private struct MarginRow: View {
    let label: LocalizedStringKey
    let symbol: String
    @Binding var value: Double

    var body: some View {
        GridRow {
            Label(label, systemImage: symbol).labelStyle(.iconOnly).foregroundStyle(.secondary).scaledFrame(width: 18)
            SteppedSlider(value: $value, range: TextMargins.range, step: 2)
                .accessibilityLabel(Text(label))
                .accessibilityValue(Text("\(Int(value)) points"))
            Text("\(Int(value))").font(.footnote.monospacedDigit()).foregroundStyle(.secondary).scaledFrame(width: 26, relativeTo: .footnote, alignment: .trailing)
        }
    }
}

extension ReaderFont {
    /// For labels and previews drawn by SwiftUI.
    func swiftUIFont(size: CGFloat, bold: Bool = false, italic: Bool = false) -> Font {
        Font(font(size: size, bold: bold, italic: italic))
    }
}

extension LayoutKey {
    /// The situation in words, for the margins it keeps: "iPhone in portrait", "iPhone Duo, open, in landscape".
    var situationName: String {
        let orientation = orientation == .landscape ? String(localized: "in landscape") : String(localized: "in portrait")
        switch device {
        case .phone: return String(localized: "iPhone \(orientation)")
        case .pad: return String(localized: "iPad \(orientation)")
        case .mac: return String(localized: "a Mac window \(orientation)")
        case .duo:
            switch posture {
            case .open: return String(localized: "iPhone Duo open, \(orientation)")
            case .half: return String(localized: "iPhone Duo half open")
            default: return String(localized: "iPhone Duo closed, \(orientation)")
            }
        }
    }
}

private extension View {
    /// The width "Text and layout" asks for. The numbers are only clamps: a sheet gives the panel its own width.
    func panelWidth() -> some View {
        frame(minWidth: 280, idealWidth: 340, maxWidth: .infinity)
    }
}
