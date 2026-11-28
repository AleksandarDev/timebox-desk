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
        NSColor(srgbRed: 0.048, green: 0.063, blue: 0.083, alpha: 1).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 20, yRadius: 20).fill()
        let inset: CGFloat = 16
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
    private let settings = UserDefaults.standard
    private let t3Queue = DispatchQueue(label: "local.timeboxdesk.t3", qos: .utility)
    private let bluetoothQueue = DispatchQueue(label: "local.timeboxdesk.paired", qos: .userInitiated)
    private let sources: DesktopSources
    private let connectOnLaunch: Bool
    private let startInMenuBar: Bool
    private var timer: Timer?
    private var reading = false
    private var counts: ThreadCounts?
    private var feed = FeedState()
    private var mode: FeedMode
    private var enabledSources: Set<ThreadSource>
    private var slideSource: ThreadSource?
    private var nextSlideAt = Date.distantFuture
    private var displayMenu: DisplayMenu!
    private lazy var preferences = PreferencesPanel(defaults: settings) { [weak self] in self?.updateDashboard() }
    private var pulseTimer: Timer?
    private var pulseCountdown = 0
    private var completionTimer: Timer?
    private var completionQueued = false
    private var image: PixelFrame?
    private var link: DisplayLink?
    private var connectionRequested = false
    private var hasConnected = false
    private var reconnectAt: Date?
    private var outbox: Output?
    private var lastFrame: PixelFrame?
    private var lastBrightness: Int?
    private var debounceBrightness: DispatchWorkItem?
    private var brightness: Int

    private var window: NSWindow!
    private let matrix = MatrixView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let sourceStatus = NSTextField(wrappingLabelWithString: "")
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

    init(database: URL, connectOnLaunch: Bool, startInMenuBar: Bool = false) {
        sources = DesktopSources(t3URL: database)
        self.connectOnLaunch = connectOnLaunch
        self.startInMenuBar = startInMenuBar
        let defaults = UserDefaults.standard
        let enabled = Set(ThreadSource.enabled(in: defaults))
        enabledSources = enabled
        let savedMode = defaults.string(forKey: "feedMode").flatMap(FeedMode.init) ?? .combined
        mode = savedMode.source.map { !enabled.contains($0) } == true ? .combined : savedMode
        brightness = UserDefaults.standard.object(forKey: "brightness") as? Int ?? 45
        brightness = min(100, max(5, brightness))
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        createMenu()
        createWindow()
        populateDevices([])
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
        guard !connectionRequested else { return }
        let saved = settings.string(forKey: "device")
        if let saved, saved != "ble" {
            refreshDevices { [weak self] in
                guard let self, !self.connectionRequested else { return }
                self.selectDevice(saved)
                if self.selectedDevice == saved {
                    self.connectionRequested = true
                    self.hasConnected = true
                    self.beginConnection()
                }
            }
        } else if connectOnLaunch || saved == "ble" {
            connectionRequested = true
            hasConnected = saved == "ble"
            beginConnection()
        }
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
        timer?.invalidate()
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
            toggleSource: { [weak self] in self?.toggleSource($0) }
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
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 696, height: 420),
                          styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.title = "Timebox Desk"
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = .windowBackgroundColor
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()

        let content = NSView()
        window.contentView = content

        matrix.widthAnchor.constraint(equalToConstant: 256).isActive = true
        matrix.heightAnchor.constraint(equalTo: matrix.widthAnchor).isActive = true
        matrix.setAccessibilityLabel("16 by 16 Timebox preview")
        let preview = NSTextField(labelWithString: "Display preview")
        preview.font = .systemFont(ofSize: 12, weight: .medium)
        preview.textColor = .secondaryLabelColor
        let left = vertical([matrix, preview], spacing: 9, alignment: .centerX)

        displayMode.selectedSegment = 0
        displayMode.target = self
        displayMode.action = #selector(modeChanged)
        displayMode.setEnabled(false, forSegment: ScreenMode.image.rawValue)
        displayMode.setAccessibilityLabel("Display source")
        let openImage = button("Choose Image…", action: #selector(chooseImage))
        let sources = horizontal([displayMode, openImage], spacing: 9)

        sourceMenu.setAccessibilityLabel("Thread feed")
        sourceMenu.target = self
        sourceMenu.action = #selector(modeSelectionChanged)
        populateFeedModes()
        let filters = horizontal([NSTextField(labelWithString: "Feed"), sourceMenu], spacing: 7)

        attentionLabel.toolTip = "Unread results and threads waiting for your approval or input"
        let rows = [
            countRow(NSTextField(labelWithString: "In progress"), color: .running, value: values[0]),
            countRow(attentionLabel, color: .attention, value: values[1]),
            countRow(NSTextField(labelWithString: "Done, unsettled"), color: .unsettled, value: values[2])
        ]
        let legend = vertical(rows, spacing: 7)
        pinWidths(rows, to: legend)
        sourceStatus.font = .systemFont(ofSize: 11)
        sourceStatus.textColor = .secondaryLabelColor
        sourceStatus.stringValue = "Reading thread feeds…"

        deviceMenu.setAccessibilityLabel("Bluetooth connection")
        deviceMenu.target = self
        deviceMenu.action = #selector(deviceChanged)
        refreshButton.target = self
        refreshButton.action = #selector(refreshClicked)
        connectButton.target = self
        connectButton.action = #selector(toggleConnection)
        connectButton.bezelStyle = .rounded
        connectButton.keyEquivalent = "\r"
        let devices = horizontal([deviceMenu, refreshButton, connectButton], spacing: 7)

        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.stringValue = "Connect over Bluetooth LE or choose a paired Timebox."
        let bluetooth = button("Bluetooth Settings…", action: #selector(openBluetoothSettings))
        let settingsButton = button("Settings…", action: #selector(showPreferences))
        let setup = horizontal([bluetooth, settingsButton], spacing: 8)

        brightnessSlider.target = self
        brightnessSlider.action = #selector(brightnessChanged)
        brightnessSlider.isContinuous = true
        brightnessSlider.integerValue = brightness
        brightnessSlider.setAccessibilityLabel("Timebox brightness")
        brightnessSlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 126).isActive = true
        brightnessText.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        brightnessText.stringValue = "\(brightness)%"
        brightnessText.widthAnchor.constraint(equalToConstant: 38).isActive = true
        let brightnessLabel = NSTextField(labelWithString: "Brightness")
        brightnessLabel.font = .systemFont(ofSize: 12, weight: .medium)
        let brightnessRow = horizontal([brightnessLabel, brightnessSlider, brightnessText], spacing: 10)

        let divider = separator()
        let right = vertical([sources, filters, legend, sourceStatus, divider, devices, status, setup, brightnessRow],
                             spacing: 9)
        pinWidths([legend, divider, status, sourceStatus, brightnessRow], to: right)
        let body = horizontal([left, right], spacing: 24)
        body.alignment = .top
        content.addSubview(body)
        body.translatesAutoresizingMaskIntoConstraints = false
        let belowTitleBar = (window.contentLayoutGuide as? NSLayoutGuide)?.topAnchor ?? content.safeAreaLayoutGuide.topAnchor
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            body.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            body.topAnchor.constraint(equalTo: belowTitleBar, constant: 17),
            body.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20)
        ])
    }

    private func countRow(_ title: NSTextField, color: Pixel, value: NSTextField) -> NSStackView {
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.backgroundColor = color.color.cgColor
        dot.layer?.cornerRadius = 4
        dot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        dot.heightAnchor.constraint(equalTo: dot.widthAnchor).isActive = true
        title.font = .systemFont(ofSize: 13, weight: .medium)
        value.font = .monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
        value.setAccessibilityLabel(title.stringValue + " count")
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return horizontal([dot, title, spacer, value], spacing: 8)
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
        if link == nil {
            status.stringValue = "Checking for paired Timeboxes…"
        }
        refreshDevices { [weak self] in
            guard let self, !self.connectionRequested else { return }
            self.status.stringValue = self.deviceMenu.numberOfItems > 1
                ? "Select the paired Timebox or connect over Bluetooth LE."
                : "No paired Timebox found. Bluetooth LE can connect directly."
        }
    }

    @objc private func deviceChanged() {
        if connectionRequested { stopConnection() }
    }

    @objc private func openBluetoothSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func toggleConnection() {
        if connectionRequested { stopConnection() }
        else {
            connectionRequested = true
            hasConnected = false
            beginConnection()
        }
    }

    private func stopConnection() {
        connectionRequested = false
        hasConnected = false
        reconnectAt = nil
        settings.removeObject(forKey: "device")
        releaseLink()
        connectButton.title = "Connect"
        status.stringValue = "Disconnected"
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
        let key = selectedDevice
        let transport: DisplayLink = key == "ble" ? LowEnergyLink() : ClassicLink(address: key)
        releaseLink()
        reconnectAt = nil
        connectButton.title = "Disconnect"
        link = transport
        transport.onState = { [weak self] state in self?.handleState(state, device: key) }
        transport.onSent = { [weak self] in self?.sentOutput() }
        transport.connect()
    }

    private func handleState(_ state: DisplayLink.State, device: String) {
        switch state {
        case .connecting(let message):
            status.stringValue = message
            logger.info("\(message, privacy: .public)")
        case .ready(let name):
            hasConnected = true
            settings.set(device, forKey: "device")
            status.stringValue = "Connected to \(name)."
            logger.notice("Connected to \(name, privacy: .public)")
        case .disconnected(let message):
            releaseLink()
            logger.notice("\(message, privacy: .public)")
            if connectionRequested && hasConnected {
                reconnectAt = Date().addingTimeInterval(10)
                status.stringValue = "\(message) Retrying…"
            } else {
                connectionRequested = false
                connectButton.title = "Connect"
                status.stringValue = message
            }
        }
        updateDashboard()
    }

    private var orderedSources: [ThreadSource] {
        ThreadSource.allCases.filter { enabledSources.contains($0) }
    }

    private var displayedSource: ThreadSource? { mode == .slideshow ? slideSource : mode.source }

    private func tick() {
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
        if connectionRequested, let retry = reconnectAt, retry <= now { beginConnection() }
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
        attentionLabel.stringValue = details.isEmpty
            ? "Needs attention"
            : "Needs attention (\(details.joined(separator: " · ")))"
        if blocked == 0 && elsewhere == 0 { stopPulse() }
        let numbers = [counts?.running, counts?.attention, counts?.unsettled]
        for (label, count) in zip(values, numbers) { label.stringValue = count.map(String.init) ?? "–" }

        let stale = feed.staleSources(displayedSource.map { [$0] } ?? sources, at: now)
        if sources.isEmpty {
            sourceStatus.stringValue = "No sources enabled"
        } else if !stale.isEmpty {
            sourceStatus.stringValue = "Stale · " + stale.map(\.title).joined(separator: ", ")
        } else if snapshot == nil {
            sourceStatus.stringValue = "Reading thread feeds…"
        } else if let displayedSource {
            let prefix = mode == .slideshow ? "Slideshow · " : ""
            sourceStatus.stringValue = prefix + displayedSource.statusLabel
        } else {
            sourceStatus.stringValue = "Combined · \(sources.count) \(sources.count == 1 ? "tool" : "tools")"
        }
        let health = TrayHealth(disconnected: link?.ready != true, staleSources: stale)
        displayMenu.update(screen: screen, hasImage: image != nil, feed: mode, page: slideSource,
                           enabled: enabledSources, health: health, blocked: blocked + elsewhere)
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
                self.image = try PixelFrame(imageURL: url)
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
