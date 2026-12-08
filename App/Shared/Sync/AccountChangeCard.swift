import Library
import SwiftUI

/// Another iCloud account is signed in while the library syncs through iCloud. Sync waits on
/// this card: join that account's library (every book here stays, on this device only, until it is added), keep the
/// books on this device only, or keep the two apart. Nothing is merged without an answer, so there is no Cancel.
/// A plain card over the dimmed shelf, like the other questions about the library.
struct AccountChangeCard: View {
    let answer: (AccountChoice) -> Void
    /// The card's widest: a comfortable line of its text, growing with it; a narrower window makes it narrower.
    @ScaledMetric(relativeTo: .body) private var measure = 380
    #if os(tvOS)
    /// The remote's focus starts on the first answer.
    @FocusState private var joinFocused: Bool
    #endif

    var body: some View {
        ZStack {
            Color.black.opacity(0.32).ignoresSafeArea()
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 14) {
                Label {
                    Text("You're signed in to another iCloud account")
                        .font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "person.crop.circle.badge.questionmark")
                        .foregroundStyle(.tint)
                }
                .accessibilityAddTraits(.isHeader)
                Text("Sync waits until you choose. Nothing is merged: if you join, the books on this device stay here and aren't uploaded until you add them.")
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 10) {
                    Button { answer(.join) } label: {
                        Text("Join This Account's Library").font(.body.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 4)
                    }
                    .primaryActionStyle()
                    #if os(tvOS)
                    .focused($joinFocused)
                    #endif
                    .accessibilityIdentifier("account.join")
                    Button { answer(.thisDeviceOnly) } label: {
                        Text("Keep My Books on This Device Only").font(.body.weight(.medium)).frame(maxWidth: .infinity).padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("account.deviceOnly")
                    Button { answer(.separate) } label: {
                        Text("Keep Separate").font(.body.weight(.medium)).frame(maxWidth: .infinity).padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("account.separate")
                }
                .controlSize(.large)
                .padding(.top, 4)
            }
            .padding(22)
            .frame(maxWidth: measure)
            .background(Color(light: 0xFFFFFF, dark: 0x1C1C1E), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 24, y: 8)
            .padding(24)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityIdentifier("accountChange")
        }
        #if os(tvOS)
        // It must be answered: Back neither closes it nor leaves the book under it.
        .takesRemote($joinFocused) {}
        #endif
    }
}
