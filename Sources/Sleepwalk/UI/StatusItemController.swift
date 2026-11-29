import SwiftUI
import AppKit
import Combine

/// Owns the menu bar item and the drop-down panel.
///
/// This uses a plain NSStatusItem + NSPanel rather than SwiftUI's MenuBarExtra, so the panel hugs
/// its content exactly and resizes as pages change. On macOS 27+ the menu bar drives the panel's
/// open/close session (and the item's highlight); earlier systems use a target/action toggle.
@MainActor
final class StatusItemController: NSObject {
    private let controller: AwakeController
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let panel: DropDownPanel
    private let hosting: NSHostingController<AnyView>
    private var cancellables = Set<AnyCancellable>()
    private var outsideClickMonitor: Any?   // clicks in other apps close the panel
    private var iconClickMonitor: Any?      // macOS 27+: a second click on the icon closes it
    private var mouseUpMonitor: Any?        // pre-27: keeps the icon highlighted while open
    private var lastClosed = Date.distantPast
    /// A click that lands this soon after the panel closed is the click that closed it.
    private static let reopenGuard: TimeInterval = 0.3
    private var updateScheduled = false
    /// What the menu bar button currently shows, so unchanged ticks skip the reassignment.
    private var shownButtonState: ButtonState?
    /// While the panel is open, re-check the admin setup every few seconds so removing or
    /// installing it outside the app shows up without reopening.
    private var authPoll: Timer?
    /// While the admin password prompt is up (and briefly after), ignore the focus change,
    /// clicks, and menu bar session end it causes, so the panel stays open on Settings.
    private var authorizing = false
    private var suppressCloseUntil = Date.distantPast
    private var closeSuppressed: Bool { authorizing || Date() < suppressCloseUntil }

    init(controller: AwakeController) {
        self.controller = controller
        hosting = NSHostingController(rootView: AnyView(PanelView().environmentObject(controller)))
        hosting.sizingOptions = []
        panel = DropDownPanel(content: hosting.view)
        super.init()
        panel.onCancel = { [weak self] in self?.closePanel() }
        panel.onClickOutsideTextField = { controller.commitEditing() }
        controller.requestShutdown = { [weak self] in self?.confirmShutdown() }
        controller.onPageChange = { [weak self] in
            guard let self else { return }
            // Make SwiftUI apply the new page now, so the measurement below sees it.
            self.hosting.view.needsLayout = true
            self.hosting.view.layoutSubtreeIfNeeded()
            self.resizePanel()
        }
        controller.willAuthorize = { [weak self] in self?.authorizing = true }
        controller.didAuthorize = { [weak self] in
            guard let self else { return }
            self.authorizing = false
            self.suppressCloseUntil = Date().addingTimeInterval(1.0)
            if !self.panel.isVisible { self.openPanel() }
            controller.page = .settings
            self.panel.makeKeyAndOrderFront(nil)
        }

        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            if #available(macOS 27.0, *) {
                // The menu bar drives open/close (and the item's highlight, keyboard navigation,
                // and menu tracking) exactly like a native menu.
                statusItem.expandedInterfaceDelegate = self
            } else {
                button.target = self
                button.action = #selector(togglePanel)
                button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            }
        }
        updateButton()

        // objectWillChange fires before each change, often several times per action; refresh
        // once on the next turn of the run loop, after the changes have landed.
        controller.objectWillChange
            .sink { [weak self] _ in
                guard let self, !self.updateScheduled else { return }
                self.updateScheduled = true
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.updateScheduled = false
                        self.updateButton()
                        self.resizePanel()
                    }
                }
            }
            .store(in: &cancellables)

        // The panel opens on mouse-down, but the button's own click tracking clears its
        // highlight on mouse-up. Re-apply it after every mouse-up while the panel is open so
        // the icon keeps the pressed background like native menu bar items.
        mouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .rightMouseUp]) { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.syncHighlight() }
            }
            return event
        }

        // Close when the user switches to another app (like a menu would).
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            MainActor.assumeIsolated { self?.closePanel() }
        }
    }

    var panelWindow: NSWindow { panel }
    var panelVisibleFrame: NSRect { panel.visibleFrame }

    // MARK: Menu bar button

    private struct ButtonState: Equatable {
        var symbol: String, tint: NSColor?, title: String, active: Bool
    }

    private func updateButton() {
        guard let button = statusItem.button else { return }
        let lowBattery = controller.nearBatteryCutoff
        let tint = lowBattery ? .systemOrange : timeoutTint
        let title = controller.showCountdownInMenuBar && !lowBattery ? controller.remaining.map { " " + $0.compactString } ?? "" : ""
        let symbol = lowBattery ? "battery.25percent" : controller.isActive ? "cup.and.saucer.fill" : "cup.and.saucer"
        let state = ButtonState(symbol: symbol, tint: tint, title: title, active: controller.isActive)
        guard state != shownButtonState else { return }
        shownButtonState = state

        if lowBattery {
            // Low-battery warning: an orange battery replaces the cup until the session ends.
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemOrange])
            let image = NSImage(systemSymbolName: "battery.25percent", accessibilityDescription: "Sleepwalk: battery low")?
                .withSymbolConfiguration(config)
            image?.isTemplate = false
            button.image = image
        } else {
            let symbol = controller.isActive ? "cup.and.saucer.fill" : "cup.and.saucer"
            var image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Sleepwalk")
            if let tint = timeoutTint {
                image = image?.withSymbolConfiguration(.init(paletteColors: [tint]))
                image?.isTemplate = false
            } else {
                image?.isTemplate = true
            }
            button.image = image
        }
        // Near the battery cutoff the countdown is no longer trustworthy, so show only the warning.
        if !title.isEmpty {
            let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            var attrs: [NSAttributedString.Key: Any] = [.font: font]
            if let tint = timeoutTint { attrs[.foregroundColor] = tint }
            button.attributedTitle = NSAttributedString(string: title, attributes: attrs)
        } else {
            button.title = ""
        }
        button.setAccessibilityLabel(controller.isActive ? "Sleepwalk: awake" : "Sleepwalk: off")
    }

    /// Timed session nearing its end: yellow at 10 minutes left, orange at 5, red at 1.
    private var timeoutTint: NSColor? {
        guard let r = controller.remaining else { return nil }
        switch r {
        case ...60: return .systemRed
        case ...300: return .systemOrange
        case ...600: return .systemYellow
        default: return nil
        }
    }

    // MARK: Panel

    /// Before macOS 27 we keep the button highlighted ourselves; on 27+ the menu bar does it.
    private var usesLegacyHighlight: Bool {
        if #available(macOS 27.0, *) { return false }
        return true
    }

    private func syncHighlight() {
        guard usesLegacyHighlight, let button = statusItem.button else { return }
        button.isHighlighted = panel.isVisible
    }

    /// Apply now and again after the current click finishes (its tracking resets the highlight).
    private func syncHighlightSoon() {
        syncHighlight()
        DispatchQueue.main.async { MainActor.assumeIsolated { self.syncHighlight() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { MainActor.assumeIsolated { self.syncHighlight() } }
    }

    // MARK: Close or uninstall

    /// "Uninstall Sleepwalk" asks first: Close just quits; Uninstall also removes the admin setup first.
    /// Uninstall is only offered when Sleepwalk's own rule is installed.
    func confirmShutdown() {
        controller.refreshAuthorization()
        let hasRule = controller.setupInstalled
        let canUninstall = hasRule || Watchdog.isInstalled
        closePanel()

        let alert = NSAlert()
        alert.messageText = canUninstall ? "Close or uninstall Sleepwalk?" : "Close Sleepwalk?"
        alert.informativeText = canUninstall
            ? (hasRule
               ? "Close quits Sleepwalk. Uninstall also removes the admin permission Sleepwalk added for lid-closed and High Power modes, its Sleep Guard, its login item and its settings. You can then delete the app."
               : "Close quits Sleepwalk. Uninstall also removes its Sleep Guard background helper, its login item and its settings. You can then delete the app.")
            : "Sleepwalk will quit and your Mac will sleep normally."
        alert.addButton(withTitle: "Close")                    // default (Return)
        if canUninstall { alert.addButton(withTitle: "Uninstall") }
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"                         // Esc
        if #available(macOS 14.0, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
        let response = alert.runModal()

        switch response {
        case .alertFirstButtonReturn:
            NSApp.terminate(nil)
        case .alertSecondButtonReturn where canUninstall:
            // Quit only if removal worked; if the password prompt was cancelled, stay running.
            if controller.uninstall() { NSApp.terminate(nil) }
        default:
            break   // Cancel
        }
    }

    // MARK: Open / close

    @objc func togglePanel() {
        if panel.isVisible { closePanel(); return }
        // If the panel just closed because of this same click, don't reopen it.
        guard Date().timeIntervalSince(lastClosed) > Self.reopenGuard else { return }
        openPanel()
    }

    private var isOpening = false

    func openPanel() {
        removeEventMonitors()   // re-opening (e.g. a new menu bar session) must not stack monitors
        controller.page = .main
        controller.showCustom = false
        controller.untilTarget = AwakeController.defaultUntilTarget()
        controller.refreshAuthorizationInBackground()
        isOpening = true
        resizePanel()
        isOpening = false
        positionPanel()
        if usesLegacyHighlight { syncHighlightSoon() }
        // Non-activating panel: it takes keyboard focus (for the time field and Esc)
        // without activating the app, so no other windows are ever brought forward.
        authPoll?.invalidate()
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.controller.refreshAuthorizationInBackground() }
        }
        RunLoop.main.add(t, forMode: .common)
        authPoll = t
        panel.acceptsMouseMovedEvents = true
        panel.makeKeyAndOrderFront(nil)

        // Clicks elsewhere close the panel. Clicks on our own menu bar button are skipped here
        // (on recent macOS they arrive as global events); its action toggles the panel closed.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Legacy path: a click on our icon is handled by its action (toggle). On macOS 27
                // the menu bar doesn't end the session on a second click, so we close it here.
                if self.isMouseOverStatusItem() && self.usesLegacyHighlight { return }
                self.closePanel()
            }
        }
        // The same second click may instead arrive in-process (the status item window is ours).
        if !usesLegacyHighlight {
            iconClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                let handled = MainActor.assumeIsolated { () -> Bool in
                    guard let self, self.panel.isVisible, self.isMouseOverStatusItem() else { return false }
                    self.closePanel()
                    return true
                }
                return handled ? nil : event   // swallow it so it doesn't immediately start a new session
            }
        }
    }

    /// Close for any reason (outside click, Esc, app switch, ...). On macOS 27 this ends the
    /// menu bar's expanded-interface session, which calls back into `hidePanel()`.
    func closePanel() {
        guard !closeSuppressed else { return }
        if #available(macOS 27.0, *), let session = statusItem.expandedInterfaceSession {
            session.cancel()
            return
        }
        hidePanel()
    }

    fileprivate func hidePanel() {
        guard panel.isVisible, !closeSuppressed else { return }
        lastClosed = Date()
        authPoll?.invalidate(); authPoll = nil
        panel.orderOut(nil)
        syncHighlight()
        removeEventMonitors()
        controller.page = .main
        controller.showCustom = false
        controller.editing = nil
    }

    // MARK: Debug hooks (snapshot mode)

    var statusButton: NSStatusBarButton? { statusItem.button }
    var isStatusItemHighlighted: Bool { statusItem.button?.isHighlighted ?? false }
    func clickStatusItem() { statusItem.button?.performClick(nil) }

    // MARK: Helpers

    private func removeEventMonitors() {
        if let m = outsideClickMonitor { NSEvent.removeMonitor(m); outsideClickMonitor = nil }
        if let m = iconClickMonitor { NSEvent.removeMonitor(m); iconClickMonitor = nil }
    }

    private func isMouseOverStatusItem() -> Bool {
        guard let button = statusItem.button, let w = button.window else { return false }
        let rect = w.convertToScreen(button.convert(button.bounds, to: nil)).insetBy(dx: -2, dy: -2)
        return rect.contains(NSEvent.mouseLocation)
    }

    private func positionPanel() {
        guard let button = statusItem.button, let buttonWindow = button.window else { return }
        let buttonRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        // Position the visible panel; the window extends past it by its transparent margin.
        let insets = DropDownPanel.glassInsets
        let width = panel.frame.width - insets.left - insets.right
        let screen = buttonWindow.screen ?? NSScreen.main
        var x = buttonRect.midX - width / 2
        if let visible = screen?.visibleFrame {
            x = min(max(x, visible.minX + 6), visible.maxX - width - 6)
        }
        panel.setFrameTopLeftPoint(NSPoint(x: x - insets.left, y: buttonRect.minY - 5 + insets.top))
    }

    // MARK: Layout

    /// Fit the panel to its SwiftUI content, keeping the top edge pinned under the menu bar.
    /// Only while visible: `openPanel` sizes it before showing, so hidden ticks skip the layout pass.
    func resizePanel() {
        guard panel.isVisible || isOpening else { return }
        // Propose zero height: the content is fixedSize vertically, so this returns its natural height.
        let fit = hosting.sizeThatFits(in: NSSize(width: PanelView.width, height: 0))
        guard fit.height > 0 else { return }
        let insets = DropDownPanel.glassInsets
        let size = NSSize(width: PanelView.width + insets.left + insets.right,
                          height: ceil(fit.height) + insets.top + insets.bottom)
        var frame = panel.frame
        guard abs(frame.height - size.height) > 0.5 || abs(frame.width - size.width) > 0.5 else { return }
        let top = frame.maxY
        frame.size = size
        frame.origin.y = top - size.height
        panel.setFrame(frame, display: true, animate: false)   // animated resizing jitters the content
    }
}

@available(macOS 27.0, *)
extension StatusItemController: NSStatusItemExpandedInterfaceDelegate {
    nonisolated func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        MainActor.assumeIsolated {
            // A click on the icon that just closed the panel must not reopen it.
            if Date().timeIntervalSince(lastClosed) < Self.reopenGuard {
                session.cancel()
                return
            }
            openPanel()
        }
    }

    nonisolated func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        MainActor.assumeIsolated { hidePanel() }
    }
}
