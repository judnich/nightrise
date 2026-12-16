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
    private var mouseUpMonitor: Any?        // before macOS 27: keeps the icon highlighted while open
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
    /// The panel is showing where to switch "Open at login" back on, and the user is over in
    /// System Settings doing it. It stays up through the app switch and clicks elsewhere, so the
    /// instructions remain visible; only the user closing it (Esc, or clicking the icon) hides it.
    private var pinnedOpen: Bool { controller.loginItemOff && controller.loginItemNeedsSystemSettings }
    /// Set while a close the user asked for is in progress, so it gets past `pinnedOpen`.
    private var userClosing = false

    private lazy var detailWindow = DetailWindowController(store: controller.activity)

    init(controller: AwakeController) {
        self.controller = controller
        hosting = NSHostingController(rootView: AnyView(PanelView().environmentObject(controller)))
        hosting.sizingOptions = []
        panel = DropDownPanel(content: hosting.view)
        super.init()
        panel.onCancel = { [weak self] in self?.closePanel(byUser: true) }
        controller.didOpenSystemSettings = { [weak self] in
            // Opening System Settings takes focus away; make sure the instructions are on screen.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                MainActor.assumeIsolated {
                    guard let self, self.pinnedOpen, !self.panel.isVisible else { return }
                    self.openPanel()
                }
            }
        }
        panel.onClickOutsideTextField = { controller.commitEditing() }
        controller.requestShutdown = { [weak self] in self?.confirmShutdown() }
        controller.openDetail = { [weak self] in
            guard let self else { return }
            self.closePanel(byUser: true)
            // Its own app when this copy has one; in this process otherwise (a bare build).
            if !UtilizationHelper.open() { self.detailWindow.show() }
        }
        controller.activity.confirmDeletingHistory = { [weak self] days in self?.confirmDeletingHistory(days: days) ?? false }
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

        // Before macOS 27 the panel opens on mouse-down, but the button's own click tracking
        // clears its highlight on mouse-up. Re-apply it after every mouse-up while the panel is
        // open so the icon keeps the pressed background like native menu bar items.
        if !menuBarDrivesPanel {
            mouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .rightMouseUp]) { [weak self] event in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.syncHighlight() }
                }
                return event
            }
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

    // MARK: Menu bar button

    private struct ButtonState: Equatable {
        enum Icon: Equatable { case attention, settings, lowBattery, cup(steaming: Bool), unlimited(battery: Int?) }
        var icon: Icon, tint: NSColor?, title: String
    }

    private func updateButton() {
        guard let button = statusItem.button else { return }
        // A blocking problem (see `AwakeController.needsAttention`) outranks everything else.
        let icon: ButtonState.Icon
        if controller.needsAttention { icon = .attention }
        else if controller.settingWarning { icon = .settings }
        else if controller.nearBatteryCutoff { icon = .lowBattery }
        else if controller.showCountdownInMenuBar, controller.session == .indefinite {
            icon = .unlimited(battery: controller.power.isOnACPower ? nil : controller.power.batteryPercent)
        } else {
            icon = .cup(steaming: controller.isActive)
        }
        let warning = controller.needsAttention || controller.nearBatteryCutoff
        let tint: NSColor? = warning ? .systemOrange : timeoutTint
        // Near the battery cutoff the countdown can't be trusted, so a warning shows no time.
        let title = controller.showCountdownInMenuBar && !warning ? controller.remaining.map { " " + $0.compactString } ?? "" : ""
        let state = ButtonState(icon: icon, tint: tint, title: title)
        guard state != shownButtonState else { return }
        shownButtonState = state

        let label: String
        switch icon {
        case .attention:
            // An orange warning triangle replaces the cup until the problem is fixed; the panel
            // explains it.
            label = "Nightrise needs attention"
            button.image = Self.warningImage("exclamationmark.triangle.fill", description: label)
        case .settings:
            label = "Nightrise detected a sleep or power setting change. Open the popup for details."
            button.image = Self.warningImage("exclamationmark.triangle.fill", description: label)
        case .lowBattery:
            // An orange battery replaces the cup until the session ends.
            label = "Nightrise: battery low"
            button.image = Self.warningImage("battery.25percent", description: label)
        case .unlimited(let battery):
            label = "Nightrise: Stay Awake indefinitely" + (battery.map { ", battery \($0)%" } ?? "")
            button.image = CupIcon.unlimitedImage(battery: battery)
        case .cup(let steaming):
            // A plain cup while the Mac sleeps normally and a steaming one while it is being
            // kept awake. It is a template image, which the menu bar tints, until a timer nears
            // its end and the cup takes the deadline color.
            label = steaming ? "Nightrise: Stay Awake on" : "Nightrise: Stay Awake off"
            let image = CupIcon.image(steaming: steaming, pointSize: 18, color: tint)
            image.accessibilityDescription = "Nightrise"
            button.image = image
        }
        if !title.isEmpty {
            let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            var attrs: [NSAttributedString.Key: Any] = [.font: font]
            if let tint { attrs[.foregroundColor] = tint }
            button.attributedTitle = NSAttributedString(string: title, attributes: attrs)
        } else {
            button.title = ""
        }
        button.setAccessibilityLabel(label)
    }

    /// An orange system symbol that stands in for the cup while something needs the user's attention.
    private static func warningImage(_ symbol: String, description: String) -> NSImage? {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)?
            .withSymbolConfiguration(.init(paletteColors: [.systemOrange]))
        image?.isTemplate = false
        return image
    }

    /// A timed session nearing its end: the item shifts continuously from its usual color to
    /// yellow, orange and red over the last half hour (see `DeadlineColor`).
    ///
    /// While the battery is expected to run out before the timer does, the item is at least the
    /// warning's orange: it keeps that color until the deadline color has moved past it toward red.
    private var timeoutTint: NSColor? {
        if controller.batteryEndsFirst != nil, (controller.remaining ?? 0) > DeadlineColor.orangeAt { return .systemOrange }
        let dark = statusItem.button?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return DeadlineColor.tint(remaining: controller.remaining, from: dark ? .white : .black)
    }

    // MARK: Panel

    /// On macOS 27 and later the menu bar runs the panel's open/close session and highlights
    /// the item. Earlier systems toggle the panel from the button's action, and the highlight
    /// is kept in step here.
    private var menuBarDrivesPanel: Bool {
        if #available(macOS 27.0, *) { return true }
        return false
    }

    private func syncHighlight() {
        guard !menuBarDrivesPanel, let button = statusItem.button else { return }
        button.isHighlighted = panel.isVisible
    }

    /// Apply now and again after the current click finishes (its tracking resets the highlight).
    private func syncHighlightSoon() {
        syncHighlight()
        DispatchQueue.main.async { MainActor.assumeIsolated { self.syncHighlight() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { MainActor.assumeIsolated { self.syncHighlight() } }
    }

    // MARK: Quit or uninstall

    /// "Remove Nightrise" asks what to do besides quitting, then does it. If something
    /// chosen couldn't be done (the password prompt was canceled, say), Nightrise stays running.
    func confirmShutdown() {
        controller.refreshAuthorization()
        closePanel(byUser: true)
        guard let options = QuitDialog().run() else { return }
        if controller.prepareToQuit(options) { AppDelegate.quit() }
    }

    /// Shortening "Keep history" deletes what is older than the new limit: ask first.
    /// The panel closes for the alert and comes back on Settings afterward.
    private func confirmDeletingHistory(days: Int) -> Bool {
        closePanel(byUser: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete activity history older than \(days) days?"
        alert.informativeText = "Nightrise will keep only the last \(days) days of activity. Older history is deleted now and can't be recovered."
        let delete = alert.addButton(withTitle: "Delete Older History")
        delete.hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        if #available(macOS 14.0, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
        let confirmed = alert.runModal() == .alertFirstButtonReturn
        suppressCloseUntil = Date().addingTimeInterval(1.0)
        if !panel.isVisible { openPanel() }
        controller.page = .settings
        return confirmed
    }

    // MARK: Open / close

    @objc func togglePanel() {
        if panel.isVisible { closePanel(byUser: true); return }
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
        controller.refreshLoginItem()
        // Sample every second and keep the plot current while the popup is on screen.
        // (Only if the plot is shown; with it hidden there is nothing to keep current.)
        controller.panelIsOpen = true
        isOpening = true
        resizePanel()
        isOpening = false
        positionPanel()
        if !menuBarDrivesPanel { syncHighlightSoon() }
        authPoll?.invalidate()
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            // Also notices "Open at login" being switched back on in System Settings.
            MainActor.assumeIsolated { self?.controller.refreshAuthorizationInBackground(); self?.controller.refreshLoginItem() }
        }
        RunLoop.main.add(t, forMode: .common)
        authPoll = t
        // Non-activating panel: it takes keyboard focus (for the time field and Esc)
        // without activating the app, so no other windows are ever brought forward.
        panel.acceptsMouseMovedEvents = true
        panel.makeKeyAndOrderFront(nil)

        // Clicks elsewhere close the panel. Clicks on our own menu bar button are skipped here
        // (on recent macOS they arrive as global events); its action toggles the panel closed.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Before macOS 27 a click on our icon is handled by its action (toggle). On
                // macOS 27 the menu bar doesn't end the session on a second click, so we close
                // it here.
                if self.isMouseOverStatusItem() && !self.menuBarDrivesPanel { return }
                self.closePanel()
            }
        }
        // The same second click may instead arrive in-process (the status item window is ours).
        if menuBarDrivesPanel {
            iconClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                let handled = MainActor.assumeIsolated { () -> Bool in
                    guard let self, self.panel.isVisible, self.isMouseOverStatusItem() else { return false }
                    self.closePanel(byUser: true)
                    return true
                }
                return handled ? nil : event   // swallow it so it doesn't immediately start a new session
            }
        }
    }

    /// Close for any reason (outside click, Esc, app switch, ...). On macOS 27 this ends the
    /// menu bar's expanded-interface session, which calls back into `hidePanel()`.
    func closePanel(byUser: Bool = false) {
        if byUser {
            userClosing = true
            // The hide may arrive a moment later (via the menu bar session ending); don't let
            // the flag outlive this close.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { self.userClosing = false } }
        }
        guard !closeSuppressed, userClosing || !pinnedOpen else { return }
        if #available(macOS 27.0, *), let session = statusItem.expandedInterfaceSession {
            session.cancel()
            return
        }
        hidePanel()
    }

    fileprivate func hidePanel() {
        guard panel.isVisible, !closeSuppressed, userClosing || !pinnedOpen else { return }
        userClosing = false
        lastClosed = Date()
        controller.panelIsOpen = false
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
