import AppKit
import SwiftUI

/// The crosshair and the stretch being dragged out, drawn over the plots, with the pointer
/// handling on top.
struct DetailOverlay: View {
    let model: DetailModel
    @ObservedObject var motion: DetailMotion
    @ObservedObject var pointer: DetailPointer
    let sidewaysOnly: Bool

    var body: some View {
        ZStack {
            Canvas { context, size in
                if let selection = pointer.selection {
                    let r = model.range
                    func x(_ t: Double) -> CGFloat { CGFloat((t - r.start) / max(r.end - r.start, 1)) * size.width }
                    let a = x(min(selection.from, selection.to)), b = x(max(selection.from, selection.to))
                    let rect = CGRect(x: a, y: 0, width: b - a, height: size.height)
                    context.fill(Path(rect), with: .color(Color.accentColor.opacity(0.16)))
                    context.stroke(Path(rect), with: .color(Color.accentColor.opacity(0.7)), lineWidth: 1)
                } else if let fraction = pointer.hover {
                    let x = CGFloat(fraction) * size.width
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: 0)); line.addLine(to: CGPoint(x: x, y: size.height))
                    context.stroke(line, with: .color(Color.primary.opacity(0.5)), lineWidth: 0.75)
                }
            }
            .allowsHitTesting(false)
            DetailInput(model: model, pointer: pointer, sidewaysOnly: sidewaysOnly)
        }
    }
}

/// Turns pointer input over the plots into hover, pan, zoom and drag-to-zoom:
///  - a sideways swipe moves through time; pinch zooms around the pointer;
///  - with a mouse, Shift plus the wheel moves through time and Option or Command plus the wheel zooms;
///  - dragging across the plots selects a stretch and zooms into it; a double-click resets.
struct DetailInput: NSViewRepresentable {
    let model: DetailModel
    let pointer: DetailPointer
    let sidewaysOnly: Bool

    func makeNSView(context: Context) -> InputView {
        let view = InputView()
        view.model = model; view.pointer = pointer; view.sidewaysOnly = sidewaysOnly
        return view
    }

    func updateNSView(_ view: InputView, context: Context) {
        view.model = model; view.pointer = pointer; view.sidewaysOnly = sidewaysOnly
    }

    final class InputView: NSView {
        weak var model: DetailModel?
        weak var pointer: DetailPointer?
        /// The page can't scroll up or down, so only the sideways part of a swipe counts.
        var sidewaysOnly = false
        private var tracking: NSTrackingArea?
        private var dragFrom: Double?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
            addTrackingArea(area)
            tracking = area
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

        /// How far across the plots the event is, from 0 to 1.
        private func fraction(_ event: NSEvent) -> Double {
            guard bounds.width > 0 else { return 1 }
            return Double(min(max(convert(event.locationInWindow, from: nil).x / bounds.width, 0), 1))
        }

        private func time(_ event: NSEvent) -> Double? { model?.time(at: fraction(event)) }

        override func mouseEntered(with event: NSEvent) { pointer?.hover = fraction(event) }
        override func mouseMoved(with event: NSEvent) { pointer?.hover = fraction(event) }
        override func mouseExited(with event: NSEvent) { pointer?.hover = nil }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { model?.reset(); dragFrom = nil; return }
            dragFrom = time(event)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let from = dragFrom, let to = time(event) else { return }
            pointer?.hover = fraction(event)
            // A few points of movement before it counts as a drag.
            let moved = abs(to - from) / max((model?.span ?? 1), 1) * Double(bounds.width)
            pointer?.selection = moved >= 4 ? (from, to) : nil
        }

        override func mouseUp(with event: NSEvent) {
            defer { dragFrom = nil; pointer?.selection = nil }
            guard let selection = pointer?.selection else { return }
            model?.zoom(to: selection.from, selection.to)
        }

        override func scrollWheel(with event: NSEvent) {
            guard let model, bounds.width > 0 else { return }
            let precise = event.hasPreciseScrollingDeltas
            if !event.modifierFlags.intersection([.option, .command]).isEmpty {
                model.zoom(by: exp(Double(event.scrollingDeltaY) * (precise ? 0.01 : 0.12)), at: fraction(event))
                return
            }
            let dx = Double(event.scrollingDeltaX), dy = Double(event.scrollingDeltaY)
            // Sideways moves through time. Up and down belongs to the page (it scrolls the
            // lanes when they don't all fit), unless Shift turns a mouse wheel sideways.
            let sideways = event.modifierFlags.contains(.shift) && dx == 0 ? dy : (sidewaysOnly || abs(dx) > abs(dy) ? dx : 0)
            guard sideways != 0 else {
                if !sidewaysOnly { super.scrollWheel(with: event) }
                return
            }
            model.pan(by: sideways * (precise ? 1 : 12) / Double(bounds.width))
            pointer?.scrolled(to: fraction(event))
        }

        override func magnify(with event: NSEvent) {
            model?.zoom(by: 1 + Double(event.magnification), at: fraction(event))
        }
    }
}
