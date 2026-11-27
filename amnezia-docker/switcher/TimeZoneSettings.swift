import Cocoa
import UniformTypeIdentifiers

struct TimeZoneSettings: Codable {
    struct App: Codable {
        let name: String
        let path: String
    }

    var zone: String
    var enabled: Bool
    var apps: [App]

    mutating func edit() -> Bool {
        let zoneField = NSComboBox()
        zoneField.addItems(withObjectValues: TimeZone.knownTimeZoneIdentifiers)
        zoneField.completes = true
        zoneField.stringValue = zone
        let enabledButton = NSButton(checkboxWithTitle: "Switch while a selected app is open", target: nil, action: nil)
        enabledButton.state = enabled ? .on : .off
        let appsLabel = NSTextField(wrappingLabelWithString: "")
        appsLabel.maximumNumberOfLines = 3
        let form = NSStackView(views: [NSTextField(labelWithString: "VPN time zone"), zoneField, enabledButton, appsLabel])
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 8
        form.frame = NSRect(x: 0, y: 0, width: 350, height: 137)
        zoneField.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true
        appsLabel.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true

        let dialog = NSAlert()
        dialog.messageText = "VPN Time Zone"
        dialog.informativeText = "macOS restores your previous time zone after the last selected app quits."
        dialog.accessoryView = form
        dialog.addButton(withTitle: "Save")
        dialog.addButton(withTitle: "Choose Apps…").keyEquivalent = ""
        dialog.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"

        while true {
            appsLabel.stringValue = apps.isEmpty ? "No apps selected" : apps.map(\.name).joined(separator: ", ")
            switch dialog.runModal() {
            case .alertFirstButtonReturn:
                enabled = enabledButton.state == .on
                zone = zoneField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                return true
            case .alertSecondButtonReturn:
                let picker = NSOpenPanel()
                picker.directoryURL = URL(fileURLWithPath: "/Applications")
                picker.allowedContentTypes = [.applicationBundle]
                picker.allowsMultipleSelection = true
                picker.prompt = "Use Selected Apps"
                picker.message = "Choose the apps that should use this time zone. This replaces the current selection."
                if picker.runModal() == .OK {
                    apps = picker.urls.map { App(name: $0.deletingPathExtension().lastPathComponent, path: $0.path) }
                }
            default:
                return false
            }
        }
    }
}
