import SwiftUI

/// The smallest a control may be: a touch target of at least `base` points, growing with the text size, and larger
/// whenever its content is. Never a fixed size.
struct ControlTarget: ViewModifier {
    @ScaledMetric private var side: CGFloat

    init(_ base: CGFloat) {
        _side = ScaledMetric(wrappedValue: base, relativeTo: .title3)
    }

    func body(content: Content) -> some View {
        content.frame(minWidth: side, minHeight: side)
    }
}

/// A size that follows the text size: for parts whose size comes from the text beside them (a column of numbers,
/// a thumbnail under a caption, a slider in a bar), not from the container.
struct ScaledFrame: ViewModifier {
    @ScaledMetric private var width: CGFloat
    @ScaledMetric private var height: CGFloat
    private let hasWidth: Bool, hasHeight: Bool
    private let alignment: Alignment

    init(width: CGFloat?, height: CGFloat?, relativeTo style: Font.TextStyle, alignment: Alignment) {
        _width = ScaledMetric(wrappedValue: width ?? 0, relativeTo: style)
        _height = ScaledMetric(wrappedValue: height ?? 0, relativeTo: style)
        hasWidth = width != nil
        hasHeight = height != nil
        self.alignment = alignment
    }

    func body(content: Content) -> some View {
        content.frame(width: hasWidth ? width : nil, height: hasHeight ? height : nil, alignment: alignment)
    }
}

extension View {
    /// At least `base` points each way (44 by default, the smallest touch target), scaled with the text size.
    func controlTarget(_ base: CGFloat = 44) -> some View {
        modifier(ControlTarget(base))
    }

    /// A frame whose sides follow the text size from the given base.
    func scaledFrame(width: CGFloat? = nil, height: CGFloat? = nil, relativeTo style: Font.TextStyle = .body,
                     alignment: Alignment = .center) -> some View {
        modifier(ScaledFrame(width: width, height: height, relativeTo: style, alignment: alignment))
    }
}
