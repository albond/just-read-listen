import Charts
import Library
import ReaderCore
import SwiftUI

/// Settings, Statistics: the time spent with books this week, this month and by year, and whether it is counted.
struct StatisticsSettings: View {
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var store
    /// Nil where the app keeps no statistics.
    @Environment(ReadingStats.self) private var stats: ReadingStats?
    @State private var confirmClear = false
    /// The widest "books, hours" line of the years, so every year's bar starts and ends in line.
    @State private var yearTotalsWidth: CGFloat = 0
    /// The week's chart grows with the size of its labels.
    @ScaledMetric(relativeTo: .caption2) private var chartHeight = 150

    private var calendar: Calendar { .current }
    private var hasData: Bool { !(stats?.days.isEmpty ?? true) }

    var body: some View {
        @Bindable var settings = settings
        Form {
            if let stats, hasData {
                overview(stats)
                weekChart(stats)
                monthGrid(stats)
                byYear(stats)
            } else {
                Section {
                    Text(settings.keepStats
                         ? "Nothing counted yet. Open a book, and the time you spend reading or listening shows up here."
                         : "Turn on Keep reading statistics, and the time you spend with your books shows up here.")
                        .foregroundStyle(.secondary)
                } header: {
                    SettingsIntro("Counted on your devices and kept with your library. Nothing is sent anywhere.")
                }
            }
            Section {
                Toggle("Keep reading statistics", isOn: $settings.keepStats)
                LabeledContent {
                    Button("Clear…", role: .destructive) { confirmClear = true }
                        .disabled(!hasData)
                        // The question comes out of the button that asked it.
                    .confirmationDialog("Clear all reading statistics?", isPresented: $confirmClear, titleVisibility: .visible) {
                        Button("Clear Statistics", role: .destructive) { stats?.clear() }
                    } message: {
                        Text("The time read on every day is removed. Books, positions and statuses stay as they are.")
                    }
                } label: {
                    Text("Clear all statistics")
                    Text("Books and positions are not touched")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Statistics")
    }

    // MARK: Tiles

    private func overview(_ stats: ReadingStats) -> some View {
        let now = Date.now
        let week = stats.week(containing: now, calendar: calendar).reduce(0) { $0 + $1.seconds }
        let streak = stats.streak(now: now, calendar: calendar)
        let year = calendar.component(.year, from: now)
        let finished = store.books.filter { $0.finished.map { calendar.component(.year, from: $0) == year } ?? false }.count
        return Section {
            HStack(alignment: .top, spacing: 0) {
                StatTile(value: Text("\(Self.hours(week, decimals: true)) h"), label: Text("This week"))
                Divider()
                StatTile(value: Text("^[\(streak) day](inflect: true)"), label: Text("Reading every day"))
                Divider()
                StatTile(value: Text(finished, format: .number), label: Text("Books finished in \(String(year))"))
            }
            .padding(.vertical, 4)
        } header: {
            SettingsIntro("Counted on your devices and kept with your library. Nothing is sent anywhere.")
        }
    }

    // MARK: This week

    private func weekChart(_ stats: ReadingStats) -> some View {
        let days = stats.week(containing: .now, calendar: calendar)
        return Section("Hours per day, this week") {
            Chart(days, id: \.day) { entry in
                let hours = Double(entry.seconds) / 3600
                BarMark(x: .value("Day", entry.day.formatted(.dateTime.weekday(.abbreviated))),
                        y: .value("Hours", hours))
                    .foregroundStyle(settings.accent.tint)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .annotation(position: .top, spacing: 4) {
                        // Days still ahead have no figure yet.
                        if entry.day <= .now {
                            Text(hours, format: .number.precision(.fractionLength(1)))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityLabel(entry.day.formatted(.dateTime.weekday(.wide)))
                    .accessibilityValue(Text("\(Self.hours(entry.seconds, decimals: true)) hours"))
            }
            .chartYAxis(.hidden)
            .chartXAxis {
                AxisMarks { _ in AxisValueLabel() }
            }
            .chartYScale(domain: 0...max(days.map { Double($0.seconds) / 3600 }.max() ?? 0, 0.5) * 1.2)
            .frame(height: chartHeight)
            .padding(.vertical, 6)
        }
    }

    // MARK: This month

    private func monthGrid(_ stats: ReadingStats) -> some View {
        let now = Date.now
        let days = stats.month(containing: now, calendar: calendar)
        let most = max(days.map(\.seconds).max() ?? 0, 1)
        let lead = days.first.map { (calendar.component(.weekday, from: $0.day) - calendar.firstWeekday + 7) % 7 } ?? 0
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        let best = stats.bestDay(inMonthContaining: now, calendar: calendar)
        let columns = Array(repeating: GridItem(.flexible(), spacing: 5), count: 7)
        return Section {
            LazyVGrid(columns: columns, spacing: 5) {
                ForEach(0..<7, id: \.self) { column in
                    Text(symbols[(calendar.firstWeekday - 1 + column) % 7])
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                ForEach(0..<lead, id: \.self) { _ in Color.clear.frame(height: 1).accessibilityHidden(true) }
                ForEach(days, id: \.day) { entry in
                    DayCell(day: entry.day, seconds: entry.seconds, share: Double(entry.seconds) / Double(most),
                            today: calendar.isDateInToday(entry.day), future: entry.day > now, calendar: calendar,
                            tint: settings.accent.tint)
                }
            }
            .padding(.vertical, 6)
            HStack {
                Text("Darker days mean more minutes read")
                Spacer()
                if let best { Text("Best day: \(best.seconds / 60) min") }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        } header: {
            Text(now.formatted(.dateTime.month(.wide).year()))
        }
    }

    // MARK: By year

    private func byYear(_ stats: ReadingStats) -> some View {
        let years = stats.years(finished: store.books, calendar: calendar)
        let most = max(years.map(\.seconds).max() ?? 0, 1)
        return Section("By year") {
            ForEach(years, id: \.year) { year in
                HStack(spacing: 12) {
                    Text(String(year.year))
                        .fontWeight(.semibold)
                        .monospacedDigit()
                        .fixedSize()
                    YearBar(share: Double(year.seconds) / Double(most), tint: settings.accent.tint)
                    Text("^[\(year.books) book](inflect: true), \(Self.hours(year.seconds, decimals: year.seconds < 36_000)) h")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { yearTotalsWidth = max(yearTotalsWidth, $0) }
                        .frame(minWidth: yearTotalsWidth, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// Hours as text: one decimal, or whole hours.
    static func hours(_ seconds: Int, decimals: Bool) -> String {
        let hours = Double(seconds) / 3600
        return decimals ? hours.formatted(.number.precision(.fractionLength(1))) : hours.formatted(.number.precision(.fractionLength(0)))
    }
}

/// One figure of the overview with what it stands for.
private struct StatTile: View {
    let value: Text
    let label: Text

    var body: some View {
        VStack(spacing: 4) {
            value
                .font(.title2.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            label
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
    }
}

/// A day of the month, darker for more minutes; today is outlined.
private struct DayCell: View {
    let day: Date
    let seconds: Int
    let share: Double
    let today: Bool
    let future: Bool
    let calendar: Calendar
    let tint: Color

    /// The largest a day gets: room for its number, growing with the text. Narrower columns make it smaller.
    @ScaledMetric(relativeTo: .caption) private var largest = 34

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: largest)
            .overlay {
                Text(calendar.component(.day, from: day), format: .number)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(future ? AnyShapeStyle(.tertiary) : share > 0.55 ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                    .fixedSize()
            }
            .background {
                if future {
                    Color.clear
                } else if seconds > 0 {
                    shape.fill(tint.opacity(0.18 + 0.82 * share))
                } else {
                    shape.fill(.quaternary)
                }
            }
            .overlay { if today { shape.strokeBorder(.primary, lineWidth: 1.5) } }
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(day.formatted(.dateTime.month(.wide).day()))
            .accessibilityValue(future ? Text("") : seconds > 0 ? Text("\(max(seconds / 60, 1)) min") : Text("No reading"))
            .accessibilityAddTraits(today ? .isSelected : [])
    }
}

/// The share of the busiest year's time, as a bar.
private struct YearBar: View {
    let share: Double
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            Capsule()
                .fill(.quaternary)
                .overlay(alignment: .leading) {
                    Capsule().fill(tint).frame(width: max(proxy.size.width * share, share > 0 ? 6 : 0))
                }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}

#if DEBUG
extension ReadingStats {
    /// `-seedStats` fills empty statistics with ten weeks of made-up reading, for screenshots.
    static func seedIfAsked(_ stats: ReadingStats, book: Book.ID?) {
        guard ProcessInfo.processInfo.arguments.contains("-seedStats"), stats.days.isEmpty else { return }
        let book = book ?? UUID()
        let calendar = stats.calendar
        let today = calendar.startOfDay(for: .now)
        let pattern = [25, 70, 40, 95, 10, 130, 55, 0, 85, 60, 115, 30, 75, 45]
        for back in 0..<400 {
            guard let day = calendar.date(byAdding: .day, value: -back, to: today),
                  let noon = calendar.date(byAdding: .hour, value: 12, to: day) else { continue }
            // Recent weeks every day, then a gap, then lighter reading back into last year.
            if back > 23 && back < 27 { continue }
            var minutes = pattern[(back * 7 + 3) % pattern.count]
            if back > 70 { minutes /= back % 3 == 0 ? 1 : 3 }
            if back < 24 { minutes = max(minutes, 5) }
            var left = minutes * 60
            while left > 0 {
                let part = min(left, ReadingStats.maxAdd)
                stats.add(seconds: part, listened: back % 4 == 0, book: book, at: noon)
                left -= part
            }
        }
        stats.saveNow()
    }
}
#endif
