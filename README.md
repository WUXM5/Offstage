# Offstage

**Run background UI tests and record app demos on a virtual display on your Mac.** Offstage is a macOS menu bar app with a CLI and a local MCP server. Send an agent to a specific window, watch it work, and take over when needed.

[Download the latest release](https://github.com/WUXM5/Offstage/releases/latest) · [Install](#install) · [Agent guide](Resources/SKILL.md) · [Run the regression tests](#desktop-regression-tests)

- **Automate a window.** Use a [managed desktop](#managed-desktops-for-background-tests) to send clicks and keystrokes to a selected app, inspect controls, and capture screenshots. Each session has its own pointer state.
- **Keep control.** Pause a task in Display Overview, interact with the app yourself, and hand it back when you are ready. Press Esc to leave the task paused.
- **Run a batch.** [Reuse one display](#reuse-one-display-across-a-batch) across approved apps and cooperating test processes to reduce display changes. Each process gets fresh authorization and input state.
- **Reduce interruptions.** [Check background launch support](#start-a-supported-app-in-the-background) before opening an app. Use `--if-idle` when reserving or releasing a display to avoid changes while you type. A pointer guard helps keep mouse movements and drags on visible screens.
- **Record a demo.** Pick a window in the menu bar and click Record. Stop to put it back, or [arrange several windows](#use-a-desktop-without-recording) on one display.

**Local access changed in 0.5.2.** Any process running under your macOS account can request to view, control and record a specific window without an Offstage confirmation prompt. Run only software you trust in this account.

Connecting a display or launching an app can move windows or draw focus. Use a separate VM for tests that need global input or an isolated desktop. See [limitations](#limitations).

The interface and messages are in English or Simplified Chinese, following the system language.

## Requirements

- macOS 15 or later. Releases include Apple silicon and Intel binaries. Testing has focused on Apple silicon.

## Install

1. Download the `.dmg` from the [latest release](https://github.com/WUXM5/Offstage/releases/latest). Open the disk image and drag Offstage into Applications.
2. The app is self-signed and has no Apple notarization. If macOS blocks the first launch, verify that you downloaded it from this repository, then use **Open Anyway** in System Settings → Privacy & Security.
3. Open Offstage from Applications. **Quick Setup** explains Screen Recording (thumbnails, preview and capture) and Accessibility (window placement and targeted input). Enable both in System Settings, then reopen when prompted. Continue through the setup preview and review any macOS request to bypass the system window picker. An outstanding system prompt can take focus during a test.
4. Install the CLI and selected skills together, or skip this step for manual use. Try the walkthrough for recording a window or copy an example prompt for an agent. Open **Quick Setup** again from the menu bar or Settings.

For a background launch without Quick Setup, use `open -g /Applications/Offstage.app --args --offstage-background`. The additional `-j` flag hides the app. If an older build highlights the menu bar icon without showing the panel, finish any active tasks and recordings, quit Offstage and reopen it with `-g` alone.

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
- **The menu bar icon** shows the folded O when idle, an Agent count for managed tasks and a timer for your own recording. A star beside the timer indicates concurrent agent activity.
- **Settings**: the output folder, the window size (by default the same size as the Mac's built-in screen), the frame rate, H.264 or HEVC, video pixels at 2× or 1× the window size, the system pointer, and the app's sound.

### Use a desktop without recording

1. In the menu bar, choose **New Display**. Give it an optional name, choose a size and click **Create Display**. The display opens ready for use. Recording stays off.
2. Drag a Mac window from the sidebar onto the picture, or click it to move it in. **This Mac** shows a gallery of windows you can drag to a display thumbnail or the plus sign. For a standing display, you can also drag a standard Mac window by its actual title bar and release it over the picture in a pinned monitor. This drop target is unavailable during an Agent recording.
3. **View** lets you watch. Double-click the picture or choose **Control** to interact. Drag a title bar to move a window or drag an edge or corner to resize. Click in an app before typing. Press Esc to return to View. Entering an Agent recording requires confirmation and leaves the agent running.
4. Use **Fill** for one window or **Split** for two. Hover over the button at the bottom right to preview the layout. The first window you moved in goes on the left. If one app needs more than half the width, Offstage gives the other window the remaining space. If both cannot fit, Offstage restores the previous layout. With more windows, choose **Tile**. Fixed-size windows can only move.
5. Click **Restore** to return to the previous sizes and positions. You can also double-click a title bar to fill or restore one window. Each display remembers its own layout until you change the windows or adjust them manually.
6. Drag a window by its title bar to another standing display or **This Mac**. The return arrow sends one window back. The display menu lets you rename the display, return all its windows, or remove it.
7. **Record** captures the display. Closing the overview or monitor lets the recording continue. **Stop** keeps the display and layout. Stop before removing a display.

In **This Mac**, click **×** at the top right of a local window thumbnail to close that specific window. The app handles any unsaved changes. You can cancel in its save sheet. Windows reserved by a recording or managed task are protected.

When Display Overview is minimized or fully covered, it pauses its read-only previews and window scans. Bring the window back to refresh them. Recordings, running agent tasks and separate monitors continue independently.

## For AI agents

In **Quick Setup** or **Settings → For AI Agents → Manage**, select the detected agents and install once. Offstage links `~/.local/bin/offstage` to the bundled executable and copies its skill to `~/.claude/skills/offstage` for Claude Code and `~/.agents/skills/offstage` for Codex and pi. Installed skills update with the app. Start a new agent session to load the skill. The installer leaves shell startup files alone. If `~/.local/bin` is outside your PATH, use the full command path.

Setup checks the running app by calling `status --no-launch` and matching the responding process ID. If this fails, finish any active tasks and recordings, quit duplicate copies, eject the disk image and reopen the copy in Applications. Run `~/.local/bin/offstage status --no-launch` to check the connection without launching a second app.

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

### Watch an agent task

The first verified window of a running managed task triggers a six-second banner. Empty reservations do not trigger it. Hover to pause the timer, click **×** to dismiss it or click the body or **Preview** to watch without taking control. The banner avoids the current pointer when it appears. It still accepts clicks in its area. Choose **Settings → For AI Agents → Menu bar only** to keep the desktop clear. Open the menu for a live thumbnail, elapsed time and recent activity. **Overview** and **Take over** are explicit actions that can bring Offstage to the front.

Agents can report actual progress with `offstage desktop progress "$SESSION" --completed 2 --total 5`. A task ending carries no pass/fail result. The agent must report that separately.

### Start a supported app in the background

Run `offstage desktop preflight --app "$APP"` with Offstage running. This checks eligibility without connecting a display or launching the target. For an unmodified app, use `--app` with `--strict`. Unsupported apps are rejected before a display is created. Offstage never retries these launches in ordinary mode.

| Target | Strict startup | Limits |
| --- | --- | --- |
| System Calculator and TextEdit | Launch hidden, position the window, then confirm its identity after showing it | Start with the app closed. Use a blank document. Directly opening a document, saved windows and file dialogs can behave differently. |
| Signed Google Chrome 159+ | Launch with an empty temporary profile and no startup window. Request each new window through a private [DevTools pipe](https://developer.chrome.com/blog/remote-debugging-port). | The agent can create an HTTP(S) or blank window. Website popups, native dialogs and new windows opened by the app can still take focus. |
| Cooperating executable | A launcher places every window before showing it and calls `attach` | The launcher owns startup. Offstage verifies identity and current containment. |

Two side-by-side Chrome windows can share a desktop. Set `SESSION` to the ID returned by `open`.

```bash
APP="/Applications/Google Chrome.app"
offstage desktop preflight --app "$APP"
offstage desktop open --task "Two documents" --app "$APP" --strict --follow --width 1920 --height 1080
offstage desktop launch "$SESSION" --x 40 --y 45 --width 860 --height 720
offstage desktop new-window "$SESSION" --x 980 --y 45 --width 860 --height 720
offstage desktop windows "$SESSION"
offstage desktop close "$SESSION"
```

For Chrome, supply all four optional placement arguments together, in task-local points. `--url` defaults to `about:blank`. The connection and profile belong to that browser instance. Closing it removes the temporary profile, including browser state. Use disposable data. Offstage does not listen on a debugging port or attach to an existing browser.

**Strict startup has a limited scope.** Offstage shares the login session. It can detect activation or an escaped window after it happens. It cannot veto another app's activation or prove that every frame stayed off the primary display. In tests, JavaScript `window.open()` activated Chrome even when the popup stayed on the virtual display. Keep such workflows and tests requiring real foreground focus or uninterrupted physical display output in a separate VM.

### Manage a window's lifetime

- Dedicated sessions watch visible windows of the target process and identifiable descendants. A window outside the authorized area pauses control with `WINDOW_ESCAPED`. Inspect `status.incident` for the owning PID, window ID, bounds and physical-display intersection. A helper never gains input or capture access from ancestry. Borrowing with `--window` stays limited to that window.
- Add `--follow` to `open` or `acquire` to grant access to additional ordinary windows of that same process. Each gets a separate `target`. Modal dialogs and sheets pause automation.
- On disappearance, the old window reference, controls, image coordinates, stream and input lease expire. The session can remain running with `windowState: "waitingForWindow"`. Call `windows` after a return and use fresh references. An unchanged identity can be readmitted after verification. For a deliberate transition, use `suspend-window SESSION --target REF`, then `rebind SESSION --window ID`. A replacement needs explicit `--previous OLD_ID` with the old surface gone. A human pause always requires handback.
- A cooperating launcher can call `begin-action SESSION --target REF --may-hide` before an operation that hides a window and `end-action SESSION --id REQUEST_ID` afterwards. Input remains unavailable while hidden.
- If an app needs help quitting, `close` reports `CLEANUP_PENDING`. Resolve any unsaved changes or stop the test process, refresh `status` and close again. Offstage can cancel its own quit to keep the display connected. It never chooses a save or discard action for you.

### Place windows before showing them

Use the `workspace` object in a grant. `bounds` is the full display, `workArea` is the system's visible frame and `area` is the authorized rectangle. They use global top-left points. `usable` is the intersection of the last two, relative to `area`. Window frames and input points use that same task-local origin. `appKitArea` uses AppKit's bottom-left coordinates. `scale` and `pixelWidth`/`pixelHeight` describe the full display. For a window screenshot, always use the returned capture ID for pixel conversion.

The standalone Swift package product `OffstagePlacement` accepts only the workspace object. In a cooperating background process, position each new window before making it visible. The helper checks the live display and refuses a visible window or an active app.

```swift
import AppKit
import OffstagePlacement

// In your own inactive app, before showing this window.
let workspace = try JSONDecoder().decode(OffstageWorkspace.self, from: workspaceData)
try workspace.showInactive(window, at: CGRect(x: 48, y: 60, width: 700, height: 420))
```

Bind the reported PID and window ID using `attach SESSION --pid PID --window ID [--wait MS]`. The default wait is 4 seconds, configurable from 0 to 15000 ms. Inspect `attachment.stage`, `attempts` and `waitedMs`. A readiness timeout returns `INSTANCE_NOT_READY`. Prior instances, recycled PIDs and wrong executables fail identity checks. Never retry by dropping the window or process check.

After a readiness timeout the verified PID remains pinned without input authority. Retry the same process with a fresh request ID or quit the peer before releasing the display. A late window can outlive the attach deadline. For unexpected interruptions, filter Console by subsystem `Offstage` and category `DesktopIsolation`.

### Reuse one display across a batch

Reserve a display once for a sequence of tests. Register up to 16 distinct binaries by repeating or mixing `--executable` for cooperating processes and `--app` for supported background launches. Keep the reservation ID. Each `acquire` must select exactly one registered path in its original mode. A new child gets its own credentials, window references and input state. Rebuilding a binary requires a new reservation.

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

For a supported app, use the same `--app "$APP"` in `reserve` and `acquire`. These grants always require a background adapter. Use `launch` and `close` for each child. Only continue after `closed` and `reusable` are both true.

For example, reserve both targets with `offstage desktop reserve --task "Mixed" --executable "$TEST_BINARY" --app /System/Applications/Calculator.app`. After the first child closes cleanly, use `offstage desktop acquire "$RESERVATION" --task "Calculator" --app /System/Applications/Calculator.app`. RPC and MCP accept one path string or an array for each of `app` and `executable` on `reserve` only.

When the user is working, an agent can add `--if-idle` to `reserve` and `close RESERVATION` (`ifIdle: true` over RPC or MCP). Recent keyboard or pointer activity within three seconds, or a held mouse button, returns `USER_ACTIVE` without queuing a change. Retry after a quiet interval. Input can resume during a display change. Keep the display connected across cases and close child sessions normally.

One idle display consumes a slot and its pixel budget. Without `--idle`, the idle period follows `--ttl` (default 90 seconds). Set `--idle 30m`, `--idle 2h` or `--idle always` to keep it between batches. Run `keep-alive RESERVATION [--idle POLICY]` while idle to renew or change this policy. The CLI-only `always` policy ends at explicit close or app exit. Input sessions always have a finite heartbeat. Interrupted children revoke reuse.

An expired reservation denies new children immediately. Automatic disconnection waits for a quiet keyboard and mouse. An unconditional close releases the reservation directly. Use `desktop list` and `status` to inspect slots, pixels, `removalDeferred` and remaining idle time. Check `transition` or `lastTransition` for layout and window changes at connection and release. These counters compare endpoints and cannot measure a transient flash.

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
- Connecting or disconnecting a display can briefly delay typing, flash the desktop or move windows. Starting and quitting regular apps can also resize a crowded Dock and change the usable work area. Use a VM for stronger isolation.
- `take-over` pauses automation. The CLI can cancel its own handoff with `give-back` until you interact. Once you pause, take over in Display Overview, use manual input or press Esc, only **Hand back** in Display Overview can return control. Esc leaves automation paused. A running external action must finish before manual input begins.
- Offstage pauses for application dialogs and sheets. On some versions of macOS, the system sharing indicator appears as a dialog. Offstage checks for its sharing button over a bound window. To diagnose `UNSAFE_DIALOG`, filter Console by subsystem `Offstage` and category `DesktopWindows`. The log includes the process ID, window ID, role and reason without titles or typed text.
- The shortcut to reveal hidden task spaces is blocked while a process belongs to a managed session.
- Offstage relies on private macOS interfaces (`CGVirtualDisplay`, and a few accessibility and window-server calls for finding windows). They may stop working after a macOS update.
- Control targets the selected app window. It uses Accessibility and sends input to that process. Apps that require the real system pointer or foreground focus may behave differently. Support for complex input methods, system shortcuts, and auxiliary windows varies. Esc is reserved for leaving Control.
- The display size stays fixed during recording. Resizing a window changes its layout within the captured area. Fixed-size windows can only move.
- Only ego lite draws an agent cursor. In other apps the video shows no pointer unless the automation tool draws one.
- macOS allows diagonal movement through touching display corners. While Offstage owns displays, a dedicated HID event tap clamps moves and drags headed into those displays to the nearest visible edge. The tap does not subscribe to keyboard events, clicks or scrolling. Offstage delivers task input directly to the target process. Managed tasks require a working guard (`POINTER_GUARD_UNAVAILABLE`). Ordinary recording screens get the guard when post-event permission is available.
- This guard handles movement events. Direct cursor warps can bypass it, and globally injected absolute events can transiently change the raw cursor position. A disabled tap or a display reconfiguration can interrupt protection. Keep the isolation checks enabled and avoid global input tools.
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
node Tests/Regression/isolation.ts .build/release lifecycle
node Tests/Regression/isolation.ts .build/release escape
node Tests/Regression/isolation.ts .build/release idle
node Tests/Regression/isolation.ts .build/release mixed
clang -O2 -framework ApplicationServices -framework IOKit Tests/Regression/Corner.c -o .build/release/Corner
node Tests/Regression/isolation.ts .build/release corner
node Tests/Regression/isolation.ts .build/release shutdown
node Tests/Regression/isolation.ts .build/release reuse /System/Applications/Calculator.app
node Tests/Regression/isolation.ts .build/release reuse /System/Applications/TextEdit.app
# Optional when the guest has a supported Chrome build
node Tests/Regression/isolation.ts .build/release reuse "/Applications/Google Chrome.app"
```

For banner and focus tests, run the installed build in a disposable VM with permissions and setup complete and no active tasks. Select **Banner and menu bar** for the first command and **Menu bar only** for the second. Both generate foreground keystrokes, pointer movements and drags. The tests check the active app, input delivery, actual banner windows and sampled pixels in the foreground fixture.

```bash
node Tests/Regression/run.ts .build/release banners /Applications/Offstage.app/Contents/Helpers/offstage
node Tests/Regression/run.ts .build/release quiet /Applications/Offstage.app/Contents/Helpers/offstage

# With a US keyboard layout, check typing after clicking Preview in the menu twice.
swiftc -parse-as-library Tests/Regression/MenuVisibility.swift -o .build/release/MenuVisibility
node Tests/Regression/run.ts .build/release preview /Applications/Offstage.app/Contents/Helpers/offstage
```

To test the menu bar, install the build under test as `/Applications/Offstage.app` in the disposable VM and quit it first. Compile `swiftc -parse-as-library Tests/Regression/MenuVisibility.swift -o /tmp/MenuVisibility` and run the resulting executable in the VM. It checks that ordinary background and hidden launches both stay out of the foreground, then clicks the icon and checks the on-screen panel after each click.

The dialog test verifies that ordinary dialogs, empty panels and sheets still pause input, even when a panel matches the system sharing indicator in size and position.

The isolation suite needs a disposable, logged-in guest. The `escape` case deliberately creates windows on the guest's primary display. The `reuse` cases open a supported app three times on one display. For Chrome, two local test pages independently confirm native clicks and exact text delivery. The `idle` case checks that an expired grant is unusable while disconnection waits for the foreground user to stop typing. The `shutdown` case keeps a late window on its original display.

The `corner` test requires a single primary display in the VM. It sends relative HID movement and checks the raw pointer, the delivered events and session state. The `mixed` test requires Calculator and TextEdit to be closed. It alternates four children across three authorized binaries and checks scope rejection. The foreground audit fails on every screen-parameter notification. Compare `displaySamples` to distinguish display movement from work-area changes.

Each round starts two independent AppKit processes on the same reserved display. The editor case checks pointer placement, clicks, scrolling, native typing, Unicode and a clean capture. The layout case drags while the foreground editor also drags, then resizes and restores its window. The suite checks the receiving controls and the foreground text, sampled pixels, focus, pointer, display notifications and clipboard. It rejects incomplete observations, stale grants and leaked reservations. No other application or test repository is required.

A build you make yourself is ad-hoc signed unless `OFFSTAGE_SIGN_IDENTITY` names a code signing certificate in your keychain, so macOS asks for the permissions again after every rebuild. It doesn't update itself: only release builds set `OFFSTAGE_UPDATE_FEED`.

## License

[MIT](LICENSE). The app bundles [Sparkle](https://github.com/sparkle-project/Sparkle), which has its own MIT license (`Contents/Resources/LICENSE-Sparkle.txt`).
