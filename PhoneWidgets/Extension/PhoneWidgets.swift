import ActivityKit
import AppIntents
import SwiftUI
import WatchLink
import WidgetKit

@main
struct PhoneWidgets: WidgetBundle {
    var body: some Widget {
        ContinueReadingWidget()
        ListeningWidget()
        ListeningLiveActivity()
    }
}

// MARK: Timeline

nonisolated struct BookEntry: TimelineEntry {
    let date: Date
    let reading: NowReading?
}

/// The book the app wrote last: the one read aloud or open, or else the one read last. The app reloads the
/// timelines when it changes; a sleep timer that runs out changes it on its own.
nonisolated struct BookProvider: TimelineProvider {
    static let sample = NowReading(bookID: UUID(), title: "Glass Harbor", author: "Ines Varga", chapterTitle: "The Pier",
                                   chapter: 11, chapterCount: 28, progress: 0.38, speaking: true)

    func placeholder(in context: Context) -> BookEntry {
        BookEntry(date: .now, reading: Self.sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (BookEntry) -> Void) {
        completion(context.isPreview ? BookEntry(date: .now, reading: Self.sample) : entries(at: .now)[0])
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BookEntry>) -> Void) {
        completion(Timeline(entries: entries(at: .now), policy: .never))
    }

    private func entries(at now: Date) -> [BookEntry] {
        guard let state = SharedContainer.defaults().flatMap({ SharedContainer.loadPhone(from: $0) }) else {
            return [BookEntry(date: now, reading: nil)]
        }
        // The phone's own state is never stale the way the watch's is: the app writes it on every change.
        let stale = TimeInterval.greatestFiniteMagnitude
        let dates = [now] + Freshness.changes(of: state, after: now, staleAfter: stale)
        return dates.map { BookEntry(date: $0, reading: Freshness.shown(state, now: $0, staleAfter: stale)) }
    }

    /// The cover the app wrote for `book`, when it is the book it wrote.
    static func cover(of book: UUID) -> Data? {
        guard let reading = SharedContainer.defaults().flatMap({ SharedContainer.loadPhone(from: $0) })?.reading,
              reading.bookID == book else { return nil }
        return reading.cover
    }
}

// MARK: Pieces

private extension NowReading {
    var percent: String { min(max(progress, 0), 1).formatted(.percent.precision(.fractionLength(0))) }
    var key: Color { Color(rgb: keyDark ?? KeyColor.defaultDark) }
}

extension Color {
    init(rgb: RGB) {
        self.init(red: rgb.red, green: rgb.green, blue: rgb.blue)
    }
}

/// The cover, or a book drawn in the key colour while there is none. Its size comes from the place it is given.
struct CoverView: View {
    let data: Data?
    let key: Color

    var body: some View {
        if let data, let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .widgetAccentedRenderingMode(.fullColor)
                .aspectRatio(contentMode: .fit)
                .clipShape(.rect(cornerRadius: 4))
        } else {
            RoundedRectangle(cornerRadius: 4)
                .fill(key.gradient)
                .aspectRatio(2 / 3, contentMode: .fit)
                .overlay { Image(systemName: "book.closed.fill").foregroundStyle(.white.opacity(0.85)) }
        }
    }
}

/// Play or pause, as a button the widget and the Live Activity give the app.
struct PlayPauseButton: View {
    let playing: Bool

    var body: some View {
        Button(intent: ToggleListeningIntent()) {
            Image(systemName: playing ? "pause.fill" : "play.fill")
                .contentTransition(.symbolEffect(.replace))
        }
        .accessibilityLabel(playing ? Text("Pause") : Text("Play"))
    }
}

/// The sleep timer: the moon while none is set, the time or the chapters left while one runs. Each tap sets the
/// next choice.
struct SleepButton: View {
    let reading: NowReading

    var body: some View {
        Button(intent: CycleSleepTimerIntent()) {
            HStack(spacing: 3) {
                Image(systemName: "moon.zzz.fill")
                if let ends = reading.sleepEnds, ends > .now {
                    Text(timerInterval: Date.now...ends, countsDown: true)
                        .monospacedDigit()
                        .frame(maxWidth: 52)
                } else if let left = reading.sleepChaptersLeft {
                    Text("Chapters left: \(left)").monospacedDigit()
                }
            }
            .font(.caption.weight(.semibold))
            .lineLimit(1)
        }
        .accessibilityLabel(Text("Sleep timer"))
    }
}

private struct EmptyBook: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: "books.vertical.fill").font(.title3).widgetAccentable()
            Text("No book").font(.headline)
            Text("Open a book in the app").font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

// MARK: Continue reading

struct ContinueReadingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "ContinueReading", provider: BookProvider()) { entry in
            ContinueReadingView(reading: entry.reading)
                // The system's own widget background: legible on any wallpaper, removed by the system in the clear and
                // tinted looks and on the Lock Screen.
                .containerBackground(.background, for: .widget)
                .widgetURL(entry.reading.map { WidgetLink.open($0.bookID) })
        }
        .configurationDisplayName("Continue Reading")
        .description("The book you are reading, where you left it.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

struct ContinueReadingView: View {
    let reading: NowReading?
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if let reading {
            switch family {
            case .accessoryCircular:
                Gauge(value: min(max(reading.progress, 0), 1)) { Image(systemName: "book.fill") } currentValueLabel: {
                    Text(reading.percent).monospacedDigit()
                }
                .gaugeStyle(.accessoryCircularCapacity)
                .accessibilityLabel(Text("\(reading.title), \(reading.percent) read"))
            case .accessoryInline:
                Label { Text(verbatim: "\(reading.title) · \(reading.percent)") } icon: { Image(systemName: "book.fill") }
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 1) {
                    Text(reading.title).font(.headline).lineLimit(1).widgetAccentable()
                    Text(reading.author).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    ProgressView(value: min(max(reading.progress, 0), 1)) { EmptyView() } currentValueLabel: {
                        Text("\(reading.percent) of the book read").monospacedDigit()
                    }
                    .font(.caption2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            case .systemMedium:
                HStack(spacing: 12) {
                    CoverView(data: reading.cover, key: reading.key)
                    details(reading)
                }
            default:
                VStack(alignment: .leading, spacing: 6) {
                    CoverView(data: reading.cover, key: reading.key)
                        .frame(maxHeight: .infinity, alignment: .leading)
                    Text(reading.title).font(.caption.weight(.semibold)).lineLimit(1)
                    ProgressView(value: min(max(reading.progress, 0), 1)).tint(reading.key).widgetAccentable()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if family == .accessoryInline {
            Label { Text(verbatim: "Just Read") } icon: { Image(systemName: "book.fill") }
        } else if family == .accessoryCircular {
            Image(systemName: "book.fill").font(.title2)
        } else {
            EmptyBook()
        }
    }

    private func details(_ reading: NowReading) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(reading.title).font(.system(.headline, design: .serif)).lineLimit(2)
            Text(reading.author).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            if !reading.chapterTitle.isEmpty {
                Text(reading.chapterTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            ProgressView(value: min(max(reading.progress, 0), 1)) { EmptyView() } currentValueLabel: {
                Text("\(reading.percent) of the book read").monospacedDigit()
            }
            .font(.caption)
            .tint(reading.key)
            .widgetAccentable()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: Listening

struct ListeningWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Listening", provider: BookProvider()) { entry in
            ListeningView(reading: entry.reading)
                // The system's own widget background: legible on any wallpaper, removed by the system in the clear and
                // tinted looks and on the Lock Screen.
                .containerBackground(.background, for: .widget)
                .widgetURL(entry.reading.map { WidgetLink.open($0.bookID) })
        }
        .configurationDisplayName("Listening")
        .description("Play, pause and the sleep timer of the book read aloud.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}

struct ListeningView: View {
    let reading: NowReading?
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if let reading {
            switch family {
            case .accessoryRectangular:
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(reading.title).font(.headline).lineLimit(1).widgetAccentable()
                        Text(reading.chapterTitle).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    controls(reading, sleep: false)
                }
            case .systemMedium:
                HStack(spacing: 12) {
                    CoverView(data: reading.cover, key: reading.key)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(reading.title).font(.system(.headline, design: .serif)).lineLimit(2)
                        Text(reading.chapterTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 0)
                        controls(reading, sleep: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            default:
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top) {
                        CoverView(data: reading.cover, key: reading.key)
                        Spacer(minLength: 0)
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                    Text(reading.title).font(.caption.weight(.semibold)).lineLimit(1)
                    controls(reading, sleep: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            EmptyBook()
        }
    }

    /// While a voice reads: Play or Pause, and the sleep timer where there is room. Otherwise the widget opens the
    /// book, where Listen starts the voice.
    @ViewBuilder
    private func controls(_ reading: NowReading, sleep: Bool) -> some View {
        if reading.speaking {
            HStack(spacing: 8) {
                PlayPauseButton(playing: reading.playing)
                if sleep { SleepButton(reading: reading) }
            }
            .buttonStyle(.bordered)
            .tint(reading.key)
            .widgetAccentable()
        } else {
            Label("Open to listen", systemImage: "headphones")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: Live Activity

/// The book read aloud on the Lock Screen, in the Dynamic Island and, small, in the watch's Smart Stack.
struct ListeningLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ListeningActivityAttributes.self) { context in
            ListeningActivityView(context: context)
                .activityBackgroundTint(Color.black.opacity(0.55))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(WidgetLink.open(context.attributes.bookID))
        } dynamicIsland: { context in
            let state = context.state
            let key = Color(rgb: state.key ?? KeyColor.defaultDark)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    CoverView(data: BookProvider.cover(of: context.attributes.bookID), key: key)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.attributes.title).font(.headline).lineLimit(1)
                        Text(state.chapterTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    PlayPauseButton(playing: !state.paused).font(.title2).tint(key)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ProgressView(value: min(max(state.progress, 0), 1)).tint(key)
                }
            } compactLeading: {
                Image(systemName: "book.fill").foregroundStyle(key)
            } compactTrailing: {
                VoiceSymbol(paused: state.paused, key: key)
            } minimal: {
                ProgressView(value: min(max(state.progress, 0), 1)) { Image(systemName: "book.fill") }
                    .progressViewStyle(.circular)
                    .tint(key)
            }
            .widgetURL(WidgetLink.open(context.attributes.bookID))
            .keylineTint(key)
        }
        .supplementalActivityFamilies([.small])
    }
}

/// The voice in the compact Dynamic Island: a waveform that moves while it reads, still with Reduce Motion.
struct VoiceSymbol: View {
    let paused: Bool
    let key: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: paused ? "pause.fill" : "waveform")
            .foregroundStyle(key)
            .symbolEffect(.variableColor.iterative, isActive: !paused && !reduceMotion)
    }
}

struct ListeningActivityView: View {
    let context: ActivityViewContext<ListeningActivityAttributes>
    @Environment(\.activityFamily) private var activityFamily
    @Environment(\.isLuminanceReduced) private var dimmed

    private var state: ListeningActivityContent { context.state }
    private var key: Color { Color(rgb: state.key ?? KeyColor.defaultDark).opacity(dimmed ? 0.6 : 1) }

    /// The reading as the sleep button knows it.
    private var reading: NowReading {
        NowReading(bookID: context.attributes.bookID, title: context.attributes.title, author: context.attributes.author,
                   chapterTitle: state.chapterTitle, chapter: state.chapter, chapterCount: state.chapterCount,
                   progress: state.progress, speaking: true, paused: state.paused, sleepEnds: state.sleepEnds,
                   sleepChaptersLeft: state.sleepChaptersLeft)
    }

    var body: some View {
        switch activityFamily {
        case .small:
            // The watch's Smart Stack: the title, the chapter, how far, and Play or Pause.
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(context.attributes.title).font(.headline).lineLimit(1)
                    Spacer(minLength: 4)
                    PlayPauseButton(playing: !state.paused).tint(key)
                }
                Text(state.chapterTitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                ProgressView(value: min(max(state.progress, 0), 1)).tint(key)
            }
            .foregroundStyle(.white)
            .padding(8)
        default:
            HStack(spacing: 12) {
                CoverView(data: BookProvider.cover(of: context.attributes.bookID), key: key)
                    .frame(maxHeight: 64)
                VStack(alignment: .leading, spacing: 3) {
                    Text(context.attributes.title).font(.system(.headline, design: .serif)).lineLimit(1)
                    Text(state.chapterTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    ProgressView(value: min(max(state.progress, 0), 1)).tint(key)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    SleepButton(reading: reading)
                    PlayPauseButton(playing: !state.paused).font(.title3)
                }
                .buttonStyle(.bordered)
                .tint(key)
            }
            .foregroundStyle(.white)
            .padding()
        }
    }
}

#Preview("Continue", as: .systemMedium) {
    ContinueReadingWidget()
} timeline: {
    BookEntry(date: .now, reading: BookProvider.sample)
}

#Preview("Listening", as: .systemSmall) {
    ListeningWidget()
} timeline: {
    BookEntry(date: .now, reading: BookProvider.sample)
}
