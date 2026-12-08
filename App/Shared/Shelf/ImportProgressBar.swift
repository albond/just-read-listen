import Library
import SwiftUI

/// A slim card at the top of the shelf while a large import runs: what is being read and how far it has come.
/// It shows only once the import has taken a moment, so a quick one does not flash it.
struct ImportProgressBar: View {
    let progress: ImportProgress
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The card's widest: a comfortable line of the file's name, growing with the text. A narrower shelf
    /// makes it as wide as the shelf, less the margins.
    @ScaledMetric(relativeTo: .subheadline) private var measure = 480

    var body: some View {
        // Nothing until the import has taken a moment; then its glass lights in, and out when the import ends.
        ZStack {
            if shown {
                card
                    .glassEffectTransition(.materialize)
            }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(400))
            withAnimation(reduceMotion ? nil : .spring(duration: 0.35)) { shown = true }
        }
    }

    private var card: some View {
        HStack(spacing: 12) {
            Image(systemName: progress.unpacking ? "archivebox" : "books.vertical")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .contentTransition(.symbolEffect(.replace))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: progress.unpacking)
            // The name and the percent change faster than any fade could finish, so they change at once: a fade
            // drew two names over each other.
            VStack(alignment: .leading, spacing: 6) {
                Text(progress.unpacking ? "Unpacking \(progress.name)" : "Adding \(progress.name)")
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                ProgressView(value: min(max(progress.fraction, 0), 1))
                    .progressViewStyle(.linear)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: progress.fraction)
            }
            Text(progress.fraction, format: .percent.precision(.fractionLength(0)))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .floatingGlass()
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .frame(maxWidth: measure)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(progress.unpacking ? "Unpacking \(progress.name)" : "Adding books")
        .accessibilityValue(Text(progress.fraction, format: .percent.precision(.fractionLength(0))))
    }
}
