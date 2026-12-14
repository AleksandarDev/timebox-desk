import AppKit
import ServiceManagement

struct QuietHours {
    let enabled: Bool
    let start: Int
    let end: Int
    let level: Int

    init(enabled: Bool, start: Int, end: Int, level: Int) {
        self.enabled = enabled
        self.start = min(1439, max(0, start))
        self.end = min(1439, max(0, end))
        self.level = min(100, max(5, level))
    }

    init(settings: UserDefaults) {
        self.init(enabled: settings.bool(forKey: "quietHours.enabled"),
                  start: settings.object(forKey: "quietHours.start") as? Int ?? 22 * 60,
                  end: settings.object(forKey: "quietHours.end") as? Int ?? 7 * 60,
                  level: settings.object(forKey: "quietHours.level") as? Int ?? 10)
    }

    func isActive(at minute: Int) -> Bool {
        guard enabled, start != end else { return false }
        return start < end ? start <= minute && minute < end : start <= minute || minute < end
    }

    func brightness(_ normal: Int, at date: Date, calendar: Calendar = .current) -> Int {
        let time = calendar.dateComponents([.hour, .minute], from: date)
        let minute = (time.hour ?? 0) * 60 + (time.minute ?? 0)
        return isActive(at: minute) ? min(level, normal) : normal
    }
}

final class PreferencesPanel: NSObject {
    private let defaults: UserDefaults
    private let didChange: () -> Void
    private let copyDiagnostics: () -> Bool
    private let login = NSButton(checkboxWithTitle: "Launch at login", target: nil, action: nil)
    private let loginStatus = NSTextField(wrappingLabelWithString: "")
    private let loginSettings = NSButton(title: "Open Login Items…", target: nil, action: nil)
    private let quiet = NSButton(checkboxWithTitle: "Dim during quiet hours", target: nil, action: nil)
    private let start = NSDatePicker()
    private let end = NSDatePicker()
    private let dim = NSSlider(value: 10, minValue: 5, maxValue: 100, target: nil, action: nil)
    private let dimLabel = NSTextField(labelWithString: "10%")
    private let completionCheckmark = NSButton(checkboxWithTitle: "Show a checkmark when a thread finishes", target: nil, action: nil)
    private let diagnosticsButton = NSButton(title: "Copy Diagnostics", target: nil, action: nil)
    private var panel: NSPanel?

    init(defaults: UserDefaults, didChange: @escaping () -> Void, copyDiagnostics: @escaping () -> Bool) {
        self.defaults = defaults
        self.didChange = didChange
        self.copyDiagnostics = copyDiagnostics
    }

    var completionCheckmarkEnabled: Bool {
        defaults.object(forKey: "completionCheckmark.enabled") as? Bool ?? true
    }

    func show() {
        if panel == nil { createPanel() }
        refreshLogin()
        refreshQuiet()
        completionCheckmark.state = completionCheckmarkEnabled ? .on : .off
        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func createPanel() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 365, height: 306),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Timebox Desk Settings"
        panel.isReleasedWhenClosed = false
        panel.center()
        self.panel = panel

        login.target = self
        login.action = #selector(toggleLogin)
        loginStatus.font = .systemFont(ofSize: 11)
        loginStatus.textColor = .secondaryLabelColor
        loginSettings.target = self
        loginSettings.action = #selector(openLoginSettings)

        quiet.target = self
        quiet.action = #selector(quietChanged)
        for (picker, label) in [(start, "Quiet hours start"), (end, "Quiet hours end")] {
            picker.datePickerStyle = .textFieldAndStepper
            picker.datePickerElements = [.hourMinute]
            picker.target = self
            picker.action = #selector(quietChanged)
            picker.setAccessibilityLabel(label)
        }
        dim.target = self
        dim.action = #selector(quietChanged)
        dim.widthAnchor.constraint(equalToConstant: 140).isActive = true
        dim.setAccessibilityLabel("Quiet hours brightness")
        dimLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        completionCheckmark.target = self
        completionCheckmark.action = #selector(completionSettingChanged)
        diagnosticsButton.target = self
        diagnosticsButton.action = #selector(copySupportReport)

        let times = row([NSTextField(labelWithString: "From"), start,
                         NSTextField(labelWithString: "to"), end])
        let level = row([NSTextField(labelWithString: "Brightness"), dim, dimLabel])
        let divider = NSBox()
        divider.boxType = .separator
        let displayDivider = NSBox()
        displayDivider.boxType = .separator
        let diagnosticsDivider = NSBox()
        diagnosticsDivider.boxType = .separator
        let stack = NSStackView(views: [login, loginStatus, loginSettings, divider, quiet, times, level,
                                        displayDivider, completionCheckmark, diagnosticsDivider, diagnosticsButton])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        let view = NSView()
        panel.contentView = view
        view.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 22),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -22),
            loginStatus.widthAnchor.constraint(equalTo: stack.widthAnchor),
            divider.widthAnchor.constraint(equalTo: stack.widthAnchor),
            displayDivider.widthAnchor.constraint(equalTo: stack.widthAnchor),
            diagnosticsDivider.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private func refreshLogin() {
        let status = SMAppService.mainApp.status
        login.state = status == .enabled || status == .requiresApproval ? .on : .off
        switch status {
        case .enabled: loginStatus.stringValue = "Enabled in macOS Login Items."
        case .requiresApproval: loginStatus.stringValue = "Approve Timebox Desk in macOS Login Items."
        case .notFound: loginStatus.stringValue = "Open Timebox Desk from its app bundle to register it."
        default: loginStatus.stringValue = "Start Timebox Desk when you sign in to this Mac."
        }
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if login.state == .on {
                if service.status != .enabled && service.status != .requiresApproval { try service.register() }
            } else if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
            }
            refreshLogin()
        } catch {
            refreshLogin()
            loginStatus.stringValue = error.localizedDescription
        }
    }

    @objc private func openLoginSettings() { SMAppService.openSystemSettingsLoginItems() }

    @objc private func completionSettingChanged() {
        defaults.set(completionCheckmark.state == .on, forKey: "completionCheckmark.enabled")
    }

    @objc private func copySupportReport() {
        guard copyDiagnostics() else { return }
        diagnosticsButton.title = "Copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.diagnosticsButton.title = "Copy Diagnostics"
        }
    }

    private func refreshQuiet() {
        let schedule = QuietHours(settings: defaults)
        quiet.state = schedule.enabled ? .on : .off
        start.dateValue = date(for: schedule.start)
        end.dateValue = date(for: schedule.end)
        dim.integerValue = schedule.level
        refreshQuietControls()
    }

    @objc private func quietChanged() {
        defaults.set(quiet.state == .on, forKey: "quietHours.enabled")
        defaults.set(minute(for: start.dateValue), forKey: "quietHours.start")
        defaults.set(minute(for: end.dateValue), forKey: "quietHours.end")
        defaults.set(dim.integerValue, forKey: "quietHours.level")
        refreshQuietControls()
        didChange()
    }

    private func refreshQuietControls() {
        for control in [start, end, dim] as [NSControl] { control.isEnabled = quiet.state == .on }
        dimLabel.stringValue = "\(dim.integerValue)%"
    }

    private func minute(for date: Date) -> Int {
        let time = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (time.hour ?? 0) * 60 + (time.minute ?? 0)
    }

    private func date(for minute: Int) -> Date {
        Calendar.current.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Date()) ?? Date()
    }
}
