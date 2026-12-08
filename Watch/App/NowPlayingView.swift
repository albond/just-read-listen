import SwiftUI
import WatchKit
import WatchLink

/// The watch player: the cover's glow, the book's title and chapter, sentence buttons around Play with a progress ring,
/// speed and iPhone's volume in the bottom corners, the sleep timer in the top corner. A pull down reveals the books and chapters.
struct NowPlayingView: View {
    let reading: NowReading
    let sleepBadge: SleepBadge?
    let freshness: Freshness?
    let palette: WatchPalette
    /// The player is the page on screen, with nothing over it: the crown is then the volume's.
    var active = true
    /// The pages pushed over the player grow out of the control that opened them (`pageSource`).
    var pages: Namespace.ID?
    var open: (WatchPage) -> Void = { _ in }

    @Environment(WatchSession.self) private var session
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var ringSize = 70
    @ScaledMetric(relativeTo: .body) private var sideButton = 36
    /// The room the bottom row keeps for the volume control; the control itself is drawn at the system's size.
    @ScaledMetric(relativeTo: .caption2) private var volumeSize = 28
    /// The room the player has, and what its header and its bottom row take of it: the controls are fitted into the rest.
    @State private var room = CGSize.zero
    /// Where the player is on the screen while it rests: a scroll view reaches a little past the screen's edges.
    @State private var restingFrame = CGRect.zero
    @State private var scrolling = false
    @State private var headerHeight: CGFloat = 0
    @State private var bottomHeight: CGFloat = 0
    /// The screen's own insets. The bottom one grows with the rounding of the screen's corners, so the bottom
    /// row keeps away from the corners by it.
    @State private var screenInsets = EdgeInsets()
    /// The height the screen gives the player. `room` is the player's own size, which grows past this where its
    /// content does not fit, so the controls are fitted into this one.
    @State private var placeHeight: CGFloat = 0
    /// The largest text the player is drawn at: the largest it is laid out for, one size smaller at a time while
    /// even its smallest controls leave it taller than its place (40 mm with Accessibility sizes), so the title
    /// never slides under the top bar.
    @State private var typeCap = Self.largestType
    /// Where the sleep button is on the screen: the chevron sits in line with it, and only where the two do not meet.
    @State private var sleepFrame = CGRect.zero
    /// The chevron's width, measured: it is drawn at text no larger than the bar's controls.
    @State private var hintWidth: CGFloat = 0
    /// The pull down shows the books and the chapters.
    @State private var pulledDown = false
    @State private var showSleep = false
    /// The sleep sheet grows out of the moon that opened it and goes back into it.
    @Namespace private var sheets
    /// Changed whenever the crown may have been taken from the volume, so the volume takes it back.
    @State private var volumeFocusRequest = 0

    var body: some View {
        // The system keeps the controls of `.primaryAction` above a scroll view's content, out of sight until a pull
        // down reveals them. The player fills the screen exactly, so there is nothing else to scroll to.
        ScrollView {
            player
                .containerRelativeFrame(.vertical)
                // The player's place: the screen's height under the top bar, whatever its content asks for.
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { placeHeight = $0 }
        }
        .scrollIndicators(.hidden)
        // A pull hands the crown to the scroll view; once the finger is off, it is the volume's again.
        .onScrollPhaseChange { _, phase in
            scrolling = phase != .idle
            if phase == .idle { refocusVolume() }
        }
        // Only a change between shown and hidden reaches the view, not every step of a pull.
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y < -geometry.contentInsets.top - Self.pullSlack
        } action: { _, shown in
            pulledDown = shown
        }
        // The bottom row sits low, in the room the screen's corners leave.
        .ignoresSafeArea(edges: .bottom)
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { screenInsets = $0 }
        .overlay {
            // The whole screen, so the chevron can sit in line with the sleep button in the top bar. It stays in
            // place while hidden, so the capsule always knows where it ends.
            GeometryReader { screen in
                let origin = screen.frame(in: .global).origin
                pullHint
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { hintWidth = $0 }
                    .position(x: screenMidX - origin.x, y: sleepFrame.midY - origin.y)
                    .opacity(showsPullHint ? 1 : 0)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
        .background(alignment: .top) { Aura(cover: reading.cover, palette: palette, strength: dimmed ? 0.2 : 1) }
        .containerBackground(for: .navigation) { FaceBackground(palette: palette) }
        .toolbar {
            // Only while the player is on screen: carried into a page pushed over it, it would cover that page's back button.
            if active {
                ToolbarItem(placement: .topBarLeading) { sleepButton.matchedTransitionSource(id: "sleep", in: sheets) }
            }
            ToolbarItem(placement: .primaryAction) { revealed.dynamicTypeSize(...DynamicTypeSize.xxxLarge) }
        }
        .onAppear { refocusVolume() }
        // Back from a list or the sleep sheet, the wrist raised, the app brought forward: the crown is the volume's again.
        .onChange(of: active) { _, now in if now { refocusVolume() } }
        .onChange(of: showSleep) { _, now in if !now { refocusVolume() } }
        .onChange(of: dimmed) { refocusVolume() }
        // Another text size starts again from the largest text the player is laid out for.
        .onChange(of: typeSize) { typeCap = Self.largestType }
        .onChange(of: scenePhase) { _, phase in if phase == .active { refocusVolume() } }
        // The system brought the app forward for what iPhone plays: the player itself, with no sheet over it.
        .onReceive(NotificationCenter.default.publisher(for: WatchAppDelegate.showPlayer)) { _ in showSleep = false }
        .sheet(isPresented: $showSleep) {
            SleepSheet(reading: reading, palette: palette) { choice in
                session.send(.sleepTimer(for: choice))
                showSleep = false
            }
            .navigationTransition(.zoom(sourceID: "sleep", in: sheets))
        }
    }

    private var player: some View {
        VStack(spacing: 0) {
            headerLines
                // A gap under the books and chapters a pull down reveals, so no letter of the title touches them.
                .padding(.top, Self.headerTop)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
            controls
                .padding(.top, Self.controlsTop)
            Spacer(minLength: Self.minimumGap)
            bottomRow
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomHeight = $0 }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            room = size
            fitType()
        }
        // Taken only at rest: pulled down, the player moves, and its bottom row should not move inside it. While a
        // page is pushed or popped the player slides or shrinks; at rest it is centred on the screen at its own size.
        .onGeometryChange(for: CGRect?.self) { [screenMidX] proxy in
            let frame = proxy.frame(in: .global)
            let resting = abs(frame.midX - screenMidX) < 1 && abs(frame.width - proxy.size.width) < 1
            return resting ? frame : nil
        } action: { frame in
            if let frame, active, !scrolling, !pulledDown { restingFrame = frame }
        }
        .padding(.horizontal, Self.sidePadding)
        // The player is laid out for the watch's screen; past this size its parts would no longer fit.
        .dynamicTypeSize(...typeCap)
    }

    /// The book's title, then the chapter's position and its own title; each line slides when it is too long.
    private var headerLines: some View {
        VStack(spacing: 1) {
            MarqueeText(text: reading.title, moving: active && !showSleep)
                .font(.system(.headline, design: .serif, weight: .medium))
            // Always as tall as the chapter's line, whatever it shows, so the player below never moves.
            ZStack {
                chapterLine(moving: false).hidden()
                // A command not yet answered says so, then that iPhone did not answer; the state shown is the phone's own.
                if let status = session.commandStatus, status != .confirmed {
                    Text(status == .pending ? "Sending to iPhone…" : "iPhone did not answer")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(status == .pending ? palette.foreground.opacity(0.6) : palette.key)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                } else if case .lastKnown(let since) = freshness {
                    Text("iPhone out of reach, \(since, format: .relative(presentation: .named))")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.foreground.opacity(0.6))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                } else {
                    chapterLine(moving: active && !showSleep)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(ChapterSpoken.position(reading.chapter, title: reading.chapterTitle))
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// The chapter's position and its own title in the key colour.
    private func chapterLine(moving: Bool) -> some View {
        HStack(spacing: 4) {
            Text("#\(ChapterPosition.number(reading.chapter))")
                .monospacedDigit()
                .layoutPriority(1)
            if !reading.chapterTitle.isEmpty {
                MarqueeText(text: reading.chapterTitle, moving: moving)
            }
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(palette.key)
    }

    /// The ring and the side buttons at their size for the text, made smaller together where the screen is
    /// too narrow or too low for them.
    private var controlScale: CGFloat {
        let needed = ringSize + 2 * sideButton + 2 * Self.controlSpacing
        let byWidth = room.width > 0 && needed > room.width ? room.width / needed : 1
        let height = placeHeight > 0 ? min(room.height, placeHeight) : room.height
        let tall = height - headerHeight - bottomHeight - Self.headerTop - Self.controlsTop - Self.minimumGap
        let byHeight = height > 0 && ringSize > tall ? max(tall, 0) / ringSize : 1
        // Never so small that the buttons stop being buttons.
        return max(min(byWidth, byHeight), Self.smallestScale)
    }

    /// One text size smaller while the player, its controls at their smallest, is still taller than its place.
    private func fitType() {
        guard placeHeight > 0, room.height > placeHeight + 0.5, controlScale <= Self.smallestScale,
              let smaller = DynamicTypeSize.allCases.last(where: { $0 < min(typeCap, typeSize) }),
              smaller >= .large else { return }
        typeCap = smaller
    }

    private static let controlSpacing: CGFloat = 8
    /// The gap above the title, so no letter of it touches the books and chapters a pull down reveals.
    private static let headerTop: CGFloat = 4
    private static let smallestScale: CGFloat = 0.6
    private static let largestType = DynamicTypeSize.xxxLarge
    private static let controlsTop: CGFloat = 10
    private static let minimumGap: CGFloat = 4
    private static let sidePadding: CGFloat = 6
    /// How far past the top a pull has to go before the books and chapters count as shown.
    private static let pullSlack: CGFloat = 4

    /// How far the bottom row keeps from the screen's bottom and side edges: half the bottom inset, which the
    /// system makes larger where the corners are rounder. Measured against the screens' masks, half of it keeps a
    /// round button wholly inside the corner on every size; the clamps cover a screen that reports no inset.
    private var cornerInset: CGFloat {
        min(max(screenInsets.bottom / 2, 6), 24)
    }

    private var controls: some View {
        HStack(spacing: Self.controlSpacing) {
            RoundButton(systemImage: "backward.fill", palette: palette, label: "Previous sentence", size: sideButton * controlScale) {
                command(.sentence(-1))
            }
            .disabled(!reading.speaking)
            PlayRing(reading: reading, palette: palette, size: ringSize * controlScale, dimmed: dimmed) { command(.togglePlay) }
            RoundButton(systemImage: "forward.fill", palette: palette, label: "Next sentence", size: sideButton * controlScale) {
                command(.sentence(1))
            }
            .disabled(!reading.speaking)
        }
    }

    /// What a pull down from the top reveals, in two equal halves: the books read lately, where another book
    /// replaces the one reading, and the chapter list.
    private var revealed: some View {
        HStack(spacing: 4) {
            Button { open(.books) } label: {
                Chip(palette: palette, wide: true) { Image(systemName: "books.vertical") }
            }
            .buttonStyle(.plain)
            .pageSource(.books, in: pages)
            .accessibilityLabel("Library")
            Button { open(.chapters) } label: {
                Chip(palette: palette, wide: true) {
                    Image(systemName: "list.bullet")
                    Text("#\(ChapterPosition.number(reading.chapter))")
                        .monospacedDigit()
                }
            }
            .buttonStyle(.plain)
            .pageSource(.chapters, in: pages)
            .accessibilityLabel("Chapters")
            .accessibilityValue(Text("Position \(ChapterPosition.number(reading.chapter)) of \(reading.chapterCount)"))
        }
        .frame(maxWidth: .infinity)
        // A gap under the halves, so a large title never touches them (40 mm, Accessibility sizes on 49 mm).
        .padding(.bottom, 6)
    }

    /// The speed in the bottom left corner; a tap on it opens the speed alone. iPhone's volume in the bottom right:
    /// the system's standard control, which the crown turns and which shows the level itself; a tap on it opens the
    /// volume alone.
    /// Both keep away from the screen's rounded corners.
    private var bottomRow: some View {
        HStack(alignment: .center, spacing: 4) {
            Button { open(.speed) } label: {
                Chip(palette: palette) {
                    Text("\(Speed.number(reading.speed))×")
                        .monospacedDigit()
                        .contentTransition(.numericText(value: reading.speed))
                }
            }
            .buttonStyle(.plain)
            .pageSource(.speed, in: pages)
            .accessibilityLabel("Speed")
            .accessibilityValue(Text("\(Speed.number(reading.speed)) times"))
            .accessibilityHint("Opens the speed screen")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: session.send(.speed(Speed.stepped(reading.speed, by: 1)))
                case .decrement: session.send(.speed(Speed.stepped(reading.speed, by: -1)))
                @unknown default: break
                }
            }
            Spacer(minLength: 0)
            VolumeControl(palette: palette, focused: active && !showSleep, focusRequest: volumeFocusRequest)
                .fixedSize()
                .pageSource(.volume, in: pages)
                .accessibilityHidden(true)
                .overlay {
                    Button { open(.volume) } label: {
                        Circle().fill(.clear).contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .ignore)
                    .volumeAccessibility(reading.volume)
                    .accessibilityHint("Opens the volume screen")
                    .accessibilityAddTraits(.isButton)
                }
                // The system draws its control at its own size, larger than the row. The row keeps its own height,
                // so the controls above keep their size; the control stays in line with the speed and reaches a
                // little past the row, into the free room above and below it.
                .frame(width: volumeSize, height: volumeSize, alignment: .trailing)
        }
        .padding(cornerPadding)
    }

    private var screenMidX: CGFloat { WKInterfaceDevice.current().screenBounds.midX }

    /// What the bottom row adds to the player's own padding to keep `cornerInset` from the screen's edges.
    private var cornerPadding: EdgeInsets {
        guard restingFrame.width > 0 else { return EdgeInsets() }
        let screen = WKInterfaceDevice.current().screenBounds.size
        return EdgeInsets(top: 0, leading: max(cornerInset - restingFrame.minX, 0),
                          bottom: max(restingFrame.maxY - (screen.height - cornerInset), 0),
                          trailing: max(cornerInset - (screen.width - restingFrame.maxX), 0))
    }

    /// While the books and chapters are out of sight, a small chevron at the top middle, in line with the sleep
    /// button, says they are there. It is a hint only: watchOS has no call that reveals them (a scroll asked for in
    /// code stops at the top of the player), so a touch on it goes through to the pull. Left out where the sleep
    /// timer's capsule reaches the middle.
    private var showsPullHint: Bool {
        active && !pulledDown && !dimmed && !showSleep && sleepFrame.width > 0
            && sleepFrame.maxX + Self.controlSpacing <= screenMidX - hintWidth / 2 + 0.5
    }

    private var pullHint: some View {
        PullHint(palette: palette)
            .dynamicTypeSize(...Self.largestType)
            .allowsHitTesting(false)
            // The books and chapters are reached in the list of controls; the hint adds nothing for VoiceOver.
            .accessibilityHidden(true)
    }

    private var sleepButton: some View {
        Button { showSleep = true } label: {
            if reading.sleepChoice != nil {
                SleepCapsule(badge: sleepBadge, palette: palette)
            } else {
                Image(systemName: "moon.zzz")
                    .foregroundStyle(palette.foreground)
                    .frame(width: 32, height: 32)
                    .glassEffect(.regular.tint(palette.dim).interactive(), in: Circle())
            }
        }
        .buttonStyle(.plain)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { sleepFrame = $0 }
        .disabled(!reading.speaking)
        .accessibilityLabel("Sleep timer")
        .accessibilityValue(Text(SleepLabel.spoken(reading)))
    }

    /// A command from a button: a tap may move the focus, so the volume takes the crown back after it.
    private func command(_ command: RemoteCommand) {
        session.send(command)
        refocusVolume()
    }

    private func refocusVolume() {
        volumeFocusRequest &+= 1
    }
}

/// The face behind a page. The system draws the clock in white whatever the app's colours, so the light face
/// keeps a dark band behind it that fades into the light below.
struct FaceBackground: View {
    let palette: WatchPalette

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                palette.background
                if palette.isLight {
                    // About the top quarter of the screen: the clock and a fade below it.
                    LinearGradient(stops: [.init(color: palette.foreground.opacity(0.92), location: 0),
                                           .init(color: palette.foreground.opacity(0.6), location: 0.45),
                                           .init(color: palette.foreground.opacity(0), location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: proxy.size.height * 0.23)
                }
            }
        }
        .ignoresSafeArea()
    }
}

/// The cover, blurred and saturated into a glow at the top that fades into the face.
struct Aura: View {
    let cover: Data?
    let palette: WatchPalette
    var strength = 1.0

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width + 68
            if let image = CoverImages.image(cover) {
                image
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: proxy.size.height * 0.75)
                    .blur(radius: 22)
                    .saturation(1.9)
                    .opacity(palette.auraOpacity * strength)
                    .mask {
                        RadialGradient(stops: [.init(color: .black, location: 0.18), .init(color: .clear, location: 0.72)],
                                       center: UnitPoint(x: 0.5, y: 0.22), startRadius: 0, endRadius: width * 0.62)
                    }
                    .offset(x: -34, y: -34)
            } else {
                // No picture: a glow of the key colour.
                RadialGradient(colors: [palette.key.opacity(0.45 * strength), .clear], center: UnitPoint(x: 0.5, y: 0.05),
                               startRadius: 0, endRadius: proxy.size.width * 0.8)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Play or pause in the key colour, inside a ring that shows how much of the book is read.
struct PlayRing: View {
    let reading: NowReading
    let palette: WatchPalette
    var size: CGFloat = 70
    /// Always On, wrist down: the bright disc becomes an outline.
    var dimmed = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(palette.dim)
                Circle()
                    .trim(from: 0, to: max(0.005, min(reading.progress, 1)))
                    .stroke(palette.key, style: StrokeStyle(lineWidth: 6, lineCap: .butt))
                    .rotationEffect(.degrees(-90))
                    .padding(3)
                if dimmed {
                    Circle()
                        .stroke(palette.key, lineWidth: 2)
                        .padding(8)
                } else {
                    Circle()
                        .fill(palette.key)
                        .padding(6)
                        .overlay(Circle().stroke(palette.background, lineWidth: 3).padding(6))
                }
                Image(systemName: reading.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: size * 0.34, weight: .bold))
                    .foregroundStyle(dimmed ? palette.key : palette.background)
                    .offset(x: reading.playing ? 0 : 2)
                    .contentTransition(.symbolEffect(.replace))
            }
            .frame(width: size, height: size)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(reading.playing ? "Pause" : "Play")
        .accessibilityValue(Text("\(reading.percentText) of the book read"))
    }
}

/// A round button on the dim fill.
struct RoundButton: View {
    let systemImage: String
    let palette: WatchPalette
    let label: LocalizedStringKey
    var size: CGFloat = 36
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size * 0.42, weight: .semibold))
                .frame(width: size, height: size)
                .background(palette.dim, in: Circle())
                .opacity(isEnabled ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// A chip on the player: the speed in its corner, the halves a pull down reveals.
struct Chip<Content: View>: View {
    let palette: WatchPalette
    /// As wide as its place, as each half of the pulled-down controls.
    var wide = false
    @ViewBuilder let content: Content

    @ScaledMetric(relativeTo: .caption2) private var height = 30
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 5) { content }
            .font(.caption2.weight(.semibold))
            .imageScale(.small)
            .lineLimit(1)
            .padding(.horizontal, 9)
            .frame(maxWidth: wide ? .infinity : nil, minHeight: height)
            .foregroundStyle(palette.foreground)
            .background(palette.dim, in: Capsule())
            .opacity(isEnabled ? 1 : 0.5)
    }
}

/// What the sleep timer is doing, in words for VoiceOver.
enum SleepLabel {
    static func spoken(_ reading: NowReading) -> String {
        guard let choice = reading.sleepChoice else { return String(localized: "Off") }
        if choice.minutes != nil, let ends = reading.sleepEnds {
            return ends.formatted(.relative(presentation: .numeric))
        }
        if let chapters = choice.chapters {
            return chaptersLeft(reading.sleepChaptersLeft ?? chapters)
        }
        return name(choice)
    }

    /// A choice as the list shows it.
    static func name(_ choice: SleepChoice) -> String {
        switch choice {
        case .minutes(let minutes): String(localized: "\(minutes) min")
        case .chapters(1): String(localized: "End of chapter")
        // Only an attributed string applies "inflect"; a plain String(localized:) shows the markup as it is.
        case .chapters(let chapters): String(AttributedString(localized: "^[\(chapters) chapter](inflect: true)").characters)
        }
    }

    /// The chapters a timer has left, the one being read counted in.
    static func chaptersLeft(_ left: Int) -> String {
        left <= 1 ? String(localized: "End of chapter")
                  : String(AttributedString(localized: "^[\(left) chapter](inflect: true) left").characters)
    }
}

/// A chapter's place for VoiceOver: "Position 79, The Pier". The position counts every part of the book, so it
/// holds even where the book's own chapter numbers skip or repeat.
enum ChapterSpoken {
    static func position(_ index: Int, title: String) -> Text {
        let number = ChapterPosition.number(index)
        return title.isEmpty ? Text("Position \(number)") : Text("Position \(number), \(title)")
    }
}

/// Sizes from the screen so measuring the toolbar never changes its own layout.
private struct SleepCapsule: View {
    let badge: SleepBadge?
    let palette: WatchPalette

    @ScaledMetric(relativeTo: .caption2) private var textSize = 13.0

    var body: some View {
        let width = WKInterfaceDevice.current().screenBounds.width * 0.28
        return HStack(spacing: 2) {
            Image(systemName: "moon.zzz.fill").imageScale(.small)
            switch badge?.amount {
            case .minutes(let count), .chapters(let count): Text(count, format: .number)
            case nil: EmptyView()
            }
        }
        // Three monospaced digits and the moon fit in the same tap target throughout the countdown.
        .font(.system(size: min(textSize, width / 3.8), weight: .semibold))
        .monospacedDigit()
        .lineLimit(1)
        .foregroundStyle(palette.background)
        .padding(.vertical, 4)
        .frame(width: width)
        .glassEffect(.regular.tint(palette.key).interactive(), in: Capsule())
        .overlay {
            if let badge {
                ZStack {
                    CapsuleOutline().stroke(palette.background.opacity(0.3), lineWidth: 1.5)
                    CapsuleOutline()
                        .trim(from: 0, to: badge.fractionLeft)
                        .stroke(palette.background, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                }
                .padding(1.5)
            }
        }
    }
}

/// The chevron at the top of the player that hints at the books and chapters above it.
struct PullHint: View {
    let palette: WatchPalette
    @ScaledMetric(relativeTo: .caption2) private var size = 22

    var body: some View {
        Image(systemName: "chevron.down")
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(palette.foreground)
            .frame(width: size, height: size)
            .glassEffect(.regular, in: Circle())
    }
}

/// A capsule's outline drawn clockwise from the middle of its top edge, so a trimmed stroke grows like a clock's
/// hand. Shapes are drawn off the main thread, so it is nonisolated.
nonisolated struct CapsuleOutline: Shape {
    func path(in rect: CGRect) -> Path {
        let radius = min(rect.width, rect.height) / 2
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addArc(center: CGPoint(x: rect.maxX - radius, y: rect.midY), radius: radius,
                    startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        path.addArc(center: CGPoint(x: rect.minX + radius, y: rect.midY), radius: radius,
                    startAngle: .degrees(90), endAngle: .degrees(270), clockwise: false)
        path.closeSubpath()
        return path
    }
}

/// The sleep timer: what is left and Turn Off while it runs, then the choices every device offers (15 min, 30 min,
/// End of chapter, the last custom one) and "Custom…" with pickers for any minutes or chapters, turned with the crown.
struct SleepSheet: View {
    let reading: NowReading
    let palette: WatchPalette
    let choose: (SleepChoice?) -> Void

    @Environment(\.isLuminanceReduced) private var dimmed

    private var current: SleepChoice? { reading.sleepChoice }

    var body: some View {
        NavigationStack {
            List {
                if let current {
                    Group {
                        if let minutes = current.clamped.minutes, let ends = reading.sleepEnds {
                            if dimmed {
                                Text("Stops \(ends, format: .relative(presentation: .numeric))")
                            } else {
                                let start = ends.addingTimeInterval(-Double(minutes) * 60)
                                Text("Stops in \(Text(timerInterval: start...ends, countsDown: true, showsHours: true))")
                            }
                        } else if let chapters = current.chapters {
                            Text(SleepLabel.chaptersLeft(reading.sleepChaptersLeft ?? chapters))
                        }
                    }
                    .font(.footnote.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(palette.key)
                    .listRowBackground(Color.clear)
                    Button("Turn Off", systemImage: "moon.zzz") { choose(nil) }
                }
                // The same list as on the phone and the Mac: 15 min, 30 min, End of chapter, the last custom choice,
                // then "Custom…".
                Section {
                    ForEach(SleepChoice.offered(custom: reading.sleepLast)) { choice in
                        Button { choose(choice) } label: {
                            HStack {
                                Text(SleepLabel.name(choice))
                                Spacer()
                                if choice == current {
                                    Image(systemName: "checkmark").foregroundStyle(palette.key)
                                }
                            }
                        }
                        .accessibilityAddTraits(choice == current ? .isSelected : [])
                    }
                    NavigationLink("Custom…") {
                        List {
                            NavigationLink {
                                SleepAmountPicker(chapters: false, start: SleepChoice.initialMinutes(last: reading.sleepLast),
                                                  palette: palette, choose: choose)
                            } label: {
                                Label("Minutes", systemImage: "timer")
                            }
                            NavigationLink {
                                SleepAmountPicker(chapters: true, start: SleepChoice.initialChapters(last: reading.sleepLast),
                                                  palette: palette, choose: choose)
                            } label: {
                                Label("Chapters", systemImage: "book")
                            }
                        }
                        .navigationTitle("Custom…")
                    }
                }
            }
            .navigationTitle("Sleep Timer")
        }
    }
}

/// Any number of minutes or chapters, turned with the crown, then Start.
struct SleepAmountPicker: View {
    let chapters: Bool
    let palette: WatchPalette
    let choose: (SleepChoice?) -> Void
    @State private var value: Int

    init(chapters: Bool, start: Int, palette: WatchPalette, choose: @escaping (SleepChoice?) -> Void) {
        self.chapters = chapters
        self.palette = palette
        self.choose = choose
        _value = State(initialValue: start)
    }

    private var range: ClosedRange<Int> { chapters ? SleepChoice.chapterRange : SleepChoice.minuteRange }

    var body: some View {
        VStack(spacing: 6) {
            Picker(selection: $value) {
                ForEach(range, id: \.self) { amount in
                    Text(chapters ? SleepLabel.name(.chapters(amount)) : SleepLabel.name(.minutes(amount))).tag(amount)
                }
            } label: {
                Text(chapters ? "Chapters" : "Minutes")
            }
            .pickerStyle(.wheel)
            .labelsHidden()
            Button("Start") { choose(chapters ? .chapters(value) : .minutes(value)) }
                .buttonStyle(.borderedProminent)
                .tint(palette.key)
                .foregroundStyle(palette.background)
        }
        .navigationTitle(chapters ? "Chapters" : "Minutes")
    }
}

/// iPhone's volume alone: the crown's dial (`CrownDial`) with the volume's scale, as the speed screen is. A ring in
/// the key colour cut at the quarters, a speaker whose waves follow the level and the percent under it. The crown
/// moves the dial at once in steps of 5%, and the level goes to iPhone once the crown rests, and when the screen
/// closes; otherwise the dial shows the level iPhone reports. While iPhone reports no level, the ring is empty and
/// the percent left out.
struct VolumeView: View {
    /// iPhone's volume, 0...1, or the watch's guess while a level sent is on its way; nil from a phone that sends none.
    let level: Double?
    /// The level in the last state iPhone itself sent, never the guess.
    var phoneLevel: Double?
    let palette: WatchPalette

    var body: some View {
        CrownDial(scale: .volume, value: VolumeLevel.clamp(level), phoneValue: VolumeLevel.clamp(phoneLevel),
                  palette: palette)
    }
}

extension View {
    /// "iPhone volume", with the percent iPhone reports as the value while it reports one.
    func volumeAccessibility(_ level: Double?) -> some View {
        accessibilityLabel("iPhone volume")
            .accessibilityValue(VolumeLevel.clamp(level).map { Text($0, format: .percent.precision(.fractionLength(0))) }
                                ?? Text(verbatim: ""))
    }
}

/// iPhone's own volume: the system's standard volume control, in the key colour, turned by the crown.
struct VolumeControl: View {
    let palette: WatchPalette
    /// The crown goes to the volume; otherwise the crown is free for the rest of the screen.
    let focused: Bool
    /// A new value asks the volume to take the crown again: the system can take the focus away (a list pushed and
    /// popped, a sheet, the wrist lowered) without `focused` changing, and nothing else would give it back.
    var focusRequest = 0

    var body: some View {
        SystemVolumeControl(tint: palette.key, focused: focused, focusRequest: focusRequest)
            .background { Circle().fill(.black) }
    }
}

/// The system's control itself.
private struct SystemVolumeControl: WKInterfaceObjectRepresentable {
    let tint: Color
    let focused: Bool
    let focusRequest: Int

    func makeWKInterfaceObject(context: Context) -> WKInterfaceVolumeControl {
        WKInterfaceVolumeControl(origin: .companion)
    }

    func updateWKInterfaceObject(_ control: WKInterfaceVolumeControl, context: Context) {
        control.setTintColor(UIColor(tint))
        guard focused else {
            control.resignFocus()
            return
        }
        control.focus()
        // Once more after the update: a view that appears or goes away in the same update settles the focus after
        // this call, and could otherwise keep it.
        DispatchQueue.main.async { if focused { control.focus() } }
    }
}

extension View {
    /// Marks this control as the one the page `page` grows out of when it is pushed over the player, and shrinks
    /// back into when it goes (`navigationTransition(.zoom)` on the page).
    @ViewBuilder
    func pageSource(_ page: WatchPage, in namespace: Namespace.ID?) -> some View {
        if let namespace {
            matchedTransitionSource(id: page, in: namespace)
        } else {
            self
        }
    }

    /// A page pushed over the player that grows out of its control there (`pageSource`).
    @ViewBuilder
    func zoomedPage(_ page: WatchPage, in namespace: Namespace.ID?) -> some View {
        if let namespace {
            navigationTransition(.zoom(sourceID: page, in: namespace))
        } else {
            self
        }
    }
}
