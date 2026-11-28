import Foundation

enum FeedMode: String, CaseIterable {
    case combined, slideshow, t3, codex, claude

    var source: ThreadSource? { ThreadSource(rawValue: rawValue) }

    var title: String {
        switch self {
        case .combined: return "Combined"
        case .slideshow: return "Slideshow"
        default: return source?.title ?? "Combined"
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
        var hasError = false
        var blockers = BlockerTracker()
        var seenCompletions: [CompletionKey: Date] = [:]
    }

    private var entries: [ThreadSource: Entry] = [:]

    mutating func enable(_ source: ThreadSource, at date: Date) { entries[source] = Entry(since: date) }

    mutating func disable(_ source: ThreadSource) { entries.removeValue(forKey: source) }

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
            for (threadID, completion) in snapshot.completions where completion.at >= recent && completion.at <= date {
                let key = CompletionKey(thread: threadID, run: completion.id)
                // A source can finish while another source in the same polling batch
                // is still loading. Allow one polling interval for that handoff.
                if entry.lastSuccess != nil, completion.at >= earliest, entry.seenCompletions[key] == nil {
                    changes.newCompletion = true
                }
                entry.seenCompletions[key] = completion.at
            }
            entry.snapshot = snapshot
            entry.lastSuccess = date
            entry.hasError = false
            changes.newBlocker = entry.blockers.observe(snapshot.requestIDs)
        case .failure:
            entry.hasError = true
        }
        entries[source] = entry
        return changes
    }

    func staleSources(_ sources: [ThreadSource], at date: Date) -> [ThreadSource] {
        sources.filter { source in
            guard let entry = entries[source] else { return false }
            if let updated = entry.lastSuccess { return date.timeIntervalSince(updated) >= Self.staleAfter }
            return entry.hasError || date.timeIntervalSince(entry.since) >= Self.staleAfter
        }
    }

    func view(sources: [ThreadSource], selected: ThreadSource?, projectID: String?) -> ThreadSnapshot? {
        if sources.isEmpty { return ThreadSnapshot() }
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
