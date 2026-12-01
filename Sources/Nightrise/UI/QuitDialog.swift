import AppKit

/// What to do besides quitting, as chosen in the quit dialog.
struct QuitOptions: Equatable {
    /// Stop opening Nightrise at login.
    var removeLoginItem = false
    /// Move the app to the Trash, and remove the admin permission it added.
    var deleteApp = false
    /// Delete the recorded history and the settings.
    var deleteData = false
}

/// The dialog behind "Remove Nightrise": the app's icon beside its title, a list of checkboxes
/// for what to do (of which only quitting is always done), and a button named for what is ticked.
/// It is a window of its own because a system alert puts its title under the icon.
@MainActor
final class QuitDialog: NSObject {
    private let quit = NSButton(checkboxWithTitle: "Quit toolbar", target: nil, action: nil)
    private let loginItem = NSButton(checkboxWithTitle: "Remove from startup", target: nil, action: nil)
    private let app = NSButton(checkboxWithTitle: "Delete application", target: nil, action: nil)
    private let data = NSButton(checkboxWithTitle: "Delete settings and data", target: nil, action: nil)
    private let confirm = NSButton(title: "Quit Toolbar", target: nil, action: nil)
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private let window = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)

    override init() {
        super.init()
        quit.state = .on
        quit.isEnabled = false
        for box in [loginItem, app, data] {
            box.target = self
            box.action = #selector(toggled)
        }
        confirm.keyEquivalent = "\r"
        confirm.target = self
        confirm.action = #selector(confirmed)
        cancel.keyEquivalent = "\u{1b}"
        cancel.target = self
        cancel.action = #selector(canceled)

        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.widthAnchor.constraint(equalToConstant: 48).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 48).isActive = true
        let title = NSTextField(labelWithString: "Remove Nightrise")
        title.font = .boldSystemFont(ofSize: 15)
        let header = NSStackView(views: [icon, title])
        header.spacing = 12
        // Room to the right of the title, which is the widest line when the checkboxes are short.
        header.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 20)
        let boxes = NSStackView(views: [quit, loginItem, app, data])
        boxes.orientation = .vertical
        boxes.alignment = .leading
        boxes.spacing = 8
        // An empty view takes up the slack, which puts the buttons at the right.
        let slack = NSView()
        slack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [slack, cancel, confirm])
        buttons.spacing = 10
        let content = NSStackView(views: [header, boxes, buttons])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 16
        content.setCustomSpacing(20, after: boxes)
        content.edgeInsets = NSEdgeInsets(top: 20, left: 22, bottom: 20, right: 22)
        buttons.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -44).isActive = true
        window.contentView = content
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
    }

    /// Shows the dialog. Returns the choices, or nil if it was canceled.
    func run() -> QuitOptions? {
        if #available(macOS 14.0, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
        window.setContentSize(window.contentView?.fittingSize ?? .zero)
        window.center()
        let response = NSApp.runModal(for: window)
        window.orderOut(nil)
        return response == .OK ? options : nil
    }

    private var options: QuitOptions {
        QuitOptions(removeLoginItem: loginItem.state == .on, deleteApp: app.state == .on, deleteData: data.state == .on)
    }

    @objc private func confirmed() { NSApp.stopModal(withCode: .OK) }
    @objc private func canceled() { NSApp.stopModal(withCode: .cancel) }

    @objc private func toggled() {
        // A deleted app can't open at startup, so deleting it always removes that too.
        if app.state == .on { loginItem.state = .on }
        loginItem.isEnabled = app.state != .on
        confirm.title = Self.buttonTitle(for: options)
    }

    /// The button says "Quit" only when nothing else is ticked.
    static func buttonTitle(for options: QuitOptions) -> String {
        switch (options.deleteApp, options.deleteData) {
        case (true, true): return "Delete App & Data"
        case (true, false): return "Delete App"
        case (false, true): return "Delete Data"
        case (false, false): return options.removeLoginItem ? "Disable Toolbar" : "Quit Toolbar"
        }
    }
}
