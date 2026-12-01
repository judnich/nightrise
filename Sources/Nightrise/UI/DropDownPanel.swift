import AppKit

/// Borderless, rounded, translucent panel that can take keyboard focus (for the time field).
final class DropDownPanel: NSPanel {
    init(content: NSView) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 320, height: 300),
                   styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        // With Liquid Glass the glass view casts its own soft shadow, and the window shadow would
        // trace a tighter-cornered outline around it; see `glassInsets`.
        hasShadow = !Self.usesGlass
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]

        if #available(macOS 26.0, *) {
            // Liquid Glass, the same effect the system menu bar dropdowns use.
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = Self.cornerRadius
            glass.contentView = TopPinnedContainer(content: content)
            // Inset the glass inside a larger transparent window, so its shadow has room to fade
            // out instead of being cut off square at the window's edges.
            let holder = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 300))
            let i = Self.glassInsets
            glass.frame = NSRect(x: i.left, y: i.bottom, width: holder.bounds.width - i.left - i.right,
                                 height: holder.bounds.height - i.top - i.bottom)
            glass.autoresizingMask = [.width, .height]
            holder.addSubview(glass)
            contentView = holder
        } else {
            // macOS 13–15: the menu material macOS uses for menus and menu bar extras.
            let effect = PanelBackgroundView()
            effect.material = .menu
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = Self.cornerRadius
            effect.layer?.cornerCurve = .continuous
            effect.layer?.masksToBounds = true
            effect.layer?.borderWidth = 0.5
            effect.updateBorderColor()

            let container = TopPinnedContainer(content: content)
            container.frame = effect.bounds
            effect.addSubview(container)
            contentView = effect
        }
    }

    static var usesGlass: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    /// Transparent margin around the visible panel (zero without Liquid Glass). The top margin
    /// is just the gap below the menu bar, so the window never covers menu bar items.
    static var glassInsets: NSEdgeInsets {
        usesGlass ? NSEdgeInsets(top: 5, left: 36, bottom: 48, right: 36) : NSEdgeInsets()
    }

    /// The visible panel's frame on screen (the window minus its transparent margin).
    var visibleFrame: NSRect {
        let i = Self.glassInsets
        return NSRect(x: frame.minX + i.left, y: frame.minY + i.bottom,
                      width: frame.width - i.left - i.right, height: frame.height - i.top - i.bottom)
    }

    /// Close to the system menu bar dropdowns (Battery, Wi-Fi).
    static let cornerRadius: CGFloat = 16

    override var canBecomeKey: Bool { true }

    var onCancel: (() -> Void)?
    var onClickOutsideTextField: (() -> Void)?

    /// AppKit doesn't take focus away from a text field when you click empty space or a
    /// non-focusable control, so do it ourselves: any click outside the field being edited
    /// ends editing (which applies the typed value).
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .rightMouseDown,
           let editor = firstResponder as? NSTextView, editor.isFieldEditor,
           let field = editor.delegate as? NSView {
            let p = field.convert(event.locationInWindow, from: nil)
            if !field.bounds.contains(p) {
                makeFirstResponder(nil)
                onClickOutsideTextField?()
            }
        }
        super.sendEvent(event)
    }

    /// Esc closes the panel.
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// Translucent panel background whose hairline border follows light/dark changes live
/// (CGColor doesn't adapt by itself, so re-resolve it whenever the appearance changes).
final class PanelBackgroundView: NSVisualEffectView {
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorderColor()
    }

    func updateBorderColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}

/// Holds the SwiftUI content pinned to the top at a generous fixed height, clipped to the panel.
/// When a page change makes the content taller, the frame that renders before the window has
/// grown shows the new page's top in place (cut off at the bottom) instead of squeezing or
/// re-centering it, so switching pages never visibly jumps.
private final class TopPinnedContainer: NSView {
    private static let contentHeight: CGFloat = 2000

    private let content: NSView

    init(content: NSView) {
        self.content = content
        super.init(frame: .zero)
        clipsToBounds = true
        autoresizingMask = [.width, .height]
        content.translatesAutoresizingMaskIntoConstraints = true
        content.autoresizingMask = []
        addSubview(content)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }   // y = 0 is the top edge

    /// Explicit layout (not autoresizing, which drifts when the container starts at zero size):
    /// full width, fixed tall height, anchored at the top.
    override func layout() {
        super.layout()
        content.frame = NSRect(x: 0, y: 0, width: bounds.width, height: Self.contentHeight)
    }
}
