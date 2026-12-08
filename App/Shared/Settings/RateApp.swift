import Library
import SwiftUI

/// "🙏 Please Rate our App": a quiet item the person chooses, never a pop-up, a system review prompt or a reminder.
/// On the Mac it is in the app menu; on iPhone and iPad in the shelf's "More" menu and at the bottom of Settings.
/// It is hidden while the app's App Store id (`AppStoreID` in Info.plist) is not set.
enum RateApp {
    /// The App Store's review page for this build, or nil while the id is not set.
    static let url = AppStoreReview.url()

    /// The item's words, with the 🙏 in front.
    static var title: String { "🙏 " + String(localized: "Please Rate our App") }
}

#if os(iOS) || os(visionOS)
/// The item as a button: a row in a menu or in the Settings list.
struct RateAppButton: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        if let url = RateApp.url {
            Button(RateApp.title) { openURL(url) }
                .accessibilityIdentifier("rateApp")
        }
    }
}
#endif

#if os(macOS)
/// The item in the app menu, just above Quit, after a separator.
struct RateAppCommands: Commands {
    var body: some Commands {
        CommandGroup(before: .appTermination) {
            if let url = RateApp.url {
                Divider()
                // The Mac App Store app opens straight on its Write a Review sheet.
                Button(RateApp.title) { NSWorkspace.shared.open(url) }
            }
        }
    }
}
#endif
