import AppKit

/// The app icon, drawn in code from the same artwork as the menu bar cup (`CupIcon`): the
/// steaming cup against a sky. It has a look for each appearance: a cream cup on a deep,
/// saturated night sky in dark mode, and a black cup on a pale sky in light mode. An icon file
/// can hold only one look, so `Resources/AppIcon.icns` carries the dark one (see
/// `scripts/make-icon.sh`) and the running app swaps in the look that matches, which is what
/// the Dock and the app's own dialogs show.
enum AppIcon {
    enum Look {
        case light, dark

        /// The sky, top to bottom: by night navy into purples that lean red at the horizon, by
        /// day blue into a warm glow.
        var sky: [NSColor] {
            switch self {
            case .dark:
                return [NSColor(srgbRed: 0.04, green: 0.07, blue: 0.22, alpha: 1),
                        NSColor(srgbRed: 0.20, green: 0.15, blue: 0.44, alpha: 1),
                        NSColor(srgbRed: 0.36, green: 0.17, blue: 0.46, alpha: 1),
                        NSColor(srgbRed: 0.54, green: 0.18, blue: 0.40, alpha: 1)]
            case .light:
                return [NSColor(srgbRed: 0.55, green: 0.69, blue: 0.93, alpha: 1),
                        NSColor(srgbRed: 0.69, green: 0.69, blue: 0.91, alpha: 1),
                        NSColor(srgbRed: 0.90, green: 0.68, blue: 0.74, alpha: 1),
                        NSColor(srgbRed: 0.99, green: 0.77, blue: 0.56, alpha: 1)]
            }
        }

        /// A thin border just inside the edge, which sets the tile apart from a Dock or a
        /// window of a similar shade: a light rim on the dark look, a dark one on the light.
        var border: NSColor {
            switch self {
            case .dark: return NSColor(white: 1, alpha: 0.22)
            case .light: return NSColor(white: 0, alpha: 0.32)
            }
        }

        var cup: NSColor {
            switch self {
            case .dark: return NSColor(srgbRed: 0.98, green: 0.93, blue: 0.85, alpha: 1)
            case .light: return NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            }
        }
    }

    @MainActor private static var observation: NSKeyValueObservation?

    /// Shows the look that matches the appearance in the Dock and the app's dialogs, now and
    /// whenever the appearance changes.
    @MainActor static func followAppearance() {
        observation = NSApp.observe(\.effectiveAppearance, options: [.initial]) { app, _ in
            MainActor.assumeIsolated { app.applicationIconImage = image(look(for: app.effectiveAppearance)) }
        }
    }

    /// The look for an appearance.
    static func look(for appearance: NSAppearance) -> Look {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }

    /// The icon as an image for the Dock and dialogs.
    static func image(_ look: Look) -> NSImage {
        let image = NSImage(size: NSSize(width: 512, height: 512))
        image.addRepresentation(bitmap(pixels: 1024, look))
        return image
    }

    /// The icon drawn `pixels` wide and tall.
    static func bitmap(pixels: Int, _ look: Look) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: 512, height: 512)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let graphics = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.current = graphics
        let context = graphics.cgContext
        // Work in pixels whatever size the bitmap reports in points.
        context.scaleBy(x: 512 / CGFloat(pixels), y: 512 / CGFloat(pixels))
        let s = CGFloat(pixels) / 1024   // drawn on the standard 1024-point icon grid
        let plate = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
        let shape = NSBezierPath(roundedRect: plate, xRadius: 185 * s, yRadius: 185 * s)
        NSGradient(colors: look.sky, atLocations: [0, 0.45, 0.78, 1], colorSpace: .sRGB)!.draw(in: shape, angle: -90)
        let width = 10 * s
        let rim = NSBezierPath(roundedRect: plate.insetBy(dx: width / 2, dy: width / 2), xRadius: 185 * s - width / 2, yRadius: 185 * s - width / 2)
        rim.lineWidth = width
        look.border.setStroke()
        rim.stroke()
        // The artwork's y axis points down; flip for this bottom-left-origin bitmap.
        context.translateBy(x: 0, y: CGFloat(pixels))
        context.scaleBy(x: 1, y: -1)
        let side = 560 * s
        // The artwork fills its 24-point grid edge to edge, but its weight doesn't sit in the
        // middle: the cup's body is left of center (the handle balances it only on paper) and
        // the cup is far heavier than the steam above it. Nudge it right and up so it looks
        // centered on the tile.
        let unit = side / CupIcon.grid
        let box = CGRect(x: (CGFloat(pixels) - side) / 2 + 0.9 * unit, y: (CGFloat(pixels) - side) / 2 - 1.1 * unit,
                         width: side, height: side)
        CupIcon.draw(steaming: true, in: box, color: look.cup.cgColor, context: context)
        return rep
    }
}
