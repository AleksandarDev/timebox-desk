import AppKit

private final class TestLink: DisplayLink {
    var closed = false
    var output: [[UInt8]] = []

    override func disconnect() { closed = true }

    override func send(_ payload: [UInt8]) {
        output.append(payload)
        sent()
    }
}

struct ReconnectRestoreChecks {
    @MainActor static func run() {
        let app = NSApplication.shared
        let suite = "local.timeboxdesk.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let deviceID = UUID()
        var image = PixelFrame()
        image[2, 7] = Pixel(123, 45, 209)
        let imagePayload = TimeboxProtocol.imagePayload(image)
        precondition(PixelFrame(rgbData: image.rgbData) == image)
        precondition(PixelFrame(rgbData: Data([1, 2, 3])) == nil)

        // Migrate a 1.4 connection with a saved transport and no peripheral identifier.
        defaults.set("ble", forKey: "device")
        defaults.set([String](), forKey: "enabledSources")
        defaults.set(image.rgbData, forKey: "displayImage")
        defaults.set(ScreenMode.image.rawValue, forKey: "screenMode")

        var devices: [(transport: String, uuid: UUID?)] = []
        var links: [TestLink] = []
        func start() -> DeskApp {
            let desk = DeskApp(sources: DesktopSources(t3URL: URL(fileURLWithPath: "/dev/null")), connectOnLaunch: false,
                               startInMenuBar: true, defaults: UserDefaults(suiteName: suite)!) { transport, id in
                devices.append((transport, id))
                let link = TestLink()
                links.append(link)
                return link
            }
            desk.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
            return desk
        }
        func stop(_ desk: DeskApp) {
            desk.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        }
        func displayMenu() -> NSMenu {
            let menu = app.mainMenu!.items.compactMap(\.submenu).first { $0.title == "Display" }!
            menu.delegate?.menuNeedsUpdate?(menu)
            return menu
        }
        func choose(_ title: String, in menu: NSMenu) {
            let item = menu.item(withTitle: title)!
            precondition(app.sendAction(item.action!, to: item.target, from: item))
        }
        func run(for seconds: TimeInterval) {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
        }

        let desk = start()
        run(for: 0.6)
        precondition(devices.count == 1 && devices[0].transport == "ble" && devices[0].uuid == nil)
        links[0].report(.ready("Evo", peripheralID: deviceID))
        precondition(defaults.string(forKey: "blePeripheralID") == deviceID.uuidString)
        precondition(links[0].output.last == imagePayload)

        links[0].fail(.notReachable)
        precondition(displayMenu().item(withTitle: "Timebox not reachable · Retrying…") != nil)
        run(for: 3.2)
        precondition(devices.count == 2 && devices[1].uuid == deviceID)
        links[1].report(.ready("Evo", peripheralID: deviceID))
        precondition(links[1].output.last == imagePayload)

        let center = NSWorkspace.shared.notificationCenter
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        precondition(links[1].closed)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        precondition(devices.count == 3 && devices[2].uuid == deviceID)
        links[2].report(.ready("Evo", peripheralID: deviceID))
        precondition(links[2].output.last == imagePayload)

        choose("Reconnect Timebox", in: displayMenu())
        precondition(links[2].closed && devices.count == 4 && devices[3].uuid == deviceID)
        links[3].report(.ready("Evo", peripheralID: deviceID))
        choose("Preview Checkmark", in: displayMenu())
        precondition(links[3].output.last == TimeboxProtocol.imagePayload(.completionCheckmark))
        run(for: 1.65)
        precondition(links[3].output.last == imagePayload)
        stop(desk)

        let restarted = start()
        run(for: 0.6)
        precondition(devices.count == 5 && devices[4].uuid == deviceID)
        links[4].report(.ready("Evo", peripheralID: deviceID))
        precondition(links[4].output.last == imagePayload)
        choose("Thread counts", in: displayMenu().item(withTitle: "Screen · Image")!.submenu!)
        precondition(defaults.integer(forKey: "screenMode") == ScreenMode.counts.rawValue)
        stop(restarted)

        let countsScreen = start()
        precondition(displayMenu().item(withTitle: "Screen · Thread counts") != nil)
        choose("Image", in: displayMenu().item(withTitle: "Screen · Thread counts")!.submenu!)
        precondition(defaults.integer(forKey: "screenMode") == ScreenMode.image.rawValue)
        stop(countsScreen)

        defaults.set(false, forKey: "autoConnectTimebox")
        defaults.set(Data([1, 2, 3]), forKey: "displayImage")
        let disconnected = start()
        run(for: 0.6)
        precondition(devices.count == 5)
        precondition(displayMenu().item(withTitle: "Screen · Thread counts") != nil)
        choose("Reconnect Timebox", in: displayMenu())
        precondition(devices.count == 6 && devices[5].uuid == deviceID)
        links[5].fail(.permission)
        precondition(displayMenu().item(withTitle: "Open Bluetooth Privacy Settings")?.action != nil)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        precondition(devices.count == 6)
        stop(disconnected)

        print("Passed remembered Evo, lost connection retry, sleep/wake, menu reconnect, screen/image restore, and checkmark recovery.")
    }
}
