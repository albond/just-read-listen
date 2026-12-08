import ReaderLayout
import SwiftUI
#if os(iOS) || os(visionOS)
import UIKit
#endif

/// A sheet being turned, drawn on the GPU: the page is rasterised once and a Metal shader rolls it over a
/// cylinder (see PageCurl.metal).
/// The sheet is taken by a point on its outer edge (`corner`) and that point follows the finger (`touch`, in page
/// coordinates). The roll always lies across the direction the hand moved: pull straight and the fold is upright,
/// pull up or down and it leans. `touch` is animatable, so letting go carries the sheet on or back.
struct CurlSheet<Front: View>: View, Animatable {
    var touch: CGPoint
    /// The point of the outer edge that was taken.
    let corner: CGPoint
    let pageSize: CGSize
    /// The whole reading area; the sheet may land outside its own page (on the other page of a spread).
    let area: CGSize
    /// The sheet sits on the right-hand half of the area.
    let spread: Bool
    /// True for a left-hand page turning to the right: the same roll, drawn mirrored.
    let mirrored: Bool
    /// A turn started by a tap or a key rolls tighter than one pulled by hand.
    let tight: Bool
    let paper: Color
    /// The page printed on the other side of the sheet, in a spread; nil for a sheet printed on one side.
    var back: Image? = nil
    let front: Front
    @Environment(\.displayScale) private var displayScale

    nonisolated var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(touch.x, touch.y) }
        set { touch = CGPoint(x: newValue.first, y: newValue.second) }
    }

    var body: some View {
        let flip: CGFloat = mirrored ? -1 : 1
        let x0 = spread ? pageSize.width : 0
        // Radius -1: the sheet lies wholly over on the other side (`PageTurnGeometry.shaderRoll`).
        let currentRoll = PageTurnGeometry.shaderRoll(corner: corner, touch: touch, page: pageSize, tight: tight)
        ZStack(alignment: .topLeading) {
            Color.clear
            front.scaleEffect(x: flip).frame(width: pageSize.width, height: pageSize.height).offset(x: x0)
        }
        .frame(width: area.width, height: area.height, alignment: .topLeading)
        .layerEffect(shader(x0: x0, roll: currentRoll), maxSampleOffset: sampleOffset(roll: currentRoll, x0: x0))
        .scaleEffect(x: flip)
    }

    /// Tight sampling bounds for `.layerEffect` so upright turns never triple the vertical texture size and large
    /// Retina displays stay safely below Metal's 16,384 px texture limit.
    private func sampleOffset(roll: (origin: CGPoint, normal: CGPoint, radius: CGFloat)?, x0: CGFloat) -> CGSize {
        guard let roll, area.width > 0, area.height > 0 else { return .zero }
        let scale = max(displayScale, 1)
        let limitX = floor(max((15_800 / scale - area.width) / 2, 0))
        let limitY = floor(max((15_800 / scale - area.height) / 2, 0))
        // Lying over, the back on the other page is read from the sheet's own place, mirrored about the spine.
        if roll.radius < 0 { return CGSize(width: min(min(area.width, 2 * x0 + 2), limitX), height: 0) }
        guard roll.radius >= 0.01 else { return .zero }
        let sheetMaxD = max(0, (pageSize.width - roll.origin.x) * roll.normal.x)
            + max(-roll.origin.y * roll.normal.y, (pageSize.height - roll.origin.y) * roll.normal.y) + 2
        let maxShift = max(.pi * roll.radius, 2 * sheetMaxD - .pi * roll.radius)
        let extraX = abs(roll.normal.y) < 0.001 ? max(area.width - (x0 + pageSize.width), 0) : x0
        let extraY = max(area.height - pageSize.height, 0)
        let maxHorizontal = ceil(abs(roll.normal.x) * maxShift + extraX + 2)
        let rawX = min(area.width, maxHorizontal)
        let rawY = abs(roll.normal.y) < 0.001 && extraY < 0.5
            ? 0
            : min(area.height, ceil(abs(roll.normal.y) * maxShift + extraY + 2))
        return CGSize(width: min(rawX, limitX), height: min(rawY, limitY))
    }


    private func shader(x0: CGFloat, roll: (origin: CGPoint, normal: CGPoint, radius: CGFloat)?) -> Shader {
        let origin = roll.map { CGPoint(x: x0 + $0.origin.x, y: $0.origin.y) } ?? CGPoint(x: x0 + pageSize.width, y: 0)
        return ShaderLibrary.pageCurl(
            .float4(x0, 0, pageSize.width, pageSize.height),
            .float2(origin),
            .float2(roll?.normal ?? CGPoint(x: 1, y: 0)),
            .float(roll?.radius ?? 0),
            .color(paper),
            .float(1 / max(displayScale, 1)),
            .float(back == nil ? 0 : 1),
            .float(mirrored ? 1 : 0),
            .image(back ?? BlankImage.pixel))
    }
}

/// A page turn in progress. The same state and the same rules drive the turn on every device and in both
/// reading layouts: where the corner rests, where it is now, and where it goes when let go.
struct TurnState {
    /// 1 forward, -1 back.
    var direction: Int
    /// Resting place of the pulled corner, in the sheet's coordinates.
    var corner: CGPoint
    var touch: CGPoint
    /// The taken point follows the finger up and down as well as sideways.
    var free: Bool
    /// True when the sheet starts on the far side and comes back (a single page going back).
    var returns: Bool
    /// Started by a tap or a key: the roll is tighter.
    var tight = false

    /// The sheet is taken at the outer edge, at the height of the finger, wherever that is: near a corner it
    /// lifts the corner, in the middle it bends straight, and everything between blends smoothly, forward or back.
    static func begin(direction: Int, grabY: CGFloat?, page: CGSize, returns: Bool) -> TurnState {
        let y = min(max(grabY ?? page.height, 0), page.height)
        let corner = CGPoint(x: page.width, y: y)
        let start = returns ? CGPoint(x: -page.width, y: y) : corner
        return TurnState(direction: direction, corner: corner, touch: start, free: true, returns: returns)
    }

    /// Moves the corner with the finger. `across` is the horizontal travel in the direction that turns the sheet.
    mutating func drag(across: CGFloat, down: CGFloat, page: CGSize) {
        if returns {
            touch = CGPoint(x: min(-page.width + 2 * max(across, 0), page.width), y: corner.y + down)
        } else {
            touch = CGPoint(x: min(page.width - max(across, 0), page.width), y: free ? corner.y + down : corner.y)
        }
    }

    /// Where the corner comes to rest.
    /// A little past it, so the slow end of the spring happens where the sheet already lies flat
    /// (`PageTurnGeometry.landing`).
    func rest(complete: Bool, page: CGSize) -> CGPoint {
        PageTurnGeometry.landing(turned: complete != returns, cornerY: corner.y, page: page)
    }

    /// Once moved, a sheet goes over, unless the finger is moving back when it lets go: then it drops back.
    /// `travel` and `predicted` are horizontal screen translations; `direction` is the turn's direction.
    static func completes(direction: Int, travel: CGFloat, predicted: CGFloat, width: CGFloat) -> Bool {
        GestureArbiter.turnCompletes(direction: direction, travel: travel, predicted: predicted, width: width)
    }

    /// A tap or a key turns the sheet as if a hand took it just above the bottom corner, lifted it a little
    /// and carried it over.
    static func tapped(direction: Int, page: CGSize, returns: Bool) -> TurnState {
        var state = begin(direction: direction, grabY: returns ? nil : page.height * 0.99, page: page, returns: returns)
        state.tight = true
        if !returns { state.touch = CGPoint(x: page.width * 0.92, y: page.height * 0.94) }
        return state
    }

    /// The motion that carries the sheet on or back once it is let go: a spring that starts at the speed the
    /// finger had and settles without bouncing. `acrossSpeed` is the finger's speed in the direction that turns
    /// the sheet, in points per second (the same measure as `drag(across:)`).
    func release(to target: CGPoint, acrossSpeed: CGFloat, page: CGSize, reduceMotion: Bool) -> Animation {
        if reduceMotion { return .linear(duration: 0.01) }
        let speed = returns ? 2 * acrossSpeed : -acrossSpeed
        let distance = target.x - touch.x
        let duration = 0.24 + 0.26 * Double(abs(distance) / max(page.width * 2, 1))
        // Only speed toward the target carries on; the spring wants it relative to the distance left.
        let toward = abs(distance) > 1 ? max(speed / distance, 0) : 0
        return .interpolatingSpring(duration: duration, bounce: 0, initialVelocity: Double(min(toward, 12)))
    }
}

/// A light tap felt in the hand when a turned page settles. Only on devices that have it.
@MainActor
enum TurnFeedback {
    #if os(iOS)
    private static let generator = UIImpactFeedbackGenerator(style: .soft)
    #endif

    static func landed() {
        #if os(iOS)
        generator.impactOccurred(intensity: 0.55)
        #endif
    }
}

/// A one-pixel image for the shader's texture slot when a sheet has nothing printed on its back.
enum BlankImage {
    static let pixel: Image = {
        if let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
           let cgImage = context.makeImage() {
            return Image(decorative: cgImage, scale: 1)
        }
        return Image(systemName: "square.fill")
    }()
}
