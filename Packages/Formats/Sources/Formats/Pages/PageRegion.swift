import CoreGraphics
import Foundation

/// A part of a page shown as a picture in the adapted view: a figure between paragraphs, or a whole page that has no
/// text. Addressed by a virtual path that `PageReflowContent.resource(at:)` draws through `PageRenderRequest.region`.
public struct PageRegion: Hashable, Sendable {
    /// The page, counted from 0, in the numbering of the `PageBook` it was cut from.
    public var page: Int
    /// The part of the page, in page points from the top left, rounded to whole points.
    public var rect: CGRect

    public init(page: Int, rect: CGRect) {
        self.page = page
        self.rect = CGRect(x: rect.minX.rounded(.down), y: rect.minY.rounded(.down),
                           width: rect.width.rounded(.up), height: rect.height.rounded(.up))
    }

    static let scheme = "jrl-page-region:"

    /// `jrl-page-region:<page>/<x>,<y>,<width>,<height>`.
    public var path: String {
        "\(Self.scheme)\(page)/\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))"
    }

    /// The region a path names; nil for any other path.
    public init?(path: String) {
        guard path.hasPrefix(Self.scheme) else { return nil }
        let rest = path.dropFirst(Self.scheme.count).split(separator: "/", omittingEmptySubsequences: false)
        guard rest.count == 2, let page = Int(rest[0]), page >= 0 else { return nil }
        let numbers = rest[1].split(separator: ",").compactMap { Int($0) }
        guard numbers.count == 4, numbers[2] > 0, numbers[3] > 0 else { return nil }
        self.init(page: page, rect: CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3]))
    }
}
