import Foundation

enum FeedMode: String, CaseIterable {
    case combined, slideshow, t3, codex, claude, orca

    var source: ThreadSource? { ThreadSource(rawValue: rawValue) }

    var title: String {
        switch self {
        case .combined: return "Combined"
        case .slideshow: return "Slideshow"
        default: return source?.title ?? "Combined"
        }
    }
}

struct FeedStatus: Equatable {
    enum State: String {
        case checking = "Checking"
        case healthy = "Healthy"
        case missing = "Missing"
        case stale = "Stale"
        case incompatible = "Incompatible"
        case disabled = "Disabled"
    }

    let source: ThreadSource
    let state: State
    var lastRefresh: Date?

    var hasIssue: Bool { state == .missing || state == .stale || state == .incompatible }

    var summary: String { "\(source.title) · \(state.rawValue)" }

    var displayLine: String {
        let refresh = lastRefresh.map { date in
            date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated,
                           time: .standard)
        }
        return summary + " · " + (refresh.map { "Refreshed \($0)" } ?? "Never refreshed")
    }

    var recoveryGuidance: String? {
        switch state {
        case .missing:
            switch source {
            case .t3: return "Open T3 Code and start or open a thread so it creates its local data."
            case .codex: return "Open a chat in Codex Desktop so it creates its local data."
            case .claude: return "Open a local session in Claude Desktop’s Code tab. Claude chat and cloud sessions are separate."
            case .orca: return "Install or update Orca on this Mac, then open it. Timebox Desk uses the CLI bundled with Orca."
            }
        case .stale where source == .orca: return "Open Orca and check that its local workspaces load, then refresh the feeds."
        case .stale: return "Check that the tool can still open its local data, then refresh the feeds."
        case .incompatible: return "This version of Timebox Desk can’t read the tool’s local format. Check for a Timebox Desk update, or disable this feed."
        default: return nil
        }
    }
}

struct FeedState {
    static let staleAfter: TimeInterval = 20
    private struct CompletionKey: Hashable {
        let thread: String
        let run: String
    }

    private struct Entry {
        var since = Date()
        var snapshot: ThreadSnapshot?
        var lastSuccess: Date?
        var enabled = true
        var failure: SourceError.Kind?
        var blockers = BlockerTracker()
        var seenCompletions: [CompletionKey: Date] = [:]
    }

    private var entries: [ThreadSource: Entry] = [:]

    mutating func enable(_ source: ThreadSource, at date: Date) { entries[source] = Entry(since: date) }

    mutating func disable(_ source: ThreadSource) { entries[source]?.enabled = false }

    struct Changes {
        var newBlocker = false
        var newCompletion = false
    }

    mutating func receive(_ result: Result<ThreadSnapshot, Error>, source: ThreadSource, at date: Date) -> Changes {
        var entry = entries[source] ?? Entry()
        var changes = Changes()
        switch result {
        case .success(let snapshot):
            let recent = date.addingTimeInterval(-120)
            entry.seenCompletions = entry.seenCompletions.filter { $0.value >= recent }
            let earliest = max(entry.lastSuccess?.addingTimeInterval(-5) ?? date, recent)
            for (threadID, completion) in snapshot.completions where completion.at <= date {
                // T3 timestamps the parent run, which can finish minutes before
                // the last background task. Only promote an observed transition.
                let finishedInBackground = entry.snapshot?.backgroundRuns[threadID] == completion.id
                    && (entry.lastSuccess ?? .distantPast) >= recent
                let finishedAt = finishedInBackground ? date : completion.at
                guard finishedAt >= recent else { continue }
                let key = CompletionKey(thread: threadID, run: completion.id)
                // A source can finish while another source in the same polling batch
                // is still loading. Allow one polling interval for that handoff.
                if entry.lastSuccess != nil, finishedAt >= earliest, entry.seenCompletions[key] == nil {
                    changes.newCompletion = true
                }
                entry.seenCompletions[key] = finishedAt
            }
            entry.snapshot = snapshot
            entry.lastSuccess = date
            entry.failure = nil
            changes.newBlocker = entry.blockers.observe(snapshot.requestIDs)
        case .failure(let error):
            entry.failure = (error as? SourceError)?.kind ?? .stale
        }
        entries[source] = entry
        return changes
    }

    func status(_ source: ThreadSource, at date: Date) -> FeedStatus {
        guard let entry = entries[source], entry.enabled else {
            return FeedStatus(source: source, state: .disabled, lastRefresh: entries[source]?.lastSuccess)
        }
        let state: FeedStatus.State
        switch entry.failure {
        case .missing: state = .missing
        case .incompatible: state = .incompatible
        case .stale: state = .stale
        case nil:
            if date.timeIntervalSince(entry.lastSuccess ?? entry.since) >= Self.staleAfter {
                state = .stale
            } else {
                state = entry.lastSuccess == nil ? .checking : .healthy
            }
        }
        return FeedStatus(source: source, state: state, lastRefresh: entry.lastSuccess)
    }

    func view(sources: [ThreadSource], selected: ThreadSource?, projectID: String?) -> ThreadSnapshot? {
        if let selected {
            guard var snapshot = entries[selected]?.snapshot?.scoped(to: projectID) else { return nil }
            for source in sources where source != selected {
                snapshot.outsideBlockers += entries[source]?.snapshot?.threads[.blocked] ?? []
            }
            snapshot.counts.outsideBlocked = snapshot.outsideBlockers.count
            return snapshot
        }
        return combined(sources)?.scoped(to: projectID)
    }

    private func combined(_ sources: [ThreadSource]) -> ThreadSnapshot? {
        var result = ThreadSnapshot()
        var projects: [String: DisplayProject] = [:]
        var hasSnapshot = false
        for source in sources {
            guard let snapshot = entries[source]?.snapshot else { continue }
            hasSnapshot = true
            var mapping: [String: String] = [:]
            for project in snapshot.projects {
                // Match workspaces by their path. Names alone can collide across accounts or repositories.
                let id: String
                if let folder = project.folder, folder.hasPrefix("/") {
                    id = URL(fileURLWithPath: folder).standardizedFileURL.path
                } else {
                    id = "\(source.rawValue)/\(project.id)"
                }
                mapping[project.id] = id
                if projects[id] == nil {
                    projects[id] = DisplayProject(id: id, title: project.title, folder: project.folder)
                }
            }
            for bucket in ThreadBucket.allCases {
                for thread in snapshot.threads[bucket] ?? [] {
                    result.append(DisplayThread(id: thread.id, title: thread.title, project: thread.project,
                                                projectID: mapping[thread.projectID] ?? "\(source.rawValue)/\(thread.projectID)",
                                                bucket: bucket, runStatus: thread.runStatus,
                                                requests: thread.requests, source: thread.source))
                }
            }
        }
        guard hasSnapshot else { return nil }
        result.projects = projects.values.sorted {
            let comparison = $0.title.localizedStandardCompare($1.title)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
        return result
    }
}
