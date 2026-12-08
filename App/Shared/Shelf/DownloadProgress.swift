import Library
import SwiftUI

extension FileDownload {
    /// "From iCloud · 2.1 MB of 4.3 MB": where the book's files come from and how far they have come.
    var line: String {
        let done = doneBytes.formatted(.byteCount(style: .file))
        let total = totalBytes.formatted(.byteCount(style: .file))
        return String(localized: "From \(source.name) · \(done) of \(total)")
    }
}

/// How far a book's files have come, as a ring that fills: one look on the cover and in the reader. The ring
/// takes the size it is given.
struct DownloadRing: View {
    let fraction: Double
    /// The colour of the arc and the arrow; the track is a faint copy of it.
    var tint: Color = .white

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let line = max(side * 0.1, 2)
            ZStack {
                Circle().stroke(tint.opacity(0.28), lineWidth: line)
                Circle()
                    .trim(from: 0, to: min(max(fraction, 0), 1))
                    .stroke(tint, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.2), value: fraction)
                Image(systemName: "arrow.down")
                    .font(.system(size: side * 0.36, weight: .semibold))
                    .foregroundStyle(tint)
            }
            .padding(line / 2)
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityElement()
        .accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
    }
}
