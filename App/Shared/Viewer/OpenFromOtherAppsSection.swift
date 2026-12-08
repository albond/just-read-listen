import Library
import SwiftUI

/// Settings, Library: what happens to a book opened in the app from Files, Finder, Mail or another app.
/// Kept on this device only.
struct OpenFromOtherAppsSection: View {
    @AppStorage(ExternalOpenPreference.key) private var choice: ExternalOpenChoice = .ask

    var body: some View {
        Section {
            Picker("Opening files from other apps", selection: $choice) {
                ForEach(ExternalOpenChoice.allCases) { Text($0.label).tag($0) }
            }
        } footer: {
            Text(choice.explanation)
        }
    }
}

extension ExternalOpenChoice {
    var label: LocalizedStringKey {
        switch self {
        case .ask: "Ask"
        case .add: "Add to Library"
        case .view: "Just Open"
        }
    }

    var explanation: LocalizedStringKey {
        switch self {
        case .ask: "Each time, you choose whether a book from another app goes into your library or only opens to read."
        case .add: "Books from other apps go into your library, as with Import."
        case .view: "Books from other apps open to read without being added. Your place in them is kept on this device."
        }
    }
}
