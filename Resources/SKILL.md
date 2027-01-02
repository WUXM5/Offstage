---
name: offstage-virtual-screen-for-ui-checks
description: Read this before running any command that opens an app window on the user's Mac, so the window goes to a virtual display instead of the user's screen. Covers every kind of GUI test (UI, end-to-end, interaction, visual regression, headed browser), preview and render scripts, launching a built or dev app to check a change, app screenshots and demo recordings. It also applies partway through a bug fix or release, when you are about to run the project's own UI check and the user never mentioned windows. Not for headless runs, unit or backend tests, plain builds, or browsing websites. 界面测试、UI 自动化、启动应用验证改动、窗口截图、虚拟桌面、录屏。
---

# Offstage

Offstage puts an app window on its own virtual display. The app draws and responds as usual while the user keeps their screen, pointer and keyboard. They can watch the window from the menu bar and take over.

**Every window you open for a test, a check, a screenshot or a video goes on an Offstage display.** When that is not possible, use a separate VM or report the check as not done. Never fall back to the user's screens.

You don't need this skill when no window opens, as in headless runs, unit or backend tests and plain builds. For a website, use your browser tool.

## Choose a path

| Situation | Path |
|---|---|
| The project already has an Offstage script or rule. Search the repo for `offstage` first | Follow it |
| A command starts the app: a test suite, a preview or dev script, the app's own binary | [Run a command](#run-a-command). This is the default |
| You need to click, type or take screenshots in that app yourself | [Drive the project's own app](#drive-the-projects-own-app) |
| Google Chrome 159+, Calculator or TextEdit, unmodified | [Open a supported app](#open-a-supported-app) |
| The window is already open | [Borrow an open window](#borrow-an-open-window) |
| The user wants a video | [Record](#record) |
| The check needs global input, hover effects of native controls, system drag and drop, an input method such as Pinyin, the clipboard, minimize, full screen, the Dock or a permission prompt | A separate VM. Offstage cannot stand in for these |

A suite can mix these. Run the cases that fit on Offstage, send the rest to a VM, and say which ran where.

## Rules for every path

1. **Read a script before you run it.** Build, render and preview scripts often start the app as their last step. Put `offstage run` in front of such a script.
2. **Window coordinates are the only proof.** A connected display does not mean the window landed on it. In a session, compare every window frame with `workspace.bounds` when the window appears and again during the run. Stop the app if one is outside. Do not say a test ran on the virtual display without those samples.
3. **Wait for the user to pause.** Connecting or removing a display can flash the screens and delay typing for a moment. Pass `--if-idle` to `reserve` and to closing a reservation. It refuses only when a display would connect or disconnect. On `USER_ACTIVE` nothing changed. Wait at least three seconds and try again.
4. **Do not wait for the app to become frontmost.** While `status` reports `focusGuard: active`, apps started by the task cannot take the front or the keyboard. Drive the app through its test channel (CDP, Playwright, an in-process driver, accessibility) or through the session. Never use tools that move the system pointer.
5. **Close what you opened,** also when the test fails.
6. **Use a free display before you connect another.** See [Find a free display](#find-a-free-display).

## Run a command

```bash
offstage run npm run test:ui
offstage run --task "Settings tests" -- ./scripts/e2e.sh --headed
```

Put `offstage run` in front of the command you would run anyway. Every window that the command or anything it starts opens goes to a virtual display, and none of them can take the user's front or keyboard. That holds for test runners, scripts that build an app and open it, `open`, several apps at once, and an app started again and again. You don't need the path of the binary, and the test needs no change. Output, input and exit code stay the command's own.

- Apps the command leaves open are quit when it ends, and named on stderr. To keep an app open and look at it, use a session.
- Some apps hide their environment: those that come with macOS, Google Chrome and the apps it makes for websites, and ego lite. Offstage also recognizes them when the command starts them with `open`. If a window of one still opens on the user's screen, add `--app /path/App.app`, once per app.
- `offstage run --active …` tells the app in front on the display that it is active, for tests that check `isActive`, `isKeyWindow` or the focus. The user keeps the front and the keyboard. It takes up to a second after the window appears, so let the test wait for the state.
- A program that turns its run loop without ever reading events isn't told when a display connects or leaves. Its later windows then sit in the corner of the display while it believes they moved, with or without Offstage. If your test waits with `RunLoop.run` instead of `NSApp.run`, let it call `NSApp.nextEvent(matching:until:inMode:dequeue:)` about once a second.
- macOS moves a window with a title bar into the display before it shows, and keeps no trace of the place the program asked for. A child window or panel at fixed screen coordinates then ends up away from its parent. Place it from the parent's current `frame`, and both stay together.
- Inside the command, `offstage desktop open` works on what the command started: `--window ID` with `bind`, `--executable` with `attach`, or `--app` with `launch`. The task shares the display of the run, so leave out the size. That way one `offstage run` covers a whole suite that also clicks and captures. `close` leaves the app to the command.
- Exit code 125 means Offstage did not run the command, 127 that it was not found.
- It cannot hold an app the user already has open and the command only brings to the front. It also does not cover XCUITest, which drives the real pointer. Use a VM for those.

## Drive the project's own app

You start the process and control its window through a session.

```bash
APP=/abs/path/to/the/real/binary   # the process that owns the window, not a wrapper script

offstage desktop reserve --task "Settings tests" --executable "$APP" --ttl 300 --if-idle
# {"ok": true, "session": RESERVATION, "workspace": {...}}
offstage desktop acquire "$RESERVATION" --task "case 1" --executable "$APP"
# {"ok": true, "session": SESSION, "workspace": {"bounds": …, "area": …, "appKitArea": …, "scale": 2}}

# Start $APP with its window inside the area and check its frame. Run the binary, or use open -g -n.
# A plain open -n brings the new process to the user's front.
offstage desktop attach "$SESSION" --pid "$PID" --window "$WINDOW"
# Run the test.
offstage desktop heartbeat "$SESSION"               # repeat well within the ttl

offstage desktop prepare-exit "$SESSION"            # then quit the app and wait for it to exit
offstage desktop close "$SESSION"
offstage desktop close "$RESERVATION" --if-idle     # after the last case
```

**Position the window before it shows.** `workspace.area` uses global points from the top left. `x` and `y` can be negative. They do not change while other displays connect or disconnect. Use it for `--window-position=x,y` in Chromium and `x`, `y` in Electron. `workspace.appKitArea` is the same area for `NSWindow`, measured from the bottom left. If the app has no way to set a position, add an environment variable or flag that only tests use. Swift apps can use the `OffstagePlacement` product of the Offstage package. Keep a new window hidden or transparent until its frame is confirmed, and exit if the frame is wrong.

**Check the frames.** This prints the id and frame of each on-screen window of a process, in the same coordinates as `workspace.bounds`. An empty list means the window is not up yet, not that it passed. Poll until it appears.

```bash
osascript -l JavaScript -e 'ObjC.import("CoreGraphics"); function run(a) { return JSON.stringify(ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo(1, 0))).filter(w => w.kCGWindowOwnerPID == a[0]).map(w => ({ window: w.kCGWindowNumber, frame: w.kCGWindowBounds }))) }' "$PID"
```

**Attach with the window id from that command.** `offstage list` leaves out apps without a Dock icon. Add `--wait MS`, up to 15000, for a slow start. `INSTANCE_NOT_READY` means it timed out, and `attachment.stage` says where. `INSTANCE_MISMATCH` means the process is not the registered binary or started before the session. Do not work around it.

**Some tests quit the app themselves.** For a single case, skip `attach` and `prepare-exit`, let the test finish, then run `status SESSION` and `close SESSION`. The display cannot be reused after that, so close the reservation too.

**If you cannot set the position at all,** `offstage desktop open --task NAME --app /path/App.app` and then `launch SESSION` starts a fresh instance with its windows on the display. `launch` takes `--arg VALUE` and `--env NAME=VALUE`, each as often as needed. macOS does not guarantee it, and the app may take focus while it starts, so tell the user before you do this, or use a VM.

**Windows the app opens later** go to the task's display too, including a second document, a page popup or another browser profile. Open or acquire with `--follow` to control them, and read `windows` for their targets. If one appeared on the user's screen first, `status` lists it in `returnedWindows` with the time it took. A session covers one process and its child processes. When a test starts the program again as a separate process, give that process its own session.

### Several cases

Reserve once and acquire per case, so the display connects and disconnects only once. Every case needs `attach` and `prepare-exit` before the app quits. Without them `close` returns `reusable: false` and the next `acquire` fails with `RESERVATION_REVOKED`. Start the next case only after `reusable: true`, and do not open a second display to get around it.

`reserve` takes up to 16 `--executable` or `--app` targets, and each `acquire` starts one of them. A rebuilt binary needs a new reservation.

To keep the display between batches, add `--idle 30m` or `--idle 2h`, and extend it with `keep-alive RESERVATION`. `--idle always` keeps it until someone closes the reservation, so use it when you expect to come back over a long period, and close it when the work is done.

Show progress with `offstage desktop progress SESSION --completed 2 --total 5` when the total is known. Task names appear on the user's screen, so keep them short and free of private data.

## Open a supported app

```bash
offstage desktop preflight --app "/Applications/Google Chrome.app"      # starts nothing
offstage desktop open --task "Checkout page" --app "/Applications/Google Chrome.app" --strict [--follow]
offstage desktop launch "$SESSION" --url http://localhost:3000
```

- If `supported` or `available` is false, stop. Do not drop `--strict` or start the executable by hand to get around it.
- Chrome gets a fresh temporary profile that is deleted on close. `launch` and `new-window` also take `--x --y --width --height` together. `new-window` needs `--follow` at open time. Page popups and windows of a second profile open on the same display. Tests that need existing browser data belong in a VM.
- Calculator and TextEdit must not be running, and only blank windows work. Never discard the user's unsaved work.
- In a batch, pass `--app` to `reserve` and `acquire`, then use `launch` and `close` for each case.

## Borrow an open window

```bash
offstage list --app Notes                                                # window ids
offstage desktop open --task "Notes check" --window 34460
offstage desktop bind "$SESSION"
```

This works with any app the user has open, including parts of its own interface such as tabs, sidebars or the spaces in ego lite. Use `capture --save`, find the spot, and `click` it.

The window leaves the user's screen and returns on close with its old size, so tell them first. It must not be the front app. While the task runs, the app cannot come to the front by itself. If the user turns to it, it gives way at once and the task pauses. Run `resume` once they are in another app. Its other windows stay where they are, and a command that acts on the whole app, such as Command-Q or Command-H, reaches them too.

A window or dialog that the app opens within 3 seconds of your input comes to the display as well. It is listed in `windows` and goes to the user's screen on close. Add `--no-follow` to leave such windows on the user's screen. What the app opens at any other time is the user's. If that is a dialog, the task pauses with `UNSAFE_DIALOG`. A sheet on the borrowed window works as below. `--screen s1` uses an idle standing display.

## Find a free display

`offstage desktop list` returns every connected display in `displays`:

```json
{"screen": "s4", "kind": "spare", "state": "free", "width": 1920, "height": 1080, "freeFor": 35, "removedIn": 565, "open": {"width": 1920, "height": 1080}}
{"screen": "s2", "kind": "standing", "state": "free", "width": 1512, "height": 982, "createdBy": "agent", "freeFor": 840, "open": {"screen": "s2"}}
```

- `state` is `free`, `busy` or `reserved`. Only a `free` display has `open`, the arguments for `desktop open` that take it.
- A `spare` is left from a finished task, and nobody else is waiting for it. Without a size, `open`, `reserve` and `run` take one on their own. Without `removedIn` it has no set end, either because the user keeps spares or because a display attached after it is still needed.
- A `standing` display stays until someone removes it. Take one with `createdBy: agent` when it fits and has been free for a minute or more. Another agent may be about to use a newer one. Leave those with `createdBy: user` unless the user tells you to use them. `reserve` and `--strict` cannot use standing displays.
- If nothing free fits, open a new one.

**Leave the size out.** The default display is as large as the laptop screen. If that is too small, take a larger preset from `sizes` in the same reply. Use a custom size only when you need one, with `--width W --height H` for `open` and `reserve`, or `-s WxH` for `run` and `screen create`. When a preset holds it, no display connects and `USE_PRESET` names the one to use. A window can have any size on its display.

## Input and capture

Every call after `open` or `acquire` takes the session id. Read `windows SESSION` for the current `target` and pass it with `--target`.

- **Look.** `capture --save` returns a clean PNG of the window. Add `--popups` to include its open menus and popovers. The files are deleted a day after the task ends, so copy the ones that must last. `controls` lists accessibility controls, and `capabilities` says which input works.
- **Active window.** A click, a key or a menu command first makes the app treat the window as active, while the user keeps the front and the keyboard. `activate` does only that. `deactivate` tests what the app does when the user switches away.
- **Dialogs.** A dialog of the task's app belongs to the task. A separate one is listed in `windows` with `dialog: true` and its own `target`. A sheet answers to the `target` of its window, and `controls` lists its buttons first. `press`, clicks, keys and `capture` work as in any window, and in open and save panels too.
- **Pointer.** `move --x --y`, `click`, `down`, `up`, `drag --to-x --to-y`, `scroll --dx 0 --dy -60`. All of them take `--x --y` or use the current position. `move` does not trigger hover effects of native controls. Coordinates are display points in the task area. Add `--capture ID` to use pixels of that PNG. An app may move or resize its window at any time, and the `target` stays valid. Coordinates from before a move fail once with `WINDOW_MOVED`. The task has its own pointer. `click` takes `--count 2` and `--button right` or `middle`. `scroll` takes `--phase` and `--momentum` for trackpad gestures. A drag on the window's corner resizes it. In Chromium pages, `buttons` is 0 in the `mousemove` events of a drag, because Chromium asks macOS for the real mouse. If the page depends on it, drag through CDP.
- **Keyboard.** `key --code N` sends a macOS key code, with `--modifiers cmd,shift` for a shortcut. `text --stdin` types UTF-8 without the clipboard. Command-C and Command-X still write to the user's clipboard, so avoid them.
- **Menus.** After a click opens a pop-up or context menu, `controls` lists its items by title. `controls --menu-bar` lists the app's menu bar commands. Run one with `press --control ID`, click it at its place in a `capture --popups`, or use the arrow keys and Return. A click by the user anywhere closes the menu, so choose right after you open it. A click where you last saw a menu that has closed since fails with `MENU_CLOSED`.
- **Accessibility.** `press --control ID` and `set-value --control ID --stdin` follow a different path from real clicks, so report them separately.
- **Confirm.** Give each action a unique `--request ID`. A posted event is not proof. Look at the result, or use `verify --id ID --control CONTROL --stdin` for a text field. If an outcome is unclear, read `action --id ID` before you send anything again.
- **Observe again** after each action, after a layout change, and when a capture is older than 10 seconds.
- **Live frames.** `subscribe`, `frame --after INDEX` and `unsubscribe` give JPEG previews. `record [--cursor]` and `stop-recording` save a video of the task. Neither suits pixel assertions. The video is deleted after 30 days, unless the user started it. If the user will need it longer, run `offstage desktop keep --movie PATH` with the `movie` path from `stop-recording`.

Offstage does not limit the number of displays, but macOS can only keep up with so many. Each one that connects or disconnects while eight or more are there adds to its work, and that can end in a restart of the whole desktop. Offstage watches this and refuses with `DISPLAY_OVERLOAD` before it gets there. So use a free display first, and close each task when it ends. Requests that arrive together wait their turn, and running tasks continue while a display connects.

The default lease is 90 seconds. Send `heartbeat` during waits. When it runs out, input pauses and `status` reports `HEARTBEAT_EXPIRED`. The app stays open for another 10 minutes. Run `resume` and read `windows` to continue. After that Offstage closes the app.

**When the user's screens sleep or are locked,** `offstage run` goes on, and a new run can start. In a session, macOS hides all windows from other apps until the screen is unlocked. Commands fail with `SCREEN_LOCKED` and the task doesn't pause, so keep sending `heartbeat` and go on when the user is back. The `target` stays valid. A display is only removed after that too. For a long unattended run that needs clicks or pictures, tell the user and put `caffeinate -d` in front of it, which keeps the screens on.

Displays, windows and apps stay when Offstage crashes or is updated, and it is back in a few seconds. `offstage run` goes on by itself. Any other task pauses, and its next command fails with `RESTARTED`. Send the `end-action` of an open `begin-action`, run `resume` and read `windows` again, because targets and pictures from before no longer count. A video ends there too. After an update `stop-recording` still returns it, after a crash it fails with `RECORDING_FAILED`. A strict browser task and a reservation end with the old Offstage.

After `close` the display stays connected for 10 minutes, unless the user chose otherwise, and the next task takes it. So close each task when it ends. Each time another display connects, the user's whole Mac stalls for a moment, usually a quarter of a second and sometimes a full one.

If a window hides and returns, its old `target` is dead. Read `windows` again. Around a planned hide use `suspend-window` and then `rebind --window ID`, with `--previous OLD_ID` if the app made a new window. Wrap actions sent through another channel that may hide the window in `begin-action --target REF --may-hide` and `end-action --id REQUEST_ID`.

## When something stops

| Signal | What to do |
|---|---|
| `USER_ACTIVE` | Nothing changed. Wait for a pause and retry |
| `ISOLATION_BREACH` | The app took the front or the keyboard, or the user's pointer entered the display. `status` says which in `incident`. Stop the app and tell the user |
| `WINDOW_ESCAPED` | A window left the display. If `incident.type` is `windowTooLarge`, open a larger display. Otherwise stop the app, read `status`, tell the user what may have shown on their screen |
| `APP_BUSY` | The app did not answer in time. The task keeps running. Wait a moment, capture again, then continue |
| `OCCLUDED` | Another window covers this place, often a screenshot tool of the user. Offstage waited up to 3 seconds, and sent no click. The task keeps running. Capture again, then repeat the step |
| `OCCLUDED_MIDWAY` | The same, but some of the clicks were sent. Capture and look before you go on |
| `MENU_CLOSED` | The menu you saw at this place in `controls` or `capture --popups` has closed, usually because the user clicked. No button was pressed, and the task keeps running. Open it again and choose right away |
| `WINDOW_MOVED` | The app moved its window after the last reply you got, so your coordinates are off. Nothing was sent, and the task keeps running. `windows` in this reply has the new place. Calculate again from there |
| `SYSTEM_DRAG` | The app started a system drag and drop, which follows the real pointer. The task keeps running. Deliver the content another way, or test it in a VM |
| `SCREEN_LOCKED` | The user locked the screen, or it went to sleep. Nothing was sent and the task keeps running. Send `heartbeat`, and repeat the step when the screen is unlocked |
| `SCREEN_LOCKED_MIDWAY` | The same, but part of the text, clicks or drag was sent. Capture and look before you go on |
| `WINDOWS_ASIDE` | The user opened Mission Control or looks at the desktop. macOS moves all windows aside then, on virtual displays too. Offstage waited up to 3 seconds and sent nothing, and the task keeps running. Send `heartbeat`, and repeat the step a little later. The `target` stays valid |
| `WINDOWS_ASIDE_MIDWAY` | The same, but part of the text, clicks or drag was sent. Capture and look before you go on |
| `DISPLAYS_ASLEEP` | The user's screens are asleep, so there are no pictures, or macOS cannot place another display. Take a free display, or wait until the screens are awake |
| `RESTARTED` | Offstage was reopened, and the display and windows are still there. `resume`, then read `windows` |
| `SESSION_NOT_FOUND` | The session ended. Check `recovery`, then open a new one |
| `DISPLAY_CHANGED` | The task's display is gone. Close the session and open a new one |
| `DISPLAY_OVERLOAD` | One more display would be too much for macOS. The error lists the displays and which are free. Take a free one, or close a task you are done with and use its display. Do not disconnect displays to make room, since every change adds work, and do not retry in a loop. If it keeps coming back, ask the user to click **Clear** in the Offstage panel, or run `offstage screen clean`, which says how to clear the displays macOS still remembers. The user can also let Offstage clear them by itself from then on. With a monitor on HDMI, disconnecting every virtual display and unplugging the monitor for 10 seconds also helps |
| `RESTART_NEEDED` | macOS is close to logging the user out without warning, because its window server ran out of ports. No new task starts. Do not retry. Ask the user to restart the Mac. Logging out does not help. Tasks that are already open go on |
| `USE_PRESET` | No display was connected. Use the size named in the error |
| `DISPLAY_BUDGET` | macOS did not connect another display. Close the ones you no longer need, then retry |
| `UNSAFE_DIALOG` | A borrowed app opened a dialog on the user's screen. Ask the user to answer it, then `resume` |
| `ON_DISPLAY` | The window to borrow is on a virtual display already. Move it back first |
| `STALE_TARGET`, `STALE_CAPTURE`, `WINDOW_UNAVAILABLE` | Read `windows` and capture again |
| `CONTROL_REVOKED`, or the user paused or took over | Wait until they choose **Hand back** in the Offstage window, then read `status` |
| `POINTER_GUARD_UNAVAILABLE`, `PERMISSION_REQUIRED` | Ask the user to check Screen Recording and Accessibility for Offstage. Do not retry in a loop |
| `APP_STILL_OPEN`, `STILL_RUNNING` | Quit the app, or let the user choose **Handle it** for unsaved work, then close again |
| `focusGuard: unavailable` | The task still runs but pauses if its app takes the front, and `activate` does not work. `focusGuardReason` says why. Offstage retries after 10 seconds |
| `CLEANUP_PENDING` | Read `recovery`, then `recover SESSION`. Use `--acknowledge` only after checking the leftover by hand |

If the command cannot connect, start the app with `open -g /Applications/Offstage.app --args --offstage-background`, without `-j` or `--hide`. `offstage status --no-launch` checks a running app without opening it. If `offstage` is not on PATH, try `~/.local/bin/offstage` or `/Applications/Offstage.app/Contents/Helpers/offstage`.

## Record

```bash
offstage list                                 # windows, and ego lite task spaces while it runs
offstage start --window-id 34460 -s laptop    # or --app NAME [--title TEXT], --pid N, --space-id N, --screen s1
offstage stop                                 # {"output": "/…/….mp4", "seconds": 42.1, …}
```

- Pass `-s laptop` unless the user names a size for the video, which goes in as `-s WxH`. It matches the Mac's built-in screen. Do not look up display sizes yourself.
- `-o FILE`, `-t SECONDS`, `--audio`, `--cursor` and `-r FPS` are optional. For a small file use `--codec hevc` or `--scale 1`. Both together save nothing more. Options you leave out come from the user's settings.
- If several windows match, the command lists them and records nothing. Pick one with `--window-id`.
- With several recordings running, stop yours with `--id r2`. Stop only what you started.
- Tell the user before you record a window they are looking at. It leaves their screen and returns afterwards. Do not record windows that show secrets unless they ask.
- Only ego lite draws an agent pointer. In other apps the video shows none unless your tool draws it.

**Several windows in one video.** Arrange them on a standing display before you start. A standing display is never removed on its own, so remove the one you created, and check `offstage desktop list` for a free one first. `remove` returns the windows at once and keeps the display as a spare for the next `create` of that size (`connected` in the reply says whether it is still attached). `offstage screen remove spare` disconnects all spares:

```bash
offstage screen create -s laptop                                  # {"screen": {"id": "s1", "origin": [x, y], …}}
offstage screen place s1 --window-id 34460 --frame 0,0,756,982    # points from the top left. Without --frame it fills the display
offstage start --screen s1
offstage stop
offstage screen remove s1                                         # returns the windows. Leave displays the user created
```

**Another background.** The space around the windows shows the user's wallpaper. To record something else there, pass `--background` to `screen create` or to `start`, or change a standing display with `offstage screen background s1 BG`. BG is a color such as `#1E6F5C`, an image file that fills the display, or `default` for the wallpaper. Give the window a `--frame` smaller than the display to leave a margin around it. The user's own wallpaper does not change.

**ego lite.** Create the task space first, then run `offstage start --space-id ID -s laptop`. Stop the recording before `finish()`. If the space is not on screen, Offstage brings ego lite to the front for about a second and may borrow the pointer for half a second. Mention that before the first recording.

## More

`offstage --help`, `offstage run --help` and `offstage desktop help` list every option. `offstage desktop rpc` reads one JSON request from stdin, and `offstage mcp` offers the same operations over stdio with its own grants. Any process in this macOS account can use Offstage without a prompt, so touch only the apps the task is about. Do not print or share the grant files.
