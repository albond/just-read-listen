import AppIntents
import SwiftUI
import WatchLink
import WidgetKit

@main
struct ReadingWidgets: WidgetBundle {
    var body: some Widget {
        NowReadingWidget()
        PlayPauseControl()
    }
}

nonisolated struct ReadingEntry: TimelineEntry {
    let date: Date
    let reading: NowReading?
    /// While the phone reads aloud, the Smart Stack keeps the reading at hand, unless the phone's setting says not to.
    var keepPlayer = true

    var relevance: TimelineEntryRelevance? {
        TimelineEntryRelevance(score: ListeningRelevance.score(reading, keepPlayer: keepPlayer))
    }
}

/// The book being read, from the last state the watch app kept. The app reloads the timeline when the phone
/// reports a change worth it.
nonisolated struct ReadingProvider: TimelineProvider {
    static let sample = NowReading(bookID: UUID(), title: "Glass Harbor", author: "Ines Varga", chapterTitle: "The Pier",
                                   chapter: 11, chapterCount: 28, progress: 0.38)

    func placeholder(in context: Context) -> ReadingEntry {
        ReadingEntry(date: .now, reading: Self.sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (ReadingEntry) -> Void) {
        completion(context.isPreview ? ReadingEntry(date: .now, reading: Self.sample) : entries(at: .now)[0])
    }

    /// The state now, and again each time it changes on its own: a sleep timer runs out, or a "playing" the phone
    /// stopped confirming is no longer believed.
    func getTimeline(in context: Context, completion: @escaping (Timeline<ReadingEntry>) -> Void) {
        completion(Timeline(entries: entries(at: .now), policy: .never))
    }

    private func entries(at now: Date) -> [ReadingEntry] {
        guard let state = SharedContainer.defaults().flatMap({ SharedContainer.load(from: $0) }) else {
            return [ReadingEntry(date: now, reading: nil)]
        }
        let stale = Freshness.complicationStaleAfter
        let keep = SharedContainer.keepPlayer(in: SharedContainer.defaults())
        let dates = [now] + Freshness.changes(of: state, after: now, staleAfter: stale)
        return dates.map { ReadingEntry(date: $0, reading: Freshness.shown(state, now: $0, staleAfter: stale), keepPlayer: keep) }
    }
}

struct NowReadingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "NowReading", provider: ReadingProvider()) { entry in
            NowReadingView(entry: entry)
                .containerBackground(for: .widget) { Color.clear }
        }
        .configurationDisplayName("Current Book")
        .description("How far the book you are reading is read.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline, .accessoryCorner])
    }
}

struct NowReadingView: View {
    let entry: ReadingEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCircular: circular
        case .accessoryRectangular: rectangular
        case .accessoryInline: inline
        case .accessoryCorner: corner
        default: circular
        }
    }

    private var progress: Double { min(max(entry.reading?.progress ?? 0, 0), 1) }

    private var key: Color { Color(rgb: entry.reading?.keyDark ?? KeyColor.defaultDark) }

    private var percent: String { progress.formatted(.percent.precision(.fractionLength(0))) }

    /// The concept's complication: the cover, clean, inside a ring of progress on a dim track, with a gap of the
    /// face between them. The percent is for VoiceOver; without a cover it is shown.
    private var circular: some View {
        ZStack {
            Circle().inset(by: 2).stroke(.white.opacity(0.22), lineWidth: 4)
            Circle()
                .inset(by: 2)
                .trim(from: 0, to: progress)
                .stroke(key, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .widgetAccentable()
            if let data = entry.reading?.cover, let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .widgetAccentedRenderingMode(.desaturated)
                    .scaledToFill()
                    .clipShape(Circle())
                    .padding(7)
            } else {
                VStack(spacing: 0) {
                    Image(systemName: "book.fill").font(.caption2)
                    Text(percent).font(.caption2.weight(.semibold)).monospacedDigit().minimumScaleFactor(0.6)
                }
            }
        }
        .accessibilityLabel(entry.reading.map { Text("\($0.title), \(percent) read") } ?? Text("No book"))
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let reading = entry.reading {
                HStack(spacing: 4) {
                    Image(systemName: reading.playing ? "speaker.wave.2.fill" : "book.fill")
                        .font(.caption2)
                    Text(reading.title)
                        .font(.system(.headline, design: .serif))
                        .lineLimit(1)
                }
                .widgetAccentable()
                Text("\(percent) · Chapter \(reading.chapter + 1)")
                    .font(.footnote.weight(.medium))
                    .monospacedDigit()
                Text(reading.chapterTitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                ProgressView(value: progress)
                    .tint(key)
                    .widgetAccentable()
            } else {
                Text("Just Read").font(.headline).widgetAccentable()
                Text("Open a book on iPhone").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var inline: some View {
        if let reading = entry.reading {
            Label("\(reading.title) · \(percent)", systemImage: "book.fill")
        } else {
            Label("Just Read", systemImage: "book.fill")
        }
    }

    private var corner: some View {
        Image(systemName: "book.fill")
            .font(.title3)
            .widgetAccentable()
            .widgetLabel {
                Gauge(value: progress) { Text(percent) }
                    .tint(key)
            }
    }
}

/// Play or pause the book read aloud on the phone, from Control Centre, the Smart Stack or the Action button.
struct PlayPauseControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "PlayPauseReading") {
            ControlWidgetButton(action: TogglePlaybackIntent()) {
                Label("Play or Pause", systemImage: "playpause.fill")
            }
        }
        .displayName("Play or Pause Reading")
        .description("Plays or pauses the book read aloud on your phone.")
    }
}

#Preview(as: .accessoryRectangular) {
    NowReadingWidget()
} timeline: {
    ReadingEntry(date: .now, reading: ReadingProvider.sample)
}

#Preview(as: .accessoryCircular) {
    NowReadingWidget()
} timeline: {
    ReadingEntry(date: .now, reading: ReadingProvider.sample)
}
