import Foundation

enum ConnectionAction {
    case bluetoothPrivacy, bluetoothSettings, reconnect

    var title: String {
        switch self {
        case .bluetoothPrivacy: return "Open Bluetooth Privacy Settings"
        case .bluetoothSettings: return "Open Bluetooth Settings"
        case .reconnect: return "Reconnect Timebox"
        }
    }
}

enum ConnectionIssue: String {
    case permission = "Bluetooth access needed"
    case poweredOff = "Bluetooth is off"
    case bluetoothBusy = "Bluetooth is restarting"
    case notReachable = "Timebox not reachable"
    case pairing = "Timebox pairing needed"
    case unsupported = "Bluetooth LE is unavailable"
    case displayService = "Timebox display service unavailable"
    case lost = "Timebox connection lost"
    case transfer = "Display update failed"

    var retryable: Bool {
        switch self {
        case .permission, .pairing, .unsupported, .displayService: return false
        default: return true
        }
    }

    var action: ConnectionAction {
        switch self {
        case .permission: return .bluetoothPrivacy
        case .poweredOff, .pairing, .unsupported: return .bluetoothSettings
        default: return .reconnect
        }
    }

    var guidance: String {
        switch self {
        case .permission: return "Allow Timebox Desk in Privacy & Security → Bluetooth, then reconnect."
        case .poweredOff: return "Turn on Bluetooth for this Mac."
        case .bluetoothBusy: return "Give Bluetooth a moment to restart."
        case .notReachable, .lost: return "Check that the Evo is powered on, nearby, and free from a phone connection."
        case .pairing: return "Pair Timebox-Evo-audio in Bluetooth Settings, then refresh the device list."
        case .unsupported: return "Pair Timebox-Evo-audio and select it as a Bluetooth Classic device."
        case .displayService: return "Try the other connection type, or power-cycle the Evo and reconnect."
        case .transfer: return "Reconnect to resend the current screen."
        }
    }
}

enum ConnectionStatus {
    case disconnected, starting, searching, connecting, sleeping
    case connected(String)
    case problem(ConnectionIssue, retrying: Bool)

    var title: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .starting: return "Starting Bluetooth…"
        case .searching: return "Looking for the Timebox…"
        case .connecting: return "Connecting to the Timebox…"
        case .sleeping: return "Waiting for this Mac to wake…"
        case .connected(let name): return "Connected to \(name)"
        case .problem(let issue, let retrying): return issue.rawValue + (retrying ? " · Retrying…" : "")
        }
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var diagnosticTitle: String { isConnected ? "Connected" : title }

    var issue: ConnectionIssue? {
        if case .problem(let issue, _) = self { return issue }
        return nil
    }
}

enum DeskDiagnostics {
    static func report(version: String, os: OperatingSystemVersion, usingBLE: Bool,
                       connection: ConnectionStatus, feeds: [FeedStatus]) -> String {
        let collected = ISO8601DateFormatter()
        var lines = [
            "Timebox Desk \(version)",
            "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "Transport: Bluetooth \(usingBLE ? "LE" : "Classic")",
            "Timebox: \(connection.diagnosticTitle)"
        ]
        for feed in feeds {
            let refreshed = feed.lastRefresh.map(collected.string(from:)) ?? "never"
            lines.append("\(feed.source.title): \(feed.state.rawValue) (last refresh: \(refreshed))")
        }
        return lines.joined(separator: "\n")
    }
}
