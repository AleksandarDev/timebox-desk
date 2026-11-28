import AppKit

enum ScreenMode: Int, CaseIterable {
    case counts, image

    var title: String { self == .counts ? "Thread counts" : "Image" }
}

struct TrayHealth {
    var disconnected = true
    var staleSources: [ThreadSource] = []

    var warnings: [String] {
        var result: [String] = []
        if disconnected { result.append("Timebox disconnected") }
        if !staleSources.isEmpty {
            result.append("Stale feed · " + staleSources.map(\.title).joined(separator: ", "))
        }
        return result
    }

    func badge(blocked: Int) -> String {
        var parts: [String] = []
        if disconnected { parts.append("×") }
        if !staleSources.isEmpty { parts.append("◷") }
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

    private var screen: ScreenMode = .counts
    private var hasImage = false
    private var feed: FeedMode = .combined
    private var page: ThreadSource?
    private var enabled: Set<ThreadSource> = []
    private var health = TrayHealth()

    init(showWindow: @escaping () -> Void, showSettings: @escaping () -> Void,
         chooseImage: @escaping () -> Void, previewCheckmark: @escaping () -> Void,
         selectScreen: @escaping (ScreenMode) -> Void, selectFeed: @escaping (FeedMode) -> Void,
         toggleSource: @escaping (ThreadSource) -> Void) {
        self.showWindow = showWindow
        self.showSettings = showSettings
        self.chooseImage = chooseImage
        self.previewCheckmark = previewCheckmark
        self.selectScreen = selectScreen
        self.selectFeed = selectFeed
        self.toggleSource = toggleSource
        super.init()
        menu.delegate = self
        applicationMenu.delegate = self
        item.menu = menu
        if let button = item.button {
            let icon = NSImage(systemSymbolName: "square.grid.3x3.fill", accessibilityDescription: "Timebox Desk")
            icon?.isTemplate = true
            button.image = icon
            button.imagePosition = .imageLeading
        }
    }

    func update(screen: ScreenMode, hasImage: Bool, feed: FeedMode, page: ThreadSource?,
                enabled: Set<ThreadSource>, health: TrayHealth, blocked: Int) {
        self.screen = screen
        self.hasImage = hasImage
        self.feed = feed
        self.page = page
        self.enabled = enabled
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
            menu.addItem(.separator())
        }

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
