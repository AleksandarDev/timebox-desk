# Timebox Desk

<img src="branding/TimeboxDesk.png" alt="Timebox Desk icon" width="96">

Timebox Desk shows AI coding thread counts and local images on the 16×16 Divoom Timebox Evo. It runs on Apple Silicon Macs with macOS 13 or later and uses the Mac’s Bluetooth stack.

## Build and run

From the repository root, run the following with Apple’s Command Line Tools installed.

```sh
./source/build.sh
open "Timebox Desk.app"
```

The app reads local data from enabled tools. No API keys are required.

## Connect the Timebox

1. Power on the Timebox and keep it near the Mac. If a phone is already connected to it, disconnect the phone.
2. Open **Timebox Desk.app**. Leave **Bluetooth LE** selected, click **Connect**, and allow Bluetooth access if macOS asks.
3. Choose **Display → Preview Checkmark** to show the green checkmark with its multicolored border. After about 1½ seconds, the Timebox returns to the current screen.

If the LE scan fails or the Timebox stays on its clock, connect **Timebox-Evo-audio** under **System Settings → Bluetooth**. In Timebox Desk, click **Refresh**, select the paired Timebox from the menu, and click **Connect**. A power cycle can release the serial channel if it fails to open. If Bluetooth access was denied, allow Timebox Desk under **System Settings → Privacy & Security → Bluetooth**.

After a successful connection, Timebox Desk remembers that Evo and reconnects on launch, after waking the Mac, and when the Evo comes back into range. To retry immediately, click the menu-bar icon and choose **Reconnect Timebox**. **Disconnect** pauses automatic reconnection until you connect again.

**Choose Image…** shows a local image scaled and letterboxed onto the panel. Timebox Desk saves the selected screen and the rendered 16×16 image locally and restores both on launch. **Brightness** controls the hardware. Closing the window moves the app to the menu bar and leaves the display running. Click the menu-bar icon and choose **Show Timebox Desk** to reopen the window, or **Quit Timebox Desk** to stop it.

## Feeds and screens

**Combined** is the default feed and includes all enabled tools. Use **Display → Enabled tools** in the app or **Enabled tools** under the menu-bar icon to include or exclude T3 Code, Codex Desktop, Claude Desktop, and Orca. Timebox Desk includes Orca by default when it finds the app on your Mac. If you already saved a tool selection, enable Orca there to add it.

Pick **Slideshow** to rotate through enabled tools about every ten seconds. The bottom bar identifies the current page. From left to right, the four positions are T3 Code (green), Codex Desktop (blue), Claude Desktop (amber), and Orca (purple). You can also select one tool directly.

Choose **Thread counts** or **Image** as the screen. An amber chevron and a small amber bar indicate a blocker in another enabled tool. If the displayed tool also has a blocker, it keeps the pause icon alongside the bar.

| Source | Local coverage |
| --- | --- |
| T3 Code | Each active thread and running subagent counts once, including work that T3 runs through Codex or Claude. If only subagents remain after a run ends, only those workers count. Background commands and tools can keep the parent in progress. Child approvals and questions appear on the parent. T3 visits and settlement determine which finished threads remain visible. |
| Codex Desktop | Timebox reads the latest turn from the local history index and event log, including long turns and pending approvals. An asynchronous question stays pending until the next user message or the end of the turn. Running subagents count individually. Desktop read receipts distinguish unread and reviewed results. |
| Claude Desktop | Local Code sessions and their side sessions count separately. Timebox matches live Claude Desktop workers to sessions and falls back to recent activity timestamps. For running sessions, it counts unfinished subagents recorded in the current turn’s local metadata. It compares the last turn with the last focus time to estimate unread results. Older sessions without a turn timestamp use their completed turn count and last activity. Saved interruptions awaiting a person count as blockers. |
| Orca | Timebox reads local chat and terminal agents with the CLI bundled in Orca. Working subagents count individually. Approvals and questions appear on the parent. Orca’s unread flag separates unread results from reviewed ones. Clearing a result in Orca removes it from the count. Archived workspaces and remote hosts are excluded. |

Reviewed Codex and Claude results stay in the third row until archived. The feeds cover local desktop work. Standalone CLI runs, Claude chat, Cowork, and cloud Code are outside their scope.

Keep Orca open while using its feed. Timebox Desk runs `orca worktree ps --environment local --limit 2000 --json` and reads status metadata. It does not save prompts or replies. If the command times out or returns a truncated list, the feed shows **Stale** and keeps its last successful counts.

## The three rows

| On the Timebox | What it counts |
| --- | --- |
| Green play symbol | Threads in progress plus active subagents. A running parent with two working subagents counts as three. |
| Amber exclamation mark or pause symbol | Threads with unread results or pending approvals or questions. |
| Blue hourglass | Finished threads that have been reviewed and remain open. |

A new approval or input request briefly pulses amber twice. A request already present when Timebox Desk starts gets the steady blocker indicator. The app reads enabled feeds every five seconds and sends a new frame when the display changes. The panel shows exact counts through 999 and `1k+` above that.

When an enabled tool records a new completion, the checkmark appears for about 1½ seconds and the current screen resumes. Old completions are skipped on startup. The automatic checkmark can be turned off under **Settings…**. **Display → Preview Checkmark** is available for a manual preview.

## Menu bar and settings

The main window and the menu bar’s **Feed Status** show each tool’s status and last successful refresh. A feed is **Healthy** after a successful read, **Missing** when its local data hasn’t appeared, **Stale** after a read failure or 20 seconds without a successful refresh, and **Incompatible** when its data uses an unsupported format. A disabled feed pauses refreshes.

The menu-bar icon gains **×** when the Timebox is disconnected, **◷** when a displayed feed is stale, and **!** when a displayed feed is missing or incompatible. The last successful counts stay visible during a read failure. A feed contributes counts after its first successful read. The panel shows dashes if there is no snapshot to display.

Open **Settings…** from the window or the menu bar. **Launch at login** registers Timebox Desk with macOS Login Items. **Dim during quiet hours** uses your Mac’s local clock, defaults to 22:00–07:00 at 10%, and returns to the usual brightness when the interval ends. Both are opt-in.

## Troubleshooting

Use the action in the **Timebox** panel when Bluetooth is off, permission is needed, or the Evo is unreachable. Choose **Help…** beside a feed, or select an unhealthy feed in the menu bar’s **Feed Status**, for recovery steps.

In **Settings…**, click **Copy Diagnostics** to copy the build and macOS versions, connection status and transport type, and each feed’s status and last refresh. The report omits chat content, file paths, and Bluetooth names and identifiers.

## Source

The executable at `Timebox Desk.app/Contents/MacOS/TimeboxDesk` accepts `--counts` to print the combined snapshot, `--source t3|codex|claude|orca` to read a single tool, `--project ID` to filter the result, `--db /path/to/statev2.sqlite` to select a different local T3 database, `--connect` to connect at startup, and `--menu-bar` to start with the window closed. For Orca, use the absolute workspace path as the project ID.

Run `./tests/check.sh` to test all four feed readers, feed status transitions, blocker pulses, completion checkmarks, connection recovery, and display restoration. The tests use temporary data, a stand-in Orca CLI, and a simulated Timebox.

- [RomRider’s Timebox Evo protocol notes](https://github.com/RomRider/node-divoom-timebox-evo/blob/master/PROTOCOL.md) cover Classic serial framing, brightness, and static images.
- [Timebox Studio](https://github.com/TheMarco/timebox-studio) documents the macOS serial connection and the Bluetooth LE wrapper.
- [T3 Code’s architecture](https://github.com/pingdotgg/t3code/blob/main/docs/internals/01_architecture.md) describes persisted settlement. [Codex’s protocol notes](https://github.com/openai/codex/blob/main/codex-rs/docs/protocol_v1.md) describe turn lifecycle events. [Claude’s guide](https://support.claude.com/en/articles/12618689-use-claude-code-in-the-cloud) describes local and cloud Code sessions.
- [Apple’s Login Items API](https://developer.apple.com/documentation/servicemanagement/smappservice) handles launch at login and any required approval.
