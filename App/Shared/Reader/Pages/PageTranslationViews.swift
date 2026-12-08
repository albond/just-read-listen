import CoreText
import Formats
import ReaderCore
import SwiftUI
#if os(iOS) || os(macOS)
import Translation
#endif
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// The Translate menu of a book of pictures, in More: show the translation, the book's language and the language
/// to translate into, and what is missing when the translator can't work yet. Shows nothing where Apple's
/// translator isn't (Apple TV, Apple Vision Pro), while Settings › Features has it off, or for a book with text.
struct PageTranslateMenu: View {
    let pager: PageReaderModel

    var body: some View {
        #if os(iOS) || os(macOS)
        if let translation = pager.translation {
            PageTranslateMenuContent(pager: pager, translation: translation)
        }
        #endif
    }
}

#if os(iOS) || os(macOS)
private struct PageTranslateMenuContent: View {
    let pager: PageReaderModel
    let translation: PageTranslationModel
    @Environment(AppSettings.self) private var settings

    var body: some View {
        TranslateMenu(
            isOn: Binding(get: { translation.isOn }, set: { value in
                pager.change { $0.translate = value }
                Task { await translation.recheck() }
            }),
            source: Binding(get: { pager.reader.book?.pageSettings?.textLanguage }, set: { value in
                pager.change { $0.textLanguage = value }
                Task { await translation.recheck() }
            }),
            target: Binding(get: { translation.target }, set: { value in
                settings.translateTo = value
                Task { await translation.recheck() }
            }),
            sourceChoices: translation.sourceChoices, targetChoices: translation.targetChoices,
            automaticSource: translation.automaticSource, state: translation.state,
            requestDownload: { translation.requestDownload() })
    }
}

/// The Translate menu in More, one for every kind of book: a book of pictures and a book of text offer
/// the same switch and the same pickers. Show the translation, the book's language and the language to translate
/// into, and what is missing when the translator can't work yet.
struct TranslateMenu: View {
    let isOn: Binding<Bool>
    let source: Binding<String?>
    let target: Binding<String>
    let sourceChoices: [String]
    let targetChoices: [String]
    let automaticSource: String?
    let state: PageTranslationModel.State
    let requestDownload: () -> Void

    var body: some View {
        Menu {
            Toggle(isOn: isOn) {
                Label("Show translation", systemImage: "character.bubble")
            }
            // The languages are looked up only while the translation is on.
            if isOn.wrappedValue {
                Picker(selection: source) {
                    Text(automaticLabel).tag(String?.none)
                    ForEach(sourceChoices, id: \.self) { Text(PageTranslationLanguages.name($0)).tag(String?.some($0)) }
                } label: {
                    Label("Language of the book", systemImage: "text.viewfinder")
                }
                .pickerStyle(.menu)
                Picker(selection: target) {
                    ForEach(targetChoices, id: \.self) { Text(PageTranslationLanguages.name($0)).tag($0) }
                } label: {
                    Label("Translate into", systemImage: "globe")
                }
                .pickerStyle(.menu)
                Divider()
                status
            }
        } label: {
            Label("Translate", systemImage: "translate")
        }
        // A menu's own check marks, on the switch and on every language: More's panel sets its switches as `.switch`,
        // which a menu item can't be, and each language of a picker in a menu is such an item too. Taken from the
        // panel, the languages showed greyed out and could not be chosen.
        .toggleStyle(.automatic)
        .accessibilityIdentifier("reader.translate")
    }

    private var automaticLabel: String {
        if let automatic = automaticSource {
            String(localized: "Automatic (\(PageTranslationLanguages.name(automatic)))")
        } else {
            String(localized: "Automatic")
        }
    }

    /// What the translator can do with these languages, and what to do when it can't yet.
    @ViewBuilder private var status: some View {
        switch state {
        case .checking:
            Button("Checking languages…", systemImage: "hourglass") {}.disabled(true)
        case .noLanguage:
            Button("Choose the language of the book", systemImage: "questionmark.bubble") {}.disabled(true)
        case .ready:
            Button("Ready: translated on this device", systemImage: "checkmark.circle") {}.disabled(true)
        case .sameLanguage:
            Button("The book is already in this language", systemImage: "equal.circle") {}.disabled(true)
        case .unsupported:
            Button("Apple’s translator can’t translate this pair yet", systemImage: "exclamationmark.bubble") {}.disabled(true)
        case .needsDownload:
            Button("Download languages…", systemImage: "arrow.down.circle") { requestDownload() }
            settingsPath
        }
    }

    /// Where the system keeps the translation languages, to add them there.
    @ViewBuilder private var settingsPath: some View {
        #if os(macOS)
        Button("Open Language & Region…", systemImage: "gear") {
            if let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
        }
        Button("Or add them in System Settings › General › Language & Region › Translation Languages", systemImage: "info.circle") {}
            .disabled(true)
        #else
        Button("Or add them in Settings › Apps › Translate", systemImage: "info.circle") {}.disabled(true)
        #endif
    }
}

/// The system's prompt to download the book's languages, shown when the reader asks for it in the Translate
/// menu. It needs a view on screen, so the page reader carries it.
struct PageTranslationDownloadHost: ViewModifier {
    let translation: PageTranslationModel?

    func body(content: Content) -> some View {
        content.translationTask(translation?.download) { session in
            // The system hands the session to this closure alone.
            nonisolated(unsafe) let session = session
            try? await session.prepareTranslation()
            await translation?.recheck()
        }
    }
}

/// The translations of a page's text, each written over the place its original was found, on paper of the colour
/// around it, in print that reads on that paper. While the page is translated, each block still waiting for its
/// translation is veiled (`TranslationFog`), and the veil clears as the translation comes in.
struct PageTranslationLayer: View {
    let blocks: [TranslatedRegion]
    /// The translations are still coming in: blocks with none yet are veiled.
    let arriving: Bool
    /// The size of the whole page in points.
    let pageSize: CGSize
    /// The part of the page the tile shows, in page points.
    let shownRegion: CGRect
    /// The translations on their paper, drawn under the page's turn into the theme's colours; or the veils, drawn
    /// over it.
    let part: Part
    /// The theme's colours the page is shown in ("Match theme"), nil for its own: a veil of the paper's colour takes
    /// the colour the paper shows.
    var tone: PageTone?

    enum Part {
        case patches
        case fog
    }

    var body: some View {
        GeometryReader { proxy in
            let sx = proxy.size.width / max(shownRegion.width, 1), sy = proxy.size.height / max(shownRegion.height, 1)
            let bounds = CGRect(origin: .zero, size: proxy.size)
            // A block that gave part of its box to another lies beneath it.
            let order = blocks.indices.sorted { (blocks[$0].beneath == true ? 0 : 1) < (blocks[$1].beneath == true ? 0 : 1) }
            ZStack(alignment: .topLeading) {
                ForEach(order, id: \.self) { index in
                    let block = blocks[index]
                    let place = { (box: CGRect) in
                        CGRect(x: (box.minX * pageSize.width - shownRegion.minX) * sx, y: (box.minY * pageSize.height - shownRegion.minY) * sy,
                               width: box.width * pageSize.width * sx, height: box.height * pageSize.height * sy)
                    }
                    let box = place(block.box)
                    // Kept before covers were known: a little more than the letters, so their edges never show.
                    let cover = block.cover.map(place) ?? box.insetBy(dx: -max(box.height * 0.08, 2), dy: -max(box.height * 0.06, 2))
                    // A block beneath another writes only in the part it kept; its paper still hides its original.
                    let writing = block.beneath == true ? Self.inside(box, bounds) : Self.inside(cover, bounds)
                    TranslationBlock(block: block, cover: Self.inside(cover, bounds), writing: writing,
                                     room: block.beneath == true ? nil : block.room.map { Self.inside(place($0), bounds) },
                                     letters: max(block.letterSize * pageSize.height * sy, 7), veiled: arriving && block.translation.isEmpty,
                                     seed: Float(index), part: part, tone: tone)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// A box moved (and cut, only when larger) into the tile, so no translation is cut at the tile's edge.
    static func inside(_ box: CGRect, _ bounds: CGRect) -> CGRect {
        var box = box
        if box.width > bounds.width { box.origin.x = bounds.minX; box.size.width = bounds.width }
        if box.height > bounds.height { box.origin.y = bounds.minY; box.size.height = bounds.height }
        box.origin.x = min(max(box.minX, bounds.minX), bounds.maxX - box.width)
        box.origin.y = min(max(box.minY, bounds.minY), bounds.maxY - box.height)
        return box
    }
}

/// One block: its translation on its paper, or its veil while the translation is on its way.
private struct TranslationBlock: View {
    let block: TranslatedRegion
    /// The paper over the original, in the tile's points.
    let cover: CGRect
    /// Where the words are written: the cover, or the part a block beneath another kept.
    let writing: CGRect
    /// The empty paper around it the words may spread into.
    let room: CGRect?
    /// The original's letter size in points.
    let letters: CGFloat
    let veiled: Bool
    let seed: Float
    let part: PageTranslationLayer.Part
    let tone: PageTone?
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    private var reduceMotion: Bool { systemReduceMotion || TranslationFogStyle.still }

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch part {
            case .patches:
                // A block whose translation is its original (a name, a sound) keeps the page as drawn.
                if !veiled, block.translation != block.original {
                    patch.transition(.opacity)
                }
            case .fog:
                // Always there, so it can dissolve when the translation comes; a block that was never veiled (a
                // page translated before) draws nothing.
                TranslationFog(block: cover, paper: block.paper.toned(tone), seed: seed, reduceMotion: reduceMotion,
                               dissolve: veiled ? 0 : 1)
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.4) : .easeOut(duration: 1.1), value: veiled)
    }

    private var patch: some View {
        let fit = TranslationFit.choose(cover: writing, room: room, letters: letters, minimum: 7) { size, width in
            TranslationText.height(block.translation, size: size, width: width)
        }
        let paper = Color(red: block.paper.red, green: block.paper.green, blue: block.paper.blue)
        let corner = min(cover.width, cover.height) * 0.2
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: corner, style: .continuous).fill(paper)
                .frame(width: cover.width, height: cover.height)
                .position(x: cover.midX, y: cover.midY)
            if fit.box != writing, fit.box != cover {
                // The room is empty paper of the same colour: laid over, it only makes room for the words.
                RoundedRectangle(cornerRadius: corner, style: .continuous).fill(paper)
                    .frame(width: fit.box.width, height: fit.box.height)
                    .position(x: fit.box.midX, y: fit.box.midY)
            }
            Text(block.translation)
                .font(.system(size: fit.size, weight: .semibold, design: .rounded))
                .foregroundStyle(block.paper.wantsLightInk ? Color.white : Color.black)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.75)
                .padding(TranslationFit.padding(for: fit.size))
                .frame(width: fit.box.width, height: fit.box.height)
                .position(x: fit.box.midX, y: fit.box.midY)
        }
    }
}

/// How tall the words of a translation stand when set as the layer sets them, to fit them in their block.
nonisolated enum TranslationText {
    static func height(_ text: String, size: CGFloat, width: CGFloat) -> CGFloat {
        #if os(macOS)
        let base = NSFont.systemFont(ofSize: size, weight: .semibold)
        let font: CTFont = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? base
        #else
        let base = UIFont.systemFont(ofSize: size, weight: .semibold)
        let font: CTFont = base.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: size) } ?? base
        #endif
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let words = NSAttributedString(string: text, attributes: [.font: font, .paragraphStyle: style])
        let setter = CTFramesetterCreateWithAttributedString(words)
        let size = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(location: 0, length: 0), nil,
                                                                CGSize(width: width, height: .greatestFiniteMagnitude), nil)
        // A little more than CoreText says, for the line spacing SwiftUI adds.
        return ceil(size.height * 1.08)
    }
}

private extension PaperColour {
    /// The colour this shows on a page shown in the theme's colours, as `PageToneEffect` turns it (`PageTone`).
    func toned(_ tone: PageTone?) -> PaperColour {
        guard let tone else { return self }
        let shown = tone.map(PageTone.RGB(components: red, green: green, blue: blue))
        return PaperColour(red: Double(shown.red) / 255, green: Double(shown.green) / 255, blue: Double(shown.blue) / 255)
    }
}

/// The looks of the veil over a block while it is translated. The app uses the violet mist; the others are kept to
/// compare, chosen in debug builds with `-uiTestFogStyle 1|2|3`.
nonisolated enum TranslationFogStyle: Int {
    /// A violet mist shaped to the block, with a glowing, crackling electric edge.
    case electricMist = 1
    /// Frosted glass with sparkles.
    case frost = 2
    /// A haze of the paper's own colour with a shimmer running over it.
    case paperHaze = 3

    /// The veil is drawn still, as with Reduce Motion, for the UI tests (`-uiTestStillFog`).
    static let still: Bool = {
        #if DEBUG
        return UITestMode.isOn && ProcessInfo.processInfo.arguments.contains("-uiTestStillFog")
        #else
        return false
        #endif
    }()

    static let current: TranslationFogStyle = {
        #if DEBUG
        if let chosen = CommandLine.value(after: "-uiTestFogStyle").flatMap(Int.init).flatMap(Self.init(rawValue:)) { return chosen }
        #endif
        return .electricMist
    }()
}

/// The veil over a block of text whose translation is on its way: a mist drawn by a Metal shader
/// (TranslationFog.metal) that drifts while it waits and dissolves when the translation comes. With Reduce Motion
/// it is a still frosted veil that fades.
private struct TranslationFog: View, Animatable {
    /// The block, in the tile's points.
    let block: CGRect
    let paper: PaperColour
    let seed: Float
    let reduceMotion: Bool
    /// 0 for the whole veil, 1 for none.
    var dissolve: Double

    nonisolated var animatableData: Double {
        get { dissolve }
        set { dissolve = newValue }
    }

    var body: some View {
        if dissolve >= 0.999 {
            EmptyView()
        } else if reduceMotion {
            // A still, light veil, whatever the system's appearance, tinted and edged like the mist. It is not a
            // blurring material: the original shows faintly through it.
            let veil = block.insetBy(dx: -3, dy: -3)
            let shape = RoundedRectangle(cornerRadius: min(veil.width, veil.height) * 0.25, style: .continuous)
            let violet = Color(red: 0.55, green: 0.42, blue: 1)
            shape.fill(Color.white.opacity(0.5))
                .overlay { shape.fill(violet.opacity(0.28)) }
                .overlay { shape.strokeBorder(violet.opacity(0.75), lineWidth: 1.5) }
                .shadow(color: violet.opacity(0.6), radius: 4)
                .frame(width: veil.width, height: veil.height)
                .opacity(1 - dissolve)
                .position(x: veil.midX, y: veil.midY)
        } else {
            // Room round the block for the veil to billow and glow a little past its edge (TranslationFog.metal
            // keeps within it), never as far as the art or the blocks around.
            let unit = min(max(min(block.width, block.height) / 2, 8), 48)
            let pad = min(unit * 1.2, 22)
            let area = block.insetBy(dx: -pad, dy: -pad)
            let style = TranslationFogStyle.current
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                let time = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600)
                Rectangle().fill(Color.white)
                    .colorEffect(ShaderLibrary.translationFog(
                        .float4(pad, pad, block.width, block.height),
                        .float(time),
                        .float(dissolve),
                        .float(Float(style.rawValue)),
                        .color(Color(red: paper.red, green: paper.green, blue: paper.blue)),
                        .float(seed),
                        .float2(area.width, area.height)))
                    .frame(width: area.width, height: area.height)
            }
            .frame(width: area.width, height: area.height)
            .position(x: area.midX, y: area.midY)
        }
    }
}
#endif
