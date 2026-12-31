import AppKit

// Integrations are read on the existing serial polling queue.
final class DesktopSources {
    private let t3URL: URL
    private let codex: CodexDesktopReader
    private let claude: ClaudeDesktopReader
    private let orca: OrcaReader
    private let isRunning: (ThreadSource) -> Bool

    init(t3URL: URL = ThreadReader.defaultURL, home: URL = FileManager.default.homeDirectoryForCurrentUser,
         orca: OrcaReader = OrcaReader(),
         isRunning: @escaping (ThreadSource) -> Bool = { source in
             let identifier = source == .codex ? "com.openai.codex" : "com.anthropic.claudefordesktop"
             return !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty
         }) {
        self.t3URL = t3URL
        self.orca = orca
        codex = CodexDesktopReader(url: home.appendingPathComponent(".codex/state_5.sqlite"))
        claude = ClaudeDesktopReader(
            root: home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions"),
            runtimeRoot: home.appendingPathComponent(".claude/sessions")
        )
        self.isRunning = isRunning
    }

    func read(_ source: ThreadSource) throws -> ThreadSnapshot {
        switch source {
        case .t3: return try ThreadReader(url: t3URL).read()
        case .codex: return try codex.read(appRunning: isRunning(.codex))
        case .claude: return try claude.read(appRunning: isRunning(.claude))
        case .orca: return try orca.read()
        }
    }
}

func projectForFolder(_ folder: String?) -> DisplayProject {
    guard let folder, !folder.isEmpty else { return DisplayProject(id: "", title: "No project") }
    let url = URL(fileURLWithPath: folder).standardizedFileURL
    return DisplayProject(id: url.path, title: url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent, folder: url.path)
}

func orderedProjects(_ projects: [String: DisplayProject]) -> [DisplayProject] {
    projects.values.sorted { left, right in
        let order = left.title.localizedStandardCompare(right.title)
        return order == .orderedSame ? left.id < right.id : order == .orderedAscending
    }
}

final class CodexDesktopReader {
    let url: URL
    private struct Rollout: Equatable {
        let modified: Date
        let length: Int
        let fileID: NSNumber?

        init?(_ path: String) {
            guard path.hasPrefix("/"),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date,
                  let length = attributes[.size] as? Int else { return nil }
            self.modified = modified
            self.length = length
            fileID = attributes[.systemFileNumber] as? NSNumber
        }
    }
    private var turnCache: [String: (file: Rollout, turn: CodexTurn)] = [:]

    init(url: URL) { self.url = url }

    func read(appRunning: Bool) throws -> ThreadSnapshot {
        let database = try LocalDatabase(url: url, source: "Codex Desktop")
        let historyURL = url.deletingLastPathComponent().appendingPathComponent("thread_history_1.sqlite")
        let history = try? LocalDatabase(url: historyURL, source: "Codex Desktop")
        var snapshot = ThreadSnapshot()
        let workspaces = readWorkspaces()
        var projects = workspaces.roots
        var activeRollouts = Set<String>()
        let cutoff = Date().addingTimeInterval(-3600)
        try database.read(Self.query) { row in
            guard let id = row[0], let title = row[1] else { return }
            let subagent = row[9] == "1"
            let updated = Date(timeIntervalSince1970: row[4].flatMap(Double.init) ?? 0)
            let published = row[6] != nil
            let path = row[3] ?? ""
            let file = Rollout(path)
            let fresh = updated >= cutoff || (file?.modified ?? .distantPast) >= cutoff
            if subagent && (!appRunning || !fresh) { return }
            var turn: CodexTurn?
            if fresh || !published {
                if let file {
                    activeRollouts.insert(path)
                    turn = readTurn(path, file: file, id: id, history: history)
                } else if fresh {
                    turn = CodexTurn.indexed(id, history: history)?.turn
                }
            }
            // Child turns contribute only while working. Their results and
            // approvals belong to the parent, including after a follow-up.
            if subagent && (turn?.status != "running" || turn?.waiting.isEmpty != true) { return }
            let folder = row[10].flatMap { workspaces.hints[$0] } ?? workspaces.hints[id]
            let project: DisplayProject
            if let projectID = row[7], let name = row[8] {
                project = DisplayProject(id: projectID, title: name, folder: folder)
            } else {
                project = projectForFolder(folder ?? row[2])
            }
            projects[project.id] = project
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

    private func readTurn(_ path: String, file: Rollout, id: String, history: LocalDatabase?) -> CodexTurn? {
        let cached = turnCache[path]
        if let cached, cached.file == file { return cached.turn }
        // Rollouts append while the turn runs. Replaced or truncated files must
        // start over, including when a new file reuses the same path.
        let turn: CodexTurn?
        if let cached, file.fileID != nil, cached.file.fileID == file.fileID,
           cached.file.length < file.length, cached.turn.endsAtNewline {
            turn = CodexTurn.read(path, from: cached.file.length, initial: cached.turn)
        } else {
            let indexed = CodexTurn.indexed(id, history: history)
            let offset = indexed?.offset ?? 0
            turn = CodexTurn.read(path, from: offset < file.length ? offset : 0)
            if turn == nil { return indexed?.turn }
        }
        guard let turn else { return nil }
        turnCache[path] = (file, turn)
        return turn
    }

    private static let query = """
    WITH desktop AS (
        SELECT id, CASE WHEN json_valid(source) THEN
            json_extract(source, '$.subagent.thread_spawn.parent_thread_id') END AS parent_id
        FROM threads
        WHERE archived = 0 AND attached_thread_parent_id IS NULL
          AND thread_source IS NOT 'guardian_review'
          AND (originator = 'Codex Desktop' COLLATE NOCASE OR originator = 'codex_work_desktop' COLLATE NOCASE)
    )
    SELECT t.id, COALESCE(NULLIF(t.name, ''), t.title), COALESCE(parent.cwd, t.cwd), t.rollout_path,
           t.updated_at, r.first_unread_turn, r.last_published_turn, p.id, p.name,
           (t.thread_source IS 'subagent' OR d.parent_id IS NOT NULL), d.parent_id
    FROM desktop d
    JOIN threads t ON t.id = d.id
    LEFT JOIN threads parent ON parent.id = d.parent_id
    LEFT JOIN thread_read_receipts r ON r.thread_id = t.id
    LEFT JOIN projects p ON p.id = COALESCE(parent.project_id, t.project_id)
    WHERE t.source NOT LIKE '{"subagent"%' OR d.parent_id IS NOT NULL
    ORDER BY t.updated_at DESC, t.id;
    """
}

private struct CodexTurn {
    var status: String?
    var completion: ThreadCompletion?
    var waiting: [String: PendingThreadRequest] = [:]
    var requests: [PendingThreadRequest] { waiting.values.sorted { $0.id < $1.id } }

    private var asyncQuestions = Set<String>()
    private(set) var endsAtNewline = false

    // The local history index is optional. Its offset points at task_started,
    // even when a single tool result is larger than the old 2 MiB tail.
    static func indexed(_ id: String, history: LocalDatabase?) -> (offset: Int, turn: CodexTurn)? {
        var result: (Int, CodexTurn)?
        try? history?.read("""
            SELECT rollout_byte_offset, status, turn_id, completed_at
            FROM thread_turns WHERE thread_id = ?
            ORDER BY rollout_ordinal DESC LIMIT 1
            """, binding: id) { row in
            var turn = CodexTurn()
            switch row[1] {
            case "inProgress": turn.status = "running"
            case "completed":
                turn.status = "completed"
                if let key = row[2], let seconds = row[3].flatMap(Double.init) {
                    turn.completion = ThreadCompletion(id: key, at: Date(timeIntervalSince1970: seconds))
                }
            case "interrupted", "failed": turn.status = row[1]
            default: return
            }
            result = (max(0, row[0].flatMap(Int.init) ?? 0), turn)
        }
        return result
    }

    static func read(_ path: String, from offset: Int, initial: CodexTurn = CodexTurn()) -> CodexTurn? {
        guard let file = fopen(path, "r") else { return nil }
        var buffer: UnsafeMutablePointer<CChar>?
        var capacity = 0
        defer { free(buffer); fclose(file) }
        guard fseeko(file, off_t(offset), SEEK_SET) == 0 else { return nil }
        var turn = initial
        let decoder = JSONDecoder()
        let timestamp = ISO8601DateFormatter()
        timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let wholeSeconds = ISO8601DateFormatter()
        // Stream one record at a time, including on older installs without the
        // index. Never retain prompt, message or tool result bodies in the cache.
        while true {
            let count = getline(&buffer, &capacity, file)
            guard count > 0, let buffer else { break }
            turn.endsAtNewline = buffer[count - 1] == 10
            let line = Data(bytesNoCopy: buffer, count: count, deallocator: .none)
            guard let entry = try? decoder.decode(CodexEvent.self, from: line) else { continue }
            let payload = entry.payload
            if entry.type == "event_msg" {
                switch payload.type {
                case "task_started", "turn_started":
                    turn.status = "running"
                    turn.completion = nil
                    turn.clearRequests()
                case "task_complete", "turn_complete":
                    turn.status = "completed"
                    turn.completion = nil
                    if let time = entry.timestamp,
                       let date = timestamp.date(from: time) ?? wholeSeconds.date(from: time) {
                        turn.completion = ThreadCompletion(id: payload.turn_id ?? time, at: date)
                    }
                    turn.clearRequests()
                case "turn_aborted":
                    turn.status = "interrupted"
                    turn.completion = nil
                    turn.clearRequests()
                case "exec_approval_request", "apply_patch_approval_request":
                    if let key = payload.call_id {
                        let kind = payload.type == "exec_approval_request" ? "command" : "file-change"
                        turn.waiting[key] = PendingThreadRequest(id: key, kind: kind)
                    }
                case "exec_command_end", "patch_apply_end":
                    if let key = payload.call_id { turn.waiting.removeValue(forKey: key) }
                case "user_message":
                    turn.clearQuestions()
                case "item_completed" where payload.item?.type == "UserMessage":
                    turn.clearQuestions()
                default: break
                }
            }
            if entry.type == "response_item", let key = payload.call_id {
                if payload.type == "function_call",
                   payload.name == "request_user_input" || payload.name == "request_user_input_async" {
                    turn.waiting[key] = PendingThreadRequest(id: key, kind: "user_input")
                    if payload.name == "request_user_input_async" { turn.asyncQuestions.insert(key) }
                } else if payload.type == "function_call_output" {
                    if turn.asyncQuestions.contains(key),
                       let reply = try? decoder.decode(QuestionReply.self, from: line),
                       let receipt = try? decoder.decode(Receipt.self, from: Data(reply.payload.output.utf8)),
                       receipt.accepted { continue }
                    turn.asyncQuestions.remove(key)
                    turn.waiting.removeValue(forKey: key)
                }
            }
        }
        guard ferror(file) == 0 else { return nil }
        // An index can briefly point into a rewritten rollout.
        if turn.status == nil { return offset > 0 ? read(path, from: 0) : nil }
        return turn
    }

    // The async tool's immediate output only acknowledges delivery. The next
    // user message or turn boundary clears it, independently of approvals.
    private mutating func clearQuestions() {
        for key in asyncQuestions { waiting.removeValue(forKey: key) }
        asyncQuestions.removeAll()
    }

    private mutating func clearRequests() {
        waiting.removeAll()
        asyncQuestions.removeAll()
    }

    // Decode the output only for the matching tool, not for large command results.
    private struct QuestionReply: Decodable {
        let payload: Payload
        struct Payload: Decodable { let output: String }
    }

    private struct Receipt: Decodable { let accepted: Bool }

    private struct CodexEvent: Decodable {
        let type: String
        let timestamp: String?
        let payload: Payload
        struct Payload: Decodable {
            let type: String?
            let name: String?
            let call_id: String?
            let turn_id: String?
            let item: Item?
            struct Item: Decodable { let type: String? }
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
        let cliSessionId: String?
        let title: String?
        let cwd: String?
        let originCwd: String?
        let isArchived: Bool?
        let lastActivityAt: Double?
        let latestUserFrameAt: Double?
        let lastTurnEdgeAt: Double?
        let completedTurns: Int?
        let lastTurnCutShort: Bool?
        let errorAt: Double?
        let lastFocusedAt: Double?
        let interruptedAwaitingPerson: Bool?
        let interruptedByQuitAt: Double?
    }

    private struct RuntimeSession: Decodable {
        let pid: Int32
        let entrypoint: String
        let sessionId: String
        let hostSessionId: String
        let status: String
        let statusUpdatedAt: Double
    }

    private struct Subagent: Decodable {
        let toolUseId: String
        let finished: Bool?
    }

    let root: URL
    private let runtimeRoot: URL
    private var cache: [URL: CacheEntry] = [:]

    init(root: URL, runtimeRoot: URL) {
        self.root = root
        self.runtimeRoot = runtimeRoot
    }

    // Desktop and T3 can both run Claude Code. Only enrich an existing
    // Desktop record with its own live worker, never count a worker twice.
    private func liveSessions() -> [String: RuntimeSession] {
        let files = try? FileManager.default.contentsOfDirectory(
            at: runtimeRoot, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
        )
        let decoder = JSONDecoder()
        var sessions: [String: RuntimeSession] = [:]
        for file in files ?? [] where file.pathExtension == "json" {
            guard let pid = Int32(file.deletingPathExtension().lastPathComponent), pid > 0, kill(pid, 0) == 0,
                  let facts = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  facts.isRegularFile == true, facts.isSymbolicLink != true,
                  let data = try? Data(contentsOf: file),
                  let worker = try? decoder.decode(RuntimeSession.self, from: data),
                  worker.pid == pid, worker.entrypoint == "claude-desktop",
                  worker.status == "busy" || worker.status == "idle",
                  worker.statusUpdatedAt > (sessions[worker.hostSessionId]?.statusUpdatedAt ?? 0) else { continue }
            sessions[worker.hostSessionId] = worker
        }
        return sessions
    }

    // Claude stores one metadata file per agent beside the CLI transcript.
    // Older versions left unfinished files behind, so limit these to the current turn.
    private func runningSubagents(_ session: Session) -> Set<String> {
        guard let start = session.latestUserFrameAt, let cwd = session.cwd, cwd.hasPrefix("/"),
              let id = session.cliSessionId, !id.isEmpty, id != ".", id != "..", !id.contains("/") else { return [] }
        let folder = cwd.replacingOccurrences(of: "[^a-zA-Z0-9]", with: "-", options: .regularExpression)
        let directory = runtimeRoot.deletingLastPathComponent().appendingPathComponent("projects")
            .appendingPathComponent(folder).appendingPathComponent(id).appendingPathComponent("subagents")
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            else { return [] }
        let decoder = JSONDecoder()
        var active = Set<String>()
        for file in files where file.lastPathComponent.hasPrefix("agent-") && file.lastPathComponent.hasSuffix(".meta.json") {
            guard let facts = try? file.resourceValues(forKeys: keys), facts.isRegularFile == true,
                  facts.isSymbolicLink != true, let modified = facts.contentModificationDate,
                  modified.timeIntervalSince1970 * 1_000 >= start,
                  let data = try? Data(contentsOf: file),
                  let agent = try? decoder.decode(Subagent.self, from: data), agent.finished != true else { continue }
            active.insert(agent.toolUseId)
        }
        return active
    }

    func read(appRunning: Bool) throws -> ThreadSnapshot {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey, .fileSizeKey, .isSymbolicLinkKey]
        func children(_ url: URL) throws -> [URL] {
            try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        }
        let roots: [URL]
        do {
            roots = try children(root)
        } catch {
            throw SourceError.storage(error, source: "Claude Desktop")
        }
        let decoder = JSONDecoder()
        var nextCache: [URL: CacheEntry] = [:]
        do {
            for group in roots where try isDirectory(group) {
                for folder in try children(group) where try isDirectory(folder) {
                    for file in try children(folder) where file.pathExtension == "json" && file.lastPathComponent.hasPrefix("local_") {
                        let facts = try file.resourceValues(forKeys: keys)
                        guard facts.isRegularFile == true, facts.isSymbolicLink != true,
                              let modified = facts.contentModificationDate, let length = facts.fileSize else { continue }
                        if let cached = cache[file], cached.modified == modified, cached.length == length {
                            nextCache[file] = cached
                            continue
                        }
                        let data = try Data(contentsOf: file)
                        guard let session = try? decoder.decode(Session.self, from: data), !session.sessionId.isEmpty,
                              session.isArchived == true || session.lastActivityAt != nil || session.latestUserFrameAt != nil
                              || session.lastTurnEdgeAt != nil || session.interruptedByQuitAt != nil else {
                            throw SourceError("Claude Desktop’s local session format isn’t supported.", kind: .incompatible)
                        }
                        nextCache[file] = CacheEntry(modified: modified, length: length, session: session)
                    }
                }
            }
        } catch let error as SourceError {
            throw error
        } catch {
            throw SourceError("Couldn’t refresh Claude Desktop’s local sessions.")
        }
        cache = nextCache
        let sessions = cache.values.map(\.session).filter { $0.isArchived != true }
        let live = appRunning ? liveSessions() : [:]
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
            let activity = session.lastActivityAt ?? start
            let running: Bool
            if let worker = live[session.sessionId], worker.sessionId == session.cliSessionId,
               worker.statusUpdatedAt > end, worker.statusUpdatedAt >= start {
                running = worker.status == "busy"
            } else {
                running = appRunning && start > end && start > (session.interruptedByQuitAt ?? 0)
                    && now - max(start, activity) < 60 * 60 * 1_000
            }
            let bucket: ThreadBucket
            let requests: [PendingThreadRequest]
            if session.interruptedAwaitingPerson == true,
               let interrupted = session.interruptedByQuitAt ?? session.lastTurnEdgeAt ?? session.latestUserFrameAt,
               interrupted >= start {
                bucket = .blocked
                requests = [PendingThreadRequest(id: "\(session.sessionId)/\(interrupted)", kind: "awaiting-person")]
            } else if running {
                bucket = .running
                requests = []
            } else if end > 0, end >= start {
                // Errors and cancelled turns also write an edge. They can be
                // unread, but don't warrant a successful completion animation.
                if session.lastTurnCutShort != true, (session.errorAt ?? 0) < end {
                    snapshot.completions[session.sessionId] = ThreadCompletion(
                        id: String(end), at: Date(timeIntervalSince1970: end / 1_000)
                    )
                }
                bucket = end > (session.lastFocusedAt ?? 0) ? .attention : .unsettled
                requests = []
            } else if end == 0, (session.completedTurns ?? 0) > 0, activity > start {
                // Older Claude Code records have a turn count but no turn edge.
                // Activity is a proxy for read status only, never a new completion.
                bucket = activity > (session.lastFocusedAt ?? 0) ? .attention : .unsettled
                requests = []
            } else {
                continue
            }
            let title = session.title ?? "Claude Code session"
            let status = bucket == .running ? "running" : "completed"
            snapshot.append(DisplayThread(id: session.sessionId, title: title, project: project.title, projectID: project.id,
                                          bucket: bucket, runStatus: status, requests: requests, source: .claude))
            if bucket == .running {
                for key in runningSubagents(session) {
                    snapshot.append(DisplayThread(id: "\(session.sessionId)/\(key)", title: title, project: project.title,
                                                  projectID: project.id, bucket: .running, runStatus: "running",
                                                  requests: [], source: .claude))
                }
            }
        }
        snapshot.projects = orderedProjects(projects)
        return snapshot
    }

    private func isDirectory(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values.isDirectory == true && values.isSymbolicLink != true
    }
}
