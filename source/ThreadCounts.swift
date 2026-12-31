import Foundation
import SQLite3

struct ThreadCounts: Equatable {
    var running = 0
    var attention = 0
    var unsettled = 0
    var blocked = 0
    var outsideBlocked = 0
}

struct DisplayProject: Equatable {
    let id: String
    let title: String
    var folder: String? = nil
}

enum ThreadSource: String, CaseIterable {
    case t3, codex, claude, orca

    var title: String {
        switch self {
        case .t3: return "T3 Code"
        case .codex: return "Codex Desktop"
        case .claude: return "Claude Desktop"
        case .orca: return "Orca"
        }
    }

    static func enabled(in settings: UserDefaults) -> [ThreadSource] {
        guard let saved = settings.stringArray(forKey: "enabledSources") else {
            return allCases.filter { $0 != .orca || OrcaReader.installedCLI != nil }
        }
        return allCases.filter { saved.contains($0.rawValue) }
    }
}

enum ThreadBucket: String, CaseIterable {
    case blocked, attention, running, unsettled

    var title: String {
        switch self {
        case .blocked: return "Blocked"
        case .attention: return "Unread results"
        case .running: return "In progress"
        case .unsettled: return "Done, unsettled"
        }
    }
}

struct PendingThreadRequest: Decodable {
    let id: String
    let kind: String
}

struct DisplayThread {
    let id: String
    let title: String
    let project: String
    let projectID: String
    let bucket: ThreadBucket
    let runStatus: String?
    let requests: [PendingThreadRequest]
    var source: ThreadSource = .t3

}

struct ThreadCompletion {
    let id: String
    let at: Date
}

struct ThreadSnapshot {
    var counts = ThreadCounts()
    var threads: [ThreadBucket: [DisplayThread]] = [:]
    var requestIDs = Set<String>()
    var projects: [DisplayProject] = []
    var outsideBlockers: [DisplayThread] = []
    var completions: [String: ThreadCompletion] = [:]
    var backgroundRuns: [String: String] = [:]

    func scoped(to projectID: String?) -> ThreadSnapshot {
        guard let projectID else { return self }
        var result = ThreadSnapshot(projects: projects)
        for bucket in ThreadBucket.allCases {
            for thread in threads[bucket] ?? [] {
                if thread.projectID == projectID {
                    result.append(thread)
                } else if bucket == .blocked {
                    result.outsideBlockers.append(thread)
                }
            }
        }
        result.counts.outsideBlocked = result.outsideBlockers.count
        return result
    }

    mutating func append(_ thread: DisplayThread) {
        threads[thread.bucket, default: []].append(thread)
        switch thread.bucket {
        case .blocked:
            counts.blocked += 1
            counts.attention += 1
            requestIDs.formUnion(thread.requests.map(\.id))
        case .attention: counts.attention += 1
        case .running: counts.running += 1
        case .unsettled: counts.unsettled += 1
        }
    }
}

struct BlockerTracker {
    private var seen: Set<String>?

    mutating func observe(_ current: Set<String>) -> Bool {
        defer { seen = current }
        guard let seen else { return false }
        return !current.isSubset(of: seen)
    }
}

struct ThreadReader {
    static let defaultURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".t3/userdata/statev2.sqlite")

    let url: URL

    func read() throws -> ThreadSnapshot {
        let database = try LocalDatabase(url: url, source: "T3 Code")
        let decoder = JSONDecoder()
        var snapshot = ThreadSnapshot()
        try database.read("SELECT project_id, title, workspace_root FROM projection_projects WHERE archived_at IS NULL AND deleted_at IS NULL ORDER BY title COLLATE NOCASE, project_id") { row in
            guard let id = row[0], let title = row[1] else { return }
            snapshot.projects.append(DisplayProject(id: id, title: title, folder: row[2]))
        }
        var hasTurnItems = false
        try database.read("SELECT 1 FROM sqlite_schema WHERE name = 'orchestration_v2_projection_turn_items'") { _ in
            hasTurnItems = true
        }
        try database.read(Self.query(hasTurnItems: hasTurnItems)) { row in
            guard let id = row[0] else { return }
            if let runID = row[7], let seconds = row[8].flatMap(Double.init) {
                snapshot.completions[id] = ThreadCompletion(id: runID, at: Date(timeIntervalSince1970: seconds))
            }
            if row[9] == "1", row[4] == "completed" { snapshot.backgroundRuns[id] = row[7] }
            guard let title = row[1], let project = row[2],
                  let bucket = row[3].flatMap(ThreadBucket.init), let projectID = row[6] else { return }
            guard let requests = try? decoder.decode([PendingThreadRequest].self, from: Data((row[5] ?? "[]").utf8)) else {
                throw SourceError("T3 Code’s request format isn’t supported.", kind: .incompatible)
            }
            snapshot.append(DisplayThread(id: id, title: title, project: project, projectID: projectID,
                                          bucket: bucket, runStatus: row[4], requests: requests))
        }
        return snapshot
    }

    // The turn item projection can outlive the parent run. Match T3's partial
    // index so polling never needs to scan the entire tool history.
    private static let backgroundThreads = """
        SELECT i.thread_id, CASE WHEN i.type = 'subagent'
            THEN json_extract(i.payload_json, '$.childThreadId') END AS child_id, i.status
        FROM orchestration_v2_projection_turn_items i
        LEFT JOIN orchestration_v2_projection_runs r ON r.run_id = i.run_id
        WHERE i.type IN ('command_execution', 'dynamic_tool', 'subagent')
          AND i.status IN ('pending', 'running', 'waiting')
          AND r.status IS NOT 'rolled_back'
          AND (i.type <> 'dynamic_tool' OR json_extract(i.payload_json, '$.input.persistent') IS NOT 1)
          AND (i.type <> 'command_execution' OR json_extract(i.payload_json, '$.monitor') IS NOT 1)
        """

    // T3's latest executed run is ordered by actual completion, since a held run
    // can execute after a run with a higher ordinal.
    private static func query(hasTurnItems: Bool) -> String {
        let background = hasTurnItems ? backgroundThreads : "SELECT NULL, NULL, NULL WHERE 0"
        return """
        WITH RECURSIVE listed AS MATERIALIZED (
          SELECT t.thread_id, t.title, p.title AS project, p.project_id, t.updated_at,
                 json_extract(t.payload_json, '$.lastVisitedAt') AS visited,
                 json_extract(t.payload_json, '$.settledAt') AS settled_at,
                 json_extract(t.payload_json, '$.settledOverride') AS settled_override,
                 json_extract(t.payload_json, '$.snoozedAt') AS snoozed_at,
                 COALESCE(julianday(json_extract(t.payload_json, '$.snoozedUntil')) > julianday('now'), 0) AS snoozed
          FROM orchestration_v2_projection_threads t
          JOIN projection_projects p ON p.project_id = t.project_id
          WHERE t.archived_at IS NULL AND t.deleted_at IS NULL
            AND p.archived_at IS NULL AND p.deleted_at IS NULL
            AND json_extract(t.payload_json, '$.lineage.relationshipToParent') IS NOT 'subagent'
            AND json_extract(t.payload_json, '$.lineage.sideChat') IS NOT 1
            AND json_extract(t.payload_json, '$.lineage.workflowStep') IS NOT 1
            AND json_type(t.payload_json, '$.delegatedFrom') IS NOT 'object'
            AND json_extract(t.payload_json, '$.handoff.state') IS NOT 'departed'
        ), owners(request_id, thread_id) AS (
          -- T3 surfaces a subagent's pending question on its listed ancestor.
          -- Walk only from pending requests. UNION also stops malformed cycles.
          SELECT runtime_request_id, thread_id
          FROM orchestration_v2_projection_runtime_requests
          WHERE status = 'pending' AND kind NOT IN ('auth_refresh', 'dynamic_tool_call')
          UNION
          SELECT o.request_id, json_extract(child.payload_json, '$.lineage.parentThreadId')
          FROM owners o
          JOIN orchestration_v2_projection_threads child ON child.thread_id = o.thread_id
          WHERE child.archived_at IS NULL AND child.deleted_at IS NULL
            AND json_extract(child.payload_json, '$.lineage.relationshipToParent') = 'subagent'
            AND json_type(child.payload_json, '$.delegatedFrom') IS NOT 'object'
            AND json_extract(child.payload_json, '$.handoff.state') IS NOT 'departed'
        ), pending AS MATERIALIZED (
          SELECT t.thread_id, MAX(request.created_at) AS newest,
                 json_group_array(json_object('id', request.runtime_request_id, 'kind', request.kind)) AS requests
          FROM owners o
          JOIN orchestration_v2_projection_runtime_requests request ON request.runtime_request_id = o.request_id
          JOIN listed t ON t.thread_id = o.thread_id
          WHERE (
              NOT t.snoozed OR request.kind <> 'user_input'
              OR COALESCE(julianday(request.created_at) > julianday(t.snoozed_at), 1)
            )
          GROUP BY t.thread_id
        ), items(thread_id, child_id, status) AS MATERIALIZED (
          \(background)
        ), background AS (
          SELECT thread_id, MAX(child_id IS NULL) AS own_work FROM items GROUP BY thread_id
        ), workers(thread_id) AS (
          -- Provider-native children may have no run. App-owned children can
          -- appear in both projections, so union their IDs before counting.
          SELECT child_id FROM items WHERE child_id IS NOT NULL AND status = 'running'
          UNION
          SELECT thread_id FROM orchestration_v2_projection_runs
          -- Match the active-run partial index, excluding queued and waiting workers.
          WHERE status IN ('queued', 'preparing', 'starting', 'running', 'waiting')
            AND status IN ('preparing', 'starting', 'running')
        ), facts AS (
          SELECT t.*, r.status, r.run_id, r.completed_at, pending.requests,
                 background.thread_id IS NOT NULL AS working, background.own_work,
                 COALESCE(pending.newest, r.completed_at, r.requested_at, t.updated_at) AS activity,
                 EXISTS (
                   SELECT 1 FROM orchestration_v2_projection_runs queued
                   WHERE queued.thread_id = t.thread_id AND queued.status = 'queued'
                     AND json_extract(queued.payload_json, '$.queueHeld') IS NOT 1
                 ) AS queued
          FROM listed t
          LEFT JOIN pending ON pending.thread_id = t.thread_id
          LEFT JOIN background ON background.thread_id = t.thread_id
          LEFT JOIN orchestration_v2_projection_runs r ON r.run_id = (
            SELECT latest.run_id FROM orchestration_v2_projection_runs latest
            WHERE latest.thread_id = t.thread_id AND latest.status <> 'queued'
              AND NOT (
                latest.status = 'cancelled'
                AND json_extract(latest.payload_json, '$.startedAt') IS NULL
              )
            ORDER BY latest.completed_at IS NULL DESC, latest.completed_at DESC,
                     latest.ordinal DESC, latest.run_id DESC
            LIMIT 1
          )
          WHERE NOT t.snoozed OR pending.requests IS NOT NULL
        ), bucketed AS (
          SELECT *, CASE
            WHEN requests IS NOT NULL THEN 'blocked'
            WHEN status IN ('preparing', 'starting', 'running', 'waiting')
              OR (queued AND (status IS NULL OR status = 'completed')) THEN 'running'
            WHEN settled_override = 'settled'
              OR (settled_at IS NOT NULL AND settled_override IS NOT 'active') THEN NULL
            WHEN status = 'completed' AND working THEN CASE WHEN own_work THEN 'running' END
            WHEN status IN ('completed', 'failed') AND completed_at IS NOT NULL THEN
              CASE WHEN visited IS NULL OR julianday(completed_at) > julianday(visited)
                THEN 'attention' ELSE 'unsettled' END
          END AS bucket,
          CASE WHEN status = 'completed' AND NOT working AND NOT queued AND requests IS NULL
            THEN CAST(strftime('%s', completed_at) AS REAL) END AS completion_time
          FROM facts
        )
        SELECT thread_id, title, project, bucket, status, requests, project_id, run_id, completion_time, working, activity
        FROM bucketed WHERE bucket IS NOT NULL OR (working AND status = 'completed')
          OR completion_time >= unixepoch('now', '-3 minutes')
        UNION ALL
        SELECT c.thread_id, c.title, root.project, 'running', 'running', NULL, root.project_id,
               NULL, NULL, 0, c.updated_at
        FROM workers w
        JOIN orchestration_v2_projection_threads c ON c.thread_id = w.thread_id
        JOIN listed root ON root.thread_id = COALESCE(json_extract(c.payload_json, '$.lineage.rootThreadId'),
                                                       json_extract(c.payload_json, '$.lineage.parentThreadId'))
        WHERE c.archived_at IS NULL AND c.deleted_at IS NULL AND NOT root.snoozed
          AND json_extract(c.payload_json, '$.lineage.relationshipToParent') = 'subagent'
          AND json_type(c.payload_json, '$.delegatedFrom') IS NOT 'object'
          AND json_extract(c.payload_json, '$.handoff.state') IS NOT 'departed'
          AND NOT EXISTS (SELECT 1 FROM owners o WHERE o.thread_id = c.thread_id)
        ORDER BY activity DESC, thread_id;
        """
    }
}

struct SourceError: LocalizedError {
    enum Kind { case missing, stale, incompatible }

    let kind: Kind
    let errorDescription: String?

    init(_ message: String, kind: Kind = .stale) {
        self.kind = kind
        errorDescription = message
    }

    static func storage(_ error: Error, source: String) -> Self {
        let fault = error as NSError
        let causes = [fault, fault.userInfo[NSUnderlyingErrorKey] as? NSError].compactMap { $0 }
        if causes.contains(where: {
            ($0.domain == NSCocoaErrorDomain &&
                [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains($0.code)) ||
                ($0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOENT))
        }) {
            return Self("No local data found for \(source).", kind: .missing)
        }
        if causes.contains(where: { $0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOTDIR) }) {
            return Self("\(source)’s local data format isn’t supported.", kind: .incompatible)
        }
        return Self("Couldn’t read \(source)’s local data.")
    }
}

final class LocalDatabase {
    private var database: OpaquePointer?
    private let source: String

    init(url: URL, source: String) throws {
        self.source = source
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            throw SourceError.storage(error, source: source)
        }
        let code = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil)
        guard code == SQLITE_OK else {
            sqlite3_close(database)
            database = nil
            throw Self.error(code, source: source)
        }
        sqlite3_busy_timeout(database, 800)
    }

    deinit { sqlite3_close(database) }

    func read(_ sql: String, binding: String? = nil, row: ([String?]) throws -> Void) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let prepared = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK else { throw Self.error(prepared, source: source) }
        if let binding {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            let code = sqlite3_bind_text(statement, 1, binding, -1, transient)
            guard code == SQLITE_OK else { throw Self.error(code, source: source) }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return
            case SQLITE_ROW:
                let values = (0..<sqlite3_column_count(statement)).map { index in
                    sqlite3_column_text(statement, index).map { String(cString: $0) }
                }
                try row(values)
            case let code: throw Self.error(code, source: source)
            }
        }
    }

    private static func error(_ code: Int32, source: String) -> SourceError {
        switch code & 0xff {
        case SQLITE_ERROR, SQLITE_SCHEMA, SQLITE_NOTADB, SQLITE_CORRUPT, SQLITE_FORMAT:
            return SourceError("\(source)’s local data format isn’t supported.", kind: .incompatible)
        default:
            return SourceError("Couldn’t refresh \(source)’s local data.")
        }
    }
}
