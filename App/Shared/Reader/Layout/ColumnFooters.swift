import ReaderCore
import ReaderLayout
import SwiftUI

/// The quiet line under a spread: one footer per column, laid out as the status line under one column (`StatusLine`).
/// Under the left column the chapter sits at the left and its page number in the middle; under the right column its
/// page number in the middle and the percent read, the battery and the clock at the right. So a wide window (the Mac,
/// an iPad held sideways) shows the chapter at the bottom by default, as the phone does. Parts switched off for the
/// status line stay off; the page numbers always show.
struct ColumnFooters: View {
    let model: ReaderModel
    let plan: ColumnPlan
    /// The page numbers in the chapter, one per column (nil where a column shows none), and how many there are.
    let numbers: [Int?]
    let count: Int

    @Environment(AppSettings.self) private var settings

    static let height: CGFloat = 28

    var body: some View {
        let items = settings.statusLine
        let theme = settings.readerTheme
        HStack(spacing: 0) {
            ForEach(0..<plan.columns, id: \.self) { column in
                ZStack {
                    if let number = numbers[safe: column] ?? nil {
                        Text("\(number)/\(count)")
                            .offset(x: plan.shift(column: column).width)
                            .accessibilityLabel("Page \(number) of \(count)")
                    }
                    HStack(spacing: 14) {
                        if column == 0 {
                            // The chapter at the left, as the status line of one column has it; it stops short of
                            // the page number in the middle.
                            if items.contains(.chapter) {
                                Text(model.chapterTitle)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: plan.pageSize.width * 0.4, alignment: .leading)
                            }
                            Spacer(minLength: 0)
                        } else {
                            Spacer(minLength: 0)
                            if items.contains(.percent) {
                                Text(ReadPercent.text(model.progress))
                            }
                            if items.contains(.battery), let level = StatusLine.battery {
                                Text(level, format: .percent.precision(.fractionLength(0)))
                            }
                            if items.contains(.time) {
                                TimelineView(.everyMinute) { context in Text(context.date, format: .dateTime.hour().minute()) }
                            }
                        }
                    }
                    .padding(.leading, column == 0 ? edge(plan.margins.left) : 0)
                    .padding(.trailing, column == plan.columns - 1 ? edge(plan.margins.right) : 0)
                }
                .frame(width: plan.pageSize.width)
            }
        }
        // Split at a fold, the pages may lie off the centre of the area.
        .offset(x: plan.pageOrigin + plan.pageSize.width - plan.area.width / 2)
        .lineLimit(1)
        .font(.system(size: 11, weight: .medium)).monospacedDigit()
        .foregroundStyle(theme.ink.opacity(0.5))
        .frame(width: plan.area.width, height: Self.height)
        // The share of the book read, drawn with the percent it shows (as `StatusLine` draws it).
        .background(alignment: .top) {
            if items.contains(.percent) {
                theme.ink.opacity(0.28).frame(width: plan.area.width * model.progress, height: 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(theme.paper)
        .accessibilityElement(children: .combine)
    }

    /// The status parts line up with the text, but never touch the edge of the screen.
    private func edge(_ margin: Double) -> CGFloat { max(CGFloat(margin), 12) }
}
