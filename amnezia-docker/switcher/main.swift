import Cocoa

enum LaunchPreference: String, CaseIterable {
    case system, docker

    var alternate: Self { self == .system ? .docker : .system }

    var title: String {
        switch self {
        case .system: return "Default"
        case .docker: return "Docker Amnezia"
        }
    }
}

enum AppLaunch {
    case chrome, chromeDefault, telegram, managed(AppRoute), electronDefault(AppRoute)

    private var preferenceKey: String? {
        switch self {
        case .chrome: return "launch-route.chrome"
        case .managed(let app) where app.kind == "electron": return "launch-route.electron.\(app.id)"
        default: return nil
        }
    }

    var preference: LaunchPreference {
        get {
            guard let key = preferenceKey, let saved = UserDefaults.standard.string(forKey: key) else { return .docker }
            return LaunchPreference(rawValue: saved) ?? .docker
        }
        nonmutating set {
            guard let key = preferenceKey else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }

    func preferredLaunch(alternateChromeRoute: Bool = false) -> Self {
        switch self {
        case .chrome:
            let route = alternateChromeRoute ? preference.alternate : preference
            return route == .system ? .chromeDefault : .chrome
        case .managed(let app) where preference == .system:
            return .electronDefault(app)
        default: return self
        }
    }

    var name: String {
        switch self {
        case .chrome, .chromeDefault: return "Chrome"
        case .telegram: return "Telegram"
        case .managed(let app), .electronDefault(let app): return app.name
        }
    }

    var path: String {
        switch self {
        case .chrome, .chromeDefault: return "/Applications/Google Chrome.app"
        case .telegram: return "/Applications/Telegram.app"
        case .managed(let app), .electronDefault(let app): return app.path
        }
    }

    var isInstalled: Bool {
        FileManager.default.fileExists(atPath: path)
    }

    var help: String {
        switch self {
        case .chrome: return "Open Chrome via Docker Amnezia"
        case .chromeDefault, .electronDefault: return "Open \(name) using macOS routing"
        case .telegram: return "Open Telegram with its saved proxy settings"
        case .managed: return "Open \(name) via Amnezia"
        }
    }

    var arguments: [String] {
        switch self {
        case .chrome: return ["open-chrome"]
        case .chromeDefault: return ["open-chrome-default"]
        case .telegram: return ["open-telegram"]
        case .managed(let app): return ["apps", "open", app.id]
        case .electronDefault(let app): return ["apps", "open-default", app.id]
        }
    }

    var route: String? {
        switch self {
        case .chromeDefault, .electronDefault: return nil
        case .managed(let app) where app.kind == "claude" || app.kind == "cursor": return "guard"
        default: return "docker"
        }
    }

    var nativeOption: (arguments: [String], explanation: String)? {
        switch self {
        case .chrome:
            return (AppLaunch.chromeDefault.arguments, "Keep Native to open your regular Chrome profile using macOS network routes.")
        case .telegram:
            return (arguments, "Keep Native to open Telegram. If its Docker SOCKS5 proxy is enabled, turn it off in Telegram to use macOS network routes.")
        case .chromeDefault, .managed, .electronDefault:
            return nil
        }
    }
}

final class Switcher: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum Mode: Int {
        case off, docker, native

        var command: String {
            switch self {
            case .off: return "off"
            case .docker: return "connect"
            case .native: return "open-native"
            }
        }
    }

    private static let nativeConnectedExitCode: Int32 = 20

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let statusLine = NSMenuItem(title: "Checking…", action: nil, keyEquivalent: "")
    private let guardLine = NSMenuItem(title: "App guard: Checking…", action: nil, keyEquivalent: "")
    private let shortcutItem = NSMenuItem()
    private let timeZoneItem = NSMenuItem(title: "VPN Time Zone…", action: #selector(showTimeZoneSettings),
                                           keyEquivalent: "")
    private let modeControl = NSSegmentedControl(labels: ["Off", "Docker", "Native"],
                                                 trackingMode: .selectOne, target: nil, action: nil)
    private var controls: [NSMenuItem] = []
    private var availableApps: [AppRoute] = []
    private var shortcuts: [AppLaunch] = []
    private var shortcutButtons: [NSButton] = []
    private var timeZoneAppPaths: Set<String> = []
    private var busy = false
    private var checkingStatus = false
    private var actionRevision = 0
    private var awaitingNativeConnection = false
    private var timer: Timer?
    private lazy var appsWindow = AppsWindow(run: { [weak self] arguments, completion in
        self?.run(arguments, completion: completion)
    }, openApp: { [weak self] app in
        self?.openApp(app)
    }, onPreferenceChanged: { [weak self] in
        guard let self else { return }
        updateShortcuts(availableApps)
    }, onRoutesLoaded: { [weak self] apps in
        self?.updateShortcuts(apps)
    })

    private let script = Bundle.main.url(forResource: "control-path", withExtension: "txt")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }?
        .trimmingCharacters(in: .newlines)

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        guardLine.isEnabled = false
        menu.addItem(guardLine)
        menu.addItem(makeModeItem())
        menu.addItem(.separator())
        menu.addItem(shortcutItem)
        updateShortcuts([])
        menu.addItem(.separator())
        let apps = NSMenuItem(title: "Apps via Amnezia…", action: #selector(showApps), keyEquivalent: "")
        apps.target = self
        menu.addItem(apps)
        timeZoneItem.target = self
        menu.addItem(timeZoneItem)
        controls.append(timeZoneItem)
        menuNeedsUpdate(menu)
        add("Refresh Status", command: "status", to: menu)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Switcher", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        statusItem.menu = menu

        run(["apps", "list"]) { [weak self] code, output in
            if code == 0, let apps = try? JSONDecoder().decode([AppRoute].self, from: Data(output.utf8)) {
                self?.updateShortcuts(apps)
            }
        }
        showStatus(docker: "Checking…", native: "Checking…", guardStatus: "Checking…")
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let files = FileManager.default
        let helperInstalled = files.fileExists(
            atPath: "/Library/LaunchDaemons/local.amnezia-switcher.claude-timezone.plist"
        )
        timeZoneItem.isHidden = !helperInstalled
        guard helperInstalled else {
            updateTimeZoneBadges([])
            return
        }

        let config = files.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Amnezia Switcher/vpn-timezone.json")
        guard let settings = try? config.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              settings.isRegularFile == true, let fileSize = settings.fileSize, fileSize <= 65536,
              let data = try? Data(contentsOf: config),
              let selection = try? JSONDecoder().decode(TimeZoneSettings.self, from: data) else {
            updateTimeZoneBadges([])
            return
        }
        updateTimeZoneBadges(selection.enabled ? Set(selection.apps.map(\.path)) : [])
    }

    private func updateTimeZoneBadges(_ paths: Set<String>) {
        guard timeZoneAppPaths != paths else { return }
        timeZoneAppPaths = paths
        updateShortcuts(availableApps)
    }

    @objc private func showTimeZoneSettings() {
        guard !busy else { return }
        run(["timezone", "settings"]) { [self] code, output in
            guard code == 0 else { showError(output); return }
            guard var settings = try? JSONDecoder().decode(TimeZoneSettings.self, from: Data(output.utf8)) else {
                showError("Could not read the VPN time-zone settings.")
                return
            }
            NSApp.activate(ignoringOtherApps: true)
            guard settings.edit() else { return }
            do {
                let data = try JSONEncoder().encode(settings)
                run(["timezone", "save", String(decoding: data, as: UTF8.self)]) { [self] code, output in
                    if code != 0 { showError(output) }
                }
            } catch {
                showError(error.localizedDescription)
            }
        }
    }

    @objc private func showApps() {
        appsWindow.open()
    }

    private func updateShortcuts(_ apps: [AppRoute]) {
        availableApps = apps
        shortcuts = ([.chrome, .telegram] + apps.filter(\.enabled).map(AppLaunch.managed))
            .filter(\.isInstalled)
        shortcutItem.isHidden = shortcuts.isEmpty

        let columns = 5
        let tileWidth: CGFloat = 58
        let tileHeight: CGFloat = 53
        let rowCount = (shortcuts.count + columns - 1) / columns
        let view = NSView(frame: NSRect(x: 0, y: 0, width: tileWidth * CGFloat(columns) + 24,
                                        height: tileHeight * CGFloat(rowCount) + 8))
        view.autoresizingMask = [.width]
        shortcutButtons = shortcuts.enumerated().map { index, shortcut in
            let path = URL(fileURLWithPath: shortcut.path).resolvingSymlinksInPath().path
            let switchesTimeZone = timeZoneAppPaths.contains(path)
            let icon = shortcutIcon(for: shortcut.path, switchesTimeZone: switchesTimeZone)
            let button = NSButton(title: shortcut.name, image: icon, target: self,
                                  action: #selector(openShortcut(_:)))
            button.imagePosition = .imageAbove
            button.bezelStyle = .regularSquare
            button.showsBorderOnlyWhileMouseInside = true
            button.font = .systemFont(ofSize: 10)
            (button.cell as? NSButtonCell)?.lineBreakMode = .byTruncatingTail
            var hint = shortcut.preferredLaunch().help + "."
            if case .chrome = shortcut {
                hint += " Option-click for \(shortcut.preference.alternate.title)."
            }
            if switchesTimeZone { hint += " Uses the configured VPN time zone." }
            button.toolTip = hint
            button.setAccessibilityLabel(hint)
            button.tag = index
            button.isEnabled = !busy
            button.frame = NSRect(x: 12 + tileWidth * CGFloat(index % columns),
                                  y: 4 + tileHeight * CGFloat(rowCount - 1 - index / columns),
                                  width: tileWidth, height: tileHeight)
            view.addSubview(button)
            return button
        }
        shortcutItem.view = view
    }

    @objc private func openShortcut(_ sender: NSButton) {
        guard !busy, shortcuts.indices.contains(sender.tag) else { return }
        let alternate = NSEvent.modifierFlags.contains(.option)
        statusItem.menu?.cancelTracking()
        openApp(shortcuts[sender.tag], alternateChromeRoute: alternate)
    }

    private func openApp(_ shortcut: AppLaunch, alternateChromeRoute: Bool = false) {
        guard !busy else { return }
        let app = shortcut.preferredLaunch(alternateChromeRoute: alternateChromeRoute)
        guard app.isInstalled else {
            showError("Install \(app.name) before opening it through Amnezia.")
            return
        }
        beginAction("Preparing to open \(app.name)…")
        guard let route = app.route else {
            launchApp(app.arguments)
            return
        }
        run(["prepare-app", route]) { [self] code, output in
            switch code {
            case 0:
                launchApp(app.arguments)
            case Self.nativeConnectedExitCode:
                chooseRoute(for: app)
            default:
                endAction(code: code, output: output)
            }
        }
    }

    private func chooseRoute(for app: AppLaunch) {
        let alert = NSAlert()
        alert.messageText = "Native Amnezia is connected"
        let native = app.nativeOption
        if let native {
            alert.informativeText = native.explanation + " Switching to Docker disconnects Native Amnezia."
            alert.addButton(withTitle: "Keep Native")
        } else {
            alert.informativeText = "To open \(app.name) on its configured proxy, switch to Docker. This disconnects Native Amnezia."
        }
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        let docker = alert.addButton(withTitle: "Switch to Docker")
        docker.hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()

        if response == (native == nil ? .alertSecondButtonReturn : .alertThirdButtonReturn) {
            statusLine.title = "Starting Docker Amnezia…"
            run([Mode.docker.command]) { [self] code, output in
                awaitingNativeConnection = false
                if code == 0 {
                    launchApp(app.arguments)
                } else {
                    endAction(code: code, output: output)
                }
            }
        } else if let native, response == .alertFirstButtonReturn {
            launchApp(native.arguments)
        } else {
            endAction(code: 0, output: "")
        }
    }

    private func launchApp(_ arguments: [String]) {
        run(arguments) { [self] code, output in
            endAction(code: code, output: output)
        }
    }

    private func makeModeItem() -> NSMenuItem {
        let item = NSMenuItem()
        modeControl.target = self
        modeControl.action = #selector(chooseMode(_:))
        modeControl.setAccessibilityLabel("Amnezia mode")
        modeControl.segmentDistribution = .fillEqually
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 265, height: 36))
        modeControl.frame = row.bounds.insetBy(dx: 12, dy: 4)
        modeControl.autoresizingMask = [.width]
        row.autoresizingMask = [.width]
        row.addSubview(modeControl)
        item.view = row
        return item
    }

    @objc private func chooseMode(_ sender: NSSegmentedControl) {
        guard !busy, let mode = Mode(rawValue: sender.selectedSegment) else { return }
        statusItem.menu?.cancelTracking()
        perform(mode.command)
    }

    private func add(_ title: String, command: String, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: #selector(choose(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = command
        menu.addItem(item)
        controls.append(item)
    }

    @objc private func choose(_ item: NSMenuItem) {
        guard let command = item.representedObject as? String, !busy else { return }
        if command == "status" {
            refresh()
        } else {
            perform(command)
        }
    }

    private func perform(_ command: String) {
        beginAction(command == Mode.native.command ? "Starting Native Amnezia…" : "Working…")
        run([command]) { code, output in
            if command == Mode.native.command {
                self.awaitingNativeConnection = code == 0
            } else if command == Mode.off.command || command == Mode.docker.command {
                self.awaitingNativeConnection = false
            }
            self.endAction(code: code, output: output)
        }
    }

    private func beginAction(_ title: String) {
        actionRevision += 1
        setBusy(true)
        statusLine.title = title
    }

    private func endAction(code: Int32, output: String) {
        setBusy(false)
        if code != 0 { showError(output) }
        refresh()
    }

    private func showError(_ output: String) {
        let alert = NSAlert()
        alert.messageText = "Amnezia could not complete the action"
        alert.informativeText = output.isEmpty ? "Check Docker Desktop and try again." : output
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func setBusy(_ value: Bool) {
        busy = value
        modeControl.isEnabled = !value
        controls.forEach { $0.isEnabled = !value }
        shortcutButtons.forEach { $0.isEnabled = !value }
    }

    private func refresh() {
        guard !busy, !checkingStatus else { return }
        checkingStatus = true
        let revision = actionRevision
        run(["menu-status", "--include-guard"]) { code, output in
            self.checkingStatus = false
            guard !self.busy, revision == self.actionRevision else {
                self.refresh()
                return
            }
            let lines = output.components(separatedBy: .newlines)
            guard code == 0, lines.count == 3 else {
                self.showStatus(docker: "Status unavailable", native: "Status unavailable", guardStatus: "Unavailable")
                return
            }
            self.showStatus(docker: lines[0], native: lines[1], guardStatus: lines[2])
        }
    }

    private func showStatus(docker: String, native: String, guardStatus: String) {
        let dockerRunning = docker == "Connected" || docker == "Tunnel unavailable"
        let nativeConnected = native == "Connected"
        if nativeConnected || dockerRunning {
            awaitingNativeConnection = false
            modeControl.selectedSegment = nativeConnected ? Mode.native.rawValue : Mode.docker.rawValue
        } else if awaitingNativeConnection {
            modeControl.selectedSegment = Mode.native.rawValue
        } else {
            let disconnected = docker == "Disconnected" && native == "Disconnected"
            modeControl.selectedSegment = disconnected ? Mode.off.rawValue : -1
        }
        let nativeStatus = awaitingNativeConnection && native == "Disconnected" ? "Connect in AmneziaVPN…" : native
        statusLine.title = "Docker: \(docker) · Native: \(nativeStatus)"
        guardLine.title = "App guard: \(guardStatus)"

        let color: NSColor? = nativeConnected ? .systemOrange : nil
        let activeColor = color ?? (docker == "Connected" ? .systemGreen : nil)
        statusItem.button?.image = shieldImage(color: activeColor, description: statusLine.title)
        statusItem.button?.toolTip = statusLine.title
        statusItem.button?.setAccessibilityLabel(statusLine.title)
    }

    private func run(_ arguments: [String], completion: @escaping (Int32, String) -> Void) {
        guard let script else {
            completion(1, "Reinstall the switcher to link its control script.")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [script] + arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            let result: (Int32, String)
            do {
                try process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                result = (process.terminationStatus, output)
            } catch {
                result = (1, error.localizedDescription)
            }
            DispatchQueue.main.async {
                completion(result.0, result.1)
            }
        }
    }
}

private func shortcutIcon(for path: String, switchesTimeZone: Bool) -> NSImage {
    let appIcon = NSWorkspace.shared.icon(forFile: path)
    let icon = appIcon.copy() as? NSImage ?? appIcon
    icon.size = NSSize(width: 29, height: 29)
    guard switchesTimeZone, let clock = NSImage(systemSymbolName: "clock.fill", accessibilityDescription: nil) else {
        return icon
    }
    let badge = NSImage(size: NSSize(width: 13, height: 13), flipped: false) { rect in
        clock.draw(in: rect.insetBy(dx: 1, dy: 1))
        NSColor.systemBlue.setFill()
        rect.fill(using: .sourceIn)
        return true
    }
    return NSImage(size: icon.size, flipped: false) { rect in
        icon.draw(in: rect)
        let corner = NSRect(x: rect.maxX - 13, y: rect.maxY - 13, width: 13, height: 13)
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath(ovalIn: corner).fill()
        badge.draw(in: corner)
        return true
    }
}

private func shieldImage(color: NSColor?, description: String) -> NSImage? {
    let symbol = color == nil ? "lock.shield" : "lock.shield.fill"
    let image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
    if #available(macOS 12.0, *), let color,
       let colored = image?.withSymbolConfiguration(.init(paletteColors: [color])) {
        colored.isTemplate = false
        return colored
    }
    image?.isTemplate = true
    return image
}

let app = NSApplication.shared
let delegate = Switcher()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
