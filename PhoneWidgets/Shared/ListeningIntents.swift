#if os(iOS)
import AppIntents

// The buttons of the widgets and of the Live Activity. Audio playback intents run in the app, which the system
// starts in the background when needed: the extension only names them.

/// Plays or pauses the book being read aloud.
struct ToggleListeningIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play or Pause Listening"
    static let description = IntentDescription("Plays or pauses the book being read aloud.")
    static let isDiscoverable = false

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await ListeningPresence.shared.togglePlayback()
        #endif
        return .result()
    }
}

/// Sets the sleep timer of the book being read aloud to the next choice: 15 and 30 minutes, the end of the chapter,
/// the last custom timer, then off.
struct CycleSleepTimerIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Next Sleep Timer"
    static let description = IntentDescription("Sets the sleep timer of the book being read aloud to its next choice.")
    static let isDiscoverable = false

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await ListeningPresence.shared.cycleSleep()
        #endif
        return .result()
    }
}
#endif
