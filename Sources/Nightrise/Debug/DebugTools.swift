import SwiftUI
import AppKit
import NightriseCore

// Developer tools, triggered by launch arguments. They never touch the user's saved session or
// system power settings (their controllers run with `persistSession: false`).

enum DebugTools {
    /// Flags that run inside the real app (with its status item) rather than offscreen.
    static let inAppFlags = ["--snapshot-panel", "--snapshot-transition", "--screenshots", "--record-settings"]

    /// Launched with one of the in-app debug flags.
    static var isSnapshotRun: Bool { inAppFlags.contains { CommandLine.arguments.contains($0) } }

    /// The value following `flag` on the command line, or nil when the flag wasn't given. A
    /// flag given without its value ends the run, so that a mistyped debug command can never
    /// fall through and start the real app.
    static func argument(after flag: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: flag) else { return nil }
        guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else {
            FileHandle.standardError.write("Nightrise: \(flag) needs a value\n".data(using: .utf8)!)
            exit(64)
        }
        return args[i + 1]
    }

    /// Today at a time written as "08:30", for the flags that take one.
    static func today(at clock: String) -> Date? {
        let parts = clock.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2 else { return nil }
        return Calendar.current.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: Date())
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

/// `Nightrise --render-previews <dir>` writes PNGs of the panel's states and exits.
/// Uses a real NSWindow so AppKit-backed controls (switches, pickers) render faithfully.
@MainActor
enum PreviewRenderer {
    static func runIfRequested() {
        guard let dir = DebugTools.outputDirectory(after: "--render-previews") else { return }
        NSApplication.shared.setActivationPolicy(.accessory)

        let controller = AwakeController(persistSession: false)
        let savedHighPower = controller.highPowerOnCharger
        let states: [(String, () -> Void)] = [
            ("1-off", { controller.stop() }),
            ("2-off-custom", { controller.showCustom = true }),
            ("2b-off-custom-editing", { controller.showCustom = true; controller.beginEditing(.until); controller.editText = "3:30p" }),
            ("3-timer", { controller.start(minutes: 95) }),
            ("3b-outside-change", {
                controller.power.debugOverride = (onAC: false, percent: max(controller.batteryCutoffPercent, 10) + 2)
                controller.highPowerOnCharger = true
                controller.start(minutes: 95)
            }),
            ("4-indefinite", { controller.start(.indefinite) }),
            ("4b-battery-warning", { controller.power.debugOverride = (onAC: false, percent: max(controller.batteryCutoffPercent, 10) + 2); if controller.batteryCutoffPercent == 0 { controller.batteryCutoffPercent = 10 }; controller.start(minutes: 95) }),
            ("5-settings", { controller.page = .settings }),
            ("5b-settings-setup", { controller.page = .settings; controller.highPowerOnCharger = true }),
            ("1b-off-needs-setup", { AwakeController.debugPretendUnauthorized = true; controller.highPowerOnCharger = true; controller.refreshAuthorization(); controller.stop() }),
            ("7-login-item-off", { AwakeController.debugPretendLoginItemOff = true; controller.refreshLoginItem() }),
            ("7b-login-item-off-settings", { AwakeController.debugPretendLoginItemOff = true; controller.refreshLoginItem(); controller.turnOnLoginItemPreview() }),
            ("5c-settings-needs-setup", { AwakeController.debugPretendUnauthorized = true; controller.refreshAuthorization(); controller.page = .settings }),
        ]
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for (name, setup) in states {
                controller.power.debugOverride = nil
                if AwakeController.debugPretendLoginItemOff { AwakeController.debugPretendLoginItemOff = false; controller.refreshLoginItem() }
                if AwakeController.debugPretendUnauthorized { AwakeController.debugPretendUnauthorized = false; controller.refreshAuthorization() }
                controller.page = .main; controller.showCustom = false; controller.editing = nil; controller.highPowerOnCharger = savedHighPower
                setup()
                controller.previewSettings(conflict: name == "3b-outside-change")
                render(controller, appearance: appearance, to: dir.appendingPathComponent("\(name)-\(appearance == .aqua ? "light" : "dark").png"))
            }
        }
        controller.highPowerOnCharger = savedHighPower
        HoverModel.forceHover = true
        controller.page = .main; controller.showCustom = false; controller.stop()
        render(controller, appearance: .darkAqua, to: dir.appendingPathComponent("6-hover-dark.png"))
        render(controller, appearance: .aqua, to: dir.appendingPathComponent("6-hover-light.png"))
        controller.shutdown()
        exit(0)
    }

    private static func render(_ controller: AwakeController, appearance: NSAppearance.Name, to url: URL) {
        let background = NSColor(white: appearance == .aqua ? 0.96 : 0.17, alpha: 1)
        let host = NSHostingView(rootView: PanelView().environmentObject(controller).background(Color(nsColor: background))
            .environment(\.controlActiveState, .key))
        host.appearance = NSAppearance(named: appearance)
        let size = host.fittingSize
        // A key, non-activating panel (like the real one), so switches and other controls draw in
        // their active (accent) colors. It sits offscreen; only its rendered content is captured.
        let window = KeyablePanel(contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                                  styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.backgroundColor = background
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

    /// `--write-icon <file.icns>`: regenerates the app icon file from `AppIcon`'s dark look.
    /// `--render-icon <dir>` writes both looks as PNGs instead, to compare them.
    static func writeIconIfRequested() {
        if let dir = DebugTools.outputDirectory(after: "--render-icon") {
            for (name, look) in [("light", AppIcon.Look.light), ("dark", .dark)] {
                try? AppIcon.bitmap(pixels: 512, look).representation(using: .png, properties: [:])?
                    .write(to: dir.appendingPathComponent("icon-\(name).png"))
            }
            exit(0)
        }
        guard let path = DebugTools.argument(after: "--write-icon") else { return }
        let out = URL(fileURLWithPath: path)
        func render(_ pixels: Int) -> Data {
            AppIcon.bitmap(pixels: pixels, .dark).representation(using: .png, properties: [:])!
        }
        let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("Nightrise-\(getpid()).iconset")
        try? FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: iconset) }
        for points in [16, 32, 128, 256, 512] {
            try? render(points).write(to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
            try? render(points * 2).write(to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
        }
        let status = Shell.run("/usr/bin/iconutil", ["-c", "icns", "-o", out.path, iconset.path]).status
        print(status == 0 ? "Wrote \(out.path)" : "iconutil failed")
        exit(status == 0 ? 0 : 1)
    }

    /// `--render-detail <dir> --journal <file>`: writes the detail window, drawn offscreen from
    /// a journal file (give it a copy, never the live one), at a few ranges.
    static func runDetailIfRequested() {
        guard let dir = DebugTools.outputDirectory(after: "--render-detail") else { return }
        guard let path = DebugTools.argument(after: "--journal"),
              let journal = try? Journal.openReadOnly(at: URL(fileURLWithPath: path)) else {
            FileHandle.standardError.write("--render-detail needs --journal <a copy of a journal>\n".data(using: .utf8)!)
            exit(64)
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = ActivityStore()
        store.attach(journal)
        let model = DetailModel(store: store)
        let pointer = DetailPointer()
        let size = NSSize(width: 1360, height: 1040)
        let window = DetailWindowController.makeWindow(model: model, pointer: pointer, size: size)
        // Dark unless `--light` is given.
        window.appearance = NSAppearance(named: CommandLine.arguments.contains("--light") ? .aqua : .darkAqua)
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderBack(nil)
        // The whole window, title bar included.
        guard let host = window.contentView?.superview else { exit(1) }
        model.setVisible(true)
        var variants: [(String, () -> Void)] = [
            ("detail-1h", {}),
            ("detail-1h-hover", {
                let time = model.series.time(max(0, (model.series.recorded.lastIndex(of: true) ?? 0) - 40))
                pointer.hover = (time - model.range.start) / model.span
            }),
            ("detail-1h-earlier", { pointer.hover = nil; model.pan(by: 0.3) }),
            ("detail-1h-zoomed", { model.zoom(by: 1.6, at: 0.5) }),
            ("detail-15m", { model.select(span: 900) }),
            ("detail-24h", { model.select(span: 24 * 3600) }),
        ]
        // `--range 07:30 08:30`: only that stretch of today, as `detail-range.png`.
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--range"), index + 2 < arguments.count,
           let from = DebugTools.today(at: arguments[index + 1]), let to = DebugTools.today(at: arguments[index + 2]) {
            variants = [("detail-range", { model.zoom(to: from.timeIntervalSince1970, to.timeIntervalSince1970) })]
        }
        for (name, setup) in variants {
            setup()
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            host.layoutSubtreeIfNeeded()
            DebugTools.writePNG(of: host, to: dir.appendingPathComponent("\(name).png"))
        }
        // `--bench`: also time a sideways scroll, one small step per frame, and print the
        // cost of each part of a frame.
        if CommandLine.arguments.contains("--bench"), let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            model.select(span: 3600)
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            // Scrolling: nothing should be drawn again, only slid. Every drawing of the lanes
            // raises the model's revision, so it must stay where it is.
            let frames = 240
            var worst = 0.0
            let revisionBefore = model.revision
            let start = CFAbsoluteTimeGetCurrent()
            for frame in 0..<frames {
                let t0 = CFAbsoluteTimeGetCurrent()
                model.pan(by: frame < frames / 2 ? 0.002 : -0.002)
                pointer.scrolled(to: 0.5)
                RunLoop.main.run(until: Date())
                host.layoutSubtreeIfNeeded()
                CATransaction.flush()
                worst = max(worst, CFAbsoluteTimeGetCurrent() - t0)
            }
            let total = CFAbsoluteTimeGetCurrent() - start
            print(String(format: "scroll: %.2f ms per frame, worst %.2f ms, %d redraws",
                         total * 1000 / Double(frames), worst * 1000, model.revision - revisionBefore))
            // A read arriving: every lane is drawn again, once.
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            let r0 = model.revision
            let t0 = CFAbsoluteTimeGetCurrent()
            model.reload()
            while model.revision == r0 { RunLoop.main.run(until: Date().addingTimeInterval(0.001)) }
            let read = CFAbsoluteTimeGetCurrent() - t0
            let t1 = CFAbsoluteTimeGetCurrent()
            RunLoop.main.run(until: Date())
            host.layoutSubtreeIfNeeded()
            CATransaction.flush()
            host.cacheDisplay(in: host.bounds, to: rep)
            print(String(format: "read: %.1f ms to read and draw the lanes, then %.1f ms to lay out and show them (%d redraw)",
                         read * 1000, (CFAbsoluteTimeGetCurrent() - t1) * 1000, model.revision - r0))
        }
        exit(0)
    }

    /// `--render-plot <dir>`: writes the main page (with the activity plot, on demo data) in
    /// light and dark. Unlike `--render-previews` the offscreen window never becomes key, so it
    /// doesn't take keyboard focus from whatever the user is doing.
    static func runPlotIfRequested() {
        guard let dir = DebugTools.outputDirectory(after: "--render-plot") else { return }
        NSApplication.shared.setActivationPolicy(.accessory)
        let controller = AwakeController(persistSession: false)
        // `--journal <copy>`: plot that journal's history in place of the made-up hour.
        if let path = DebugTools.argument(after: "--journal") {
            guard let journal = try? Journal.openReadOnly(at: URL(fileURLWithPath: path)) else {
                FileHandle.standardError.write("Couldn't open the journal at \(path)\n".data(using: .utf8)!)
                exit(1)
            }
            controller.activity.showHistory(of: journal)
        }
        controller.plot.setVisible(true)
        let variants: [(String, () -> Void)] = [
            ("plot", {}),
            ("plot-hover", { controller.plot.hover = 0.72 }),
            ("plot-zoomed-out", { controller.plot.hover = nil; controller.plot.zoom(by: 0.2, at: 0.5) }),
        ]
        for (name, setup) in variants {
            setup()
            for appearance in [NSAppearance.Name.darkAqua, .aqua] {
                let bg: Color = appearance == .aqua ? Color(white: 0.96) : Color(white: 0.17)
                let host = NSHostingView(rootView: PanelView().environmentObject(controller).background(bg))
                host.appearance = NSAppearance(named: appearance)
                let size = host.fittingSize
                let window = NSPanel(contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: appearance)
                window.contentView = host
                host.frame = NSRect(origin: .zero, size: size)
                host.layoutSubtreeIfNeeded()
                window.orderBack(nil)
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                DebugTools.writePNG(of: host, to: dir.appendingPathComponent("\(name)-\(appearance == .aqua ? "light" : "dark").png"))
                window.orderOut(nil)
            }
        }
        exit(0)
    }
}

/// `Nightrise --snapshot-panel <dir>` opens the real drop-down panel in several states,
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

/// `Nightrise --snapshot-transition <dir>` opens the panel, switches to Settings, and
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

/// `Nightrise --screenshots <dir>` opens the real panel in each README state and saves real screen
/// captures (Liquid Glass and all) cropped to the panel plus the menu bar strip above it.
/// Needs Screen Recording permission for the process that launches it.
@MainActor
enum ScreenshotTool {
    static func runIfRequested(item: StatusItemController, controller: AwakeController) {
        guard let dir = DebugTools.outputDirectory(after: "--screenshots") else { return }
        let suffix = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? "dark" : "light"
        // `--journal <copy> --until 08:30`: plot that journal's real history, scrolled back so
        // the view ends at that time today, in place of the made-up hour.
        var until: Date?
        if let path = DebugTools.argument(after: "--journal") {
            guard let journal = try? Journal.openReadOnly(at: URL(fileURLWithPath: path)) else {
                FileHandle.standardError.write("Couldn't open the journal at \(path)\n".data(using: .utf8)!)
                exit(1)
            }
            controller.activity.showHistory(of: journal)
            until = DebugTools.argument(after: "--until").flatMap(DebugTools.today(at:))
        }
        /// Scrolls the plot back so it ends at `until`. Opening the popup puts the plot back
        /// to live, so this runs after every step.
        func seek() {
            guard let until else { return }
            let end = controller.plot.end ?? Date().timeIntervalSince1970
            controller.plot.pan(by: (end - until.timeIntervalSince1970) / controller.plot.span)
        }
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
            seek()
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
            FileHandle.standardError.write("Click the Nightrise icon in the menu bar to start (waiting 60 s)\n".data(using: .utf8)!)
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
        guard let screen = NSScreen.main, let image = wallpaper(on: screen) else { return nil }
        // A panel that never activates: taking focus would dismiss the popup being captured.
        let window = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - 1)
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        // Shown over a full-screen app's Space too.
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        let view = NSImageView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.image = image
        view.imageScaling = .scaleAxesIndependently
        window.contentView = view
        window.orderFrontRegardless()
        return window
    }

    /// A capture of the wallpaper for the display being captured. Every Space keeps its own
    /// wallpaper window, so the one on screen is preferred; a full-screen Space shows none, and
    /// there the window macOS keeps off screen is used.
    private static func wallpaper(on screen: NSScreen) -> NSImage? {
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
        func window(_ options: CGWindowListOption) -> Int? {
            let info = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
            return info.first(where: {
                guard ($0[kCGWindowOwnerName as String] as? String) == "Wallpaper",
                      ($0[kCGWindowLayer as String] as? Int ?? 0) < 0,
                      let b = $0[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: b) else { return false }
                return bounds.intersects(CGDisplayBounds(displayID))
            })?[kCGWindowNumber as String] as? Int
        }
        guard let id = window([.optionOnScreenOnly]) ?? window([.optionAll]) else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("nightrise-wallpaper.png")
        Shell.run("/usr/sbin/screencapture", ["-x", "-o", "-l", String(id), file.path])
        defer { try? FileManager.default.removeItem(at: file) }
        return NSImage(contentsOf: file)
    }

    /// Captures from the top of the screen down to just below the panel, with a margin on the sides.
    private static func capture(_ panel: NSWindow, to url: URL) {
        guard let screen = panel.screen ?? NSScreen.main else { return }
        let margin: CGFloat = 12   // tight enough to avoid cutting neighboring menu bar items
        let f = (panel as? DropDownPanel)?.visibleFrame ?? panel.frame
        // From the top of the screen, so the menu bar is included.
        let rect = CGRect(x: f.minX - margin, y: 0, width: f.width + margin * 2, height: screen.frame.maxY - f.minY + margin)
        let region = "\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))"
        Shell.run("/usr/sbin/screencapture", ["-x", "-R", region, url.path])
        FileHandle.standardError.write("\(url.lastPathComponent): region=\(region)\n".data(using: .utf8)!)
    }
}

/// `Nightrise --record-settings <file.mov>` records real screen video of the panel while the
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
                do { try rec.run() } catch {
                    FileHandle.standardError.write("Couldn't start screencapture: \(error)\n".data(using: .utf8)!)
                    exit(1)
                }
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
