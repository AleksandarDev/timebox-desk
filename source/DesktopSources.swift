import AppKit

// The selected integration is read on the existing serial polling queue.
final class DesktopSources {
    private let t3URL: URL
    private let codex: CodexDesktopReader
    private let claude: ClaudeDesktopReader

    init(t3URL: URL = ThreadReader.defaultURL, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.t3URL = t3URL
        codex = CodexDesktopReader(url: home.appendingPathComponent(".codex/state_5.sqlite"))
        claude = ClaudeDesktopReader(root: home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions"))
    }

    func read(_ source: ThreadSource) throws -> ThreadSnapshot {
        switch source {
        case .t3: return try ThreadReader(url: t3URL).read()
        case .codex: return try codex.read()
        case .claude: return try claude.read()
        }
    }
}

private func projectForFolder(_ folder: String?) -> DisplayProject {
    guard let folder, !folder.isEmpty else { return DisplayProject(id: "", title: "No project") }
    let url = URL(fileURLWithPath: folder).standardizedFileURL
    return DisplayProject(id: url.path, title: url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent, folder: url.path)
}

private func orderedProjects(_ projects: [String: DisplayProject]) -> [DisplayProject] {
    projects.values.sorted { left, right in
        let order = left.title.localizedStandardCompare(right.title)
        return order == .orderedSame ? left.id < right.id : order == .orderedAscending
    }
}

final class CodexDesktopReader {
    let url: URL
    private var turnCache: [String: (modified: Date, length: Int, turn: CodexTurn)] = [:]

    init(url: URL) { self.url = url }

    func read() throws -> ThreadSnapshot {
        let database = try LocalDatabase(url: url, source: "Codex Desktop")
        var snapshot = ThreadSnapshot()
        let workspaces = readWorkspaces()
        var projects = workspaces.roots
        var activeRollouts = Set<String>()
        let now = Date()
        let appRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").isEmpty
        try database.read(Self.query) { row in
            guard let id = row[0], let title = row[1] else { return }
            let project: DisplayProject
            if let projectID = row[7], let name = row[8] {
                project = DisplayProject(id: projectID, title: name, folder: workspaces.hints[id])
            } else {
                project = projectForFolder(workspaces.hints[id] ?? row[2])
            }
            projects[project.id] = project
            let updated = row[4].flatMap(Double.init) ?? 0
            let published = row[6] != nil
            // Read the recent lifecycle records for active work and older sessions
            // with no desktop read receipt. A published receipt avoids opening
            // archived rollouts simply to identify older reviewed completions.
            let fresh = now.timeIntervalSince1970 - updated < 60 * 60
            let turn = (fresh || !published) ? row[3].flatMap { path in
                activeRollouts.insert(path)
                return self.readTurn(path)
            } : nil
            if let completion = turn?.completion {
                snapshot.completions[id] = completion
            }
            let bucket: ThreadBucket
            let requests: [PendingThreadRequest]
            if turn?.status == "running", fresh, appRunning {
                requests = turn?.requests ?? []
                bucket = requests.isEmpty ? .running : .blocked
            } else if row[5] != nil {
                bucket = .attention
                requests = []
            } else if published || turn?.status == "completed" {
                bucket = .unsettled
                requests = []
            } else {
                return
            }
            snapshot.append(DisplayThread(id: id, title: title, project: project.title, projectID: project.id,
                                          bucket: bucket, runStatus: turn?.status, requests: requests, source: .codex))
        }
        turnCache = turnCache.filter { activeRollouts.contains($0.key) }
        snapshot.projects = orderedProjects(projects)
        return snapshot
    }

    private func readWorkspaces() -> (roots: [String: DisplayProject], hints: [String: String]) {
        let file = url.deletingLastPathComponent().appendingPathComponent(".codex-global-state.sqlite")
        guard FileManager.default.fileExists(atPath: file.path),
              let settings = try? LocalDatabase(url: file, source: "Codex Desktop") else { return ([:], [:]) }
        let decoder = JSONDecoder()
        var roots: [String: DisplayProject] = [:]
        var hints: [String: String] = [:]
        try? settings.read("""
            SELECT key, value FROM settings
            WHERE key GLOB 'electron-owner-value:electron-saved-workspace-roots:*'
               OR key GLOB 'electron-owner-value:thread-workspace-root-hints:*'
            ORDER BY key;
            """) { row in
            guard let key = row[0], let contents = row[1] else { return }
            let data = Data(contents.utf8)
            if key.hasPrefix("electron-owner-value:electron-saved-workspace-roots:"),
               let folders = try? decoder.decode([String].self, from: data) {
                for folder in folders {
                    let project = projectForFolder(folder)
                    roots[project.id] = project
                }
            } else if let known = try? decoder.decode([String: String].self, from: data) {
                hints.merge(known) { first, _ in first }
            }
        }
        return (roots, hints)
    }

    private func readTurn(_ path: String) -> CodexTurn? {
        let location = URL(fileURLWithPath: path)
        guard let values = try? location.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate, let length = values.fileSize else { return nil }
        if let cached = turnCache[path], cached.modified == modified, cached.length == length { return cached.turn }
        guard let turn = CodexTurn.read(path: path) else { return nil }
        turnCache[path] = (modified, length, turn)
        return turn
    }

    private static let query = """
    SELECT t.id, COALESCE(NULLIF(t.name, ''), t.title), t.cwd, t.rollout_path,
           t.updated_at, r.first_unread_turn, r.last_published_turn, p.id, p.name
    FROM threads t
    LEFT JOIN thread_read_receipts r ON r.thread_id = t.id
    LEFT JOIN projects p ON p.id = t.project_id
    WHERE t.archived = 0 AND t.attached_thread_parent_id IS NULL
      AND COALESCE(t.thread_source, '') NOT IN ('subagent', 'guardian_review')
      AND t.source NOT LIKE '{"subagent"%'
      AND (t.originator = 'Codex Desktop' COLLATE NOCASE OR t.originator = 'codex_work_desktop' COLLATE NOCASE)
    ORDER BY t.updated_at DESC, t.id;
    """
}

private struct CodexTurn {
    var status: String?
    var completion: ThreadCompletion?
    var waiting: [String: PendingThreadRequest] = [:]
    var requests: [PendingThreadRequest] { waiting.values.sorted { $0.id < $1.id } }

    static func read(path: String) -> CodexTurn? {
        guard path.hasPrefix("/"), let file = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? file.close() }
        guard let end = try? file.seekToEnd(), end > 0 else { return nil }
        let limit: UInt64 = 2_097_152
        let start = end > limit ? end - limit : 0
        do { try file.seek(toOffset: start) } catch { return nil }
        guard let tail = try? file.read(upToCount: Int(end - start)) else { return nil }
        var turn = CodexTurn()
        let decoder = JSONDecoder()
        let timestamp = ISO8601DateFormatter()
        timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let wholeSeconds = ISO8601DateFormatter()
        let lines = tail.split(separator: 10)
        for line in lines.dropFirst(start > 0 ? 1 : 0) {
            guard let entry = try? decoder.decode(CodexEvent.self, from: Data(line)) else { continue }
            let payload = entry.payload
            if entry.type == "event_msg" {
                switch payload.type {
                case "task_started", "turn_started":
                    turn.status = "running"
                    turn.completion = nil
                    turn.waiting.removeAll()
                case "task_complete", "turn_complete":
                    turn.status = "completed"
                    turn.completion = nil
                    if let time = entry.timestamp,
                       let date = timestamp.date(from: time) ?? wholeSeconds.date(from: time) {
                        turn.completion = ThreadCompletion(id: payload.turn_id ?? time, at: date)
                    }
                    turn.waiting.removeAll()
                case "turn_aborted":
                    turn.status = "interrupted"
                    turn.completion = nil
                    turn.waiting.removeAll()
                case "exec_approval_request", "apply_patch_approval_request":
                    if let key = payload.call_id {
                        let kind = payload.type == "exec_approval_request" ? "command" : "file-change"
                        turn.waiting[key] = PendingThreadRequest(id: key, kind: kind)
                    }
                case "exec_command_end", "patch_apply_end":
                    if let key = payload.call_id { turn.waiting.removeValue(forKey: key) }
                default: break
                }
            }
            if entry.type == "response_item", let key = payload.call_id {
                if payload.type == "function_call", payload.name == "request_user_input" {
                    turn.waiting[key] = PendingThreadRequest(id: key, kind: "user_input")
                } else if payload.type == "function_call_output" {
                    turn.waiting.removeValue(forKey: key)
                }
            }
        }
        return turn
    }

    private struct CodexEvent: Decodable {
        let type: String
        let timestamp: String?
        let payload: Payload
        struct Payload: Decodable {
            let type: String?
            let name: String?
            let call_id: String?
            let turn_id: String?
        }
    }
}

final class ClaudeDesktopReader {
    private struct CacheEntry {
        let modified: Date
        let length: Int
        let session: Session
    }

    private struct Session: Decodable {
        let sessionId: String
        let title: String?
        let cwd: String?
        let originCwd: String?
        let isArchived: Bool?
        let lastActivityAt: Double?
        let latestUserFrameAt: Double?
        let lastTurnEdgeAt: Double?
        let lastFocusedAt: Double?
        let interruptedAwaitingPerson: Bool?
        let interruptedByQuitAt: Double?
    }

    let root: URL
    private var cache: [URL: CacheEntry] = [:]

    init(root: URL) { self.root = root }

    func read() throws -> ThreadSnapshot {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey, .fileSizeKey, .isSymbolicLinkKey]
        func children(_ url: URL) throws -> [URL] {
            try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        }
        guard let roots = try? children(root) else {
            throw SourceError("Couldn’t read Claude Desktop’s local Code sessions.")
        }
        var nextCache: [URL: CacheEntry] = [:]
        for group in roots {
            guard isDirectory(group), let folders = try? children(group) else { continue }
            for folder in folders {
                guard isDirectory(folder), let files = try? children(folder) else { continue }
                for file in files where file.pathExtension == "json" && file.lastPathComponent.hasPrefix("local_") {
                    guard let facts = try? file.resourceValues(forKeys: keys),
                          facts.isRegularFile == true, facts.isSymbolicLink != true,
                          let modified = facts.contentModificationDate, let length = facts.fileSize else { continue }
                    if let cached = cache[file], cached.modified == modified, cached.length == length {
                        nextCache[file] = cached
                    } else if let data = try? Data(contentsOf: file),
                              let session = try? JSONDecoder().decode(Session.self, from: data) {
                        nextCache[file] = CacheEntry(modified: modified, length: length, session: session)
                    }
                }
            }
        }
        cache = nextCache
        let sessions = cache.values.map(\.session).filter { $0.isArchived != true }
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.anthropic.claudefordesktop").isEmpty
        let now = Date().timeIntervalSince1970 * 1_000
        var projects: [String: DisplayProject] = [:]
        var snapshot = ThreadSnapshot()
        var seen = Set<String>()
        for session in sessions.sorted(by: { ($0.lastActivityAt ?? 0) > ($1.lastActivityAt ?? 0) }) {
            guard seen.insert(session.sessionId).inserted else { continue }
            let project = projectForFolder(session.originCwd ?? session.cwd)
            projects[project.id] = project
            let start = session.latestUserFrameAt ?? 0
            let end = session.lastTurnEdgeAt ?? 0
            let bucket: ThreadBucket
            let requests: [PendingThreadRequest]
            if session.interruptedAwaitingPerson == true, let interrupted = session.interruptedByQuitAt {
                bucket = .blocked
                requests = [PendingThreadRequest(id: "\(session.sessionId)/\(interrupted)", kind: "awaiting-person")]
            } else if running, start > end, now - (session.lastActivityAt ?? start) < 60 * 60 * 1_000 {
                bucket = .running
                requests = []
            } else if end > 0, end >= start {
                snapshot.completions[session.sessionId] = ThreadCompletion(
                    id: String(end), at: Date(timeIntervalSince1970: end / 1_000)
                )
                bucket = end > (session.lastFocusedAt ?? 0) ? .attention : .unsettled
                requests = []
            } else {
                continue
            }
            let title = session.title ?? "Claude Code session"
            let status = bucket == .running ? "running" : "completed"
            snapshot.append(DisplayThread(id: session.sessionId, title: title, project: project.title, projectID: project.id,
                                          bucket: bucket, runStatus: status, requests: requests, source: .claude))
        }
        snapshot.projects = orderedProjects(projects)
        return snapshot
    }

    private func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }
}
