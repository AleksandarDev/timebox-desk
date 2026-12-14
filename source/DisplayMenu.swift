import AppKit

enum ScreenMode: Int, CaseIterable {
    case counts, image

    var title: String { self == .counts ? "Thread counts" : "Image" }
}

struct TrayHealth {
    var connection: ConnectionStatus = .disconnected
    var feedIssues: [FeedStatus] = []

    var warnings: [String] {
        var result: [String] = []
        if !connection.isConnected { result.append(connection.title) }
        result.append(contentsOf: feedIssues.map(\.summary))
        return result
    }

    func badge(blocked: Int) -> String {
        var parts: [String] = []
        if !connection.isConnected { parts.append("×") }
        if feedIssues.contains(where: { $0.state == .stale }) { parts.append("◷") }
        if feedIssues.contains(where: { $0.state == .missing || $0.state == .incompatible }) { parts.append("!") }
        if blocked > 0 { parts.append(String(blocked)) }
        return parts.joined(separator: " ")
    }
}

final class DisplayMenu: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    let applicationMenu = NSMenu(title: "Display")

    private let showWindow: () -> Void
    private let showSettings: () -> Void
    private let chooseImage: () -> Void
    private let previewCheckmark: () -> Void
    private let selectScreen: (ScreenMode) -> Void
    private let selectFeed: (FeedMode) -> Void
    private let toggleSource: (ThreadSource) -> Void
    private let reconnect: () -> Void
    private let recoverConnection: (ConnectionAction) -> Void
    private let troubleshootFeed: (ThreadSource) -> Void

    private var screen: ScreenMode = .counts
    private var hasImage = false
    private var feed: FeedMode = .combined
    private var page: ThreadSource?
    private var enabled: Set<ThreadSource> = []
    private var feedStatuses: [FeedStatus] = []
    private var health = TrayHealth()

    init(showWindow: @escaping () -> Void, showSettings: @escaping () -> Void,
         chooseImage: @escaping () -> Void, previewCheckmark: @escaping () -> Void,
         selectScreen: @escaping (ScreenMode) -> Void, selectFeed: @escaping (FeedMode) -> Void,
         toggleSource: @escaping (ThreadSource) -> Void, reconnect: @escaping () -> Void,
         recoverConnection: @escaping (ConnectionAction) -> Void,
         troubleshootFeed: @escaping (ThreadSource) -> Void) {
        self.showWindow = showWindow
        self.showSettings = showSettings
        self.chooseImage = chooseImage
        self.previewCheckmark = previewCheckmark
        self.selectScreen = selectScreen
        self.selectFeed = selectFeed
        self.toggleSource = toggleSource
        self.reconnect = reconnect
        self.recoverConnection = recoverConnection
        self.troubleshootFeed = troubleshootFeed
        super.init()
        menu.delegate = self
        applicationMenu.delegate = self
        item.menu = menu
        if let button = item.button {
            let icon = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
                NSColor.black.setFill()
                for y: CGFloat in [3, 7, 11] {
                    NSBezierPath(roundedRect: NSRect(x: 1, y: y, width: 2, height: 2), xRadius: 0.4, yRadius: 0.4).fill()
                    NSBezierPath(roundedRect: NSRect(x: 5, y: y, width: 10, height: 2), xRadius: 0.4, yRadius: 0.4).fill()
                }
                return true
            }
            icon.isTemplate = true
            icon.accessibilityDescription = "Timebox Desk"
            button.image = icon
            button.imagePosition = .imageLeading
        }
    }

    func update(screen: ScreenMode, hasImage: Bool, feed: FeedMode, page: ThreadSource?,
                enabled: Set<ThreadSource>, feedStatuses: [FeedStatus], health: TrayHealth, blocked: Int) {
        self.screen = screen
        self.hasImage = hasImage
        self.feed = feed
        self.page = page
        self.enabled = enabled
        self.feedStatuses = feedStatuses
        self.health = health
        let summary = blocked > 0 ? "Timebox Desk, \(blocked) blocked" : "Timebox Desk"
        let description = ([summary] + health.warnings).joined(separator: ". ")
        item.button?.title = health.badge(blocked: blocked)
        item.button?.toolTip = description
        item.button?.setAccessibilityLabel(description)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if !health.warnings.isEmpty {
            for warning in health.warnings {
                menu.addItem(NSMenuItem(title: warning, action: nil, keyEquivalent: ""))
            }
        if let recovery = health.connection.issue?.action, recovery != .reconnect {
            action(recovery.title, #selector(recover), in: menu)
        }
        }
        action("Reconnect Timebox", #selector(reconnectTimebox), in: menu)
        menu.addItem(.separator())

        let screens = NSMenu()
        for choice in ScreenMode.allCases {
            let item = action(choice.title, #selector(changeScreen(_:)), in: screens)
            item.tag = choice.rawValue
            item.state = choice == screen ? .on : .off
            if choice == .image && !hasImage { item.action = nil }
        }
        addSubmenu("Screen · \(screen.title)", screens, to: menu)

        let feeds = NSMenu()
        for choice in FeedMode.allCases where choice.source.map({ enabled.contains($0) }) ?? true {
            let item = action(choice.title, #selector(changeFeed(_:)), in: feeds)
            item.representedObject = choice.rawValue
            item.state = choice == feed ? .on : .off
        }
        let feedTitle = page.map { "\(feed.title) · \($0.title)" } ?? feed.title
        addSubmenu("Feed · \(feedTitle)", feeds, to: menu)

        let feedStatus = NSMenu()
        for status in feedStatuses {
            if status.hasIssue {
                let entry = action(status.displayLine, #selector(helpFeed(_:)), in: feedStatus)
                entry.representedObject = status.source.rawValue
            } else {
                feedStatus.addItem(NSMenuItem(title: status.displayLine, action: nil, keyEquivalent: ""))
            }
        }
        addSubmenu("Feed Status", feedStatus, to: menu)

        let tools = NSMenu()
        for source in ThreadSource.allCases {
            let item = action(source.title, #selector(changeEnabled(_:)), in: tools)
            item.representedObject = source.rawValue
            item.state = enabled.contains(source) ? .on : .off
        }
        addSubmenu("Enabled tools", tools, to: menu)
        menu.addItem(.separator())

        action("Choose Image…", #selector(pickImage), in: menu)
        action("Preview Checkmark", #selector(preview), in: menu)
        menu.addItem(.separator())
        action("Show Timebox Desk", #selector(showPanel), in: menu)
        action("Settings…", #selector(openSettings), in: menu)
        let quit = NSMenuItem(title: "Quit Timebox Desk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        quit.target = NSApp
        menu.addItem(quit)
    }

    private func addSubmenu(_ title: String, _ submenu: NSMenu, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        menu.addItem(item)
    }

    @discardableResult
    private func action(_ title: String, _ selector: Selector, in menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }

    @objc private func pickImage() { chooseImage() }
    @objc private func preview() { previewCheckmark() }
    @objc private func showPanel() { showWindow() }
    @objc private func openSettings() { showSettings() }
    @objc private func reconnectTimebox() { reconnect() }
    @objc private func recover() {
        if let recovery = health.connection.issue?.action { recoverConnection(recovery) }
    }
    @objc private func helpFeed(_ item: NSMenuItem) {
        if let key = item.representedObject as? String, let source = ThreadSource(rawValue: key) {
            troubleshootFeed(source)
        }
    }

    @objc private func changeScreen(_ item: NSMenuItem) {
        if let screen = ScreenMode(rawValue: item.tag) { selectScreen(screen) }
    }

    @objc private func changeFeed(_ item: NSMenuItem) {
        if let key = item.representedObject as? String, let choice = FeedMode(rawValue: key) { selectFeed(choice) }
    }

    @objc private func changeEnabled(_ item: NSMenuItem) {
        if let key = item.representedObject as? String, let choice = ThreadSource(rawValue: key) { toggleSource(choice) }
    }
}
