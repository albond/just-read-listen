import CoreGraphics

public extension Picture {
    /// The whole pixels a part of a page (`Role.pageRegion`) of `points` is drawn at for the adapted view: twice its size
    /// in points, at most 2048 pixels on its longer side, at least one each way. The page book draws it at exactly this
    /// size, so the size is known without drawing it.
    static func regionPixels(points: CGSize) -> CGSize {
        let scale = min(2, 2048 / max(points.width, points.height, 1))
        func whole(_ value: CGFloat) -> CGFloat { value.isFinite ? max((value * scale).rounded(), 1) : 1 }
        return CGSize(width: whole(points.width), height: whole(points.height))
    }
}
