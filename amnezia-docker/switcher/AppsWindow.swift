import Cocoa
import UniformTypeIdentifiers

struct AppRoute: Decodable {
    let id: String
    let name: String
    let path: String
    let kind: String
    let enabled: Bool

    var detail: String {
        switch kind {
        case "claude", "cursor": return "App guard · follows its selected backend"
        case "grok": return "Docker Amnezia · HTTP proxy"
        default: return "Docker Amnezia · Electron proxy"
        }
    }
}

final class AppsWindow: NSWindowController {
    typealias Run = ([String], @escaping (Int32, String) -> Void) -> Void

    private let run: Run
    private let openApp: (AppLaunch) -> Void
    private let onPreferenceChanged: () -> Void
    private let onRoutesLoaded: ([AppRoute]) -> Void
    private let rows = NSStackView()
    private let feedback = NSTextField(wrappingLabelWithString: "")
    private let addButton = NSButton(title: "Add App…", target: nil, action: nil)
    private var controls: [NSControl] = []
    private var busy = false

    init(run: @escaping Run, openApp: @escaping (AppLaunch) -> Void,
         onPreferenceChanged: @escaping () -> Void,
         onRoutesLoaded: @escaping ([AppRoute]) -> Void) {
        self.run = run
        self.openApp = openApp
        self.onPreferenceChanged = onPreferenceChanged
        self.onRoutesLoaded = onRoutesLoaded
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 570, height: 428),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Apps via Amnezia"
        window.minSize = NSSize(width: 540, height: 330)
        window.isReleasedWhenClosed = false
        window.center()
        buildView()
    }

    required init?(coder: NSCoder) { nil }

    func open() {
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        if !busy { load() }
    }

    private func buildView() {
        let content = NSView()
        window?.contentView = content

        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 0

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        rows.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(rows)
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            rows.topAnchor.constraint(equalTo: document.topAnchor),
            rows.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            rows.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])

        feedback.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        feedback.textColor = .secondaryLabelColor
        feedback.translatesAutoresizingMaskIntoConstraints = false
        addButton.target = self
        addButton.action = #selector(addApp)
        addButton.translatesAutoresizingMaskIntoConstraints = false
        [scroll, feedback, addButton].forEach(content.addSubview)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: addButton.topAnchor, constant: -12),
            addButton.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            addButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            feedback.leadingAnchor.constraint(equalTo: addButton.trailingAnchor, constant: 12),
            feedback.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            feedback.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
        ])
    }

    private func load(message: String = "Choose a route for Chrome or an added app. The menu icon uses your saved choice.") {
        setBusy(true)
        run(["apps", "list"]) { [self] code, output in
            if code != 0 {
                render([])
                setBusy(false, available: false)
                feedback.stringValue = output
                return
            }
            do {
                let apps = try JSONDecoder().decode([AppRoute].self, from: Data(output.utf8))
                render(apps)
                onRoutesLoaded(apps)
                let hasApps = apps.contains { AppLaunch.managed($0).isInstalled }
                    || AppLaunch.chrome.isInstalled || AppLaunch.telegram.isInstalled
                feedback.stringValue = hasApps ? message : "Use Add App to choose an installed Electron app."
                setBusy(false)
            } catch {
                render([])
                setBusy(false, available: false)
                feedback.stringValue = "The app list could not be read."
            }
        }
    }

    private func render(_ apps: [AppRoute]) {
        for view in rows.arrangedSubviews { view.removeFromSuperview() }
        controls = []
        for app in apps {
            let installed = AppLaunch.managed(app).isInstalled
            guard installed || app.kind == "electron" else { continue }
            let toggle = RouteSwitch()
            toggle.state = app.enabled ? .on : .off
            let toggleLabel = app.kind == "electron" ? "Show \(app.name) in the shield menu" : "Use Amnezia for \(app.name)"
            toggle.setAccessibilityLabel(toggleLabel)
            toggle.toolTip = toggleLabel
            toggle.target = toggle
            toggle.action = #selector(RouteSwitch.invoke)
            toggle.handler = { [weak self] enabled in
                let message = app.kind == "electron" && enabled
                    ? "Choose a route, then use the \(app.name) icon or click Open."
                    : "Quit and reopen \(app.name) to apply its routing change."
                self?.change(["apps", "set", app.id, enabled ? "on" : "off"],
                             message: message)
            }
            var actions: [NSControl] = installed ? [toggle] : []
            if app.kind == "electron" {
                let remove = button("Remove", label: "Remove \(app.name)") { [weak self] in
                    self?.change(["apps", "remove", app.id],
                                 message: "Quit and reopen \(app.name) to clear its Amnezia launch settings.")
                }
                actions.insert(remove, at: 0)
                if app.enabled && installed {
                    actions.insert(contentsOf: launchControls(for: .managed(app)), at: 0)
                }
            }
            addRow(app.name, detail: installed ? app.detail : "App unavailable", path: app.path, actions: actions)
        }
        if AppLaunch.chrome.isInstalled {
            addRow("Google Chrome", detail: "Regular profile or separate VPN profile", path: AppLaunch.chrome.path,
                   actions: launchControls(for: .chrome))
        }
        if AppLaunch.telegram.isInstalled {
            let telegram = button("Configure SOCKS5…", label: "Configure Telegram SOCKS5") { [weak self] in
                self?.launch(["configure-telegram"])
            }
            addRow("Telegram", detail: "Enable or disable the proxy in Telegram", path: AppLaunch.telegram.path, actions: [telegram])
        }
    }

    private func launchControls(for app: AppLaunch) -> [NSControl] {
        let picker = RoutePicker(frame: .zero, pullsDown: false)
        let options = LaunchPreference.allCases
        picker.addItems(withTitles: options.map(\.title))
        picker.selectItem(withTitle: app.preference.title)
        picker.setAccessibilityLabel("Launch route for \(app.name)")
        picker.target = picker
        picker.action = #selector(RoutePicker.invoke)
        picker.handler = { [weak self] index in
            guard options.indices.contains(index) else { return }
            app.preference = options[index]
            self?.onPreferenceChanged()
        }
        let open = button("Open", label: "Open \(app.name) using its saved route") { [weak self] in
            self?.openApp(app)
        }
        return [picker, open]
    }

    private func button(_ title: String, label: String, action: @escaping () -> Void) -> NSButton {
        let button = RouteButton(title: title, target: nil, action: nil)
        button.setAccessibilityLabel(label)
        button.target = button
        button.action = #selector(RouteButton.invoke)
        button.handler = action
        return button
    }

    private func addRow(_ title: String, detail: String, path: String, actions: [NSControl]) {
        let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: path))
        icon.imageScaling = .scaleProportionallyUpOrDown
        let name = NSTextField(labelWithString: title)
        name.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let description = NSTextField(labelWithString: detail)
        description.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        description.textColor = .secondaryLabelColor
        for field in [name, description] {
            field.lineBreakMode = .byTruncatingTail
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let labels = NSStackView(views: [name, description])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2
        let buttons = NSStackView(views: actions)
        buttons.alignment = .centerY
        buttons.spacing = 8
        buttons.setContentHuggingPriority(.required, for: .horizontal)
        buttons.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = NSView()
        for view in [icon, labels, buttons] {
            view.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(view)
        }
        rows.addArrangedSubview(row)
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalTo: rows.widthAnchor),
            icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 4),
            icon.topAnchor.constraint(equalTo: row.topAnchor, constant: 10),
            icon.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -10),
            icon.widthAnchor.constraint(equalToConstant: 32),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor),
            labels.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            labels.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            labels.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor, constant: -12),
            buttons.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -8),
            buttons.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        let separator = NSBox()
        separator.boxType = .separator
        rows.addArrangedSubview(separator)
        separator.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        controls.append(contentsOf: actions)
    }

    @objc private func addApp() {
        guard let window else { return }
        let picker = NSOpenPanel()
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        picker.allowedContentTypes = [.applicationBundle]
        picker.message = "Choose an Electron app to add to the shield menu."
        picker.prompt = "Add"
        picker.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let app = picker.url else { return }
            self?.change(["apps", "add", app.path], message: "Choose a route on the new row, then click the app icon in the shield menu.")
        }
    }

    private func change(_ command: [String], message: String) {
        setBusy(true)
        run(command) { [self] code, output in
            if code == 0 {
                load(message: message)
            } else {
                load()
                showError(output)
            }
        }
    }

    private func launch(_ command: [String]) {
        run(command) { [weak self] code, output in
            if code != 0 { self?.showError(output) }
        }
    }

    private func showError(_ message: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Amnezia could not complete the action"
        alert.informativeText = message
        alert.beginSheetModal(for: window)
    }

    private func setBusy(_ value: Bool, available: Bool = true) {
        busy = value
        addButton.isEnabled = !value && available
        for control in controls {
            control.isEnabled = !value
        }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class RouteSwitch: NSSwitch {
    var handler: ((Bool) -> Void)?
    @objc func invoke() { handler?(state == .on) }
}

private final class RoutePicker: NSPopUpButton {
    var handler: ((Int) -> Void)?
    @objc func invoke() { handler?(indexOfSelectedItem) }
}

private final class RouteButton: NSButton {
    var handler: (() -> Void)?
    @objc func invoke() { handler?() }
}
