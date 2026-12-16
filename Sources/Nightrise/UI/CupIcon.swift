import SwiftUI
import AppKit

/// Nightrise's cup: the icon for staying awake, in the menu bar, the popup and the app icon.
///
/// Steam means on. The cup alone while the Mac sleeps normally; the cup with steam while it is
/// being kept awake.
///
/// The artwork is the "coffee" icon from Tabler Icons (https://tabler.io/icons), MIT license,
/// copyright Paweł Kuna; see THIRD-PARTY-NOTICES.md. It is drawn from its path data on a
/// 24 by 24 grid with a stroke of 2 and round caps and joins, as designed.
///
/// Our one change to it: the cup is filled, very lightly, and the part below the wavy line (the
/// coffee) a touch more than the part above it.
enum CupIcon {
    static let grid: CGFloat = 24
    static let strokeWidth: CGFloat = 2

    /// The wavy line across the cup (the surface of the coffee). Drawn a little thinner than
    /// the rest, so it reads as a detail inside the cup and not as part of its outline.
    static let wave: CGPath = SVGPath.parse(
        "M3 14c.83 .642 2.077 1.017 3.5 1c1.423 .017 2.67 -.358 3.5 -1c.83 -.642 2.077 -1.017 3.5 -1c1.423 -.017 2.67 .358 3.5 1")
    static let waveStrokeWidth: CGFloat = 1.3

    private static let cupPaths = [
        "M3 10h14v5a6 6 0 0 1 -6 6h-2a6 6 0 0 1 -6 -6v-5",
        "M16.746 16.726a3 3 0 1 0 .252 -5.555",
    ]
    private static let steamPaths = [
        "M8 3a2.4 2.4 0 0 0 -1 2a2.4 2.4 0 0 0 1 2",
        "M12 3a2.4 2.4 0 0 0 -1 2a2.4 2.4 0 0 0 1 2",
    ]

    /// How strongly the cup is filled, as a fraction of the stroke color, and how much more
    /// the coffee below the wave gets on top of that (so it ends up near 0.30).
    static let cupFillOpacity: CGFloat = 0.10
    static let coffeeExtraOpacity: CGFloat = 0.22
    /// The cup without steam (not staying awake) is filled a quarter more lightly, both parts.
    static let idleFillScale: CGFloat = 0.75

    /// The two fill strengths for a state: the whole inside, and the extra laid over the coffee.
    /// For the idle cup both resulting tones (above and below the wave) come out 25% lighter.
    static func fillOpacities(steaming: Bool) -> (cup: CGFloat, coffeeExtra: CGFloat) {
        guard !steaming else { return (cupFillOpacity, coffeeExtraOpacity) }
        let top = cupFillOpacity * idleFillScale
        let bottom = (1 - (1 - cupFillOpacity) * (1 - coffeeExtraOpacity)) * idleFillScale
        return (top, 1 - (1 - bottom) / (1 - top))
    }

    /// The inside of the cup (the artwork's body outline, closed).
    static let bodyFill: CGPath = SVGPath.parse("M3 10h14v5a6 6 0 0 1 -6 6h-2a6 6 0 0 1 -6 -6z")
    /// The part of it below the wavy line: the wave, then the bottom of the cup.
    static let coffeeFill: CGPath = SVGPath.parse(
        "M3 14c.83 .642 2.077 1.017 3.5 1c1.423 .017 2.67 -.358 3.5 -1c.83 -.642 2.077 -1.017 3.5 -1c1.423 -.017 2.67 .358 3.5 1v1a6 6 0 0 1 -6 6h-2a6 6 0 0 1 -6 -6z")

    /// The steam on its own, so it can fade in over a cup that stays put.
    static let steam: CGPath = combined(steamPaths)

    private static let cup: CGPath = combined(cupPaths)
    private static let steamingCup: CGPath = combined(cupPaths + steamPaths)

    private static func combined(_ data: [String]) -> CGPath {
        let path = CGMutablePath()
        data.forEach { path.addPath(SVGPath.parse($0)) }
        return path
    }

    /// The icon's outline (everything but the wave) on its own 24-point grid, y pointing down.
    static func path(steaming: Bool) -> CGPath { steaming ? steamingCup : cup }

    /// How much larger the steamless cup is drawn in `image` (it still fits the square).
    static let menuBarCupScale: CGFloat = 1.18

    /// The icon as an image `pointSize` points square. With no `color` it is a template image,
    /// so the menu bar tints it like any other status item.
    static func image(steaming: Bool, pointSize: CGFloat, color: NSColor? = nil) -> NSImage {
        let image = NSImage(size: NSSize(width: pointSize, height: pointSize), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            var box = rect
            if !steaming {
                // Without its steam the cup only fills the lower part of the artwork's grid. On
                // its own in the menu bar it is drawn a little larger and centered on the cup
                // itself, so it doesn't sit low and small beside other icons.
                let cup = path(steaming: false).boundingBoxOfPath
                let scale = rect.width / grid * menuBarCupScale
                box = CGRect(x: rect.midX - cup.midX * scale, y: rect.midY - cup.midY * scale,
                             width: grid * scale, height: grid * scale)
            }
            draw(steaming: steaming, in: box, color: (color ?? .black).cgColor, context: context)
            return true
        }
        image.isTemplate = color == nil
        return image
    }

    /// Keep the full symbol on AC or when the charge is unknown. On battery the
    /// horizontal clip measures charge across the width, not along the path.
    static func unlimitedImage(battery: Int?) -> NSImage {
        let percent = min(100, max(0, battery ?? 100))
        let image = NSImage(size: NSSize(width: 42, height: 18), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let dark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let ink: NSColor = dark ? .white : .black
            let fill: NSColor
            switch percent {
            case ...15: fill = dark ? NSColor(srgbRed: 1.000, green: 0.400, blue: 0.365, alpha: 1)
                                   : NSColor(srgbRed: 0.808, green: 0.129, blue: 0.200, alpha: 1)
            case ...25: fill = dark ? NSColor(srgbRed: 1.000, green: 0.631, blue: 0.180, alpha: 1)
                                   : NSColor(srgbRed: 0.808, green: 0.345, blue: 0.000, alpha: 1)
            case ...40: fill = dark ? NSColor(srgbRed: 1.000, green: 0.855, blue: 0.263, alpha: 1)
                                   : NSColor(srgbRed: 0.686, green: 0.475, blue: 0.000, alpha: 1)
            default: fill = ink
            }
            draw(steaming: true, in: CGRect(x: 0, y: 0, width: 18, height: 18),
                 color: ink.cgColor, context: context)
            context.translateBy(x: 22, y: 0)
            context.setLineWidth(2.2)
            context.setLineJoin(.round)
            let width = 20 * CGFloat(percent) / 100
            for (x, length, color) in [(CGFloat.zero, width, fill), (width, 20 - width, ink.withAlphaComponent(0.32))] where length > 0 {
                context.saveGState()
                context.clip(to: CGRect(x: x, y: 0, width: length, height: 18))
                context.setStrokeColor(color.cgColor)
                context.addPath(infinity)
                context.strokePath()
                context.restoreGState()
            }
            return true
        }
        image.isTemplate = percent > 40
        return image
    }

    private static let infinity = SVGPath.parse(
        "M10 9C7 5.7 6.4 5 5.1 5a4 4 0 0 0 0 8C8 13 12 5 14.9 5a4 4 0 0 1 0 8C13.6 13 13 12.3 10 9Z")

    /// Strokes the icon into `rect` of a context whose y axis points down.
    static func draw(steaming: Bool, in rect: CGRect, color: CGColor, context: CGContext) {
        let scale = min(rect.width, rect.height) / grid
        context.saveGState()
        context.translateBy(x: rect.midX - grid * scale / 2, y: rect.midY - grid * scale / 2)
        context.scaleBy(x: scale, y: scale)
        // The light fills first, then the outline over them.
        let fills = fillOpacities(steaming: steaming)
        for (shape, opacity) in [(bodyFill, fills.cup), (coffeeFill, fills.coffeeExtra)] {
            context.addPath(shape)
            context.setFillColor(color.copy(alpha: color.alpha * opacity) ?? color)
            context.fillPath()
        }
        context.setStrokeColor(color)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.addPath(wave)
        context.setLineWidth(waveStrokeWidth)
        context.strokePath()
        context.addPath(path(steaming: steaming))
        context.setLineWidth(strokeWidth)
        context.strokePath()
        context.restoreGState()
    }
}

/// The cup as a SwiftUI view: sized by its frame, colored by the foreground style.
struct CupIconView: View {
    var steaming: Bool

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let scale = side / CupIcon.grid
            let transform = CGAffineTransform(scaleX: scale, y: scale)
            let stroke = StrokeStyle(lineWidth: CupIcon.strokeWidth * scale, lineCap: .round, lineJoin: .round)
            // The cup is one drawing in both states; only the steam comes and goes. Animating
            // `steaming` therefore never fades the cup itself.
            ZStack {
                Path(CupIcon.bodyFill).applying(transform).fill().opacity(CupIcon.fillOpacities(steaming: steaming).cup)
                Path(CupIcon.coffeeFill).applying(transform).fill().opacity(CupIcon.fillOpacities(steaming: steaming).coffeeExtra)
                Path(CupIcon.wave).applying(transform)
                    .stroke(style: StrokeStyle(lineWidth: CupIcon.waveStrokeWidth * scale, lineCap: .round, lineJoin: .round))
                Path(CupIcon.path(steaming: false)).applying(transform).stroke(style: stroke)
                Path(CupIcon.steam).applying(transform).stroke(style: stroke)
                    .opacity(steaming ? 1 : 0)
                    .offset(y: steaming ? 0 : 1.5 * scale)     // the steam rises as it appears
            }
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityHidden(true)
    }
}

/// Just enough of the SVG path language for the icon's artwork: move, line, horizontal and
/// vertical lines, cubic curves, elliptical arcs and close, absolute or relative.
enum SVGPath {
    static func parse(_ data: String) -> CGPath {
        let path = CGMutablePath()
        var scanner = Tokens(data)
        var current = CGPoint.zero, start = CGPoint.zero
        var command: Character = " "
        while let next = scanner.nextCommandOrNumberStart() {
            if next.isLetter { command = next; scanner.advance() }
            let relative = command.isLowercase
            func point() -> CGPoint? {
                guard let x = scanner.number(), let y = scanner.number() else { return nil }
                return relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
            }
            switch command.lowercased() {
            case "m":
                guard let p = point() else { return path }
                path.move(to: p); current = p; start = p
                command = relative ? "l" : "L"      // further pairs are implicit line-tos
            case "l":
                guard let p = point() else { return path }
                path.addLine(to: p); current = p
            case "h":
                guard let x = scanner.number() else { return path }
                current.x = relative ? current.x + x : x
                path.addLine(to: current)
            case "v":
                guard let y = scanner.number() else { return path }
                current.y = relative ? current.y + y : y
                path.addLine(to: current)
            case "c":
                guard let c1 = point(), let c2 = point(), let p = point() else { return path }
                path.addCurve(to: p, control1: c1, control2: c2); current = p
            case "a":
                guard let rx = scanner.number(), let ry = scanner.number(), let rotation = scanner.number(),
                      let large = scanner.number(), let sweep = scanner.number(), let p = point() else { return path }
                addArc(to: p, from: current, rx: rx, ry: ry, rotation: rotation, largeArc: large != 0, sweep: sweep != 0, path: path)
                current = p
            case "z":
                path.closeSubpath(); current = start
            default:
                return path
            }
        }
        return path
    }

    /// An SVG elliptical arc as cubic curves (the standard endpoint-to-center conversion).
    private static func addArc(to end: CGPoint, from begin: CGPoint, rx: CGFloat, ry: CGFloat, rotation: CGFloat,
                               largeArc: Bool, sweep: Bool, path: CGMutablePath) {
        var rx = abs(rx), ry = abs(ry)
        guard rx > 0, ry > 0, begin != end else { path.addLine(to: end); return }
        let phi = rotation * .pi / 180
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx = (begin.x - end.x) / 2, dy = (begin.y - end.y) / 2
        let x1 = cosPhi * dx + sinPhi * dy, y1 = -sinPhi * dx + cosPhi * dy
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 { rx *= sqrt(lambda); ry *= sqrt(lambda) }
        let numerator = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var factor = denominator == 0 ? 0 : sqrt(max(0, numerator / denominator))
        if largeArc == sweep { factor = -factor }
        let cx1 = factor * rx * y1 / ry, cy1 = -factor * ry * x1 / rx
        let cx = cosPhi * cx1 - sinPhi * cy1 + (begin.x + end.x) / 2
        let cy = sinPhi * cx1 + cosPhi * cy1 + (begin.y + end.y) / 2
        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            atan2(ux * vy - uy * vx, ux * vx + uy * vy)
        }
        let theta = angle(1, 0, (x1 - cx1) / rx, (y1 - cy1) / ry)
        var delta = angle((x1 - cx1) / rx, (y1 - cy1) / ry, (-x1 - cx1) / rx, (-y1 - cy1) / ry)
        if !sweep && delta > 0 { delta -= 2 * .pi }
        if sweep && delta < 0 { delta += 2 * .pi }
        let segments = max(1, Int(ceil(abs(delta) / (.pi / 2))))
        let step = delta / CGFloat(segments)
        let t = 4 / 3 * tan(step / 4)
        var a = theta
        for _ in 0..<segments {
            let b = a + step
            func pt(_ ang: CGFloat) -> CGPoint {
                CGPoint(x: cx + rx * cos(ang) * cosPhi - ry * sin(ang) * sinPhi,
                        y: cy + rx * cos(ang) * sinPhi + ry * sin(ang) * cosPhi)
            }
            func derivative(_ ang: CGFloat) -> CGPoint {
                CGPoint(x: -rx * sin(ang) * cosPhi - ry * cos(ang) * sinPhi,
                        y: -rx * sin(ang) * sinPhi + ry * cos(ang) * cosPhi)
            }
            let p0 = pt(a), p3 = pt(b), d0 = derivative(a), d3 = derivative(b)
            path.addCurve(to: p3,
                          control1: CGPoint(x: p0.x + t * d0.x, y: p0.y + t * d0.y),
                          control2: CGPoint(x: p3.x - t * d3.x, y: p3.y - t * d3.y))
            a = b
        }
    }

    /// Walks the path string: command letters, and numbers that may be packed together
    /// ("1.5-.3", ".83 .642").
    private struct Tokens {
        private let chars: [Character]
        private var index = 0
        init(_ s: String) { chars = Array(s) }

        private mutating func skipSeparators() {
            while index < chars.count, chars[index] == " " || chars[index] == "," || chars[index] == "\n" { index += 1 }
        }

        mutating func nextCommandOrNumberStart() -> Character? {
            skipSeparators()
            return index < chars.count ? chars[index] : nil
        }

        mutating func advance() { index += 1 }

        mutating func number() -> CGFloat? {
            skipSeparators()
            var text = ""
            var seenDot = false
            if index < chars.count, chars[index] == "-" || chars[index] == "+" { text.append(chars[index]); index += 1 }
            while index < chars.count {
                let c = chars[index]
                if c.isNumber {
                    text.append(c)
                } else if c == ".", !seenDot {
                    seenDot = true
                    text.append(c)
                } else {
                    break
                }
                index += 1
            }
            return Double(text).map { CGFloat($0) }
        }
    }
}
