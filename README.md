# Offstage

**Run background UI tests and record app demos on a virtual display on your Mac.** Offstage is a macOS menu bar app with a CLI and a local MCP server. Send an agent to a specific window, watch it work, and take over when needed.

[Download the latest release](https://github.com/WUXM5/Offstage/releases/latest) · [Install](#install) · [Agent guide](Resources/SKILL.md)

- **Automate a window.** An agent gets a managed desktop where it clicks, types, inspects controls and takes screenshots in one app window. It has its own pointer, so yours stays put.
- **Keep control.** Watch a live preview, pause the task, take over, and hand it back when you are ready.
- **Record a demo.** Pick one or more windows in the menu bar and click Record. Stop to put them back.
- **Arrange windows** on a virtual display without recording, or reuse one display across a batch of tests.

**Local access.** Since 0.5.2, any process running under your macOS account can ask Offstage to view, control and record a specific window without a confirmation prompt. Run only software you trust in this account.

The interface is in English or Simplified Chinese, following the system language.

## Install

Requires macOS 15 or later, on Apple silicon or Intel. Testing has focused on Apple silicon.

1. Download the `.dmg` from the [latest release](https://github.com/WUXM5/Offstage/releases/latest). Open it and drag Offstage into Applications.
2. Offstage is self-signed and has no Apple notarization, so macOS blocks the first launch. Check that you downloaded it from this repository, then remove the quarantine flag in Terminal:

   ```bash
   xattr -dr com.apple.quarantine /Applications/Offstage.app
   ```

3. Open Offstage from Applications. The first window asks for Screen Recording and Accessibility. Turn on both in System Settings, then reopen the app when prompted.
4. Optionally install the `offstage` command and the skill for your agents in the same window, then watch the demo. You can change both later in Settings.

Release builds update themselves with [Sparkle](https://sparkle-project.org). Displays, the windows on them and most tasks stay during an update, and `offstage run` goes on without a break. If you are recording, or a task cannot go on, Offstage asks whether to end it now or update once it is done.

**Upgrading from VDRec.** VDRec is now Offstage. Update in the app or install the DMG, and keep only one copy. Replace `vdrec` with `offstage` in scripts and reinstall the command and skill from **Settings → Agent**. There is no alias for the old command.

## Use it

Click the menu bar icon, click a window, and click **Record**. Stop from the same panel. Videos are saved to `~/Movies/Offstage` unless you choose another folder.

- **Several windows in one video.** Click each window, then **Record together**. They are recorded side by side in the order you clicked them.
- **Watch it live.** Click the picture in the panel to open it in the Offstage window, or shrink it to a small floating window that never takes the keyboard. Move the pointer over the small window for its controls, and double-click to go back to the full view. Choose **Control** to work in it as if it were a remote desktop, with clicks, drags, scrolling, menus, shortcuts and input methods. The app stays off your screen meanwhile. Choose **Done** or hold Esc to leave.
- **A display without recording.** In the Offstage window, choose **Move offstage** or drag a window onto the **+** at the bottom left. Lay windows out with **Fill**, **Split** or **Tile**. **Restore** returns the previous sizes and positions.
- **Settings.** The output folder, the window size (by default the size of the Mac's built-in screen), the frame rate, H.264 or HEVC, 1× or 2× pixels, the system pointer, and the app's sound.

## For AI agents

Install the command and skills when you first open Offstage or in **Settings → Agent**. Offstage links `~/.local/bin/offstage` and copies its skill to `~/.claude/skills/offstage-virtual-screen-for-ui-checks` for Claude Code and `~/.agents/skills/offstage-virtual-screen-for-ui-checks` for Codex and pi. The skill was named `offstage` up to 0.8.0, and the app moves an installed copy to the new name. Start a new agent session to load the skill.

Run UI tests without giving up your screen. Put `offstage run` in front of the command:

```bash
offstage run npm run test:ui
```

Every window the command opens goes to a virtual display, including apps it builds, starts with `open` or starts again and again. None of them can take the front or your keyboard. The tests need no change, and the output and exit code are the command's own. Add `--active` if a test checks that the app is in front, and use `offstage desktop` in the command to click and capture. `offstage run --help` has the options and the few cases it doesn't cover.

Record a window:

```bash
offstage list                               # windows that can be recorded
offstage start --window-id 34460 -s laptop  # or --app "Google Chrome" [--title text], --pid N
offstage stop                               # prints the video path, duration and size
```

A virtual display shows your wallpaper behind the windows. To record something else there, add `--background "#1E6F5C"` or `--background picture.jpg` to `offstage start` or `offstage screen create`. For a display you made in the app, choose Background… from its ⋯ menu. Your own wallpaper stays as it is.

Drive a window in the background on a managed desktop. Copy the returned `session` and the window's `target` into the later commands:

```bash
offstage desktop open --task "Editor test" --window 34460
offstage desktop bind "$SESSION"
offstage desktop capture "$SESSION" --target "$TARGET" --save
offstage desktop move "$SESSION" --target "$TARGET" --x 650 --y 425
offstage desktop click "$SESSION" --target "$TARGET" --request step-1
offstage desktop close "$SESSION"
```

Each command prints one line of JSON. A failure has `"ok": false` and an `error`, and exits with code 1. If Offstage isn't running, the command opens it.

<a id="start-a-supported-app-in-the-background"></a><a id="reuse-one-display-across-a-batch"></a>The [agent guide](Resources/SKILL.md) has the rest: starting a supported app in the background (`preflight`, `--strict`), following new windows, placing windows before they show, reusing one display across a batch, reporting progress, and recovery. `offstage --help`, `offstage run --help` and `offstage desktop help` list every option. `offstage mcp` offers the session, window, input and capture tools over stdio once Offstage is running.

When a managed task starts, a notice with a live picture appears for six seconds. Click it for a small window you can drag and resize while you keep typing in your foreground app. Opening the menu manually takes keyboard focus until the menu closes. Turn off **Tell me when a task starts** in **Settings → Agent** to keep the desktop clear.

A blue pointer beside a screen's name means an agent is working. A solid outline means you have control. A dimmed picture is paused, and amber means the task needs you. If an app stays open because of an unsaved document, **Handle it** brings its window to your screen, and the task finishes once you save or close it.

## How it works

- **Virtual display.** The private CoreGraphics class `CGVirtualDisplay` creates a HiDPI display. Offstage moves the window there with the Accessibility API, and ScreenCaptureKit records only that window. The window stays on a real display the whole time, so the app keeps drawing at full frame rate. When you stop, the window goes back and the display is removed. Displays come in three sizes: the size of the Mac's built-in screen, 1920 × 1080 and 2560 × 1440. A custom size connects only when none of them holds it, because macOS remembers every display it has seen.
- **Out of your way.** Offstage keeps its display just outside one corner of your screens, so it never sits between two monitors. It picks a corner with no hot corner action, because macOS ignores a hot corner that touches another display. A pointer guard keeps mouse moves and drags on the visible screens, so your pointer doesn't disappear into a display you can't see.
- **Steady coordinates.** A display in use stays where it is while others connect and disconnect. Displays are removed newest first. One with another attached after it stays connected as a spare until that one is gone.
- **Managed desktops.** Each input event targets one process and is checked against the original window. The task has its own pointer and the system cursor does not move. There is no fixed limit on how many displays run at once, but macOS can only keep up with so many. Before it connects one, Offstage measures how long the system takes and refuses if one more would be too much. The error says who has the others. macOS also remembers every display it has seen, and that slows each change down. Once Offstage has left 30 behind, the panel offers to clear them. That needs your password, each time or once for good. For the second, Offstage installs a copy of its command line tool that only root can change in `/Library/PrivilegedHelperTools`, and a `sudo` rule that allows nothing but clearing old displays. It then does that by itself before it connects a display. `sudo offstage screen clean --never` removes both. Without `--never`, the command clears them once. When a task ends, its display stays connected for 10 minutes for the next one, so your screens rearrange less often. You can change that in **Settings → Agent**. Agents can list every display and pick a free one.
- **New windows stay with the task.** When the app opens another document, a popup or a second browser profile, the window goes to the task's display. Offstage pauses the task only if the app keeps moving a window away.
- **Focus guard.** While a task runs, the apps it started can't come to the front or take your keyboard, even if they try. A small helper process applies the rule and removes it when the last task ends, when Offstage quits or crashes, and while the screen is locked. Under `offstage run` it covers everything the command starts. If macOS doesn't allow it, Offstage pauses the task when it sees focus move. Offstage can also tell such an app that its window is active, so shortcuts, menus and first clicks behave as usual while you keep the front. An app you already had open is held back the same way while you control its window on a virtual display, or while an agent's task has it. Click its window, its Dock icon or press ⌘Tab, and it is yours at once.
- **Ports.** macOS keeps a Mach port in WindowServer for some of the programs that start, and never gives it back. At about 300,000 it ends your login session without warning, so a Mac that runs graphical tests day and night can get there. Offstage adds none of its own, reads the number now and then, and asks you to restart from 150,000 on. From 200,000 on it starts no new tasks. Only a restart helps. Logging out doesn't.
- **Permissions stay with the app.** The `offstage` command talks to the app over a Unix socket that only your user can open. Terminals and agents don't need Screen Recording permission.
- **Crashes and updates.** The virtual displays belong to a small helper process. If Offstage crashes, the helper opens it again, trying a few times if macOS won't, and the new one takes over the displays, windows and tasks. An agent resumes its task, and a command under `offstage run` doesn't notice. The same happens during an update. For those few seconds nothing keeps apps from the front or the pointer out of the displays. If it crashes again within a minute, the helper waits a little longer each time, and stops after opening it five times. Then the displays go away, as they do when you force Offstage to quit. A recording doesn't survive a crash.
- **Quitting.** If a task or a recording is running, Offstage asks first. Then it ends the tasks, finishes the recordings, and puts every window back.

## Limitations

- A managed desktop shares your login session. Connecting a display or launching an app can move windows or flash the desktop. Use a separate VM for tests that need global input, real foreground focus or an isolated desktop.
- Hover effects of native controls and system drag and drop follow the real pointer, so they don't work on a virtual display. Neither do minimizing and full screen. Input methods such as Pinyin work when you control a display yourself, but an agent can't test them. The clipboard is shared with you.
- `offstage run` can't hold back an app you already have open when the command only brings it forward, or tests that need the real pointer, such as XCUITest.
- Until a task ends, the Dock and ⌘Tab can't bring an app it started to the front. An app you already had open keeps working normally, even if a task uses one of its windows.
- With an action on all four hot corners, the bottom-right one stops working while a display is connected.
- While your screens sleep or are locked, commands under `offstage run` go on. macOS hides every window from other apps then, so an agent that clicks or takes screenshots waits until you are back. Offstage can connect only displays that macOS already knows how to place, and removes none until you return.
- macOS moves all windows aside while you look at the desktop or have Mission Control open, on virtual displays too. Commands under `offstage run` go on. An agent that clicks or takes screenshots waits until you are done. When another virtual display has to connect in the meantime, macOS brings the windows back.
- When any display connects, macOS tells only programs that read their events. A test that just turns its run loop doesn't notice, and its later windows open in the wrong place. This happens without Offstage too.
- Screenshots that an agent takes are deleted a day after its task ends, and recordings of its task after 30 days, unless the agent keeps them. Videos you record yourself, or with `offstage start`, stay until you delete them.
- Background input depends on the receiving app. Apps that need the real system pointer or foreground focus may behave differently. An agent can answer the dialogs of an app it started. The same goes for a window or dialog that an app you already had open shows within 3 seconds of the agent's input. It moves to the virtual display and comes back when the task ends. If such an app shows a separate dialog at any other time, the task pauses and the dialog is yours to answer.
- Offstage relies on private macOS interfaces (`CGVirtualDisplay`, and a few accessibility and window-server calls). They may stop working after a macOS update.
- The display size stays fixed during a recording. Fixed-size windows can only move.
- H.264 files at 2× are large. Choose HEVC for smaller files.
- Offstage is signed with a self-signed certificate, not a Developer ID, and is not notarized.

## Build from source

Requires the Xcode command line tools (Swift 6).

```bash
bash scripts/build-app.sh   # dist/Offstage.app and dist/Offstage-<version>.dmg (arm64 + x86_64)
swift test                  # unit tests
```

A build you make yourself is ad-hoc signed unless `OFFSTAGE_SIGN_IDENTITY` names a code signing certificate in your keychain, so macOS asks for the permissions again after every rebuild. It doesn't update itself.

The [desktop regression tests](Tests/Regression/README.md) generate real keyboard and pointer input. Run them only in a disposable macOS VM.

## License

[MIT](LICENSE). The app bundles [Sparkle](https://github.com/sparkle-project/Sparkle), which has its own MIT license (`Contents/Resources/LICENSE-Sparkle.txt`).
