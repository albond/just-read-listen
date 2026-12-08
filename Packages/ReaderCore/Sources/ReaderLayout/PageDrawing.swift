import CoreGraphics
import CoreText

/// Draws a stretch of typeset lines and pictures into a context with a top-left origin: the one drawing a page and a
/// scrolled column share. The order is fixed: pictures, what paragraphs draw around their text (quotation
/// bars, code boxes, table rules) and the boxes under code and inline pictures, the colour passes under the text
/// (spoken, found, marks), the text, the strike-through lines, then the passes over it (note signs).
public enum PageDrawing {
    /// A typeset line, placed in column coordinates: `x` from the left edge, `baseline` from the top of the column.
    public struct Line {
        public let line: CTLine
        public let x: CGFloat
        public let baseline: CGFloat
        /// Top of the line and where the next line of its paragraph starts, in column coordinates.
        public let top: CGFloat
        public let bottom: CGFloat
        /// What the line draws besides its glyphs; nil for a plain line.
        public let paint: LinePaint?

        public init(line: CTLine, x: CGFloat, baseline: CGFloat, top: CGFloat? = nil, bottom: CGFloat? = nil, paint: LinePaint? = nil) {
            self.line = line
            self.x = x
            self.baseline = baseline
            self.paint = paint
            if let top, let bottom {
                self.top = top
                self.bottom = bottom
            } else {
                var ascent: CGFloat = 0, descent: CGFloat = 0
                CTLineGetTypographicBounds(line, &ascent, &descent, nil)
                self.top = top ?? baseline - ascent
                self.bottom = bottom ?? baseline + descent
            }
        }
    }

    /// A decoded picture and its frame in column coordinates; line art is drawn in `tint`, the ink of the page.
    public struct Picture {
        public let image: CGImage
        public let frame: CGRect
        public let tint: CGColor?

        public init(image: CGImage, frame: CGRect, tint: CGColor? = nil) {
            self.image = image
            self.frame = frame
            self.tint = tint
        }
    }

    /// One pass over every line: the line's index in `lines`, where its origin lands in the flipped context, and the
    /// context.
    public typealias Pass = (_ index: Int, _ x: CGFloat, _ baseline: CGFloat, _ context: CGContext) -> Void

    /// Draws `lines` and `pictures` from `top` of the column down, `height` deep, shifted right by `x`. `width` is the
    /// column's, for the bars and rules that stand at its edges; `ink` colours them.
    public static func draw(in context: CGContext, x: CGFloat = 0, top: CGFloat = 0, height: CGFloat, width: CGFloat = 0,
                            ink: CGColor = CGColor(gray: 0, alpha: 1), lines: [Line], pictures: [Picture] = [], under: [Pass] = [],
                            over: [Pass] = []) {
        context.saveGState()
        context.translateBy(x: x, y: height)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        for picture in pictures {
            let frame = picture.frame
            drawPicture(picture.image, in: CGRect(x: frame.minX, y: height - (frame.maxY - top), width: frame.width, height: frame.height),
                        tint: picture.tint, context: context)
        }
        let painted = lines.contains { $0.paint != nil }
        if painted {
            for line in lines where line.paint != nil {
                let y = height - (line.baseline - top)
                drawDecor(line, y: y, width: width, ink: ink, in: context)
                drawMarks(line, x: line.x, y: y, under: true, ink: ink, in: context)
            }
        }
        for pass in under {
            for (index, line) in lines.enumerated() { pass(index, line.x, height - (line.baseline - top), context) }
        }
        for line in lines {
            context.textPosition = CGPoint(x: line.x, y: height - (line.baseline - top))
            CTLineDraw(line.line, context)
        }
        if painted {
            for line in lines where line.paint?.marked == true {
                drawMarks(line, x: line.x, y: height - (line.baseline - top), under: false, ink: ink, in: context)
            }
        }
        for pass in over {
            for (index, line) in lines.enumerated() { pass(index, line.x, height - (line.baseline - top), context) }
        }
        context.restoreGState()
    }
}
