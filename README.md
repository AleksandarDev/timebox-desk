# Timebox Desk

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

**Choose Image…** shows a local image scaled and letterboxed onto the panel. **Brightness** controls the hardware. Closing the window moves the app to the menu bar and leaves the display running. Click the grid icon and choose **Show Timebox Desk** to reopen the window, or **Quit Timebox Desk** to stop it.

## Feeds and screens

**Combined** is the default feed and includes all enabled tools. Use **Display → Enabled tools** in the app or **Enabled tools** under the menu-bar grid icon to include or exclude T3 Code, Codex Desktop, and Claude Desktop. Pick **Slideshow** to rotate through enabled tools about every ten seconds. A bar along the bottom of the Evo identifies the current page: left for T3 Code, center for Codex Desktop, right for Claude Desktop. You can also select one tool directly.

Choose **Thread counts** or **Image** as the screen. An amber chevron and a small amber bar indicate a blocker in another enabled tool. If the displayed tool also has a blocker, it keeps the pause icon alongside the bar.

| Source | Local coverage |
| --- | --- |
| T3 Code | Local projects, active runs and pending approvals or questions, unread completions, and T3 settlement. |
| Codex Desktop | Local desktop threads, recent recorded turn activity, and unread results from desktop read receipts. Approval and input signals depend on the local event record. A reviewed completion stays in the third row while its thread is unarchived. |
| Claude Desktop | Local sessions from the Code tab. Activity comes from recent session timestamps, unread completions from the last-focus timestamp, and blockers from saved interruptions awaiting a person. The feed covers local Code sessions. Claude chat, Cowork, and cloud Code require a separate integration. A reviewed completion stays in the third row while its session is unarchived. |

## The three rows

| On the Timebox | What it counts |
| --- | --- |
| Green play symbol | Threads in progress. |
| Amber exclamation mark or pause symbol | Threads with unread results or pending approvals or questions. |
| Blue hourglass | Finished threads that have been reviewed and remain open. |

A new approval or input request briefly pulses amber twice. A request already present when Timebox Desk starts gets the steady blocker indicator. The app reads enabled feeds every five seconds and sends a new frame when the display changes. The panel shows exact counts through 999 and `1k+` above that.

When an enabled tool records a new completion, the checkmark appears for about 1½ seconds and the current screen resumes. Old completions are skipped on startup. The automatic checkmark can be turned off under **Settings…**. **Display → Preview Checkmark** is available for a manual preview.

## Menu bar and settings

The grid gains **×** when the Timebox is disconnected and **◷** when the displayed feed is stale. Open the menu to see which feeds are affected. A feed becomes stale after 20 seconds without a successful refresh or when its first read fails. Its last successful counts remain visible during a refresh failure.

Open **Settings…** from the window or the grid menu. **Launch at login** registers Timebox Desk with macOS Login Items. **Dim during quiet hours** uses your Mac’s local clock, defaults to 22:00–07:00 at 10%, and returns to the usual brightness when the interval ends. Both are opt-in.

## Source

The executable at `Timebox Desk.app/Contents/MacOS/TimeboxDesk` accepts `--counts` to print the combined snapshot, `--source t3|codex|claude` to read a single tool, `--project ID` to filter the result, `--db /path/to/statev2.sqlite` to select a different local T3 database, `--connect` to connect at startup, and `--menu-bar` to start with the window closed.

- [RomRider’s Timebox Evo protocol notes](https://github.com/RomRider/node-divoom-timebox-evo/blob/master/PROTOCOL.md) cover Classic serial framing, brightness, and static images.
- [Timebox Studio](https://github.com/TheMarco/timebox-studio) documents the macOS serial connection and the Bluetooth LE wrapper.
- [T3 Code’s architecture](https://github.com/pingdotgg/t3code/blob/main/docs/internals/01_architecture.md) describes persisted settlement. [Codex’s protocol notes](https://github.com/openai/codex/blob/main/codex-rs/docs/protocol_v1.md) describe turn lifecycle events. [Claude’s guide](https://support.claude.com/en/articles/12618689-use-claude-code-in-the-cloud) describes local and cloud Code sessions.
- [Apple’s Login Items API](https://developer.apple.com/documentation/servicemanagement/smappservice) handles launch at login and any required approval.
