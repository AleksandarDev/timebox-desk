import Foundation

extension FeedHealthChecks {
    static func checkActivity(in folder: URL) throws {
        let fixtures = FeedFixtures(home: folder.appendingPathComponent("activity"))
        try fixtures.seed()
        let reader = fixtures.reader()
        try checkCodex(fixtures, reader)
        try checkClaude(fixtures, reader)
        try checkT3(fixtures, reader)
        try checkOrca(fixtures, reader)
        print("Passed active subagents, Codex turns, Claude workers, T3 background work and Orca workspace activity.")
    }

    private static func checkOrca(_ f: FeedFixtures, _ reader: DesktopSources) throws {
        var chat = f.orcaAgent("chat", "working", at: f.now)
        chat["prompt"] = String(repeating: "private", count: 40_000)
        chat["subagentObservation"] = "live"
        chat["children"] = [
            ["id": "a", "kind": "agent", "state": "working", "membership": "live"],
            ["id": "b", "kind": "agent", "state": "working", "membership": "settled"],
            ["id": "c", "kind": "command", "state": "working"],
            ["id": "d", "kind": "agent", "state": "idle"]
        ]
        chat["subagents"] = [["id": "a", "state": "working"]]
        var terminal = f.orcaAgent("term", "waiting", at: f.now)
        terminal["orcaSessionId"] = nil
        terminal["mainAgent"] = nil
        var cleared = f.orcaAgent("cleared", "done", at: f.now)
        cleared["activity"] = ["listed": false]
        try f.writeOrca([
            f.orcaWorkspace([chat, chat, cleared], path: "/work/project"),
            f.orcaWorkspace([terminal], path: "/other/project"),
            f.orcaWorkspace([f.orcaAgent("old", "working", at: f.now)], archived: true),
            f.orcaWorkspace([f.orcaAgent("remote", "blocked", at: f.now)], host: "ssh:other")
        ])
        var snapshot = try reader.read(.orca)
        precondition(snapshot.counts == ThreadCounts(running: 2, attention: 1, blocked: 1))
        precondition(snapshot.projects.count == 2 && snapshot.completions.isEmpty)
        precondition(snapshot.threads[.blocked]?.first?.id == "pane-term")
        precondition(snapshot.threads[.running]?.allSatisfy { $0.source == .orca && $0.title == "codex" } == true)
        var feeds = FeedState()
        _ = feeds.receive(.success(snapshot), source: .orca, at: f.now)
        let project = feeds.view(sources: [.orca], selected: nil, projectID: "/work/project")
        precondition(project?.counts == ThreadCounts(running: 2, outsideBlocked: 1))

        chat["mainAgent"] = ["state": "done", "stateStartedAt": f.millis(f.now), "outcome": "success"]
        try f.writeOrca([f.orcaWorkspace([chat])])
        snapshot = try reader.read(.orca)
        precondition(snapshot.counts == ThreadCounts(running: 1) && snapshot.completions.isEmpty)
        precondition(snapshot.threads[.running]?.first?.id == "chat/a")
        chat["children"] = nil
        chat["subagents"] = [["id": "a", "state": "waiting"], ["id": "b", "state": "working"]]
        try f.writeOrca([f.orcaWorkspace([chat])])
        snapshot = try reader.read(.orca)
        precondition(snapshot.counts == ThreadCounts(running: 1, attention: 1, blocked: 1))
        precondition(snapshot.threads[.blocked]?.first?.id == "chat" && snapshot.requestIDs.count == 1)

        var interrupted = f.orcaAgent("cancel", "done", at: f.now, unread: true)
        interrupted["interrupted"] = true
        var failed = f.orcaAgent("failed", "done", at: f.now)
        failed["mainAgent"] = ["state": "done", "stateStartedAt": f.millis(f.now), "outcome": "failure"]
        var reviewed = f.orcaAgent("reviewed", "done", at: f.now)
        reviewed["subagentObservation"] = "unverifiable"
        reviewed["subagents"] = [["id": "old", "state": "working"]]
        try f.writeOrca([f.orcaWorkspace([interrupted, failed, reviewed])])
        snapshot = try reader.read(.orca)
        precondition(snapshot.counts == ThreadCounts(attention: 1, unsettled: 2))
        precondition(Set(snapshot.completions.keys) == ["reviewed"])

        func expectStale() throws {
            do {
                _ = try OrcaReader(executable: f.orca, timeout: 0.3).read()
                preconditionFailure("Incomplete Orca report accepted")
            } catch let error as SourceError {
                precondition(error.kind == .stale)
            }
        }
        try f.writeOrca([], truncated: true)
        try expectStale()
        try f.installOrcaFixture(command: "exit 1")
        try expectStale()
        try f.installOrcaFixture(command: "exec /bin/sleep 5")
        let start = Date()
        try expectStale()
        precondition(Date().timeIntervalSince(start) < 3)
        try f.installOrcaFixture()
        try f.writeOrca([])
        let recovered = try reader.read(.orca)
        precondition(recovered.counts == ThreadCounts())
    }

    private static func checkCodex(_ f: FeedFixtures, _ reader: DesktopSources) throws {
        let start = f.event("task_started", at: f.now, fields: ["turn_id": "long-turn"])
        let large = f.event("message", at: f.now, type: "response_item",
                            fields: ["content": String(repeating: "x", count: 2_200_000)])
        let question = f.event("function_call", at: f.now, type: "response_item",
                               fields: ["name": "request_user_input_async", "call_id": "question"])
        let accepted = f.event("function_call_output", at: f.now, type: "response_item",
                               fields: ["call_id": "question", "output": #"{"accepted":true}"#])
        let answer = f.event("item_completed", at: f.now, fields: ["item": ["type": "UserMessage"]])
        let complete = f.event("task_complete", at: f.now, fields: ["turn_id": "long-turn"])

        // Both a first turn and a follow-up to a reviewed result can outgrow the old tail.
        try f.writeCodex("working", events: [start, large])
        try f.writeCodex("reviewed", events: [start, large, question, accepted])
        var snapshot = try reader.read(.codex)
        precondition(snapshot.counts == ThreadCounts(running: 2, attention: 1, blocked: 1), "Lost long Codex turn")
        precondition(snapshot.requestIDs == ["question"])
        try f.writeCodex("reviewed", events: [start, question, accepted, large, answer])
        snapshot = try reader.read(.codex)
        precondition(snapshot.counts == ThreadCounts(running: 3))
        let rejected = f.event("function_call_output", at: f.now, type: "response_item",
                               fields: ["call_id": "question", "output": #"{"accepted":false}"#])
        try f.writeCodex("working", events: [start, question, rejected])
        snapshot = try reader.read(.codex)
        precondition(snapshot.counts == ThreadCounts(running: 3))
        try f.writeCodex("working", events: [start, question, accepted, complete])
        snapshot = try reader.read(.codex)
        precondition(snapshot.completions["working"]?.id == "long-turn" && snapshot.requestIDs.isEmpty)
        precondition(snapshot.counts == ThreadCounts(running: 2, unsettled: 1))

        let history = f.codex.deletingLastPathComponent().appendingPathComponent("thread_history_1.sqlite")
        try f.writeCodex("working", events: [complete])
        let offset = try Data(contentsOf: f.rollout("working")).count
        try f.writeCodex("working", events: [complete, start, question, accepted])
        try f.execute("""
            CREATE TABLE thread_turns (thread_id TEXT, rollout_ordinal INTEGER, rollout_byte_offset INTEGER,
                                       status TEXT, turn_id TEXT, completed_at INTEGER);
            INSERT INTO thread_turns VALUES ('working', 1, 0, 'completed', 'previous', 1),
                ('working', 2, \(offset), 'inProgress', 'long-turn', NULL),
                ('finishing', 3, 0, 'completed', 'indexed', \(Int(f.now.timeIntervalSince1970)));
            """, on: history)
        try FileManager.default.removeItem(at: f.rollout("finishing"))
        snapshot = try reader.read(.codex)
        precondition(snapshot.completions["finishing"]?.id == "indexed")
        precondition(snapshot.requestIDs == ["question"])
        let append = try FileHandle(forWritingTo: f.rollout("working"))
        try append.seekToEnd()
        try append.write(contentsOf: JSONSerialization.data(withJSONObject: answer) + Data([10]))
        try append.close()
        snapshot = try reader.read(.codex)
        precondition(snapshot.counts == ThreadCounts(running: 2, unsettled: 1))

        try f.execute("""
            UPDATE threads SET originator = 'T3 Code' WHERE id = 'working';
            UPDATE threads SET attached_thread_parent_id = 'reviewed' WHERE id = 'finishing';
            UPDATE threads SET thread_source = 'subagent' WHERE id = 'reviewed';
            """, on: f.codex)
        snapshot = try reader.read(.codex)
        precondition(snapshot.counts == ThreadCounts(running: 1) && snapshot.completions.isEmpty)
        try f.writeCodex("reviewed", events: [start, question, accepted])
        snapshot = try reader.read(.codex)
        precondition(snapshot.counts == ThreadCounts() && snapshot.requestIDs.isEmpty)
        try f.writeCodex("reviewed", events: [start, complete])
        snapshot = try reader.read(.codex)
        precondition(snapshot.counts == ThreadCounts() && snapshot.completions.isEmpty)

        try f.execute("""
            UPDATE threads SET originator = 'Codex Desktop' WHERE id = 'working';
            UPDATE threads SET project_id = NULL, thread_source = NULL,
                source = '{"subagent":{"thread_spawn":{"parent_thread_id":"working"}}}' WHERE id = 'reviewed';
            UPDATE threads SET attached_thread_parent_id = NULL, thread_source = 'guardian_review'
                WHERE id = 'finishing';
            """, on: f.codex)
        try f.writeCodex("reviewed", events: [start])
        try f.writeCodex("finishing", events: [start])
        snapshot = try reader.read(.codex)
        precondition(snapshot.counts == ThreadCounts(running: 2))
        precondition(snapshot.scoped(to: "project").counts.running == 2)
        var feed = FeedState()
        _ = feed.receive(.success(snapshot), source: .codex, at: f.now)
        precondition(feed.view(sources: [.codex], selected: nil, projectID: "codex/project")?.counts.running == 2)
        try f.writeCodex("reviewed", events: [start, f.event("turn_aborted", at: f.now)])
        snapshot = try reader.read(.codex)
        precondition(snapshot.counts == ThreadCounts(running: 1))
    }

    private static func checkClaude(_ f: FeedFixtures, _ reader: DesktopSources) throws {
        let now = f.millis(f.now)
        try f.writeClaude("legacy", ["completedTurns": 2, "lastActivityAt": now - 100, "lastFocusedAt": now])
        try f.writeClaude("empty", ["completedTurns": 0, "lastActivityAt": now])
        try f.writeClaude("side", ["spawnedFrom": ["sideSession": true], "lastTurnEdgeAt": now])
        try f.writeClaude("detached", ["spawnedFrom": ["sideSession": true], "lineageDetached": true,
                                      "lastTurnEdgeAt": now, "lastFocusedAt": now])
        try f.writeClaude("failed", ["lastTurnEdgeAt": now, "errorAt": now, "lastTurnCutShort": true])
        try f.writeClaude("archived", ["lastTurnEdgeAt": now, "isArchived": true])
        let snapshot = try reader.read(.claude)
        precondition(snapshot.counts == ThreadCounts(running: 2, attention: 2, unsettled: 3))
        precondition(Set(snapshot.threads[.unsettled, default: []].map(\.id)) == ["legacy", "reviewed", "detached"])
        precondition(Set(snapshot.threads[.attention, default: []].map(\.id)) == ["failed", "side"])
        precondition(Set(snapshot.completions.keys) == ["reviewed", "detached", "side"])

        let runtime = f.home.appendingPathComponent(".claude/sessions")
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        let pid = ProcessInfo.processInfo.processIdentifier
        let file = runtime.appendingPathComponent("\(pid).json")
        let old = now - 7_200_000
        try f.writeClaude("long", ["cliSessionId": "worker", "cwd": "/test", "latestUserFrameAt": old, "lastActivityAt": old])
        let agents = f.home.appendingPathComponent(".claude/projects/-test/worker/subagents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let active = agents.appendingPathComponent("agent-one.meta.json")
        try Data(#"{"toolUseId":"one"}"#.utf8).write(to: active)
        try Data(#"{"toolUseId":"two","finished":true}"#.utf8).write(to: agents.appendingPathComponent("agent-two.meta.json"))
        let stale = agents.appendingPathComponent("agent-old.meta.json")
        try Data(#"{"toolUseId":"old"}"#.utf8).write(to: stale)
        try FileManager.default.setAttributes([.modificationDate: f.now.addingTimeInterval(-8000)], ofItemAtPath: stale.path)
        for (entrypoint, status, expected) in [("t3-code", "busy", 2), ("claude-desktop", "busy", 3),
                                                ("claude-desktop", "idle", 2)] {
            let worker: [String: Any] = ["pid": pid, "hostSessionId": "long", "sessionId": "worker",
                                         "statusUpdatedAt": old + 10, "entrypoint": entrypoint, "status": status]
            try JSONSerialization.data(withJSONObject: worker).write(to: file)
            var updated = try reader.read(.claude)
            if expected == 3 {
                precondition(updated.counts.running == 4 && updated.scoped(to: "/test").counts.running == 2)
                try Data(#"{"toolUseId":"one","finished":true}"#.utf8).write(to: active)
                updated = try reader.read(.claude)
            }
            precondition(updated.counts.running == expected)
        }
    }

    private static func checkT3(_ f: FeedFixtures, _ reader: DesktopSources) throws {
        let time = f.timestamp(f.now)
        try f.execute("""
            INSERT INTO orchestration_v2_projection_threads VALUES
                ('child', 'project', 'Child', '\(time)', NULL, NULL,
                 '{"lineage":{"relationshipToParent":"subagent","parentThreadId":"working","rootThreadId":"working"}}'),
                ('gone', 'project', 'Moved', '\(time)', NULL, NULL, '{"handoff":{"state":"departed"}}'),
                ('copy', 'project', 'Copy', '\(time)', NULL, NULL, '{"delegatedFrom":{"threadId":"working"}}');
            INSERT INTO orchestration_v2_projection_runs VALUES
                ('child-run', 'child', 'running', 1, NULL, '\(time)', '{}'),
                ('gone-run', 'gone', 'running', 1, NULL, '\(time)', '{}'),
                ('copy-run', 'copy', 'running', 1, NULL, '\(time)', '{}');
            INSERT INTO orchestration_v2_projection_runtime_requests VALUES
                ('child-question', 'child', 'user_input', 'pending', '\(time)');
            """, on: f.t3)
        var snapshot = try reader.read(.t3)
        precondition(snapshot.counts == ThreadCounts(running: 1, attention: 1, unsettled: 1, blocked: 1))
        precondition(snapshot.threads[.blocked]?.first?.id == "working" && snapshot.requestIDs == ["child-question"])
        try f.execute("UPDATE orchestration_v2_projection_runtime_requests SET status = 'resolved';", on: f.t3)
        snapshot = try reader.read(.t3)
        precondition(snapshot.counts == ThreadCounts(running: 3, unsettled: 1))
        try f.execute("UPDATE orchestration_v2_projection_threads SET archived_at = '\(time)' WHERE thread_id = 'child';",
                      on: f.t3)
        snapshot = try reader.read(.t3)
        precondition(snapshot.counts == ThreadCounts(running: 2, unsettled: 1))

        try f.execute("""
            CREATE TABLE orchestration_v2_projection_turn_items (
                thread_id TEXT, run_id TEXT, type TEXT, status TEXT, updated_at TEXT, payload_json TEXT);
            UPDATE orchestration_v2_projection_runs SET status = 'completed', completed_at = '\(f.timestamp(f.now.addingTimeInterval(-600)))'
                WHERE run_id = 'working-run';
            INSERT INTO orchestration_v2_projection_turn_items VALUES
                ('working', 'working-run', 'subagent', 'running', '\(time)', '{}'),
                ('working', 'working-run', 'command_execution', 'running', '\(time)', '{}'),
                ('reviewed', 'reviewed-run', 'dynamic_tool', 'running', '\(time)', '{"input":{"persistent":true}}'),
                ('reviewed', 'reviewed-run', 'command_execution', 'running', '\(time)', '{"monitor":true}');
            """, on: f.t3)
        snapshot = try reader.read(.t3)
        precondition(snapshot.counts == ThreadCounts(running: 2, unsettled: 1))
        precondition(snapshot.completions["working"] == nil)
        var feed = FeedState()
        feed.enable(.t3, at: f.now)
        _ = feed.receive(.success(snapshot), source: .t3, at: f.now)
        try f.execute("UPDATE orchestration_v2_projection_turn_items SET status = 'completed' WHERE thread_id = 'working';",
                      on: f.t3)
        snapshot = try reader.read(.t3)
        precondition(snapshot.counts == ThreadCounts(running: 1, attention: 1, unsettled: 1))
        precondition(snapshot.completions["working"]?.id == "working-run")
        let finished = feed.receive(.success(snapshot), source: .t3, at: f.now.addingTimeInterval(5))
        let duplicate = feed.receive(.success(snapshot), source: .t3, at: f.now.addingTimeInterval(10))
        precondition(finished.newCompletion && !duplicate.newCompletion)

        try f.execute("""
            UPDATE orchestration_v2_projection_threads SET archived_at = NULL WHERE thread_id = 'child';
            INSERT INTO orchestration_v2_projection_threads VALUES
                ('native', 'project', 'Native', '\(time)', NULL, NULL,
                 '{"lineage":{"relationshipToParent":"subagent","parentThreadId":"working","rootThreadId":"working"}}');
            INSERT INTO orchestration_v2_projection_turn_items VALUES
                ('working', 'working-run', 'subagent', 'running', '\(time)', '{"childThreadId":"child"}'),
                ('working', 'working-run', 'subagent', 'running', '\(time)', '{"childThreadId":"native"}');
            """, on: f.t3)
        snapshot = try reader.read(.t3)
        precondition(snapshot.counts == ThreadCounts(running: 3, unsettled: 1))
        precondition(Set(snapshot.threads[.running, default: []].map(\.id)) == ["finishing", "child", "native"])
        try f.execute("""
            UPDATE orchestration_v2_projection_runs SET status = 'running', completed_at = NULL WHERE run_id = 'working-run';
            """, on: f.t3)
        snapshot = try reader.read(.t3)
        precondition(snapshot.counts == ThreadCounts(running: 4, unsettled: 1))
    }
}
