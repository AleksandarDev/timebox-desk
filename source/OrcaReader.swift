import AppKit

struct OrcaReader {
    static var installedCLI: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.stablyai.orca")?
            .appendingPathComponent("Contents/Resources/bin/orca")
    }

    var executable: URL?
    var timeout: TimeInterval = 3

    // Decode just the status metadata. The CLI also returns prompts, replies and tool inputs.
    private struct Report: Decodable {
        let ok: Bool
        let result: Listing?
    }

    private struct Listing: Decodable {
        let truncated: Bool
        let worktrees: [Workspace]
    }

    private struct Workspace: Decodable {
        let hostId: String
        let isArchived: Bool
        let path: String
        let agents: [Agent]
    }

    private enum State: String, Decodable {
        case working, blocked, waiting, done

        var needsInput: Bool { self == .blocked || self == .waiting }
    }

    private struct Agent: Decodable {
        let orcaSessionId: String?
        let paneKey: String
        let agentType: String?
        let state: State
        let stateStartedAt: Double
        let interrupted: Bool?
        let mainAgent: MainAgent?
        let activity: Activity?
        let children: [Child]?
        let subagents: [Child]?
        let subagentObservation: String?
    }

    private struct MainAgent: Decodable {
        let state: State
        let stateStartedAt: Double
        let outcome: String?
    }

    private struct Activity: Decodable {
        let listed: Bool
        let status: String?
        let unread: Bool?
    }

    private struct Child: Decodable {
        let id: String
        let kind: String?
        let membership: String?
        let state: String
        let lastWaitAt: Double?
        let startedAt: Double?
    }

    func read() throws -> ThreadSnapshot {
        let data = try workspaceReport()
        guard let report = try? JSONDecoder().decode(Report.self, from: data) else {
            throw SourceError("Orca’s workspace format isn’t supported.", kind: .incompatible)
        }
        guard report.ok, let listing = report.result, !listing.truncated else {
            throw SourceError("Couldn’t load the full list of local Orca workspaces.")
        }
        var snapshot = ThreadSnapshot()
        var projects: [String: DisplayProject] = [:]
        var seen = Set<String>()
        for workspace in listing.worktrees where workspace.hostId == "local" && !workspace.isArchived {
            let project = projectForFolder(workspace.path)
            projects[project.id] = project
            for agent in workspace.agents {
                guard agent.activity?.listed != false, agent.activity?.status != "unverifiable",
                      agent.activity?.status != "idle" else { continue }
                let id = agent.orcaSessionId ?? agent.paneKey
                guard seen.insert(id).inserted else { continue }
                append(agent, id: id, project: project, to: &snapshot)
            }
        }
        snapshot.projects = orderedProjects(projects)
        return snapshot
    }

    private func append(_ agent: Agent, id: String, project: DisplayProject, to snapshot: inout ThreadSnapshot) {
        let title = agent.agentType ?? "Orca"
        var requests: [PendingThreadRequest] = []
        var workers = Set<String>()
        // The aggregate state can reflect a child after the main turn ends.
        // Newer reports include commands alongside agents in children.
        if agent.subagentObservation != "unverifiable" {
            for child in agent.children ?? agent.subagents ?? [] {
                guard child.kind == nil || child.kind == "agent", child.membership != "settled" else { continue }
                let childID = "\(id)/\(child.id)"
                switch child.state {
                case "working", "monitoring":
                    if workers.insert(childID).inserted {
                        snapshot.append(DisplayThread(id: childID, title: title, project: project.title,
                                                      projectID: project.id, bucket: .running, runStatus: "running",
                                                      requests: [], source: .orca))
                    }
                case "blocked", "waiting":
                    let at = child.lastWaitAt ?? child.startedAt ?? agent.stateStartedAt
                    requests.append(PendingThreadRequest(id: "\(childID)/\(child.state)/\(at)", kind: child.state))
                default: continue
                }
            }
        }
        let main = agent.mainAgent
        if let main, main.state.needsInput {
            requests.append(PendingThreadRequest(id: "\(id)/\(main.state.rawValue)/\(main.stateStartedAt)",
                                                 kind: main.state.rawValue))
        } else if requests.isEmpty && agent.state.needsInput {
            requests.append(PendingThreadRequest(id: "\(id)/\(agent.state.rawValue)/\(agent.stateStartedAt)",
                                                 kind: agent.state.rawValue))
        }

        let bucket: ThreadBucket
        if !requests.isEmpty {
            bucket = .blocked
        } else if agent.state == .working {
            if main?.state == .done && !workers.isEmpty { return }
            bucket = .running
        } else {
            guard workers.isEmpty else { return }
            bucket = agent.activity?.unread == true ? .attention : .unsettled
            if agent.interrupted != true, main?.outcome == nil || main?.outcome == "success",
               agent.activity?.status != "failed", agent.activity?.status != "interrupted" {
                snapshot.completions[id] = ThreadCompletion(id: String(agent.stateStartedAt),
                    at: Date(timeIntervalSince1970: agent.stateStartedAt / 1_000))
            }
        }
        snapshot.append(DisplayThread(id: id, title: title, project: project.title, projectID: project.id,
                                      bucket: bucket, runStatus: agent.state.rawValue, requests: requests, source: .orca))
    }

    private func workspaceReport() throws -> Data {
        guard let url = executable ?? Self.installedCLI, FileManager.default.isExecutableFile(atPath: url.path) else {
            throw SourceError("Couldn’t find the CLI bundled with Orca.", kind: .missing)
        }
        let process = Process()
        let output = Pipe()
        process.executableURL = url
        process.arguments = ["worktree", "ps", "--environment", "local", "--limit", "2000", "--json"]
        process.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                               "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        do {
            try process.run()
            // Bound this read on the shared polling queue and drain stdout while the CLI writes.
            let deadline = DispatchWorkItem {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
            defer { deadline.cancel() }
            let data = try output.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            if process.terminationStatus == 0 { return data }
        } catch {
            if process.isRunning { process.terminate() }
        }
        throw SourceError("Couldn’t reach Orca. Open Orca and refresh the feeds.")
    }
}
