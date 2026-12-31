import AppKit

private final class RecordingLink: DisplayLink {
    var output: [[UInt8]] = []
    override func connect() { report(.ready("Test Evo")) }
    override func send(_ payload: [UInt8]) {
        output.append(payload)
        sent()
    }
}

@main
struct FeedHealthChecks {
    @MainActor static func main() throws {
        if CommandLine.arguments.contains("--reconnect-only") {
            ReconnectRestoreChecks.run()
            return
        }
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        checkSupport()
        try checkAdapters(in: folder)
        try checkActivity(in: folder)
        try checkDisplay(in: folder)
        ReconnectRestoreChecks.run()
    }

    private static func checkSupport() {
        precondition(ConnectionIssue.permission.action == .bluetoothPrivacy)
        precondition(ConnectionIssue.poweredOff.action == .bluetoothSettings)
        precondition(ConnectionIssue.notReachable.action == .reconnect)
        precondition(ConnectionStatus.problem(.notReachable, retrying: true).title.contains("Retrying"))
        let missing = FeedStatus(source: .claude, state: .missing)
        precondition(missing.recoveryGuidance?.contains("Code tab") == true)
        precondition(FeedStatus(source: .orca, state: .missing).recoveryGuidance?.contains("Orca") == true)
        precondition(FeedStatus(source: .orca, state: .stale).recoveryGuidance?.contains("Orca") == true)
        let healthy = FeedStatus(source: .t3, state: .healthy, lastRefresh: Date(timeIntervalSince1970: 0))
        precondition(healthy.recoveryGuidance == nil)
        let report = DeskDiagnostics.report(version: "1.7 (8)",
                                            os: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0),
                                            usingBLE: true, connection: .connected("Private Evo Name"),
                                            feeds: [healthy, missing])
        precondition(report.contains("Timebox Desk 1.7 (8)") && report.contains("Transport: Bluetooth LE"))
        precondition(report.contains("Timebox: Connected") && !report.contains("Private Evo Name"))
        precondition(report.contains("T3 Code: Healthy (last refresh: 1970-01-01T00:00:00Z)"))
        precondition(report.contains("Claude Desktop: Missing (last refresh: never)"))
        print("Passed troubleshooting action mapping and diagnostic redaction.")
    }

    private static func checkAdapters(in folder: URL) throws {
        let valid = FeedFixtures(home: folder.appendingPathComponent("valid"))
        let invalid = FeedFixtures(home: folder.appendingPathComponent("invalid"))
        let missing = FeedFixtures(home: folder.appendingPathComponent("missing"))
        try valid.seed()
        try invalid.seedIncompatible()
        let reader = valid.reader()
        let missingReader = missing.reader()
        let invalidReader = invalid.reader()
        let started = valid.now
        var feeds = FeedState()
        for source in ThreadSource.allCases {
            precondition(feeds.status(source, at: started).state == .disabled)
            feeds.enable(source, at: started)
            precondition(feeds.status(source, at: started).state == .checking)
            precondition(feeds.status(source, at: started.addingTimeInterval(20)).state == .stale)
            let initial = try reader.read(source)
            precondition(initial.counts == ThreadCounts(running: 2, unsettled: 1), source.title)
            let baseline = feeds.receive(.success(initial), source: source, at: started)
            precondition(!baseline.newBlocker && !baseline.newCompletion, source.title)
            precondition(feeds.status(source, at: started).state == .healthy)
            let refreshes: [(Result<ThreadSnapshot, Error>, FeedStatus.State)] = [
                (Result { try missingReader.read(source) }, .missing),
                (Result { try invalidReader.read(source) }, .incompatible),
                (.failure(SourceError("Simulated transient read failure.")), .stale)
            ]
            let interruptedAt = started.addingTimeInterval(5)
            for (result, state) in refreshes {
                let changes = feeds.receive(result, source: source, at: interruptedAt)
                let status = feeds.status(source, at: interruptedAt)
                precondition(status.state == state, source.title)
                precondition(status.lastRefresh == started && status.hasIssue)
                precondition(status.displayLine.contains("Refreshed"))
                precondition(!changes.newBlocker && !changes.newCompletion)
                precondition(feeds.view(sources: [source], selected: source, projectID: nil)?.counts == initial.counts)

                var neverRefreshed = FeedState()
                neverRefreshed.enable(source, at: started)
                _ = neverRefreshed.receive(result, source: source, at: interruptedAt)
                precondition(neverRefreshed.status(source, at: interruptedAt).lastRefresh == nil)
                precondition(neverRefreshed.view(sources: [source], selected: source, projectID: nil) == nil)
            }
        }

        let finished = Date()
        try valid.addBlockerAndCompletion(at: finished)
        let refreshed = finished.addingTimeInterval(5)
        for source in ThreadSource.allCases {
            let updated = try reader.read(source)
            precondition(updated.counts == ThreadCounts(attention: 2, unsettled: 1, blocked: 1), source.title)
            precondition(updated.completions["finishing"] != nil, source.title)
            precondition(updated.requestIDs.count == (source == .codex ? 2 : 1), source.title)
            let changes = feeds.receive(.success(updated), source: source, at: refreshed)
            precondition(changes.newBlocker && changes.newCompletion, source.title)
            let status = feeds.status(source, at: refreshed)
            precondition(status.lastRefresh == refreshed && status.state == .healthy, source.title)
            let duplicate = feeds.receive(.success(updated), source: source, at: refreshed.addingTimeInterval(5))
            precondition(!duplicate.newBlocker && !duplicate.newCompletion, source.title)
            var startup = FeedState()
            startup.enable(source, at: refreshed)
            let firstRead = startup.receive(.success(updated), source: source, at: refreshed)
            precondition(!firstRead.newBlocker && !firstRead.newCompletion, source.title)
        }
        try valid.resolveBlockers(at: refreshed, finishedAt: finished)
        for source in ThreadSource.allCases {
            let updated = try reader.read(source)
            precondition(updated.counts == ThreadCounts(running: 1, attention: 1, unsettled: 1), source.title)
            let changes = feeds.receive(.success(updated), source: source, at: refreshed.addingTimeInterval(10))
            precondition(!changes.newBlocker && !changes.newCompletion, source.title)
        }

        let emptyTime = refreshed.addingTimeInterval(15)
        _ = feeds.receive(.success(ThreadSnapshot()), source: .t3, at: emptyTime)
        precondition(feeds.status(.t3, at: emptyTime).state == .healthy)
        precondition(feeds.view(sources: [.t3], selected: .t3, projectID: nil)?.counts == ThreadCounts())
        precondition(feeds.status(.t3, at: emptyTime.addingTimeInterval(20)).state == .stale)
        feeds.disable(.t3)
        precondition(feeds.status(.t3, at: emptyTime).state == .disabled)
        precondition(feeds.status(.t3, at: emptyTime).lastRefresh == emptyTime)

        print("Passed all four feeds’ counts, health, blocker resolution, and completion deduplication.")
    }

    @MainActor private static func checkDisplay(in folder: URL) throws {
        let fixtures = FeedFixtures(home: folder.appendingPathComponent("display"))
        try fixtures.seed()
        let app = NSApplication.shared
        let suite = "local.timeboxdesk.feed-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ThreadSource.allCases.map(\.rawValue), forKey: "enabledSources")
        let link = RecordingLink()
        let desk = DeskApp(sources: fixtures.reader(), connectOnLaunch: true, startInMenuBar: true,
                           defaults: defaults, makeLink: { _, _ in link })
        desk.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer { desk.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }

        let baseline = TimeboxProtocol.imagePayload(.dashboard(ThreadCounts(running: 8, unsettled: 4)))
        let checkmark = TimeboxProtocol.imagePayload(.completionCheckmark)
        wait(upTo: 4) { link.output.last == baseline }
        precondition(!link.output.contains(checkmark))

        let menu = app.mainMenu!.items.compactMap(\.submenu).first { $0.title == "Display" }!
        menu.delegate?.menuNeedsUpdate?(menu)
        let statusRows = menu.item(withTitle: "Feed Status")!.submenu!.items.map(\.title)
        for source in ThreadSource.allCases {
            precondition(statusRows.contains { $0.hasPrefix("\(source.title) · Healthy · Refreshed ") }, source.title)
        }

        try fixtures.addBlockerAndCompletion(at: Date())
        let counts = ThreadCounts(attention: 8, unsettled: 4, blocked: 4)
        let pulse = TimeboxProtocol.imagePayload(.dashboard(counts, pulse: true))
        let settled = TimeboxProtocol.imagePayload(.dashboard(counts))
        wait(upTo: 7) { link.output.contains(pulse) }
        wait(upTo: 4) { link.output.last == checkmark }
        let pulseIndex = link.output.firstIndex(of: pulse)!
        let checkmarkIndex = link.output.firstIndex(of: checkmark)!
        precondition(pulseIndex < checkmarkIndex)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.8))
        precondition(link.output.last == checkmark)
        wait(upTo: 1.2) { link.output.last == settled }
        precondition(link.output.filter { $0 == checkmark }.count == 1)

        let orca = menu.item(withTitle: "Feed · Combined")!.submenu!.item(withTitle: "Orca")!
        precondition(app.sendAction(orca.action!, to: orca.target, from: orca))
        precondition(defaults.string(forKey: "feedMode") == "orca")
        let single = ThreadCounts(attention: 2, unsettled: 1, blocked: 1, outsideBlocked: 3)
        precondition(link.output.last == TimeboxProtocol.imagePayload(.dashboard(single)))
        let toggle = menu.item(withTitle: "Enabled tools")!.submenu!.item(withTitle: "Orca")!
        precondition(app.sendAction(toggle.action!, to: toggle.target, from: toggle))
        precondition(defaults.string(forKey: "feedMode") == "combined")
        precondition(ThreadSource.enabled(in: defaults) == [.t3, .codex, .claude])
        precondition(link.output.last == TimeboxProtocol.imagePayload(.dashboard(
            ThreadCounts(attention: 6, unsettled: 3, blocked: 3))))

        for (index, source) in ThreadSource.allCases.enumerated() {
            let frame = PixelFrame.dashboard(nil, page: source)
            for x in 0..<16 { precondition((frame[x, 15] != .black) == (x / 4 == index)) }
        }
        print("Passed live polling with fixture feeds, amber pulse, automatic checkmark, and return to the counts screen.")
    }

    private static func wait(upTo seconds: TimeInterval, until condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        precondition(condition(), "Timed out waiting for the expected display frame.")
    }
}
