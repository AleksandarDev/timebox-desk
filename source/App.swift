import AppKit
import CoreServices
import OSLog
import UniformTypeIdentifiers

private final class MatrixView: NSView {
    var framePixels = PixelFrame.dashboard(nil) {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0.045, green: 0.055, blue: 0.078, alpha: 1).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 20, yRadius: 20).fill()
        let rim = NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 3), xRadius: 17, yRadius: 17)
        NSColor.white.withAlphaComponent(0.10).setStroke()
        rim.lineWidth = 1
        rim.stroke()
        let inset: CGFloat = 19
        let spacing = (bounds.width - 2 * inset) / 16
        for y in 0..<16 {
            for x in 0..<16 {
                let pixel = framePixels[x, y]
                let color = pixel == .black
                    ? NSColor(srgbRed: 0.095, green: 0.115, blue: 0.142, alpha: 1)
                    : pixel.color
                color.setFill()
                let rect = NSRect(x: inset + CGFloat(x) * spacing + 1,
                                  y: inset + CGFloat(y) * spacing + 1,
                                  width: spacing - 2, height: spacing - 2)
                NSBezierPath(roundedRect: rect, xRadius: 1.6, yRadius: 1.6).fill()
            }
        }
    }
}

private final class DeskPanel: NSView {
    init(_ content: NSView) {
        super.init(frame: .zero)
        addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 15),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -15)
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let surface = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 14, yRadius: 14)
        NSColor.controlBackgroundColor.withAlphaComponent(0.55).setFill()
        surface.fill()
        NSColor.separatorColor.withAlphaComponent(0.25).setStroke()
        surface.lineWidth = 1
        surface.stroke()
    }
}

final class DeskApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private enum Output: Equatable {
        case brightness(Int)
        case frame(PixelFrame)

        var payload: [UInt8] {
            switch self {
            case .brightness(let amount): return [0x74, UInt8(amount)]
            case .frame(let pixels): return TimeboxProtocol.imagePayload(pixels)
            }
        }
    }

    private let logger = Logger(subsystem: "local.timeboxdesk", category: "display")
    private let settings: UserDefaults
    private let t3Queue = DispatchQueue(label: "local.timeboxdesk.t3", qos: .utility)
    private let bluetoothQueue = DispatchQueue(label: "local.timeboxdesk.paired", qos: .userInitiated)
    private let sources: DesktopSources
    private let connectOnLaunch: Bool
    private let startInMenuBar: Bool
    private let makeLink: (String, UUID?) -> DisplayLink
    private var timer: Timer?
    private var reading = false
    private var counts: ThreadCounts?
    private var feed = FeedState()
    private var mode: FeedMode
    private var enabledSources: Set<ThreadSource>
    private var slideSource: ThreadSource?
    private var nextSlideAt = Date.distantFuture
    private var displayMenu: DisplayMenu!
    private lazy var preferences = PreferencesPanel(
        defaults: settings,
        didChange: { [weak self] in self?.updateDashboard() },
        copyDiagnostics: { [weak self] in self?.copyDiagnostics() ?? false }
    )
    private var pulseTimer: Timer?
    private var pulseCountdown = 0
    private var completionTimer: Timer?
    private var completionQueued = false
    private var image: PixelFrame?
    private var link: DisplayLink?
    private var connectionDevice: String?
    private var connectionStatus = ConnectionStatus.disconnected
    private var reconnectTimer: Timer?
    private var retryDelay: TimeInterval = 3
    private var sleeping = false
    private var powerObservers: [NSObjectProtocol] = []
    private var outbox: Output?
    private var lastFrame: PixelFrame?
    private var lastBrightness: Int?
    private var debounceBrightness: DispatchWorkItem?
    private var brightness: Int

    private var window: NSWindow!
    private let matrix = MatrixView()
    private let status = NSTextField(labelWithString: "")
    private let connectionMarker = NSImageView()
    private let connectionGuidance = NSTextField(wrappingLabelWithString: "")
    private let connectionAction = NSButton()
    private let sourceStatus = NSTextField(wrappingLabelWithString: "")
    private let feedStatusLabels = ThreadSource.allCases.map { _ in NSTextField(wrappingLabelWithString: "") }
    private let feedHelpButtons = ThreadSource.allCases.map { _ in NSButton() }
    private let displayMode = NSSegmentedControl(labels: ScreenMode.allCases.map(\.title), trackingMode: .selectOne,
                                                 target: nil, action: nil)
    private let deviceMenu = NSPopUpButton()
    private let sourceMenu = NSPopUpButton()
    private let connectButton = NSButton(title: "Connect", target: nil, action: nil)
    private let refreshButton = NSButton(title: "Refresh", target: nil, action: nil)
    private let brightnessSlider = NSSlider(value: 45, minValue: 5, maxValue: 100, target: nil, action: nil)
    private let brightnessText = NSTextField(labelWithString: "")
    private let values = (0..<3).map { _ in NSTextField(labelWithString: "–") }
    private let attentionLabel = NSTextField(labelWithString: "Needs attention")

    init(sources: DesktopSources, connectOnLaunch: Bool, startInMenuBar: Bool = false,
         defaults: UserDefaults = .standard,
         makeLink: @escaping (String, UUID?) -> DisplayLink = { device, peripheralID in
             if device == "ble" { return LowEnergyLink(rememberedID: peripheralID) }
             return ClassicLink(address: device)
         }) {
        settings = defaults
        self.sources = sources
        self.connectOnLaunch = connectOnLaunch
        self.startInMenuBar = startInMenuBar
        self.makeLink = makeLink
        let enabled = Set(ThreadSource.enabled(in: defaults))
        enabledSources = enabled
        let savedMode = defaults.string(forKey: "feedMode").flatMap(FeedMode.init) ?? .combined
        mode = savedMode.source.map { !enabled.contains($0) } == true ? .combined : savedMode
        brightness = defaults.object(forKey: "brightness") as? Int ?? 45
        brightness = min(100, max(5, brightness))
        image = defaults.data(forKey: "displayImage").flatMap { PixelFrame(rgbData: $0) }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        createMenu()
        createWindow()
        populateDevices([])
        if let remembered = settings.string(forKey: "device") { selectDevice(remembered) }
        observePowerChanges()
        for source in orderedSources { feed.enable(source, at: Date()) }
        resetSlideshow()
        updateDashboard()
        readCounts()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.tick() }
        let launchEvent = NSAppleEventManager.shared().currentAppleEvent
        let loginLaunch = launchEvent?.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) != nil
            || launchEvent?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == AEKeyword(keyAELaunchedAsLogInItem)
        if startInMenuBar || loginLaunch { NSApp.setActivationPolicy(.accessory) }
        else { showWindow() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.restoreConnection()
        }
    }

    private func restoreConnection() {
        guard connectionDevice == nil else { return }
        if let remembered = settings.string(forKey: "device"),
           settings.object(forKey: "autoConnectTimebox") as? Bool != false {
            requestConnection(to: remembered)
        } else if connectOnLaunch {
            requestConnection(to: selectedDevice)
        }
    }

    private func observePowerChanges() {
        let center = NSWorkspace.shared.notificationCenter
        powerObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                self?.prepareForSleep()
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.resumeAfterSleep()
            }
        ]
    }

    private func prepareForSleep() {
        sleeping = true
        cancelReconnect()
        releaseLink()
        stopPulse()
        stopCheckmark()
        completionQueued = false
        if connectionDevice != nil { connectionStatus = .sleeping }
        updateDashboard()
    }

    private func resumeAfterSleep() {
        sleeping = false
        if let device = connectionDevice { requestConnection(to: device) }
        tick()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        logger.info("Window closed; continuing in the menu bar")
    }

    func applicationWillTerminate(_ notification: Notification) {
        let center = NSWorkspace.shared.notificationCenter
        for token in powerObservers { center.removeObserver(token) }
        powerObservers.removeAll()
        timer?.invalidate()
        cancelReconnect()
        stopPulse()
        stopCheckmark()
        releaseLink()
    }

    private func createMenu() {
        displayMenu = DisplayMenu(
            showWindow: { [weak self] in self?.showWindow() },
            showSettings: { [weak self] in self?.showPreferences() },
            chooseImage: { [weak self] in self?.chooseImage() },
            previewCheckmark: { [weak self] in self?.previewCheckmark() },
            selectScreen: { [weak self] in self?.selectScreen($0) },
            selectFeed: { [weak self] in self?.selectMode($0) },
            toggleSource: { [weak self] in self?.toggleSource($0) },
            reconnect: { [weak self] in self?.reconnect() },
            recoverConnection: { [weak self] in self?.recoverConnection($0) },
            troubleshootFeed: { [weak self] in self?.showFeedHelp($0) }
        )
        let bar = NSMenu()
        let root = NSMenuItem()
        let menu = NSMenu()
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(showPreferences), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Timebox Desk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        root.submenu = menu
        bar.addItem(root)
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        let close = NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenu.addItem(close)
        fileItem.submenu = fileMenu
        bar.addItem(fileItem)
        let display = NSMenuItem()
        display.submenu = displayMenu.applicationMenu
        bar.addItem(display)
        NSApp.mainMenu = bar
    }

    private func showWindow() {
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func showPreferences() { preferences.show() }

    private func createWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 746, height: 482),
                          styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.title = "Timebox Desk"
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = .clear
        window.isOpaque = false
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()

        let content = NSVisualEffectView()
        content.material = .hudWindow
        content.blendingMode = .behindWindow
        window.contentView = content

        matrix.heightAnchor.constraint(equalTo: matrix.widthAnchor).isActive = true
        matrix.setAccessibilityLabel("16 by 16 Timebox preview")

        let savedScreen = ScreenMode(rawValue: settings.integer(forKey: "screenMode")) ?? .counts
        displayMode.selectedSegment = image == nil ? ScreenMode.counts.rawValue : savedScreen.rawValue
        displayMode.target = self
        displayMode.action = #selector(modeChanged)
        displayMode.setEnabled(image != nil, forSegment: ScreenMode.image.rawValue)
        displayMode.setAccessibilityLabel("Display source")
        let openImage = button("Choose Image…", action: #selector(chooseImage))

        sourceMenu.setAccessibilityLabel("Thread feed")
        sourceMenu.target = self
        sourceMenu.action = #selector(modeSelectionChanged)
        populateFeedModes()
        let feedHeader = horizontal([sectionTitle("Feeds"), NSView(), sourceMenu], spacing: 8)

        attentionLabel.toolTip = "Unread results and threads waiting for your approval or input"
        let tiles = [
            countTile(NSTextField(labelWithString: "In progress"), color: .running, value: values[0]),
            countTile(attentionLabel, color: .attention, value: values[1]),
            countTile(NSTextField(labelWithString: "Done, unsettled"), color: .unsettled, value: values[2])
        ]
        let legend = horizontal(tiles, spacing: 12)
        legend.distribution = .fillEqually
        legend.alignment = .top
        sourceStatus.font = .systemFont(ofSize: 11, weight: .medium)
        sourceStatus.textColor = .secondaryLabelColor
        let rows = feedStatusLabels.enumerated().map { index, label in
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let help = feedHelpButtons[index]
            help.title = "Help…"
            help.bezelStyle = .rounded
            help.controlSize = .small
            help.target = self
            help.action = #selector(feedHelpClicked(_:))
            help.tag = index
            help.setAccessibilityLabel("Troubleshoot \(ThreadSource.allCases[index].title)")
            return horizontal([label, NSView(), help], spacing: 7)
        }
        let feedStatuses = vertical(rows, spacing: 6)
        pinWidths(rows, to: feedStatuses)
        let feedDivider = separator()
        let feedContent = vertical([feedHeader, legend, sourceStatus, feedDivider, feedStatuses], spacing: 11)
        pinWidths([feedHeader, legend, sourceStatus, feedDivider, feedStatuses], to: feedContent)

        deviceMenu.setAccessibilityLabel("Bluetooth connection")
        deviceMenu.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        deviceMenu.target = self
        deviceMenu.action = #selector(deviceChanged)
        refreshButton.target = self
        refreshButton.action = #selector(refreshClicked)
        refreshButton.toolTip = "Refresh paired Timeboxes"
        refreshButton.setAccessibilityLabel("Refresh paired Timeboxes")
        connectButton.target = self
        connectButton.action = #selector(toggleConnection)
        connectButton.bezelStyle = .rounded
        connectButton.keyEquivalent = "\r"
        let devices = horizontal([deviceMenu, refreshButton, NSView(), connectButton], spacing: 8)

        status.font = .systemFont(ofSize: 12, weight: .medium)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        connectionMarker.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
        connectionMarker.widthAnchor.constraint(equalToConstant: 9).isActive = true
        connectionMarker.heightAnchor.constraint(equalTo: connectionMarker.widthAnchor).isActive = true
        let connectionStatusRow = horizontal([connectionMarker, status], spacing: 7)
        connectionStatusRow.distribution = .fill
        connectionGuidance.font = .systemFont(ofSize: 11)
        connectionGuidance.textColor = .secondaryLabelColor
        connectionAction.target = self
        connectionAction.action = #selector(performConnectionAction)
        connectionAction.bezelStyle = .rounded
        connectionAction.controlSize = .small
        let connectionContent = vertical([sectionTitle("Timebox"), connectionStatusRow, devices,
                                          connectionGuidance, connectionAction], spacing: 6)
        pinWidths([connectionStatusRow, devices, connectionGuidance], to: connectionContent)

        brightnessSlider.target = self
        brightnessSlider.action = #selector(brightnessChanged)
        brightnessSlider.isContinuous = true
        brightnessSlider.integerValue = brightness
        brightnessSlider.setAccessibilityLabel("Timebox brightness")
        brightnessSlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        brightnessText.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        brightnessText.stringValue = "\(brightness)%"
        brightnessText.widthAnchor.constraint(equalToConstant: 38).isActive = true
        let brightnessLabel = NSTextField(labelWithString: "Brightness")
        brightnessLabel.font = .systemFont(ofSize: 12, weight: .medium)
        let brightnessRow = horizontal([brightnessLabel, brightnessSlider, brightnessText], spacing: 10)

        let previewDivider = separator()
        let preview = vertical([sectionTitle("Display preview"), matrix, displayMode, openImage, previewDivider, brightnessRow],
                               spacing: 11)
        pinWidths([matrix, displayMode, previewDivider, brightnessRow], to: preview)
        let left = DeskPanel(preview)
        left.widthAnchor.constraint(equalToConstant: 278).isActive = true

        let settingsButton = button("Settings…", action: #selector(showPreferences))
        let connectionPanel = DeskPanel(connectionContent)
        let feedPanel = DeskPanel(feedContent)
        let right = vertical([connectionPanel, feedPanel], spacing: 12)
        pinWidths([connectionPanel, feedPanel], to: right)
        for view in [left, right, settingsButton] {
            content.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        let belowTitleBar = (window.contentLayoutGuide as? NSLayoutGuide)?.topAnchor ?? content.safeAreaLayoutGuide.topAnchor
        let alignSettingsWithPreview = settingsButton.bottomAnchor.constraint(equalTo: left.bottomAnchor)
        alignSettingsWithPreview.priority = .defaultLow
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            left.topAnchor.constraint(equalTo: belowTitleBar, constant: 12),
            right.leadingAnchor.constraint(equalTo: left.trailingAnchor, constant: 16),
            right.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            right.topAnchor.constraint(equalTo: left.topAnchor),
            settingsButton.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            settingsButton.topAnchor.constraint(greaterThanOrEqualTo: right.bottomAnchor, constant: 12),
            settingsButton.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -16),
            alignSettingsWithPreview
        ])
    }

    private func sectionTitle(_ title: String) -> NSTextField {
        let field = NSTextField(labelWithString: title)
        field.font = .systemFont(ofSize: 14, weight: .semibold)
        return field
    }

    private func countTile(_ title: NSTextField, color: Pixel, value: NSTextField) -> NSStackView {
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.backgroundColor = color.color.cgColor
        dot.layer?.cornerRadius = 4
        dot.widthAnchor.constraint(equalToConstant: 7).isActive = true
        dot.heightAnchor.constraint(equalTo: dot.widthAnchor).isActive = true
        title.font = .systemFont(ofSize: 11, weight: .medium)
        title.textColor = .secondaryLabelColor
        value.font = .monospacedDigitSystemFont(ofSize: 26, weight: .semibold)
        value.setAccessibilityLabel(title.stringValue + " count")
        return vertical([horizontal([dot, title], spacing: 5), value], spacing: 3)
    }

    private func button(_ title: String, action: Selector) -> NSButton {
        NSButton(title: title, target: self, action: action)
    }

    private func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    private func horizontal(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        return stack
    }

    private func vertical(_ views: [NSView], spacing: CGFloat, alignment: NSLayoutConstraint.Attribute = .leading) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = alignment
        stack.distribution = .fill
        stack.spacing = spacing
        return stack
    }

    private func pinWidths(_ views: [NSView], to container: NSView) {
        for view in views { view.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true }
    }

    private var selectedDevice: String {
        deviceMenu.selectedItem?.representedObject as? String ?? "ble"
    }

    private func selectDevice(_ key: String) {
        if let index = deviceMenu.itemArray.firstIndex(where: { $0.representedObject as? String == key }) {
            deviceMenu.selectItem(at: index)
        }
    }

    private func populateDevices(_ devices: [ClassicLink.PairedDevice]) {
        let previous = selectedDevice
        deviceMenu.removeAllItems()
        deviceMenu.addItem(withTitle: "Bluetooth LE")
        deviceMenu.lastItem?.representedObject = "ble"
        for paired in devices {
            let item = NSMenuItem(title: paired.name, action: nil, keyEquivalent: "")
            item.representedObject = paired.address
            deviceMenu.menu?.addItem(item)
        }
        if let remembered = settings.string(forKey: "device"), remembered != "ble",
           !devices.contains(where: { $0.address == remembered }) {
            let item = NSMenuItem(title: "Remembered Timebox", action: nil, keyEquivalent: "")
            item.representedObject = remembered
            deviceMenu.menu?.addItem(item)
        }
        selectDevice(previous)
    }

    private func refreshDevices(completion: @escaping () -> Void) {
        guard refreshButton.isEnabled else { return }
        refreshButton.isEnabled = false
        bluetoothQueue.async { [weak self] in
            let devices = ClassicLink.pairedDevices()
            DispatchQueue.main.async {
                guard let self else { return }
                self.populateDevices(devices)
                self.refreshButton.isEnabled = true
                completion()
            }
        }
    }

    @objc private func refreshClicked() {
        refreshDevices {}
    }

    @objc private func deviceChanged() {
        if connectionDevice != nil { stopConnection() }
    }

    @objc private func performConnectionAction() {
        if let action = connectionStatus.issue?.action { recoverConnection(action) }
    }

    private func recoverConnection(_ action: ConnectionAction) {
        switch action {
        case .reconnect:
            reconnect()
        case .bluetoothSettings:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings")!)
        case .bluetoothPrivacy:
            let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth")!
            if !NSWorkspace.shared.open(pane) {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension")!)
            }
        }
    }

    @objc private func feedHelpClicked(_ sender: NSButton) {
        showFeedHelp(ThreadSource.allCases[sender.tag])
    }

    private func showFeedHelp(_ source: ThreadSource) {
        let health = feed.status(source, at: Date())
        guard let guidance = health.recoveryGuidance, window.attachedSheet == nil else { return }
        if !window.isVisible { showWindow() }
        let alert = NSAlert()
        alert.messageText = health.summary
        alert.informativeText = guidance
        alert.addButton(withTitle: health.state == .incompatible ? "Disable Feed" : "Refresh Feeds")
        alert.addButton(withTitle: "Done")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            if health.state == .incompatible {
                if self.enabledSources.contains(source) { self.toggleSource(source) }
            } else {
                self.readCounts()
            }
        }
    }

    private func copyDiagnostics() -> Bool {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let now = Date()
        let report = DeskDiagnostics.report(
            version: version + (build.map { " (\($0))" } ?? ""),
            os: ProcessInfo.processInfo.operatingSystemVersion,
            usingBLE: (connectionDevice ?? selectedDevice) == "ble",
            connection: connectionStatus, feeds: ThreadSource.allCases.map { feed.status($0, at: now) }
        )
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        return clipboard.setString(report, forType: .string)
    }

    @objc private func toggleConnection() {
        if connectionDevice == nil { requestConnection(to: selectedDevice) }
        else { stopConnection() }
    }

    private func reconnect() {
        requestConnection(to: connectionDevice ?? selectedDevice)
    }

    private func requestConnection(to device: String) {
        connectionDevice = device
        retryDelay = 3
        beginConnection()
    }

    private func stopConnection() {
        connectionDevice = nil
        cancelReconnect()
        settings.set(false, forKey: "autoConnectTimebox")
        releaseLink()
        connectButton.title = "Connect"
        connectionStatus = .disconnected
        updateDashboard()
    }

    private func releaseLink() {
        link?.onState = nil
        link?.onSent = nil
        link?.disconnect()
        link = nil
        outbox = nil
        lastFrame = nil
        lastBrightness = nil
    }

    private func beginConnection() {
        cancelReconnect()
        guard !sleeping, let key = connectionDevice else { return }
        releaseLink()
        let peripheralID = settings.string(forKey: "blePeripheralID").flatMap(UUID.init(uuidString:))
        let transport = makeLink(key, peripheralID)
        connectButton.title = "Disconnect"
        link = transport
        transport.onState = { [weak self] state in self?.handleState(state, device: key) }
        transport.onSent = { [weak self] in self?.sentOutput() }
        connectionStatus = .starting
        updateDashboard()
        transport.connect()
    }

    private func scheduleReconnect() {
        cancelReconnect()
        let timer = Timer(timeInterval: retryDelay, repeats: false) { [weak self] _ in self?.beginConnection() }
        retryDelay = min(retryDelay * 2, 30)
        reconnectTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func cancelReconnect() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
    }

    private func handleState(_ state: DisplayLink.State, device: String) {
        switch state {
        case .connecting(let state):
            connectionStatus = state
            logger.info("\(state.title, privacy: .public)")
        case .ready(let name, let peripheralID):
            retryDelay = 3
            if let peripheralID { settings.set(peripheralID.uuidString, forKey: "blePeripheralID") }
            settings.set(device, forKey: "device")
            settings.set(true, forKey: "autoConnectTimebox")
            connectionStatus = .connected(name)
            logger.notice("Connected to \(name, privacy: .public)")
        case .disconnected(let issue):
            releaseLink()
            logger.notice("\(issue.rawValue, privacy: .public)")
            let retrying = issue.retryable && connectionDevice != nil && !sleeping
            connectionStatus = .problem(issue, retrying: retrying)
            if retrying {
                scheduleReconnect()
            } else {
                connectionDevice = nil
                connectButton.title = "Connect"
            }
        }
        updateDashboard()
    }

    private var orderedSources: [ThreadSource] {
        ThreadSource.allCases.filter { enabledSources.contains($0) }
    }

    private var displayedSource: ThreadSource? { mode == .slideshow ? slideSource : mode.source }

    private func tick() {
        guard !sleeping else { return }
        let now = Date()
        if mode == .slideshow, now >= nextSlideAt {
            let sources = orderedSources
            if let slideSource, let index = sources.firstIndex(of: slideSource), sources.count > 1 {
                self.slideSource = sources[(index + 1) % sources.count]
            } else {
                self.slideSource = sources.first
            }
            nextSlideAt = now.addingTimeInterval(10)
        }
        updateDashboard()
        readCounts()
    }

    private func readCounts() {
        let requested = orderedSources
        guard !reading, !requested.isEmpty else { return }
        reading = true
        let sources = self.sources
        t3Queue.async { [weak self] in
            let snapshots = requested.map { source in (source, Result { try sources.read(source) }) }
            DispatchQueue.main.async { [weak self] in self?.receiveCounts(snapshots) }
        }
    }

    private func receiveCounts(_ results: [(ThreadSource, Result<ThreadSnapshot, Error>)]) {
        reading = false
        guard !sleeping else { return }
        let now = Date()
        var newBlocker = false
        var newCompletion = false
        for (source, result) in results where enabledSources.contains(source) {
            let changes = feed.receive(result, source: source, at: now)
            newBlocker = newBlocker || changes.newBlocker
            newCompletion = newCompletion || changes.newCompletion
        }
        if newBlocker && screen == .counts { startPulse() }
        if newCompletion && preferences.completionCheckmarkEnabled && completionTimer == nil {
            completionQueued = true
        }
        updateDashboard()
        if results.map(\.0) != orderedSources { readCounts() }
    }

    private func updateDashboard() {
        let now = Date()
        let sources = orderedSources
        let snapshot = feed.view(sources: sources, selected: displayedSource, projectID: nil)
        counts = snapshot?.counts

        let blocked = counts?.blocked ?? 0
        let elsewhere = counts?.outsideBlocked ?? 0
        var details: [String] = []
        if blocked > 0 { details.append("\(blocked) blocked") }
        if elsewhere > 0 { details.append("\(elsewhere) elsewhere") }
        if blocked == 0 && elsewhere == 0 { stopPulse() }
        let numbers = [counts?.running, counts?.attention, counts?.unsettled]
        for (label, count) in zip(values, numbers) { label.stringValue = count.map(String.init) ?? "–" }

        let statuses = ThreadSource.allCases.map { feed.status($0, at: now) }
        for (index, feedStatus) in statuses.enumerated() {
            feedStatusLabels[index].stringValue = feedStatus.displayLine
            feedHelpButtons[index].isHidden = !feedStatus.hasIssue
        }
        let displayed = displayedSource.map { [$0] } ?? sources
        let displayedStatuses = statuses.filter { displayed.contains($0.source) }
        let issues = displayedStatuses.filter(\.hasIssue)
        let healthy = displayedStatuses.filter { $0.state == .healthy }.count
        if sources.isEmpty {
            details.append("No sources enabled")
        } else if mode == .slideshow, let displayedSource {
            details.append("Showing \(displayedSource.title)")
        } else if mode == .combined && healthy < sources.count {
            details.append("\(healthy) of \(sources.count) feeds healthy")
        }
        sourceStatus.stringValue = details.joined(separator: " · ")
        sourceStatus.isHidden = details.isEmpty
        status.stringValue = connectionStatus.title
        status.toolTip = status.stringValue
        let connectionIssue = connectionStatus.issue
        connectionMarker.contentTintColor = connectionStatus.isConnected ? .systemGreen
            : (connectionIssue == nil ? .tertiaryLabelColor : .systemOrange)
        connectionGuidance.stringValue = connectionIssue?.guidance ?? ""
        connectionGuidance.isHidden = connectionIssue == nil
        connectionAction.title = connectionIssue?.action.title ?? ""
        connectionAction.isHidden = connectionIssue == nil
        let health = TrayHealth(connection: connectionStatus, feedIssues: issues)
        displayMenu.update(screen: screen, hasImage: image != nil, feed: mode, page: slideSource,
                           enabled: enabledSources, feedStatuses: statuses, health: health, blocked: blocked + elsewhere)
        refreshBrightnessLabel(now)
        showCheckmarkIfReady()
        updateFrame()
    }

    private func populateFeedModes() {
        sourceMenu.removeAllItems()
        for choice in FeedMode.allCases where choice.source.map({ enabledSources.contains($0) }) ?? true {
            sourceMenu.addItem(withTitle: choice.title)
            sourceMenu.lastItem?.representedObject = choice.rawValue
        }
        sourceMenu.selectItem(withTitle: mode.title)
    }

    @objc private func modeSelectionChanged() {
        if let value = sourceMenu.selectedItem?.representedObject as? String, let next = FeedMode(rawValue: value) {
            selectMode(next)
        }
    }

    private func selectMode(_ next: FeedMode) {
        guard next != mode else { return }
        mode = next
        sourceMenu.selectItem(withTitle: mode.title)
        settings.set(mode.rawValue, forKey: "feedMode")
        resetSlideshow()
        updateDashboard()
    }

    private func toggleSource(_ source: ThreadSource) {
        if enabledSources.remove(source) == nil {
            enabledSources.insert(source)
            feed.enable(source, at: Date())
        } else {
            feed.disable(source)
        }
        settings.set(orderedSources.map(\.rawValue), forKey: "enabledSources")
        if let selected = mode.source, !enabledSources.contains(selected) {
            mode = .combined
            settings.set(mode.rawValue, forKey: "feedMode")
        }
        populateFeedModes()
        resetSlideshow()
        updateDashboard()
        readCounts()
    }

    private func resetSlideshow() {
        slideSource = mode == .slideshow ? orderedSources.first : nil
        nextSlideAt = Date().addingTimeInterval(10)
    }

    private func startPulse() {
        stopPulse()
        if completionTimer != nil {
            stopCheckmark()
            completionQueued = true
        }
        pulseCountdown = 3
        logger.notice("Pulsing the amber row for a new blocker")
        let pulse = Timer(timeInterval: 0.45, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.pulseCountdown -= 1
            if self.pulseCountdown == 0 {
                self.stopPulse()
                self.showCheckmarkIfReady()
            }
            self.updateFrame()
        }
        pulseTimer = pulse
        RunLoop.main.add(pulse, forMode: .common)
    }

    private func stopPulse() {
        pulseTimer?.invalidate()
        pulseTimer = nil
        pulseCountdown = 0
    }

    private var screen: ScreenMode { ScreenMode(rawValue: displayMode.selectedSegment) ?? .counts }

    private func previewCheckmark() {
        completionQueued = true
        showCheckmarkIfReady()
        updateFrame()
    }

    private func showCheckmarkIfReady() {
        guard completionQueued, pulseTimer == nil, completionTimer == nil else { return }
        completionQueued = false
        let hold = Timer(timeInterval: 1.5, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.stopCheckmark()
            self.showCheckmarkIfReady()
            self.updateFrame()
        }
        completionTimer = hold
        RunLoop.main.add(hold, forMode: .common)
        logger.notice("Showing completion checkmark")
    }

    private func stopCheckmark() {
        completionTimer?.invalidate()
        completionTimer = nil
    }

    private func selectScreen(_ choice: ScreenMode) {
        guard choice == .counts || image != nil else { return }
        displayMode.selectedSegment = choice.rawValue
        modeChanged()
    }

    @objc private func modeChanged() {
        settings.set(screen.rawValue, forKey: "screenMode")
        if screen != .counts { stopPulse() }
        updateDashboard()
    }

    @objc private func chooseImage() {
        if !window.isVisible { showWindow() }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do {
                let frame = try PixelFrame(imageURL: url)
                self.settings.set(frame.rgbData, forKey: "displayImage")
                self.image = frame
                self.displayMode.setEnabled(true, forSegment: ScreenMode.image.rawValue)
                self.selectScreen(.image)
            } catch {
                let alert = NSAlert(error: error)
                alert.beginSheetModal(for: self.window, completionHandler: nil)
            }
        }
    }

    private func updateFrame() {
        let frame: PixelFrame
        if completionTimer != nil {
            frame = .completionCheckmark
        } else if screen == .image, let image {
            frame = image
        } else {
            frame = .dashboard(counts, pulse: pulseCountdown % 2 == 1, page: slideSource)
        }
        if frame != matrix.framePixels { matrix.framePixels = frame }
        pump()
    }

    @objc private func brightnessChanged() {
        brightness = brightnessSlider.integerValue
        settings.set(brightness, forKey: "brightness")
        refreshBrightnessLabel(Date())
        debounceBrightness?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.debounceBrightness = nil
            self?.pump()
        }
        debounceBrightness = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    private func refreshBrightnessLabel(_ date: Date) {
        let level = QuietHours(settings: settings).brightness(brightness, at: date)
        brightnessText.stringValue = "\(level)%"
        brightnessText.toolTip = level < brightness ? "Quiet hours · Usual brightness \(brightness)%" : nil
    }

    private func pump() {
        guard let link, link.ready, outbox == nil else { return }
        let effective = QuietHours(settings: settings).brightness(brightness, at: Date())
        let next: Output
        if lastBrightness != effective && debounceBrightness == nil { next = .brightness(effective) }
        else if lastFrame != matrix.framePixels { next = .frame(matrix.framePixels) }
        else { return }
        outbox = next
        link.send(next.payload)
    }

    private func sentOutput() {
        switch outbox {
        case .brightness(let amount):
            lastBrightness = amount
            logger.info("Sent Timebox brightness \(amount, privacy: .public)%")
        case .frame(let frame):
            lastFrame = frame
            logger.notice("Sent a 16×16 frame to Bluetooth")
        case nil: break
        }
        outbox = nil
        pump()
    }
}
