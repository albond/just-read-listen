import Foundation
import Library
#if !os(tvOS)
import UserNotifications
#endif

extension Notification.Name {
    /// Reading stopped although the app may still be in front (the screen locked, the Mac is going to sleep): the
    /// open readers save their places now.
    static let readingStops = Notification.Name("JustReadListen.readingStops")
    /// The screen unlocked or the Mac woke: what follows is reading only once the reader does something.
    static let readingResumes = Notification.Name("JustReadListen.readingResumes")
}

#if os(tvOS)
/// Apple TV shows no notices from apps, so a book that arrives from another device is not announced there; it is
/// on the shelf all the same.
final class SystemNoticeCenter: NSObject, NoticeCenter {
    var opened: ((UUID) -> Void)?

    func permission() async -> NoticePermission { .denied }

    func askPermission() async -> Bool { false }

    func post(id: String, title: String, body: String, book: UUID) async {}
}
#else
/// The system's notification center, for the notice of a book that arrived from another device. The notice is
/// posted only while the app is away (see `ArrivalNotices`); a tap on it opens the book.
final class SystemNoticeCenter: NSObject, NoticeCenter, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    /// Opens the book a tapped notice tells of.
    var opened: ((UUID) -> Void)?

    override init() {
        super.init()
        center.delegate = self
    }

    func permission() async -> NoticePermission {
        switch await center.notificationSettings().authorizationStatus {
        case .notDetermined: .notAsked
        case .denied: .denied
        default: .allowed
        }
    }

    func askPermission() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func post(id: String, title: String, body: String, book: UUID) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["book": book.uuidString]
        try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let text = response.notification.request.content.userInfo["book"] as? String, let id = UUID(uuidString: text) else { return }
        await MainActor.run { self.opened?(id) }
    }
}
#endif
