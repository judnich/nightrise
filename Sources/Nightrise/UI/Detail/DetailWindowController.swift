import AppKit
import SwiftUI

/// Owns the detail window, which is created once and reused.
@MainActor
final class DetailWindowController: NSObject, NSWindowDelegate {
    private let store: ActivityStore
    private let model: DetailModel
    private let pointer = DetailPointer()
    private var window: NSWindow?

    init(store: ActivityStore) {
        self.store = store
        model = DetailModel(store: store)
    }

    func show() {
        if window == nil {
            let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let size = NSSize(width: min(1360, screen.width - 80), height: min(1040, screen.height - 60))
            let w = Self.makeWindow(model: model, pointer: pointer, size: size)
            w.center()
            w.setFrameAutosaveName("NightriseDetailWindow")
            w.delegate = self
            window = w
            // Once the restored frame has been laid out, make room for every lane.
            DispatchQueue.main.async { [weak self] in self?.growToFit() }
        }
        store.detailOpen = true
        model.setVisible(true)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Makes the window taller, as far as the screen allows, so that every lane shows without
    /// scrolling. The top edge stays where it is unless the window would run off the bottom.
    private func growToFit() {
        guard let window, let screen = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        window.layoutIfNeeded()
        var frame = window.frame
        let added = min(model.shortfall, screen.height - frame.height)
        guard added > 0.5 else { return }
        frame.size.height += added
        frame.origin.y = max(screen.minY, frame.origin.y - added)
        window.setFrame(frame, display: true)
    }

    /// The window, with the title and the controls in its title bar.
    static func makeWindow(model: DetailModel, pointer: DetailPointer, size: NSSize) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = DetailMetrics.windowTitle
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.contentMinSize = DetailMetrics.minimumSize
        w.contentView = NSHostingView(rootView: DetailView(model: model, pointer: pointer).ignoresSafeArea())
        w.setContentSize(size)

        let height = DetailMetrics.titleBarHeight
        let title = NSTitlebarAccessoryViewController()
        title.layoutAttribute = .leading
        title.view = NSHostingView(rootView: DetailTitle(model: model, motion: model.motion, pointer: pointer).frame(width: 480, height: height))
        title.view.frame = NSRect(x: 0, y: 0, width: 480, height: height)
        w.addTitlebarAccessoryViewController(title)

        let controls = NSTitlebarAccessoryViewController()
        controls.layoutAttribute = .trailing
        let host = NSHostingView(rootView: DetailControls(model: model, motion: model.motion).frame(height: height))
        host.frame = NSRect(origin: .zero, size: NSSize(width: host.fittingSize.width, height: height))
        controls.view = host
        w.addTitlebarAccessoryViewController(controls)
        return w
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        model.occluded = !(window?.occlusionState.contains(.visible) ?? true)
    }

    func windowWillClose(_ notification: Notification) {
        model.setVisible(false)
        store.detailOpen = false
        pointer.hover = nil
    }
}
