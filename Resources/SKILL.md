---
name: vdrec
description: Record a video of any app window on this Mac (a browser, an Electron app, a simulator, a terminal, or an ego lite task space with its agent overlay) on an invisible virtual display, without taking over the user's screen. Use when the user asks you to record, screen-record, 录屏, 录制, or make a demo video of work you do in a window.
---

# vdrec

`vdrec` asks the VDRec app to record a window. VDRec moves the window onto an invisible virtual display, records only that window, and puts it back when you stop. The user's own screens are not used, and the window is never covered by other windows.

While it is recorded, the window is on a separate display. The user can watch it in VDRec and explicitly enter Control mode. This does not pause your work. Drive it in ways that don't need the real mouse pointer: CDP or Playwright, a browser automation CLI, accessibility actions, AppleScript, `simctl`, `tmux send-keys`. Don't use tools that move the system pointer.

If `vdrec` is not on PATH, use `~/.local/bin/vdrec` or `/Applications/VDRec.app/Contents/Helpers/vdrec`.

## Commands

Every command prints one line of JSON. `"ok": false` comes with an `error` message and exit code 1. Messages are in English or Chinese, following the system language.

```bash
vdrec list                               # {"windows": [{"id": 34460, "app": "Google Chrome", "bundleId": …, "pid": …, "title": …, "size": "1440x900", "minimized": false, "otherDesktop": false}, …]}
vdrec list --app Chrome                  # only that app's windows
vdrec start --window-id 34460 -s laptop  # {"id": "r1", "target": …, "output": "/…/….mp4", "size": "1512x982"}
vdrec status                             # {"recording": true, "recordings": [{"id": "r1", "target": …, "output": …, "elapsed": 12.3}]}
vdrec stop                               # {"id": "r1", "output": "/…/….mp4", "seconds": 42.1, "width": 3024, "height": 1964, "bytes": …}
```

## Picking the window

- `--window-id N`: an `id` from `vdrec list`. Use this when you can; it is exact.
- `--app NAME` (app name or bundle id), optionally with `--title TEXT` (part of the window title). `--title` also works alone.
- `--pid N`: a window of a process you started yourself.
- If more than one window matches, the command fails and lists the candidates with their ids. Pick one with `--window-id`.
- A minimized window is fine; VDRec restores it for the recording and minimizes it again afterwards.

## Options for start

- `-s laptop`: **always pass this unless the user names a size.** The window becomes as large as the Mac's built-in laptop screen, so the video looks like the app does on the user's laptop. It works with the lid closed too. Do not size the window by an external monitor, and do not look up display sizes yourself. If the user names a size, pass it as `-s 1280x720` (width x height in points).
- The `start` result has `size`, the size actually recorded, in points. A window that cannot be resized is recorded at its own size. A Mac without a built-in screen gets `1920x1080` for `laptop`.
- `-o /abs/path/demo.mp4`: output file. Without it, the file goes to the folder set in VDRec (by default `~/Movies/VDRec`).
- `-t 120`: stop by itself after 120 seconds.
- `--audio`: also record the app's sound.
- `--codec hevc` or `--scale 1`: much smaller files. By default the video is H.264 with twice the window's points in pixels (`1512x982` gives 3024×1964); `--scale 1` gives 1512×982. Use `--codec hevc` when the user wants a small file or the recording is long (in one test about a fifth of the H.264 size at the same sharpness); use `--scale 1` when they want fewer pixels. Combining them does not shrink the file further.
- `-r 30`: frame rate. `--cursor`: include the system mouse pointer (it is only visible if it happens to be on the virtual display).
- Options you leave out come from the user's settings in VDRec.

## More than one recording

Recordings can run at the same time, each on its own virtual display. Each `start` returns an `id` (`r1`, `r2`, …). With several running, `vdrec stop` needs `--id r2`; with one running, plain `vdrec stop` stops it. Stop only the recordings you started.

## Several windows in one video

Put the windows on a standing virtual screen, then record the whole screen:

```bash
vdrec screen create -s laptop                             # {"screen": {"id": "s1", "size": "1512x982", "origin": [3024, 25], …}}
vdrec screen place s1 --window-id 34460 --frame 0,0,756,982    # x,y,width,height in points from the screen's top-left corner
vdrec screen place s1 --app Terminal --frame 756,0,756,982     # without --frame the window fills the screen
vdrec start --screen s1                                   # records everything on the screen
vdrec stop
vdrec screen remove s1                                    # puts the windows back where they were
```

- `origin` is the screen's top-left corner in global coordinates. If you launch an app yourself you can open its window there directly (for Chrome: `--window-position=x,y`), so it never appears on the user's screens.
- Arrange the windows before `start` so the video doesn't show the setup.
- In Display Overview, the user can choose **Control** and click **Fill**, **Split**, or **Tile**, then **Restore** to undo the layout. Split places the first window on the left. Hovering previews the layout without moving windows. These controls leave the recording state unchanged.
- **Remove the screens you create for a recording when you are done**, unless the user wants to keep them. VDRec also lists displays created by the user. Do not remove their displays. Stopping a recording leaves a standing display and its windows in place.
- With `--screen`, `--audio` records the sound of the whole Mac.

## Recording your work in ego lite

ego lite draws an agent overlay around the page (glow border, "Agent is in control" bar, agent cursor and action labels). VDRec records all of it.

1. Create or continue the task space first, and print its `taskSpaceId`.
2. Run `vdrec start --space-id <id> -s laptop` (or `--space "the space name"`) before the steps you want on video.
3. Do the browser work. Pass a short `label` to pointer actions so the cursor label reads well in the video.
4. Run `vdrec stop` and give the user the `output` path.
5. Call `finish()` on the space after `vdrec stop`. If the space window closes first, VDRec stops by itself and keeps the video.

`vdrec list` also returns `spaces` while ego lite is running.

When the space is not open on screen, VDRec opens it in its own window: it brings an ego window to the front, opens ego's Spaces overview there, hovers over the space's card, clicks "Open Space in new window", closes the overview, and switches back to the app that was in front. This takes about a second. If the user's pointer is over one of their own ego windows, it doesn't move; otherwise it jumps to the card and back in about half a second. Mention it to the user before the first recording.

## What the user will notice

- The recorded window leaves their screen for the duration of the recording and comes back to the same place afterwards. Tell the user before you record a window they are looking at.
- While only you are recording, VDRec's menu bar icon is a dark pill with ✦ and the number of recordings (a red pill with a timer when the user records). VDRec's panel shows each recording as a card with a live picture, marks yours "✦ Agent", and lets the user stop it or open a floating monitor window. Display Overview opens in View mode for an Agent recording. A confirmation is required before the user can control that recording. When a recording ends, the panel shows the finished video.
- Only ego lite draws an agent cursor. In other apps the video shows no pointer unless your automation tool draws one.
- A window VDRec opened or restored for the recording is minimized to the Dock afterwards.

## When it fails

- A permission error (Screen Recording or Accessibility for VDRec): stop and ask the user to grant it in System Settings, then reopen VDRec. Do not retry in a loop.
- No window matches: run `vdrec list` and use an `id` from it. The window must exist before `start`.
- "ego lite is not running" or no ego window on screen: ask the user to open ego lite; VDRec needs one ego window on screen to open the Spaces overview.
- If the recorded window closes, VDRec stops that recording by itself and keeps the video.
- Do not record windows that show secrets unless the user asked for it.
