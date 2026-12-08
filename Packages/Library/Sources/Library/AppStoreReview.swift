import Foundation

/// "Please Rate our App": the App Store page where a person writes a review, opened only when they choose the item.
/// The app never asks for a review by itself: no system prompt, no reminders.
public enum AppStoreReview {
    /// The Info.plist key that holds the app's App Store id (the digits of `apps.apple.com/app/id<ID>`).
    /// It is empty until the app is listed; while it is, the item is hidden.
    public static let infoKey = "AppStoreID"

    /// The kind of link: the Mac App Store app, or the App Store on iPhone and iPad.
    public enum Store: Sendable {
        case mac, mobile

        /// The store of the platform this code is built for.
        public static var current: Store {
            #if os(macOS)
            .mac
            #else
            .mobile
            #endif
        }
    }

    /// The App Store id from an Info.plist dictionary, or nil while it is missing, empty or not all digits.
    public static func appID(info: [String: Any]?) -> String? {
        guard let raw = info?[infoKey] as? String else { return nil }
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !id.isEmpty && id.allSatisfy { $0.isASCII && $0.isNumber } ? id : nil
    }

    /// The review page for this id: the Mac App Store app opens straight on the Write a Review sheet,
    /// the App Store on iPhone and iPad on the app's page with the review form.
    public static func writeReviewURL(appID: String, store: Store) -> URL? {
        let scheme = store == .mac ? "macappstore" : "https"
        return URL(string: "\(scheme)://apps.apple.com/app/id\(appID)?action=write-review")
    }

    /// The link for this build, or nil (item hidden) while the app's id is not set.
    public static func url(info: [String: Any]? = Bundle.main.infoDictionary, store: Store = .current) -> URL? {
        appID(info: info).flatMap { writeReviewURL(appID: $0, store: store) }
    }
}
