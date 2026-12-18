---
name: offstage
description: Use Offstage on macOS to run approved background UI tests, reuse a virtual display across test runs, inspect or control a scoped app window, or record an app demo. Use for 虚拟桌面, 后台窗口测试, 录屏 or 录制 requests.
---

# Offstage

Use the [managed desktop workflow](#managed-desktops) for scoped automation. For a regular recording, use the existing commands below.

`offstage` asks the Offstage app to record a window. Offstage moves the window onto an invisible virtual display, records only that window, and puts it back when you stop. The user's own screens are not used, and the window is never covered by other windows.

While it is recorded, the window is on a separate display. The user can watch it in Offstage and explicitly enter Control mode. This does not pause your work. Drive it in ways that don't need the real mouse pointer: CDP or Playwright, a browser automation CLI, accessibility actions, AppleScript, `simctl`, `tmux send-keys`. Don't use tools that move the system pointer.

If `offstage` is not on PATH, use `~/.local/bin/offstage` or the running app's `Contents/Helpers/offstage`. The default path is `/Applications/Offstage.app/Contents/Helpers/offstage`. If the app moved after an update, reinstall the command in Settings → For AI Agents.

## Commands

Every command prints one line of JSON. `"ok": false` comes with an `error` message and exit code 1. Messages are in English or Chinese, following the system language.

```bash
offstage list                               # {"windows": [{"id": 34460, "app": "Google Chrome", "bundleId": …, "pid": …, "title": …, "size": "1440x900", "minimized": false, "otherDesktop": false}, …]}
offstage list --app Chrome                  # only that app's windows
offstage start --window-id 34460 -s laptop  # {"id": "r1", "target": …, "output": "/…/….mp4", "size": "1512x982"}
offstage status                             # {"recording": true, "recordings": [{"id": "r1", "target": …, "output": …, "elapsed": 12.3}]}
offstage stop                               # {"id": "r1", "output": "/…/….mp4", "seconds": 42.1, "width": 3024, "height": 1964, "bytes": …}
```

## Picking the window

- `--window-id N`: an `id` from `offstage list`. Use this when you can; it is exact.
- `--app NAME` (app name or bundle id), optionally with `--title TEXT` (part of the window title). `--title` also works alone.
- `--pid N`: a window of a process you started yourself.
- If more than one window matches, the command fails and lists the candidates with their ids. Pick one with `--window-id`.
- A minimized window is fine; Offstage restores it for the recording and minimizes it again afterwards.

## Options for start

- `-s laptop`: **always pass this unless the user names a size.** The window becomes as large as the Mac's built-in laptop screen, so the video looks like the app does on the user's laptop. It works with the lid closed too. Do not size the window by an external monitor, and do not look up display sizes yourself. If the user names a size, pass it as `-s 1280x720` (width x height in points).
- The `start` result has `size`, the size actually recorded, in points. A window that cannot be resized is recorded at its own size. A Mac without a built-in screen gets `1920x1080` for `laptop`.
- `-o /abs/path/demo.mp4`: output file. Without it, the file goes to the folder set in Offstage (by default `~/Movies/Offstage`).
- `-t 120`: stop by itself after 120 seconds.
- `--audio`: also record the app's sound.
- `--codec hevc` or `--scale 1`: much smaller files. By default the video is H.264 with twice the window's points in pixels (`1512x982` gives 3024×1964); `--scale 1` gives 1512×982. Use `--codec hevc` when the user wants a small file or the recording is long (in one test about a fifth of the H.264 size at the same sharpness); use `--scale 1` when they want fewer pixels. Combining them does not shrink the file further.
- `-r 30`: frame rate. `--cursor`: include the system mouse pointer (it is only visible if it happens to be on the virtual display).
- Options you leave out come from the user's settings in Offstage.

## More than one recording

Recordings can run at the same time, each on its own virtual display. Each `start` returns an `id` (`r1`, `r2`, …). With several running, `offstage stop` needs `--id r2`; with one running, plain `offstage stop` stops it. Stop only the recordings you started.

## Several windows in one video

Put the windows on a standing virtual screen, then record the whole screen:

```bash
offstage screen create -s laptop                             # {"screen": {"id": "s1", "size": "1512x982", "origin": [3024, 25], …}}
offstage screen place s1 --window-id 34460 --frame 0,0,756,982    # x,y,width,height in points from the screen's top-left corner
offstage screen place s1 --app Terminal --frame 756,0,756,982     # without --frame the window fills the screen
offstage start --screen s1                                   # records everything on the screen
offstage stop
offstage screen remove s1                                    # puts the windows back where they were
```

- `origin` is the screen's top-left corner in global coordinates. If you launch an app yourself you can open its window there directly (for Chrome: `--window-position=x,y`), so it never appears on the user's screens.
- Arrange the windows before `start` so the video doesn't show the setup.
- Display Overview can stay minimized during a run. Hidden read-only previews and window scans pause until the overview is visible again. Recordings and managed tasks continue. Use the CLI for current task and window state.
- In Display Overview, the user can choose **Control** and click **Fill**, **Split**, or **Tile**, then **Restore** to undo the layout. Split places the first window on the left. Hovering previews the layout without moving windows. These controls leave the recording state unchanged.
- **Remove the screens you create for a recording when you are done**, unless the user wants to keep them. Offstage also lists displays created by the user. Do not remove their displays. Stopping a recording leaves a standing display and its windows in place.
- With `--screen`, `--audio` records the sound of the whole Mac.

## Recording your work in ego lite

ego lite draws an agent overlay around the page (glow border, "Agent is in control" bar, agent cursor and action labels). Offstage records all of it.

1. Create or continue the task space first, and print its `taskSpaceId`.
2. Run `offstage start --space-id <id> -s laptop` (or `--space "the space name"`) before the steps you want on video.
3. Do the browser work. Pass a short `label` to pointer actions so the cursor label reads well in the video.
4. Run `offstage stop` and give the user the `output` path.
5. Call `finish()` on the space after `offstage stop`. If the space window closes first, Offstage stops by itself and keeps the video.

`offstage list` also returns `spaces` while ego lite is running.

When the space is not open on screen, Offstage opens it in its own window: it brings an ego window to the front, opens ego's Spaces overview there, hovers over the space's card, clicks "Open Space in new window", closes the overview, and switches back to the app that was in front. This takes about a second. If the user's pointer is over one of their own ego windows, it doesn't move; otherwise it jumps to the card and back in about half a second. Mention it to the user before the first recording.

## What the user will notice

- The recorded window leaves their screen for the duration of the recording and comes back to the same place afterwards. Tell the user before you record a window they are looking at.
- While only you are recording, Offstage's menu bar icon is a dark pill with ✦ and the number of recordings (a red pill with a timer when the user records). Offstage's panel shows each recording as a card with a live picture, marks yours "✦ Agent", and lets the user stop it or open a floating monitor window. Display Overview opens in View mode for an Agent recording. A confirmation is required before the user can control that recording. When a recording ends, the panel shows the finished video.
- Only ego lite draws an agent cursor. In other apps the video shows no pointer unless your automation tool draws one.
- A window Offstage opened or restored for the recording is minimized to the Dock afterwards.

## When it fails

- A permission error (Screen Recording or Accessibility for Offstage): stop and ask the user to grant it in System Settings, then reopen Offstage. Do not retry in a loop.
- No window matches: run `offstage list` and use an `id` from it. The window must exist before `start`.
- "ego lite is not running" or no ego window on screen: ask the user to open ego lite; Offstage needs one ego window on screen to open the Spaces overview.
- If the recorded window closes, Offstage stops that recording by itself and keeps the video.
- Do not record windows that show secrets unless the user asked for it.

## Managed desktops

Use matching versions of Offstage and its CLI. Offstage handles local desktop requests without a confirmation dialog. Any process running under the same macOS account can request a session. Only inspect, control or record the targets the user requested. macOS Screen Recording and Accessibility permissions still apply. A managed desktop shares the user's login, focus and system permissions. Keep tests requiring global input, app activation, native menu tracking or clipboard assertions in a separate VM.

Connecting or disconnecting a display can cause visible flashes or window rearrangement. When the user needs an undisturbed desktop, run the test in a VM. Report visible changes separately from pointer movement and keyboard focus.

For a batch of cooperating test processes, the CLI can reuse a dedicated display. Run `offstage desktop reserve --task NAME --executable PATH --width W --height H --ttl 120` once. The returned session ID identifies the reservation. The reservation is restricted to new instances of that executable. Use it only for the requested batch.

- Before each launch run `offstage desktop acquire RESERVATION --task CASE --executable PATH`. Use the new session ID for that case only. Place the peer and attach as described below. Never send input to the reservation.
- Call `prepare-exit`, quit the peer and confirm exit, then close the child. Proceed only on `closed: true` and `reusable: true`. A refusal, interruption, unexpected display change, or unresolved cleanup must stop the batch. Do not silently allocate another screen.
- The reservation owner runs `offstage desktop close RESERVATION` after the last case. An idle reservation expires after the specified TTL and continues to consume one slot until released. Check `desktop list` for `reservations`, `parked` and `pixels`. Explicit reservations and regular sessions have independent lifetimes.

1. `offstage desktop open --task NAME --window ID` borrows one exact window. Follow with `offstage desktop bind SESSION`. Alternatively use `--app /path/App.app [--follow] [--title SUBSTRING]` and then `launch SESSION` for a fresh instance. Ordinary windows may appear before placement. For a pre-positioning launcher, use `--executable /path/to/binary --strict`, have the launcher place the new process at the returned display and area, then `attach SESSION --pid PID --window ID`. Strict admission checks the supplied instance and current containment. The launcher must independently attest its first frame.
2. Use `--width W --height H` on open or borrow an idle screen with `--screen s1`. Do not mix these options. The default lease lasts 90 seconds. Send `heartbeat SESSION` during waits. Expiry pauses input and starts a 30-second cleanup grace period. Use `status SESSION` after a change of control and re-observe with `windows SESSION`. Obtain the current target from that response. A previous generation cannot authorize an action.
3. Run `capabilities SESSION --target REF` and `controls SESSION --target REF` before choosing an input path. `move` and `relative` take `--x` and `--y` in display points. `position` returns only the task's own pointer. `down`, `up`, `click` and `scroll --dx 0 --dy -60` use that position. `drag --to-x 410 --to-y 260` stays in one window. Use `key --code 0` for a macOS key code, or pipe UTF-8 directly into `text SESSION --target REF --stdin`. The text is sent without the clipboard. Use `press --control ID` or `set-value --control ID --stdin` only for accessibility tests. These test a different path from native clicks.
4. `capture SESSION --target REF [--save]` returns a clean PNG inline or a private file path. Pass `--capture ID` to interpret coordinates in that PNG's pixels. Re-observe after acting, after a layout change or after 10 seconds. `subscribe` starts a preview. Poll `frame SESSION --target REF --after INDEX` for the latest JPEG. Stop with `unsubscribe`. For an explicit H.264 demo use `record SESSION --target REF [--cursor] [--fps 20]` and `stop-recording SESSION`. The optional cursor belongs to this session. Preview and recording share one stream. These frames are unsuitable for pixel assertions.
5. Give each action a unique `--request ID` and pass the observed `--generation N`. On an uncertain outcome inspect `action SESSION --id ID`. Never retry with a new ID without checking the effect. A posted event does not prove receipt. For a text control pipe the expected value into `verify SESSION --id ID --target REF --control CONTROL --stdin`. Check the returned effect. Preserve unknown interference as unknown.
6. `pause` revokes pending input. Use `give-back` only to cancel your own `take-over` before the user interacts. After a local pause, takeover, manual input or Esc, wait for the user to select Hand back in Display Overview. Refresh `status` before continuing. Only resume a non-human pause after identifying its cause. `close SESSION` returns borrowed windows and releases its display. In parallel runs, the response field `displayParked` reports an empty task display retained to avoid rearranging active screens. `list` reports the parked IDs and total physical pixel budget in use. An empty display of the same size may be reused with fresh authorization. The last close disconnects the parked displays once no session or reservation needs the current layout. A peer launcher calls `prepare-exit SESSION` before quitting its own process, then closes the session once the process exits. Preparing to exit permanently withdraws input. If cleanup needs attention, inspect status and retry close after resolving the cause. After restarting, `recovery` lists unresolved journal entries. Review `recovery` before calling `recover SESSION`. This restores eligible windows immediately. Only use `--acknowledge` after verifying an unresolved release or recording.
7. If `UNSAFE_DIALOG` pauses a task, check the target application before continuing. Inspect the `Offstage` subsystem and `DesktopWindows` category in Console for the triggering window and reason. Never bypass a dialog by retrying input or opening a second session.

`offstage desktop rpc` accepts a single line like `{"op":"windows","session":"…","generation":1,"args":{}}`. The CLI keeps local grants in a private directory. Do not print or share those files. `offstage mcp` is an optional local stdio server with separate in-memory grants. Its four tools accept the same operation structure. It cannot reuse an existing CLI session. Close tasks before disconnecting.
