import ReaderCore

/// What the device is reading by itself: one open book at most has its voice or auto-scroll on. Every open book's
/// reader registers here, and every start in one of them (the reader's own buttons, the watch, headphones and the
/// lock screen, widgets, Siri, Handoff) first makes the others give way, so a voice started for another book stops
/// the one reading before it speaks. Each narrator has its own voice, so two books would otherwise read at once.
@MainActor
final class DeviceActivity {
    static let shared = DeviceActivity()

    private struct Weak {
        weak var model: ReaderModel?
    }

    private var readers: [Weak] = []

    func track(_ model: ReaderModel) {
        readers.removeAll { $0.model == nil || $0.model === model }
        readers.append(Weak(model: model))
    }

    /// A listener continued this book on another device while this reader may be locked or in the background.
    func pauseVoice(in books: Set<Book.ID>) {
        for model in readers.compactMap(\.model) where books.contains(model.bookID) {
            if model.narrator.speaking, !model.narrator.paused { model.narrator.togglePause() }
        }
    }

    /// `event` is about to run in `model`'s reader: when it starts something there, every other reader stops
    /// what it is doing first.
    func starting(_ event: ReaderActivity.Event, in model: ReaderModel) {
        let starter = model.activity
        for other in readers.compactMap(\.model) where other !== model {
            if let yield = other.activity.yielding(to: event, from: starter) { other.giveWay(yield) }
        }
    }
}
