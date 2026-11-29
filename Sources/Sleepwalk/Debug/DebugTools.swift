import SwiftUI
import AppKit

// Developer tools, triggered by launch arguments. They never touch the user's saved session or
// system power settings (their controllers run with `persistSession: false`).

enum DebugTools {
    /// Flags that run inside the real app (with its status item) rather than offscreen.
    static let inAppFlags = ["--snapshot-panel", "--snapshot-transition", "--screenshots", "--record-settings"]

    /// Launched with one of the in-app debug flags.
    static var isSnapshotRun: Bool { inAppFlags.contains { CommandLine.arguments.contains($0) } }

    /// The path following `flag` on the command line, if the flag was given.
    static func argument(after flag: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    /// The output directory following `flag`, created if needed.
    static func outputDirectory(after flag: String) -> URL? {
        guard let path = argument(after: flag) else { return nil }
        let dir = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Writes a view's current rendering to a PNG.
    static func writePNG(of view: NSView, to url: URL) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

/// `Sleepwalk --render-previews <dir>` writes PNGs of the panel's states and exits.
/// Uses a real NSWindow so AppKit-backed controls (switches, pickers) render faithfully.
@MainActor
enum PreviewRenderer {
    static func runIfRequested() {
        guard let dir = DebugTools.outputDirectory(after: "--render-previews") else { return }
        NSApplication.shared.setActivationPolicy(.accessory)

        let controller = AwakeController(persistSession: false)
        let savedHighPower = controller.highPowerMode
        let states: [(String, () -> Void)] = [
            ("1-off", { controller.stop() }),
            ("2-off-custom", { controller.showCustom = true }),
            ("2b-off-custom-editing", { controller.showCustom = true; controller.beginEditing(.until); controller.editText = "3:30p" }),
            ("3-timer", { controller.start(minutes: 95) }),
            ("4-indefinite", { controller.start(.indefinite) }),
            ("4b-battery-warning", { controller.power.debugOverride = (onAC: false, percent: max(controller.batteryCutoffPercent, 10) + 2); if controller.batteryCutoffPercent == 0 { controller.batteryCutoffPercent = 10 }; controller.start(minutes: 95) }),
            ("5-settings", { controller.page = .settings }),
            ("5b-settings-setup", { controller.page = .settings; controller.highPowerMode = true }),
            ("1b-off-needs-setup", { AwakeController.debugPretendUnauthorized = true; controller.highPowerMode = true; controller.refreshAuthorization(); controller.stop() }),
            ("5c-settings-needs-setup", { AwakeController.debugPretendUnauthorized = true; controller.refreshAuthorization(); controller.page = .settings }),
        ]
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for (name, setup) in states {
                controller.power.debugOverride = nil
                if AwakeController.debugPretendUnauthorized { AwakeController.debugPretendUnauthorized = false; controller.refreshAuthorization() }
                controller.page = .main; controller.showCustom = false; controller.editing = nil; controller.highPowerMode = savedHighPower
                setup()
                render(controller, appearance: appearance, to: dir.appendingPathComponent("\(name)-\(appearance == .aqua ? "light" : "dark").png"))
            }
        }
        controller.highPowerMode = savedHighPower
        HoverModel.forceHover = true
        controller.page = .main; controller.showCustom = false; controller.stop()
        render(controller, appearance: .darkAqua, to: dir.appendingPathComponent("6-hover-dark.png"))
        render(controller, appearance: .aqua, to: dir.appendingPathComponent("6-hover-light.png"))
        controller.shutdown()
        exit(0)
    }

    private static func render(_ controller: AwakeController, appearance: NSAppearance.Name, to url: URL) {
        let bg: Color = appearance == .aqua ? Color(white: 0.96) : Color(white: 0.17)
        // Render as the key window's content so switches and other controls draw in their active (accent) colors.
        let host = NSHostingView(rootView: PanelView().environmentObject(controller).background(bg)
            .environment(\.controlActiveState, .key))
        host.appearance = NSAppearance(named: appearance)
        let size = host.fittingSize
        // A key, non-activating panel (like the real one), so switches and other controls draw in
        // their active (accent) colors. It sits offscreen; only its rendered content is captured.
        let window = KeyablePanel(contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                                  styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.backgroundColor = appearance == .aqua ? NSColor(white: 0.96, alpha: 1) : NSColor(white: 0.17, alpha: 1)
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        window.orderFrontRegardless()
        window.makeKey()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        if let contentView = window.contentView { DebugTools.writePNG(of: contentView, to: url) }
        window.orderOut(nil)
    }

    private final class KeyablePanel: NSPanel {
        override var canBecomeKey: Bool { true }
    }
}

/// `Sleepwalk --snapshot-panel <dir>` opens the real drop-down panel in several states,
/// writes PNGs of the actual window (sized exactly as shown), prints the frames, and quits.
@MainActor
enum PanelSnapshot {
    static func runIfRequested(item: StatusItemController, controller: AwakeController) {
        guard let dir = DebugTools.outputDirectory(after: "--snapshot-panel") else { return }

        let steps: [(String, () -> Void)] = [
            ("panel-off", { item.openPanel() }),
            ("panel-custom", { controller.showCustom = true }),
            ("panel-settings", { controller.showCustom = false; controller.page = .settings }),
            ("panel-settings-needs-setup", { AwakeController.debugPretendUnauthorized = true; controller.refreshAuthorization() }),
            ("panel-back", { AwakeController.debugPretendUnauthorized = false; controller.refreshAuthorization(); controller.page = .main }),
            ("panel-editing", { controller.showCustom = true; controller.beginEditing(.until) }),
            ("panel-typed", {
                // Type into the field editor like a user would.
                (item.panelWindow.firstResponder as? NSTextView)?.insertText("3:30p", replacementRange: NSRange(location: NSNotFound, length: 0))
            }),
            ("panel-click-away", {
                // Simulated click on the header area (empty space), routed through the panel.
                let w = item.panelWindow
                let p = NSPoint(x: 150, y: w.frame.height - 20)
                if let e = NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    w.sendEvent(e)
                }
                if let e = NSEvent.mouseEvent(with: .leftMouseUp, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0) {
                    w.sendEvent(e)
                }
            }),
            ("panel-timer", { controller.showCustom = false; controller.start(minutes: 95) }),
            ("icon-9m", { controller.start(minutes: 9) }),
            ("icon-4m", { controller.start(minutes: 4) }),
            ("icon-1m", { controller.start(.until(Date().addingTimeInterval(50))) }),
            ("icon-normal", { controller.start(minutes: 95) }),
            ("panel-closed", { item.clickStatusItem() }),
            ("panel-reopened", { item.clickStatusItem() }),
        ]
        var idx = 0
        func next() {
            guard idx < steps.count else { controller.stop(); exit(0) }
            let (name, action) = steps[idx]; idx += 1
            action()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                let w = item.panelWindow
                let others = NSApp.windows.filter { $0.isVisible && $0 !== w && !String(describing: type(of: $0)).contains("StatusBar") }
                    .map { "\(type(of: $0)) '\($0.title)'" }
                let note = "\(name): frame=\(w.frame) visible=\(w.isVisible) otherWindows=\(others) editing=\(String(describing: controller.editing)) editText='\(controller.editText)' until=\(AwakeController.timeFormatter.string(from: controller.untilTarget)) firstResponder=\(type(of: w.firstResponder as Any)) highlighted=\(item.isStatusItemHighlighted)\n"
                FileHandle.standardError.write(note.data(using: .utf8)!)
                let url = dir.appendingPathComponent("\(name).png")
                if name.hasPrefix("icon-"), let button = item.statusButton {
                    DebugTools.writePNG(of: button, to: url)
                } else if let view = w.contentView {
                    DebugTools.writePNG(of: view, to: url)
                }
                next()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { next() }
    }
}

/// `Sleepwalk --snapshot-transition <dir>` opens the panel, switches to Settings, and
/// captures the real window at several moments right after the switch (to catch layout jitter).
@MainActor
enum TransitionSnapshot {
    static func runIfRequested(item: StatusItemController, controller: AwakeController) {
        guard let dir = DebugTools.outputDirectory(after: "--snapshot-transition") else { return }
        func grab(_ name: String) {
            let w = item.panelWindow
            FileHandle.standardError.write("\(name): frame=\(w.frame)\n".data(using: .utf8)!)
            if let v = w.contentView { DebugTools.writePNG(of: v, to: dir.appendingPathComponent("\(name).png")) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            item.openPanel()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                grab("t0-main")
                controller.page = .settings
                for ms in [0, 16, 50, 120, 300] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + Double(ms) / 1000) { grab("t\(ms)ms") }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { exit(0) }
            }
        }
    }
}

/// `Sleepwalk --screenshots <dir>` opens the real panel in each README state and saves real screen
/// captures (Liquid Glass and all) cropped to the panel plus the menu bar strip above it.
/// Needs Screen Recording permission for the process that launches it.
@MainActor
enum ScreenshotTool {
    static func runIfRequested(item: StatusItemController, controller: AwakeController) {
        guard let dir = DebugTools.outputDirectory(after: "--screenshots") else { return }
        let suffix = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? "dark" : "light"
        // Show the approved state, and hide other apps' windows behind a copy of the wallpaper.
        AwakeController.debugPretendAuthorized = true
        controller.refreshAuthorization()
        let cover = wallpaperCover()

        let steps: [(String, () -> Void)] = [
            ("off", { controller.stop(); openLikeAClick(item) }),
            ("active", { controller.start(minutes: 95) }),
            ("settings", { controller.page = .settings }),
            // Settings as first seen, before the one-time admin approval.
            ("approval", {
                AwakeController.debugPretendAuthorized = false
                AwakeController.debugPretendUnauthorized = true
                controller.refreshAuthorization()
            }),
        ]
        var idx = 0
        func next() {
            guard idx < steps.count else { controller.stop(); cover?.orderOut(nil); exit(0) }
            let (name, action) = steps[idx]; idx += 1
            action()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                capture(item.panelWindow, to: dir.appendingPathComponent("\(name)-\(suffix).png"))
                next()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { next() }
    }

    /// Open the panel the way a real click does, so the menu bar icon shows its selected
    /// highlight: first a programmatic click, then a synthesized mouse click on the icon (needs
    /// Accessibility permission), then waiting a minute for a real click from whoever is at the
    /// Mac, and as a last resort a plain open without the highlight.
    private static func openLikeAClick(_ item: StatusItemController) {
        item.clickStatusItem()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        var how = "performClick"
        if !item.panelWindow.isVisible, let button = item.statusButton, let window = button.window,
           let screen = NSScreen.screens.first {
            let f = window.convertToScreen(button.convert(button.bounds, to: nil))
            let point = CGPoint(x: f.midX, y: screen.frame.maxY - f.midY)   // CG coordinates: top-left origin
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            how = "synthesized click"
        }
        if !item.panelWindow.isVisible {
            FileHandle.standardError.write("Click the Sleepwalk icon in the menu bar to start (waiting 60 s)\n".data(using: .utf8)!)
            let hint = clickHint(below: item)
            let deadline = Date().addingTimeInterval(60)
            while !item.panelWindow.isVisible && Date() < deadline {
                // Pump real events (not just the run loop), so the click reaches the status item.
                if let e = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.1), inMode: .default, dequeue: true) { NSApp.sendEvent(e) }
            }
            hint?.orderOut(nil)
            how = "real click"
        }
        if !item.panelWindow.isVisible {
            item.openPanel(); item.statusButton?.highlight(true)
            how = "plain open, highlight forced (trusted for clicks: \(AXIsProcessTrusted()))"
        }
        item.panelWindow.makeKey()   // so switches draw in their active colors
        FileHandle.standardError.write("opened via \(how)\n".data(using: .utf8)!)
    }

    /// A small floating note under the menu bar icon asking for a click. Hidden before any capture.
    private static func clickHint(below item: StatusItemController) -> NSWindow? {
        guard let button = item.statusButton, let buttonWindow = button.window else { return nil }
        let label = NSTextField(labelWithString: "Click the cup icon above to take the screenshots")
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.sizeToFit()
        let size = NSSize(width: label.frame.width + 24, height: label.frame.height + 16)
        let f = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let window = NSWindow(contentRect: NSRect(x: f.midX - size.width / 2, y: f.minY - size.height - 8, width: size.width, height: size.height),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.level = .statusBar
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        let box = NSView(frame: NSRect(origin: .zero, size: size))
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.systemBlue.cgColor
        box.layer?.cornerRadius = 8
        label.setFrameOrigin(NSPoint(x: 12, y: 8))
        box.addSubview(label)
        window.contentView = box
        window.orderFrontRegardless()
        return window
    }

    /// A borderless window just below the menu bar, showing a capture of the desktop wallpaper, so
    /// screenshots never include other apps' windows. Nil if the wallpaper window can't be found.
    private static func wallpaperCover() -> NSWindow? {
        // On-screen windows only: every Space keeps its own wallpaper window, and this must be the
        // one for the Space (and display) being captured.
        guard let screen = NSScreen.main,
              let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]],
              let wall = info.first(where: {
                  guard ($0[kCGWindowOwnerName as String] as? String) == "Wallpaper",
                        ($0[kCGWindowLayer as String] as? Int ?? 0) < 0,
                        let b = $0[kCGWindowBounds as String] as? NSDictionary,
                        let bounds = CGRect(dictionaryRepresentation: b) else { return false }
                  return bounds.intersects(CGDisplayBounds(displayID))
              }),
              let id = wall[kCGWindowNumber as String] as? Int else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("sleepwalk-wallpaper.png")
        Shell.run("/usr/sbin/screencapture", ["-x", "-o", "-l", String(id), file.path])
        guard let image = NSImage(contentsOf: file) else { return nil }
        try? FileManager.default.removeItem(at: file)
        let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - 1)
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary]
        let view = NSImageView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.image = image
        view.imageScaling = .scaleAxesIndependently
        window.contentView = view
        window.orderFrontRegardless()
        return window
    }

    /// Captures from the top of the screen down to just below the panel, with a margin on the sides.
    private static func capture(_ panel: NSWindow, to url: URL) {
        guard let screen = panel.screen ?? NSScreen.main else { return }
        let margin: CGFloat = 12   // tight enough to avoid cutting neighboring menu bar items
        let f = (panel as? DropDownPanel)?.visibleFrame ?? panel.frame
        let top = screen.frame.maxY                       // include the menu bar
        let rect = CGRect(x: f.minX - margin, y: screen.frame.maxY - top,
                          width: f.width + margin * 2, height: (top - f.minY) + margin)
        let region = "\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))"
        Shell.run("/usr/sbin/screencapture", ["-x", "-R", region, url.path])
        FileHandle.standardError.write("\(url.lastPathComponent): region=\(region)\n".data(using: .utf8)!)
    }
}

/// `Sleepwalk --record-settings <file.mov>` records real screen video of the panel while the
/// summary card is clicked (like a user opening Settings), to catch on-screen layout jitter.
@MainActor
enum SettingsRecording {
    static func runIfRequested(item: StatusItemController, controller: AwakeController) {
        guard let out = DebugTools.argument(after: "--record-settings") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            item.openPanel()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                let w = item.panelWindow
                guard let screen = w.screen else { exit(1) }
                let f = w.frame
                let region = "\(Int(f.minX) - 10),0,\(Int(f.width) + 20),\(Int(screen.frame.maxY - f.minY) + 260)"
                let rec = Process()
                rec.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                rec.arguments = ["-v", "-V", "3", "-x", "-R", region, out]
                try? rec.run()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    // Click the summary card, ~60pt above the panel's bottom edge.
                    let p = NSPoint(x: f.width / 2, y: 60)
                    for (t, pr) in [(NSEvent.EventType.leftMouseDown, Float(1)), (.leftMouseUp, Float(0))] {
                        if let e = NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: pr) {
                            w.sendEvent(e)
                        }
                    }
                    FileHandle.standardError.write("clicked; page=\(controller.page)\n".data(using: .utf8)!)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { rec.waitUntilExit(); exit(0) }
                }
            }
        }
    }
}
