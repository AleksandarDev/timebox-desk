import AppKit

let arguments = Array(CommandLine.arguments.dropFirst())
func value(_ option: String) -> String? {
    arguments.firstIndex(of: option).flatMap { index in
        arguments.indices.contains(index + 1) ? arguments[index + 1] : nil
    }
}
let database = value("--db").map { URL(fileURLWithPath: $0) } ?? ThreadReader.defaultURL

if arguments.contains("--counts") {
    do {
        let reader = DesktopSources(t3URL: database)
        let projectID = value("--project")
        let counts: ThreadCounts
        if let key = value("--source"), key != "combined" {
            guard let source = ThreadSource(rawValue: key) else {
                throw SourceError("Choose combined, t3, codex, claude, or orca.")
            }
            counts = try reader.read(source).scoped(to: projectID).counts
        } else {
            let sources = ThreadSource.enabled(in: UserDefaults.standard)
            var feed = FeedState()
            let now = Date()
            for source in sources {
                feed.enable(source, at: now)
                _ = feed.receive(Result { try reader.read(source) }, source: source, at: now)
            }
            let unavailable = sources.map { feed.status($0, at: now) }.filter(\.hasIssue)
            if !unavailable.isEmpty { print("Unavailable: " + unavailable.map(\.summary).joined(separator: ", ")) }
            guard let snapshot = feed.view(sources: sources, selected: nil, projectID: projectID) else {
                throw SourceError("No enabled feed could be read.")
            }
            counts = snapshot.counts
        }
        print("In progress: \(counts.running) | Needs attention: \(counts.attention) | Done, unsettled: \(counts.unsettled)")
        if counts.outsideBlocked > 0 { print("Blocked outside project: \(counts.outsideBlocked)") }
    } catch {
        FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
        exit(EXIT_FAILURE)
    }
} else {
    let app = NSApplication.shared
    let delegate = DeskApp(sources: DesktopSources(t3URL: database), connectOnLaunch: arguments.contains("--connect"),
                           startInMenuBar: arguments.contains("--menu-bar"))
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}
