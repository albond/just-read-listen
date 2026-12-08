#if os(iOS)
import ActivityKit
import Foundation
import WatchLink

/// The Live Activity of a book read aloud: the book, named once, and what its voice is doing, which changes. The
/// watch app is named after this type in its Info.plist, so a tap on the activity in the Smart Stack opens it.
nonisolated struct ListeningActivityAttributes: ActivityAttributes {
    typealias ContentState = ListeningActivityContent

    var bookID: UUID
    var title: String
    var author: String
}
#endif
