import Library
import ReaderCore
import SwiftUI

#if os(macOS)
extension Int {
    /// A chapter's number as it is written in the book, without a thousands mark: "1940", not "1 940".
    var plain: String { formatted(.number.grouping(.never)) }
}

// MARK: The map of the book

/// The whole book at a glance: one strip per file, laid along the chapter numbers. What a file reads is filled
/// in the accent, what it skips is hatched, a chapter read twice is marked and a missing one is flagged, so the
/// joints show before any list is read. A click picks the file.
struct ChapterMap: View {
    let rows: [EditorRow]
    @Binding var selected: EditorRow.ID?
    let tint: Color

    private static let strip: CGFloat = 9
    private static let gap: CGFloat = 5

    var body: some View {
        let spans = Self.spans(rows)
        let domain = Self.domain(spans)
        let holes = Self.holes(spans)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Chapters").font(.headline)
                Text(caption(domain: domain, holes: holes)).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                if !holes.isEmpty || spans.contains(where: { !$0.twice.isEmpty }) {
                    Label("Check the marked places", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline).foregroundStyle(.orange)
                }
            }
            Canvas { context, size in draw(spans, domain: domain, holes: holes, in: &context, size: size) }
                .frame(height: CGFloat(max(rows.count, 1)) * (Self.strip + Self.gap) + 18)
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { tap in
                    let index = Int(tap.location.y / (Self.strip + Self.gap))
                    if rows.indices.contains(index) { selected = rows[index].id }
                })
                .accessibilityElement()
                .accessibilityLabel("Map of the chapters each file reads")
                .accessibilityValue(caption(domain: domain, holes: holes))
        }
    }

    private func caption(domain: ClosedRange<Int>, holes: [ClosedRange<Int>]) -> String {
        let read = rows.reduce(0) { $0 + $1.shownCount }
        var text = String(localized: "\(read) read, \(domain.lowerBound.plain)–\(domain.upperBound.plain)")
        if let first = holes.first {
            text += first.count == 1 ? String(localized: ", chapter \(first.lowerBound.plain) missing")
                : String(localized: ", chapters \(first.lowerBound.plain)–\(first.upperBound.plain) missing")
        }
        return text
    }

    /// Where a file lies on the line of chapters: all it has, what it reads, and what it reads that a file
    /// before it already read.
    struct Span {
        var all: ClosedRange<Int>
        var read: ClosedRange<Int>?
        var twice: [ClosedRange<Int>] = []
    }

    /// Files whose chapters carry numbers lie by them; the others follow the file before, one place per chapter.
    static func spans(_ rows: [EditorRow]) -> [Span] {
        var spans: [Span] = []
        var next = 1
        var seen: [ClosedRange<Int>] = []
        for row in rows {
            let numbers = row.marks.map(\.number)
            let shown = row.layout.shown(of: row.count)
            func place(_ index: Int) -> Int {
                if let found = numbers[index] { return found }
                // Before or after the numbered ones, counted from the nearest number.
                if let before = (0..<index).reversed().first(where: { numbers[$0] != nil }) { return numbers[before]! + (index - before) }
                if let after = (index..<numbers.count).first(where: { numbers[$0] != nil }) { return numbers[after]! - (after - index) }
                return next + index
            }
            guard row.count > 0, numbers.count == row.count else { spans.append(Span(all: next...next, read: nil)); continue }
            let all = min(place(0), place(row.count - 1))...max(place(0), place(row.count - 1))
            var span = Span(all: all, read: nil)
            if !shown.isEmpty {
                let read = min(place(shown.lowerBound), place(shown.upperBound - 1))...max(place(shown.lowerBound), place(shown.upperBound - 1))
                span.read = read
                span.twice = seen.compactMap { $0.overlaps(read) ? max($0.lowerBound, read.lowerBound)...min($0.upperBound, read.upperBound) : nil }
                seen.append(read)
            }
            next = all.upperBound + 1
            spans.append(span)
        }
        return spans
    }

    static func domain(_ spans: [Span]) -> ClosedRange<Int> {
        let low = spans.map(\.all.lowerBound).min() ?? 1
        let high = spans.map(\.all.upperBound).max() ?? 1
        return low...max(high, low)
    }

    /// Chapters no file reads, between the first and the last one read.
    static func holes(_ spans: [Span]) -> [ClosedRange<Int>] {
        let read = spans.compactMap(\.read).sorted { $0.lowerBound < $1.lowerBound }
        var holes: [ClosedRange<Int>] = []
        var reach = read.first?.upperBound ?? 0
        for range in read.dropFirst() {
            if range.lowerBound > reach + 1 { holes.append((reach + 1)...(range.lowerBound - 1)) }
            reach = max(reach, range.upperBound)
        }
        return holes
    }

    private func draw(_ spans: [Span], domain: ClosedRange<Int>, holes: [ClosedRange<Int>], in context: inout GraphicsContext, size: CGSize) {
        let width = size.width
        let length = CGFloat(max(domain.upperBound - domain.lowerBound + 1, 1))
        func x(_ chapter: Int) -> CGFloat { CGFloat(chapter - domain.lowerBound) / length * width }
        func bar(_ range: ClosedRange<Int>, row: Int) -> CGRect {
            let left = x(range.lowerBound), right = x(range.upperBound + 1)
            return CGRect(x: left, y: CGFloat(row) * (Self.strip + Self.gap), width: max(right - left, 2), height: Self.strip)
        }
        let height = CGFloat(spans.count) * (Self.strip + Self.gap)
        for hole in holes {
            let area = CGRect(x: x(hole.lowerBound), y: 0, width: max(x(hole.upperBound + 1) - x(hole.lowerBound), 2), height: height)
            context.fill(Path(area), with: .color(.orange.opacity(0.18)))
        }
        for (index, span) in spans.enumerated() {
            let whole = Path(roundedRect: bar(span.all, row: index), cornerRadius: Self.strip / 2)
            // What the file has but skips: a hatched outline.
            context.stroke(whole, with: .color(.secondary.opacity(0.45)), lineWidth: 1)
            var hatch = context
            hatch.clip(to: whole)
            let area = bar(span.all, row: index)
            var lines = Path()
            var step = area.minX - Self.strip
            while step < area.maxX {
                lines.move(to: CGPoint(x: step, y: area.maxY))
                lines.addLine(to: CGPoint(x: step + Self.strip, y: area.minY))
                step += 5
            }
            hatch.stroke(lines, with: .color(.secondary.opacity(0.35)), lineWidth: 1)
            if let read = span.read {
                context.fill(Path(roundedRect: bar(read, row: index), cornerRadius: Self.strip / 2), with: .color(tint))
            }
            for twice in span.twice {
                context.fill(Path(roundedRect: bar(twice, row: index), cornerRadius: 2), with: .color(.orange))
            }
            if rows.indices.contains(index), rows[index].id == selected {
                context.stroke(Path(roundedRect: bar(span.all, row: index).insetBy(dx: -2, dy: -2), cornerRadius: Self.strip / 2 + 2),
                               with: .color(.primary.opacity(0.7)), lineWidth: 1.5)
            }
        }
        // The first and last chapter under the strips.
        let labels = [(domain.lowerBound, Alignment.leading), (domain.upperBound, Alignment.trailing)]
        for (chapter, alignment) in labels {
            let text = context.resolve(Text(chapter.plain).font(.caption2).monospacedDigit().foregroundStyle(.secondary))
            let point = CGPoint(x: alignment == .leading ? 0 : width, y: height + 2)
            context.draw(text, at: point, anchor: alignment == .leading ? .topLeading : .topTrailing)
        }
    }
}

// MARK: A file in the list

/// One file: its place in the reading order, its name and chapters, a small strip of what it reads, and above
/// it the joint with the file before, with the fix when one is needed.
struct FileRow: View {
    @Binding var row: EditorRow
    let place: Int
    let joint: Seam?
    /// The file read before this one at the joint.
    let previous: EditorRow?
    let showBook: Bool
    let tint: Color
    let apply: (JointChange) -> Void

    /// The round mark with the file's place, growing with its number's text.
    @ScaledMetric(relativeTo: .callout) private var badge = 28
    private static let spacing: CGFloat = 14

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // In line with the file's name, past the mark.
            if let joint, let previous { JointLine(seam: joint, file: row, previous: previous, indent: badge + Self.spacing, apply: apply) }
            HStack(alignment: .center, spacing: Self.spacing) {
                Text("\(place)")
                    .font(.callout.weight(.semibold)).monospacedDigit()
                    .frame(minWidth: badge, minHeight: badge)
                    .background(Circle().fill(row.hiddenWhole ? Color.secondary.opacity(0.15) : tint.opacity(0.18)))
                    .foregroundStyle(row.hiddenWhole ? Color.secondary : tint)
                    .accessibilityLabel("File \(place)")
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(row.name).font(.system(.body, design: .serif).weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        Text(range).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    }
                    ReadStrip(row: row, tint: tint).frame(height: 5)
                    Text(details).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                    if row.changed {
                        Label("This file now reads into other chapters, so they are only counted", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    } else if !row.readable {
                        Label("This file could not be read, so its chapters are only counted", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Toggle("Read this file", isOn: Binding(get: { !row.hiddenWhole }, set: { read in
                    row.hiddenLeading = read ? 0 : row.count
                    row.hiddenTrailing = 0
                }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .help(row.hiddenWhole ? "Read this file" : "Leave this file out")
                .disabled(row.count == 0)
            }
            .opacity(row.hiddenWhole ? 0.55 : 1)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }

    private var range: String {
        if let numbers = row.numbers {
            return numbers.first == numbers.last ? String(localized: "Chapter \(numbers.first.plain)")
                : String(localized: "Chapters \(numbers.first.plain)–\(numbers.last.plain)")
        }
        return row.count == 1 ? String(localized: "1 chapter") : String(localized: "\(row.count) chapters")
    }

    private var details: String {
        let read: String
        if row.hiddenWhole {
            read = String(localized: "Left out")
        } else if row.shownCount == row.count {
            read = String(localized: "Reads all \(row.count.plain)")
        } else {
            let shown = row.layout.shown(of: row.count)
            read = String(localized: "Reads \((shown.lowerBound + 1).plain)–\(shown.upperBound.plain) of \(row.count.plain)")
        }
        let added = row.added.formatted(date: .abbreviated, time: .omitted)
        return showBook ? String(localized: "\(read), added \(added), from “\(row.book)”") : String(localized: "\(read), added \(added)")
    }
}

/// The chapters of one file as a line: read in the accent, skipped as a faint track.
struct ReadStrip: View {
    let row: EditorRow
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            let count = CGFloat(max(row.count, 1))
            let shown = row.layout.shown(of: row.count)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                if !shown.isEmpty {
                    Capsule().fill(tint)
                        .frame(width: max(CGFloat(shown.count) / count * proxy.size.width, 3))
                        .offset(x: CGFloat(shown.lowerBound) / count * proxy.size.width)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// How a file follows the one before it, said plainly, with the fix when chapters repeat.
struct JointLine: View {
    let seam: Seam
    let file: EditorRow
    let previous: EditorRow
    /// How far the line is set in, to start under the file's name.
    let indent: CGFloat
    let apply: (JointChange) -> Void

    /// Every chapter this file reads, the file before already read: the file is better left out.
    private var wholly: Bool {
        if case .repeats(let count) = seam.kind { return count >= file.shownCount }
        return false
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(colour).imageScale(.small)
            Text(message).font(.callout).foregroundStyle(seam.kind == .continues ? .secondary : .primary)
            if case .repeats(let count) = seam.kind {
                Spacer(minLength: 8)
                if wholly {
                    Button("Leave This File Out") { apply(.leaveOut(seam.later)) }
                        .help("Every chapter of \(file.name) is already read in \(previous.name)")
                } else {
                    Button("Skip Them Here") { apply(.skipStart(seam.later, count)) }
                        .help("Skip the first \(count) chapters of \(file.name)")
                    // Only when the repeated chapters end the file before; its own count may differ from this
                    // file's, which also takes in front matter.
                    if let trailing = seam.earlierTrailing, trailing > 0 {
                        Button("Skip in the File Before") { apply(.skipEnd(seam.earlier, trailing)) }
                            .help("Skip the last \(trailing) chapters of \(previous.name)")
                    }
                }
            }
        }
        .controlSize(.small)
        .padding(.leading, indent)
        .help(Text("Ends with: \(seam.lastShown.joined(separator: ", "))\nThen: \(seam.firstShown.joined(separator: ", "))"))
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch seam.kind {
        case .continues: "arrow.turn.down.right"
        case .repeats, .gap: "exclamationmark.triangle.fill"
        case .unknown: "questionmark.circle"
        }
    }

    private var colour: Color {
        switch seam.kind {
        case .continues: .secondary
        case .repeats, .gap: .orange
        case .unknown: .secondary
        }
    }

    private var message: String {
        let last = seam.lastShown.last ?? "", first = seam.firstShown.first ?? ""
        switch seam.kind {
        case .continues:
            return String(localized: "Goes on from the file before")
        case .repeats(let count):
            if wholly { return String(localized: "Repeats only chapters the file before already reads") }
            return count == 1 ? String(localized: "Repeats 1 chapter of the file before")
                : String(localized: "Repeats \(count) chapters of the file before")
        case .gap(let from, let to):
            return from == to ? String(localized: "Chapter \(from.plain) is missing before this file")
                : String(localized: "Chapters \(from.plain)–\(to.plain) are missing before this file")
        case .unknown:
            return String(localized: "Check the joint: “\(last)”, then “\(first)”")
        }
    }
}

// MARK: The chosen file's chapters

/// Every chapter of the chosen file, the skipped ones faint. Any chapter can become where the file starts or
/// ends; the counts at the bottom do the same from the keyboard.
struct FileChapters: View {
    @Binding var row: EditorRow
    let tint: Color

    var body: some View {
        let shown = row.layout.shown(of: row.count)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.name).font(.system(.title3, design: .serif).weight(.semibold)).lineLimit(2).truncationMode(.middle)
                Text(shown.isEmpty ? String(localized: "Left out of the book")
                     : String(localized: "Reads chapters \((shown.lowerBound + 1).plain)–\(shown.upperBound.plain) of \(row.count.plain)"))
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(16)
            Divider()
            ScrollViewReader { proxy in
                List {
                    ForEach(Array(row.chapters.enumerated()), id: \.offset) { index, chapter in
                        // A file left out has no first or last chapter read.
                        ChapterLine(index: index, widest: row.count, title: chapter.title, read: shown.contains(index),
                                    first: !shown.isEmpty && index == shown.lowerBound,
                                    last: !shown.isEmpty && index == shown.upperBound - 1, tint: tint,
                                    startHere: { row.hiddenLeading = index; row.hiddenTrailing = min(row.hiddenTrailing, row.count - index - 1) },
                                    endHere: { row.hiddenTrailing = row.count - index - 1; row.hiddenLeading = min(row.hiddenLeading, index) })
                        .id(index)
                    }
                }
                .listStyle(.plain)
                .onAppear { if !shown.isEmpty { proxy.scrollTo(max(shown.lowerBound - 2, 0), anchor: .top) } }
            }
            Divider()
            HStack {
                Stepper(value: $row.hiddenLeading, in: 0...max(row.count - row.hiddenTrailing, 0)) {
                    Text("Skip first \(row.hiddenLeading)").monospacedDigit()
                }
                Spacer()
                Stepper(value: $row.hiddenTrailing, in: 0...max(row.count - row.hiddenLeading, 0)) {
                    Text("Skip last \(row.hiddenTrailing)").monospacedDigit()
                }
            }
            .controlSize(.small)
            .padding(12)
            .disabled(row.count == 0)
        }
    }
}

/// One chapter of the chosen file, with "Start here" and "End here" when the pointer is over it.
private struct ChapterLine: View {
    let index: Int
    /// The highest number in the list, which sets the width of the numbers' column.
    let widest: Int
    let title: String
    let read: Bool
    let first: Bool
    let last: Bool
    let tint: Color
    let startHere: () -> Void
    let endHere: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(read ? tint : Color.clear).frame(width: 3).clipShape(Capsule())
            // As wide as the highest number, so the titles start in line.
            Text(widest.plain).font(.caption).monospacedDigit().hidden()
                .overlay(alignment: .trailing) {
                    Text((index + 1).plain).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            Text(title.isEmpty ? String(localized: "Untitled") : title)
                .font(.system(.callout, design: .serif))
                .foregroundStyle(read ? .primary : .tertiary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if hovering {
                if !first { Button("Start here", action: startHere) }
                if !last { Button("End here", action: endHere) }
            } else if first || last {
                Text(first && last ? "Only chapter read" : first ? "Starts here" : "Ends here")
                    .font(.caption).foregroundStyle(tint)
            }
        }
        .controlSize(.mini)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Start Here", action: startHere).disabled(first)
            Button("End Here", action: endHere).disabled(last)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(read ? Text("Read") : Text("Skipped"))
        .accessibilityAction(named: "Start here", startHere)
        .accessibilityAction(named: "End here", endHere)
    }
}
#endif
