import Foundation
import SQLite3

struct FeedFixtures {
    let home: URL
    let t3: URL
    let codex: URL
    let claude: URL
    var orca: URL { home.appendingPathComponent("orca") }
    let now: Date

    init(home: URL, now: Date = Date()) {
        self.home = home
        self.now = now
        t3 = home.appendingPathComponent("t3.sqlite")
        codex = home.appendingPathComponent(".codex/state_5.sqlite")
        claude = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/workspace")
    }

    func reader() -> DesktopSources {
        DesktopSources(t3URL: t3, home: home, orca: OrcaReader(executable: orca), isRunning: { _ in true })
    }

    func seed() throws {
        try prepareFolders()
        try buildT3()
        try buildCodex()
        let old = now.addingTimeInterval(-30)
        try writeClaude("working", ["lastActivityAt": millis(now), "latestUserFrameAt": millis(now)])
        try writeClaude("finishing", ["lastActivityAt": millis(now), "latestUserFrameAt": millis(now)])
        try writeClaude("reviewed", ["lastTurnEdgeAt": millis(old), "lastFocusedAt": millis(now)])
        try writeOrcaActivity(working: "working", finishing: "working", at: now)
    }

    func seedIncompatible() throws {
        try prepareFolders()
        for file in [t3, codex] { try execute("CREATE TABLE unrelated(id TEXT);", on: file) }
        try writeClaude("changed_schema", ["finishedAt": millis(now)])
        try writeOrca([["changed_schema": true]])
    }

    func addBlockerAndCompletion(at date: Date) throws {
        let time = timestamp(date)
        try execute("""
            INSERT INTO orchestration_v2_projection_runtime_requests VALUES
                ('t3-question', 'working', 'user_input', 'pending', '\(time)');
            UPDATE orchestration_v2_projection_runs SET status = 'completed', completed_at = '\(time)'
            WHERE run_id = 'finishing-run';
            """, on: t3)

        try writeCodex("working", events: [
            event("task_started", at: now),
            event("exec_approval_request", at: date, fields: ["call_id": "codex-approval"]),
            event("function_call", at: date, type: "response_item",
                  fields: ["call_id": "codex-question", "name": "request_user_input"])
        ])
        try writeCodex("finishing", events: [event("task_started", at: now),
                event("task_complete", at: date, fields: ["turn_id": "codex-finished"])])
        try execute("INSERT INTO thread_read_receipts VALUES ('finishing', 'codex-finished', 'codex-finished');",
                    on: codex)

        try writeClaude("working", ["lastActivityAt": millis(date), "latestUserFrameAt": millis(now),
                                    "interruptedAwaitingPerson": true, "interruptedByQuitAt": millis(date)])
        try writeClaude("finishing", ["latestUserFrameAt": millis(now), "lastTurnEdgeAt": millis(date),
                                      "lastFocusedAt": millis(now.addingTimeInterval(-2))])
        try writeOrcaActivity(working: "blocked", finishing: "done", at: date)
    }

    func resolveBlockers(at date: Date, finishedAt: Date) throws {
        try execute("UPDATE orchestration_v2_projection_runtime_requests SET status = 'resolved';", on: t3)
        try writeCodex("working", events: [
            event("task_started", at: now),
            event("exec_approval_request", at: date, fields: ["call_id": "codex-approval"]),
            event("function_call", at: date, type: "response_item",
                  fields: ["call_id": "codex-question", "name": "request_user_input"]),
            event("exec_command_end", at: date, fields: ["call_id": "codex-approval"]),
            event("function_call_output", at: date, type: "response_item", fields: ["call_id": "codex-question"])
        ])
        try writeClaude("working", ["lastActivityAt": millis(date), "latestUserFrameAt": millis(date),
                                    "interruptedAwaitingPerson": false])
        try writeOrcaActivity(working: "working", finishing: "done", at: finishedAt)
    }

    private func prepareFolders() throws {
        for folder in [codex.deletingLastPathComponent(), claude] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try installOrcaFixture()
    }

    func installOrcaFixture(command: String = #"exec /bin/cat "$0.json""#) throws {
        let script = """
            #!/bin/sh
            [ "$*" = "worktree ps --environment local --limit 2000 --json" ] || exit 1
            \(command)
            """
        try script.write(to: orca, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: orca.path)
    }

    private func writeOrcaActivity(working: String, finishing: String, at date: Date) throws {
        try writeOrca([orcaWorkspace([
            orcaAgent("working", working, at: date),
            orcaAgent("finishing", finishing, at: date, unread: finishing == "done"),
            orcaAgent("reviewed", "done", at: now.addingTimeInterval(-30))
        ])])
    }

    func orcaAgent(_ id: String, _ state: String, at date: Date, unread: Bool = false) -> [String: Any] {
        ["paneKey": "pane-\(id)", "orcaSessionId": id, "agentType": "codex",
         "state": state, "stateStartedAt": millis(date),
         "mainAgent": ["state": state, "stateStartedAt": millis(date)],
         "activity": ["listed": true, "status": state, "unread": unread]]
    }

    func orcaWorkspace(_ agents: [[String: Any]], path: String = "/fixture", host: String = "local",
                       archived: Bool = false) -> [String: Any] {
        ["hostId": host, "path": path, "isArchived": archived, "agents": agents]
    }

    func writeOrca(_ workspaces: [[String: Any]], truncated: Bool = false) throws {
        let json = try JSONSerialization.data(withJSONObject: [
            "ok": true, "result": ["worktrees": workspaces, "truncated": truncated]
        ])
        try json.write(to: orca.appendingPathExtension("json"), options: .atomic)
    }

    private func buildT3() throws {
        let start = timestamp(now)
        let old = timestamp(now.addingTimeInterval(-30))
        try execute("""
            CREATE TABLE projection_projects (project_id TEXT PRIMARY KEY, title TEXT,
                archived_at TEXT, deleted_at TEXT, workspace_root TEXT);
            CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, project_id TEXT,
                title TEXT, updated_at TEXT, archived_at TEXT, deleted_at TEXT, payload_json TEXT);
            CREATE TABLE orchestration_v2_projection_runs (run_id TEXT PRIMARY KEY, thread_id TEXT, status TEXT,
                ordinal INTEGER, completed_at TEXT, requested_at TEXT, payload_json TEXT);
            CREATE TABLE orchestration_v2_projection_runtime_requests (runtime_request_id TEXT PRIMARY KEY,
                thread_id TEXT, kind TEXT, status TEXT, created_at TEXT);
            INSERT INTO projection_projects VALUES ('project', 'Fixture', NULL, NULL, NULL);
            INSERT INTO orchestration_v2_projection_threads VALUES
                ('working', 'project', 'Working', '\(start)', NULL, NULL, '{}'),
                ('finishing', 'project', 'Finishing', '\(start)', NULL, NULL, '{}'),
                ('reviewed', 'project', 'Reviewed', '\(start)', NULL, NULL, '{"lastVisitedAt":"\(start)"}');
            INSERT INTO orchestration_v2_projection_runs VALUES
                ('working-run', 'working', 'running', 1, NULL, '\(start)', '{}'),
                ('finishing-run', 'finishing', 'running', 1, NULL, '\(start)', '{}'),
                ('reviewed-run', 'reviewed', 'completed', 1, '\(old)', '\(old)', '{}');
            """, on: t3)
    }

    private func buildCodex() throws {
        try execute("""
            CREATE TABLE threads (id TEXT PRIMARY KEY, name TEXT, title TEXT, cwd TEXT, rollout_path TEXT,
                updated_at INTEGER, attached_thread_parent_id TEXT, thread_source TEXT, source TEXT,
                archived INTEGER, originator TEXT, project_id TEXT);
            CREATE TABLE projects (id TEXT PRIMARY KEY, name TEXT);
            CREATE TABLE thread_read_receipts (thread_id TEXT PRIMARY KEY, first_unread_turn TEXT, last_published_turn TEXT);
            INSERT INTO projects VALUES ('project', 'Fixture');
            INSERT INTO thread_read_receipts VALUES ('reviewed', NULL, 'old-turn');
            """, on: codex)
        for id in ["working", "finishing", "reviewed"] {
            let path = rollout(id).path.replacingOccurrences(of: "'", with: "''")
            try execute("""
                INSERT INTO threads VALUES ('\(id)', NULL, '\(id)', '/', '\(path)', \(Int(now.timeIntervalSince1970)),
                    NULL, NULL, 'desktop', 0, 'Codex Desktop', 'project');
                """, on: codex)
            let records = id == "reviewed"
                ? [event("turn_complete", at: now.addingTimeInterval(-30), fields: ["turn_id": "old-turn"])]
                : [event("turn_started", at: now)]
            try writeCodex(id, events: records)
        }
    }

    func writeClaude(_ id: String, _ fields: [String: Any]) throws {
        var payload = fields
        payload["sessionId"] = id
        let json = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try json.write(to: claude.appendingPathComponent("local_\(id).json"), options: .atomic)
    }

    func event(_ name: String, at date: Date, type: String = "event_msg",
               fields: [String: Any] = [:]) -> [String: Any] {
        ["type": type, "timestamp": timestamp(date), "payload": fields.merging(["type": name]) { first, _ in first }]
    }

    func rollout(_ id: String) -> URL { home.appendingPathComponent("\(id).jsonl") }

    func writeCodex(_ id: String, events: [[String: Any]]) throws {
        var rolloutData = Data()
        for event in events {
            rolloutData.append(try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]))
            rolloutData.append(10)
        }
        try rolloutData.write(to: rollout(id), options: .atomic)
    }

    func millis(_ date: Date) -> Double { date.timeIntervalSince1970 * 1_000 }

    func timestamp(_ date: Date) -> String {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format.string(from: date)
    }

    func execute(_ sql: String, on url: URL) throws {
        var database: OpaquePointer?
        let opened = sqlite3_open(url.path, &database)
        defer { sqlite3_close(database) }
        guard opened == SQLITE_OK, sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw SourceError("Couldn’t prepare the feed fixture.")
        }
    }
}
