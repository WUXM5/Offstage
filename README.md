# Offstage

**Run background UI tests and record app demos on a virtual display on your Mac.** Offstage is a macOS menu bar app with a CLI and a local MCP server. Send an agent to a specific window, watch it work, and take over when needed.

[Download the latest release](https://github.com/WUXM5/Offstage/releases/latest) · [Install](#install) · [Agent guide](Resources/SKILL.md) · [Run the regression tests](#desktop-regression-tests)

- **Automate a window.** Use a [managed desktop](#managed-desktops-for-background-tests) to send clicks and keystrokes to a selected app, inspect controls, and capture screenshots. Each session has its own pointer state.
- **Keep control.** Pause a task in Display Overview, interact with the app yourself, and hand it back when you are ready. Press Esc to leave the task paused.
- **Run a batch.** [Reuse one display](#reuse-one-display-across-a-batch) across launches of the same test app to reduce display changes. Each process gets fresh authorization and input state.
- **Record a demo.** Pick a window in the menu bar and click Record. Stop to put it back, or [arrange several windows](#use-a-desktop-without-recording) on one display.

**Local access changed in 0.5.2.** Any process running under your macOS account can request to view, control and record a specific window without an Offstage confirmation prompt. Run only software you trust in this account.

Connecting a display or launching an app can move windows or draw focus. Use a separate VM for tests that need global input or an isolated desktop. See [limitations](#limitations).

The interface and messages are in English or Simplified Chinese, following the system language.

## Requirements

- macOS 15 or later. Releases include Apple silicon and Intel binaries. Testing has focused on Apple silicon.

## Install

1. Download the `.dmg` from the [latest release](https://github.com/WUXM5/Offstage/releases/latest). Open the disk image and drag Offstage into Applications.
2. The app is self-signed and has no Apple notarization. If macOS blocks the first launch, verify that you downloaded it from this repository, then use **Open Anyway** in System Settings → Privacy & Security.
3. Click the menu bar icon (a small screen) and grant Screen Recording and Accessibility from the two cards, then quit and reopen Offstage.
4. The first time the panel opens after that, macOS asks whether Offstage may bypass the system window picker. Allow it.

### Upgrading from VDRec

VDRec is now **Offstage**. Finish active recordings and tasks before updating. Use the in-app updater or quit the old app and install Offstage from the DMG. Keep only one copy in use. Your existing recordings stay where they are.

An in-app update may leave the bundle named `VDRec.app` on disk. Check the version in Settings. If you want to rename the bundle to `Offstage.app`, quit the app first and do so before installing the new CLI.

If you use automation, go to **Settings → For AI Agents** and install the command and your agent's skill. Replace `vdrec` with `offstage` in scripts and remove any obsolete launcher or skill you previously installed. There is no legacy command alias.

## Use it

Click the menu bar icon, pick a window, and click Record. Stop from the same panel. Videos are saved to `~/Movies/Offstage` unless you choose another folder.

- **Choose a window.** The panel lists app windows, including minimized windows and windows on other desktops. While ego lite is running, its agent task spaces are listed first. The recording includes its glowing border, agent cursor and action labels.
- **Several windows in one video.** Click the ring at the start of each row (or ⌘-click the rows). The numbers in the rings are the left-to-right order; a small preview shows the layout, and Record Together records them side by side on one virtual display.
- **Several recordings at once.** Start another recording while one is running; each gets its own virtual display.
- **Watch it live.** Click a live thumbnail for a floating monitor. Double-click the picture or choose Control to work in Display Overview. The monitor stays read-only. Agent recordings are marked ✦ Agent.
- **When it's done**, the panel shows the finished video with Play and Show in Finder. The three most recent videos are listed below.
- **The menu bar icon** turns into a red pill with a timer while you record, and into a dark pill with ✦ and a count while only agents record.
- **Settings**: the output folder, the window size (by default the same size as the Mac's built-in screen), the frame rate, H.264 or HEVC, video pixels at 2× or 1× the window size, the system pointer, and the app's sound.

### Use a desktop without recording

1. In the menu bar, choose **New Display**. Give it an optional name, choose a size and click **Create Display**. The display opens ready for use. Recording stays off.
2. Drag a Mac window from the sidebar onto the picture, or click it to move it in. **This Mac** shows a gallery of windows you can drag to a display thumbnail or the plus sign. For a standing display, you can also drag a standard Mac window by its actual title bar and release it over the picture in a pinned monitor. This drop target is unavailable during an Agent recording.
3. **View** lets you watch. Double-click the picture or choose **Control** to interact. Drag a title bar to move a window or drag an edge or corner to resize. Click in an app before typing. Press Esc to return to View. Entering an Agent recording requires confirmation and leaves the agent running.
4. Use **Fill** for one window or **Split** for two. Hover over the button at the bottom right to preview the layout. The first window you moved in goes on the left. If one app needs more than half the width, Offstage gives the other window the remaining space. If both cannot fit, Offstage restores the previous layout. With more windows, choose **Tile**. Fixed-size windows can only move.
5. Click **Restore** to return to the previous sizes and positions. You can also double-click a title bar to fill or restore one window. Each display remembers its own layout until you change the windows or adjust them manually.
6. Drag a window by its title bar to another standing display or **This Mac**. The return arrow sends one window back. The display menu lets you rename the display, return all its windows, or remove it.
7. **Record** captures the display. Closing the overview or monitor lets the recording continue. **Stop** keeps the display and layout. Stop before removing a display.

When Display Overview is minimized or fully covered, it pauses its read-only previews and window scans. Bring the window back to refresh them. Recordings, running agent tasks and separate monitors continue independently.

## For AI agents

In Settings, under For AI Agents, click Install next to the command line or an agent. Offstage links `~/.local/bin/offstage` and copies its skill file to `~/.claude/skills/offstage` (Claude Code) and `~/.agents/skills/offstage` (Codex, pi), for the agents found on the Mac. Settings shows which ones are installed. Installed skill files are refreshed when Offstage is updated.

```bash
offstage list                               # windows that can be recorded (and ego lite task spaces)
offstage start --window-id 34460 -s laptop  # or --app "Google Chrome" [--title text], --pid N, --space-id 7
offstage status
offstage stop                               # prints the video path, duration and size
```

Several windows in one video:

```bash
offstage screen create -s laptop                          # a standing virtual screen
offstage screen place s1 --app Safari --frame 0,0,756,982
offstage screen place s1 --app Terminal --frame 756,0,756,982
offstage start --screen s1
offstage stop
offstage screen remove s1                                 # windows go back where they were
```

Each command prints one line of JSON. On failure it has `"ok": false` and an `error`, and exits with code 1. If more than one window matches, the command fails and lists the candidates instead of picking one. If Offstage isn't running, the command opens it. Run `offstage --help` for every option; the full instructions for agents are in [Resources/SKILL.md](Resources/SKILL.md).

An agent should drive its window independently of the system pointer using CDP or Playwright, accessibility actions, AppleScript, `simctl`, `tmux send-keys`.

### Managed desktops for background tests

Use matching versions of the app and CLI. Offstage needs Screen Recording and Accessibility permissions. Each session checks its credential, target process and window before sending input.

Start with a test window whose application is in the background. Copy the returned `session` and the window's `target` into the following commands.

```bash
offstage desktop open --task "Editor test" --window 34460 --width 1512 --height 982
offstage desktop bind "$SESSION"
offstage desktop capabilities "$SESSION" --target "$TARGET"
offstage desktop capture "$SESSION" --target "$TARGET" --save
offstage desktop move "$SESSION" --target "$TARGET" --x 650 --y 425
offstage desktop click "$SESSION" --target "$TARGET" --request step-1
offstage desktop pause "$SESSION"
offstage desktop close "$SESSION"
```

For a fresh instance, open with `--app /absolute/path/Example.app --follow`, then use `launch` instead of `bind`. Offstage preserves window sizes. Ordinary apps may appear or activate before placement. An app with verified pre-show placement can use `--executable /absolute/path --strict` and `attach --pid PID --window ID` after it launches on the returned display. After its last operation the launcher calls `offstage desktop prepare-exit "$SESSION"`, quits its process and closes the session.

Use `offstage desktop help` for operations and [the agent guide](Resources/SKILL.md#managed-desktops) for observation, interruption and recovery. The optional `offstage mcp` process offers session, window, input and capture tools over stdio. Start Offstage first. The MCP process holds its own grants in memory.

### Reuse one display across a batch

For sequential tests of the same pre-positioning executable, request a dedicated display once. The reservation is restricted to new instances of that executable. Keep the reservation ID and use a fresh session for each test.

```bash
offstage desktop reserve --task "UI batch" --executable "$TEST_BINARY" --width 1920 --height 1080 --ttl 120
# Set RESERVATION to the returned session ID.
offstage desktop acquire "$RESERVATION" --task "Case 1" --executable "$TEST_BINARY"
# Set SESSION to the new session ID. Launch the peer on the returned display.
offstage desktop attach "$SESSION" --pid "$PID" --window "$WINDOW"
# Run the test, then withdraw input before quitting the peer.
offstage desktop prepare-exit "$SESSION"
# Once that process has exited, close the child and check reusable.
offstage desktop close "$SESSION"
# Repeat from acquire. After the last child closes, release the display.
offstage desktop close "$RESERVATION"
```

The idle display counts against the display and pixel limits. Only one session can use it at a time. An interrupted or unclean session blocks further reuse. The reservation expires after the specified idle period (90 seconds by default), which restarts on each child close. Use `desktop list` to inspect reservations. Initial connection and final removal can still cause visible changes to the Mac's desktop.

## Updates

Release builds use [Sparkle](https://sparkle-project.org) to check for updates hourly and download them in the background. Offstage offers to install a ready update when you open Settings or after five minutes without keyboard or mouse input. It waits for recordings to finish and virtual displays to close before prompting or restarting. You can also check manually in Settings.

After an update, click the notice at the top of the menu bar panel to see what changed. Settings → Release Notes… lists every version.

Releases keep the same signing identity and bundle identifier. If macOS requests permission again after an update, review Screen Recording and Accessibility in System Settings.

## How it works

- **Managed desktops.** A task reserves an empty screen or creates a dedicated display. The initial limit is three sessions and 24 million physical pixels including menu-bar space. One process can belong to only one task. Closing a parallel session releases its windows immediately. To prevent macOS from moving other active windows, Offstage parks its empty display until all managed sessions and explicit reservations end. Parked displays count toward the budget and can be reused for a new grant of the same size. An Accessibility observer and periodic checks discover matching windows. The task's pointer starts unset. Its coordinates are logical points from the display area's top left. Each native event targets one process and is checked against the original window. Clean captures and optional preview or demo output use single-window filters. A demo can draw the task pointer without moving the system cursor.
- **Recording one window.** The private CoreGraphics class `CGVirtualDisplay` creates a HiDPI display 80 points taller than the window. Offstage moves and resizes the window with the Accessibility API, then ScreenCaptureKit records only that window's app, cropped to the window, and `SCRecordingOutput` writes H.264 or HEVC. When you stop, the window goes back to where it was and the display is removed. A window that can't be resized is recorded at its own size. The window stays on a real display the whole time, so the app keeps drawing at full frame rate.
- **Where the virtual display goes.** macOS attaches a new display to the right of the main one and pushes other screens aside, so a virtual display could end up between two monitors and the pointer would have to cross an invisible screen to get from one to the other. Offstage puts the other screens back where they were and moves its display outside the bottom-right corner of the screen that reaches furthest right and down, where it touches only that corner. If displays are plugged in, unplugged or rearranged while it exists, Offstage moves it there again.
- **Finding windows.** The Accessibility API only lists the windows on the current desktop. Offstage also finds windows on other desktops and in full-screen spaces by probing the app's accessibility element ids (the approach AltTab uses), and keeps only windows that are on some desktop, which leaves out windows an app keeps hidden.
- **Several windows.** A standing virtual screen (`offstage screen create`) is the same kind of display, kept until you remove it. Recording it captures everything on it below its menu bar. Picking several windows in the panel does the same with a temporary screen and an automatic side-by-side layout.
- **Sound.** With sound on, a window recording contains only that app's sound; a whole-screen recording contains the Mac's sound.
- **Hidden ego lite spaces.** ego lite doesn't create a visible window for a task space nobody is watching. Offstage opens one the way a person would: it brings an ego window to the front, opens the Spaces overview (or uses it if you already have it open), scrolls to the space's card if it's out of view, hovers over the card, clicks "Open Space in new window", closes the overview if it opened it, and switches back to the app you were using. This takes about a second, and ego lite is in front for that second. ego lite only reacts to a hover while the real pointer is over its window: if your pointer is already over one of your own ego windows, Offstage uses that window and sends the hover to ego lite only, so your pointer doesn't move; otherwise the pointer jumps to the card and back in about half a second. After recording, that window is minimized again.
- **Permissions stay with the app.** The `offstage` command sends requests to the app over a Unix socket in `~/Library/Application Support/Offstage` that only your user can open. Terminals and agents don't need Screen Recording permission.
- **`-s laptop`** uses the built-in display's current resolution in points. On Apple silicon this also works with the lid closed. Macs without a built-in display get 1920×1080.
- **Quitting.** When Offstage quits, it first stops every recording, finishes the files, and puts every window back.

## Limitations

- Background delivery depends on the receiving app. A posted event needs an independent outcome check. A managed desktop shares the login session. Global input tools, foreground-only shortcuts, system prompts, menu tracking, and apps that activate themselves still need an isolated desktop or VM.
- Adding or removing a virtual display can briefly make the desktop flash or move existing windows, even when the test leaves the pointer and keyboard focus alone. Use a VM if the desktop must remain visually undisturbed.
- `take-over` pauses automation. The CLI can cancel its own handoff with `give-back` until you interact. Once you pause, take over in Display Overview, use manual input or press Esc, only **Hand back** in Display Overview can return control. Esc leaves automation paused. A running external action must finish before manual input begins.
- Offstage pauses for application dialogs and sheets. On some versions of macOS, the system sharing indicator appears as a dialog. Offstage checks for its sharing button over a bound window. To diagnose `UNSAFE_DIALOG`, filter Console by subsystem `Offstage` and category `DesktopWindows`. The log includes the process ID, window ID, role and reason without titles or typed text.
- The shortcut to reveal hidden task spaces is blocked while a process belongs to a managed session.
- Offstage relies on private macOS interfaces (`CGVirtualDisplay`, and a few accessibility and window-server calls for finding windows). They may stop working after a macOS update.
- Control targets the selected app window. It uses Accessibility and sends input to that process. Apps that require the real system pointer or foreground focus may behave differently. Support for complex input methods, system shortcuts, and auxiliary windows varies. Esc is reserved for leaving Control.
- The display size stays fixed during recording. Resizing a window changes its layout within the captured area. Fixed-size windows can only move.
- Only ego lite draws an agent cursor. In other apps the video shows no pointer unless the automation tool draws one.
- A virtual display touches your screens only at one corner. Whether a fast flick of the pointer into that corner can get onto it has not been tested.
- macOS can restore a previously hidden window when it recognizes a display. Review the windows on a persistent screen before recording the entire display.
- Windows on other desktops are found among the first 1000 accessibility elements of an app. A long-running app that has opened very many windows may have windows Offstage can't find until you switch to their desktop.
- macOS writes a video frame only when the picture changes. If nothing changes at the end of a recording, some players show the video as ending at the last change.
- H.264 files at 2× are large; the bitrate is chosen by macOS. In one 10-second test of a 1280×720 window with changing text, H.264 at 2× was 39 MB, HEVC at 2× 8 MB, and H.264 at 1× 15 MB.
- Opening hidden ego lite spaces depends on the labels and layout of ego lite's interface.
- Offstage is signed with a self-signed certificate, not a Developer ID, and is not notarized.

## Build from source

Requires the Xcode command line tools (Swift 6).

```bash
bash scripts/build-app.sh   # dist/Offstage.app and dist/Offstage-<version>.dmg (arm64 + x86_64)
```

`swift test` runs the unit tests. The separate `DesktopProbe` test executable is excluded from the app bundle. Its host mode can create and remove a dedicated test display. Native input generation and window placement in the probe require a disposable macOS guest. The probe’s unattended test service is restricted to a guest.

### Desktop regression tests

Use a disposable Apple silicon macOS VM with a logged-in desktop and Node.js 22.18+ or 24+. The test types and drags in a foreground editor inside the guest. Give the test runner Accessibility, Screen Recording and input permissions there. Quit any running copy of Offstage in that guest first.

```bash
swift build -c release
node Tests/Regression/run.ts .build/release 4
node Tests/Regression/run.ts .build/release dialogs
```

The dialog test verifies that ordinary dialogs, empty panels and sheets still pause input, even when a panel matches the system sharing indicator in size and position.

Each round starts two independent AppKit processes on the same reserved display. The editor case checks pointer placement, clicks, scrolling, native typing, Unicode and a clean capture. The layout case drags while the foreground editor also drags, then resizes and restores its window. The suite checks the receiving controls and the foreground text, sampled pixels, focus, pointer, display notifications and clipboard. It rejects incomplete observations, stale grants and leaked reservations. No other application or test repository is required.

A build you make yourself is ad-hoc signed unless `OFFSTAGE_SIGN_IDENTITY` names a code signing certificate in your keychain, so macOS asks for the permissions again after every rebuild. It doesn't update itself: only release builds set `OFFSTAGE_UPDATE_FEED`.

## License

[MIT](LICENSE). The app bundles [Sparkle](https://github.com/sparkle-project/Sparkle), which has its own MIT license (`Contents/Resources/LICENSE-Sparkle.txt`).
