import AppIntents
import WatchLink

/// Plays or pauses the book being read aloud on the iPhone: the Control Centre and Action button control.
/// The watch app sends it to the phone; given in the extension, it is left for the app, which opens to send it.
struct TogglePlaybackIntent: AppIntent {
    static let title: LocalizedStringResource = "Play or Pause Reading"
    static let description = IntentDescription("Plays or pauses the book being read aloud on your phone.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    func perform() async throws -> some IntentResult {
        #if WIDGET_EXTENSION
        if let defaults = SharedContainer.defaults() {
            SharedContainer.savePending(CommandEnvelope(.togglePlay), to: defaults)
        }
        #else
        // Sent at once when the session is up, or kept and sent as soon as it is.
        await WatchSession.shared.start()
        await WatchSession.shared.send(.togglePlay)
        #endif
        return .result()
    }
}
