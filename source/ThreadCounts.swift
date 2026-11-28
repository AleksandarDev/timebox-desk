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
    case t3, codex, claude

    var title: String {
        switch self {
        case .t3: return "T3 Code"
        case .codex: return "Codex Desktop"
        case .claude: return "Claude Desktop"
        }
    }

    var statusLabel: String {
        self == .claude ? "Claude Desktop Code sessions" : title
    }

    static func enabled(in settings: UserDefaults) -> [ThreadSource] {
        guard let saved = settings.stringArray(forKey: "enabledSources") else { return allCases }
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
        try database.read(Self.query) { row in
            guard let id = row[0] else { return }
            if let runID = row[7], let seconds = row[8].flatMap(Double.init) {
                snapshot.completions[id] = ThreadCompletion(id: runID, at: Date(timeIntervalSince1970: seconds))
            }
            guard let title = row[1], let project = row[2],
                  let bucket = row[3].flatMap(ThreadBucket.init), let projectID = row[6] else { return }
            let requests = try decoder.decode([PendingThreadRequest].self, from: Data((row[5] ?? "[]").utf8))
            snapshot.append(DisplayThread(id: id, title: title, project: project, projectID: projectID,
                                          bucket: bucket, runStatus: row[4], requests: requests))
        }
        return snapshot
    }

    // T3's latest executed run is ordered by actual completion, since a held run
    // can execute after a run with a higher ordinal.
    private static let query = """
    WITH listed AS MATERIALIZED (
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
    ), pending AS MATERIALIZED (
      SELECT request.thread_id, MAX(request.created_at) AS newest,
             json_group_array(json_object('id', request.runtime_request_id, 'kind', request.kind)) AS requests
      FROM orchestration_v2_projection_runtime_requests request
      JOIN listed t ON t.thread_id = request.thread_id
      WHERE request.status = 'pending'
        AND request.kind NOT IN ('auth_refresh', 'dynamic_tool_call')
        AND (
          NOT t.snoozed OR request.kind <> 'user_input'
          OR COALESCE(julianday(request.created_at) > julianday(t.snoozed_at), 1)
        )
      GROUP BY request.thread_id
    ), facts AS (
      SELECT t.*, r.status, r.run_id, r.completed_at, pending.requests,
             COALESCE(pending.newest, r.completed_at, r.requested_at, t.updated_at) AS activity,
             EXISTS (
               SELECT 1 FROM orchestration_v2_projection_runs queued
               WHERE queued.thread_id = t.thread_id AND queued.status = 'queued'
                 AND json_extract(queued.payload_json, '$.queueHeld') IS NOT 1
             ) AS queued
      FROM listed t
      LEFT JOIN pending ON pending.thread_id = t.thread_id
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
        WHEN status IN ('completed', 'failed') AND completed_at IS NOT NULL THEN
          CASE WHEN visited IS NULL OR julianday(completed_at) > julianday(visited)
            THEN 'attention' ELSE 'unsettled' END
      END AS bucket,
      CASE WHEN status = 'completed' AND NOT queued AND requests IS NULL
        AND julianday(completed_at) >= julianday('now', '-3 minutes')
        THEN CAST(strftime('%s', completed_at) AS REAL) END AS completion_time
      FROM facts
    )
    SELECT thread_id, title, project, bucket, status, requests, project_id, run_id, completion_time
    FROM bucketed WHERE bucket IS NOT NULL OR completion_time IS NOT NULL
    ORDER BY activity DESC, thread_id;
    """
}

struct SourceError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

final class LocalDatabase {
    private var database: OpaquePointer?
    private let source: String

    init(url: URL, source: String) throws {
        self.source = source
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(database)
            database = nil
            throw SourceError("Couldn’t open \(source)’s local database.")
        }
        sqlite3_busy_timeout(database, 800)
    }

    deinit { sqlite3_close(database) }

    func read(_ sql: String, row: ([String?]) throws -> Void) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw error() }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return
            case SQLITE_ROW:
                let values = (0..<sqlite3_column_count(statement)).map { index in
                    sqlite3_column_text(statement, index).map { String(cString: $0) }
                }
                try row(values)
            default: throw error()
            }
        }
    }

    private func error() -> SourceError {
        let detail = sqlite3_errmsg(database).map { String(cString: $0) } ?? "Unknown error"
        return SourceError("Couldn’t read \(source)’s threads. \(detail)")
    }
}
