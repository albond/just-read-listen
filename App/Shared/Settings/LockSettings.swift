// Apple TV has no way to prove its owner (no LocalAuthentication), so the lock is not offered there.
#if !os(tvOS)
import LocalAuthentication
import SwiftUI

/// Settings, Lock: whether the app asks who is there before it opens. The lock itself is kept by the app's window.
struct LockSettings: View {
    @Environment(AppSettings.self) private var settings
    @State private var checking = false
    @State private var problem: String?

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section {
                Toggle(isOn: Binding(get: { settings.lockEnabled }, set: { on in
                    if on { Task { await turnOn() } } else { settings.lockEnabled = false }
                })) {
                    Text(DeviceOwner.requireTitle)
                    Text(DeviceOwner.requireDetail)
                }
                .disabled(checking)
                if let problem {
                    Text(problem).font(.callout).foregroundStyle(.red)
                }
                if settings.lockEnabled {
                    SegmentedRow("Lock after", selection: $settings.lockAfter) {
                        Text("Immediately").tag(0)
                        Text("1 minute").tag(60)
                        Text("5 minutes").tag(300)
                    }
                    #if os(iOS) || os(visionOS)
                    Toggle("Hide covers in the app switcher", isOn: $settings.hideInSwitcher)
                    #endif
                }
            } header: {
                SettingsIntro("Keep the app closed to anyone who picks up your device.")
            } footer: {
                Text("The lock keeps the app closed. It does not encrypt book files in your library folder. Listening keeps playing while the app is locked.")
            }
            // The rows the lock brings slide in and out with it.
            .animation(.default, value: settings.lockEnabled)
            .animation(.default, value: problem)
        }
        .formStyle(.grouped)
        .navigationTitle("Lock")
    }

    /// The lock is turned on only after the owner has proved it once, so nobody locks themselves out.
    private func turnOn() async {
        problem = nil
        checking = true
        defer { checking = false }
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            problem = DeviceOwner.reason(for: error)
            return
        }
        do {
            try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: String(localized: "Turn on the lock for Just Read & Listen"))
            settings.lockEnabled = true
        } catch let failure as LAError where [.userCancel, .systemCancel, .appCancel].contains(failure.code) {
            // Cancelled: the switch simply stays off.
        } catch {
            problem = DeviceOwner.reason(for: error as NSError)
        }
    }
}

/// How this device proves its owner: Face ID, Touch ID, Optic ID, or the passcode or password.
enum DeviceOwner {
    private static var cachedBiometry: LABiometryType?

    static var biometry: LABiometryType {
        if let cachedBiometry { return cachedBiometry }
        return refreshBiometry()
    }

    @discardableResult
    static func refreshBiometry() -> LABiometryType {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        let found = context.biometryType
        cachedBiometry = found
        return found
    }

    static var requireTitle: String {
        switch biometry {
        case .faceID: String(localized: "Require Face ID to open")
        case .touchID: String(localized: "Require Touch ID to open")
        case .opticID: String(localized: "Require Optic ID to open")
        default:
            #if os(macOS)
            String(localized: "Require your password to open")
            #else
            String(localized: "Require your passcode to open")
            #endif
        }
    }

    static var requireDetail: String {
        #if os(macOS)
        biometry == .none ? String(localized: "Your Mac login password") : String(localized: "Or your Mac login password")
        #else
        biometry == .none ? String(localized: "The passcode of this device") : String(localized: "Or the passcode of this device")
        #endif
    }

    /// Why the lock can't be turned on, in words for the reader.
    static func reason(for error: NSError?) -> String {
        guard let error, error.domain == LAError.errorDomain else {
            return String(localized: "The lock could not be turned on.")
        }
        switch LAError.Code(rawValue: error.code) {
        case .passcodeNotSet:
            #if os(macOS)
            return String(localized: "This Mac has no login password, so there is nothing to unlock with. The lock stays off.")
            #else
            return String(localized: "Set a passcode for this device first, in the Settings app. The lock stays off until then.")
            #endif
        case .biometryLockout:
            return String(localized: "Too many failed attempts. Unlock the device with its passcode, then try again.")
        case .authenticationFailed:
            return String(localized: "That didn't match. The lock stays off.")
        default:
            return error.localizedDescription
        }
    }
}
#endif
