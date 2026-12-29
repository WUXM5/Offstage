# Desktop regression tests

Use a disposable Apple silicon macOS VM with a logged-in desktop and Node.js 22.18+ or 24+. The test types and drags in a foreground editor inside the guest. Give the test runner Accessibility, Screen Recording and input permissions there. Quit any running copy of Offstage in that guest first. Dismiss notifications, and shrink the Dock until opening another app no longer resizes it. The foreground audit counts both as changes. Run the commands from the repository root.

```bash
swift build -c release
node Tests/Regression/run.ts .build/release 4
node Tests/Regression/run.ts .build/release dialogs
node Tests/Regression/isolation.ts .build/release lifecycle
node Tests/Regression/isolation.ts .build/release gather
node Tests/Regression/isolation.ts .build/release displays
node Tests/Regression/isolation.ts .build/release many
node Tests/Regression/isolation.ts .build/release spares
node Tests/Regression/isolation.ts .build/release escape
node Tests/Regression/isolation.ts .build/release focus
node Tests/Regression/isolation.ts .build/release crash
node Tests/Regression/isolation.ts .build/release restart
node Tests/Regression/isolation.ts .build/release idle
node Tests/Regression/isolation.ts .build/release mixed
clang -O2 -framework ApplicationServices -framework IOKit Tests/Regression/Corner.c -o .build/release/Corner
node Tests/Regression/isolation.ts .build/release corner
clang -O2 -framework ApplicationServices -framework IOKit Tests/Regression/Screens.c -o .build/release/Screens
node Tests/Regression/isolation.ts .build/release arrange
node Tests/Regression/isolation.ts .build/release shutdown
node Tests/Regression/isolation.ts .build/release reuse /System/Applications/Calculator.app
node Tests/Regression/isolation.ts .build/release reuse /System/Applications/TextEdit.app
# Needs a supported Chrome build. Run it before every release, without LANG, as macOS starts apps.
env -u LANG node Tests/Regression/isolation.ts .build/release launch "/Applications/Google Chrome.app"
env -u LANG node Tests/Regression/isolation.ts .build/release reuse "/Applications/Google Chrome.app"
```

For banner and focus tests, run the installed build in a disposable VM with permissions and setup complete and no active tasks. In Settings → Agent, set **Keep displays after a task** to **Off**, then turn **Tell me when a task starts** on for the first command and off for the second. Both generate foreground keystrokes, pointer movements and drags. The tests check the active app, input delivery, actual banner windows and sampled pixels in the foreground fixture.

```bash
node Tests/Regression/run.ts .build/release banners /Applications/Offstage.app/Contents/Helpers/offstage
node Tests/Regression/run.ts .build/release quiet /Applications/Offstage.app/Contents/Helpers/offstage

# With a US layout, type during and after preview drags. Check the pointer and both apps.
swiftc -parse-as-library Tests/Regression/MenuVisibility.swift -o .build/release/MenuVisibility
node Tests/Regression/run.ts .build/release preview /Applications/Offstage.app/Contents/Helpers/offstage
```

To test the menu bar, install the build under test as `/Applications/Offstage.app` in the disposable VM and quit it first. Compile `swiftc -parse-as-library Tests/Regression/MenuVisibility.swift -o /tmp/MenuVisibility` and run the resulting executable in the VM. It checks that ordinary background and hidden launches both stay out of the foreground, then clicks the icon and checks the on-screen panel after each click.

The dialog test verifies that the agent can find and press the button of a dialog and of a sheet, even when a panel matches the system sharing indicator in size and position. An empty panel of that size is left alone until it has a button.

The isolation suite needs a disposable, logged-in guest. The `gather` case opens new windows, a panel and a helper's window on the guest's primary display and checks that they end up on the task's display without a pause. The `escape` case does the same with an app that keeps moving its window back, which has to pause the task. The `displays` case keeps clicking in one task while other displays connect and disconnect, including with an app that stops answering during the change. The `many` case connects up to 20 displays, or as many as macOS keeps up with, and was tested in a guest with 16 GB of memory. The test service removes a display as soon as its last task ends. The `spares` case turns that off and checks that the list shows free displays and how to take them, that the next task reuses one, that removal waits for the user to stop typing, and that a task whose agent went quiet can be resumed. The `reuse` cases open a supported app three times on one display. For Chrome, two local test pages independently confirm native clicks and exact text delivery. The `restart` case ends the service by a crash and by an update, starts the next one, and checks that a command goes on and a paused task resumes on the same display. The `idle` case checks that an expired grant is unusable while disconnection waits for the foreground user to stop typing. The `shutdown` case keeps a late window on its original display.

`swift test` runs the rules behind `idle`, `lifecycle`, `gather`, `spares` and `escape` on a Mac in memory (Tests/OffstageFlowTests) in under a second, without a VM. Run it first. The cases here stay for what it cannot show: that a real display connects and leaves, that the foreground editor keeps every key and frame, captured pixels, and how real apps and WindowServer time their answers.

The `focus` case lets a background peer activate itself, take the keyboard with a panel and open a menu while the foreground editor keeps typing. It then kills the guard process and checks that the same actions pause the task. The `crash` case kills the desktop service and checks that existing and new windows still receive the keyboard. Start the foreground editor before opening a session for the same binary.

Every isolation case except `crash` also reads the system log and fails if WindowServer had to wait for the desktop service while a display changed. That wait stops the keyboard for the whole session. A moment when many processes miss the deadline together means the guest itself stalled, and is not counted, nor are the two seconds after it. Removing 20 displays at once does this. Run the suite while the host is quiet, because a stalled guest also fails the sampling checks.

The `corner` test requires a single primary display in the VM. It sends relative HID movement and checks the raw pointer, the delivered events, session state, and that the pointer leaves the corner as soon as the mouse is pulled back. The `arrange` test also requires a single primary display. It records every position of a display in use while others connect and disconnect around it, and that displays are removed newest first. It then pushes the pointer into corners that have an action and checks that the Dock ran it. It changes the guest's hot corners and turns them all off at the end. The `mixed` test requires Calculator and TextEdit to be closed. It alternates four children across three authorized binaries and checks scope rejection. The foreground audit fails on every screen-parameter notification. Compare `displaySamples` to distinguish display movement from work-area changes. It also logs how often the service answered WindowServer too late (`unanswered`), without failing. A slow guest causes that whatever the version, which four comparisons with older versions confirmed, so it needs no further comparison.

Each round starts two independent AppKit processes on the same reserved display. The editor case checks pointer placement, clicks, scrolling, native typing, Unicode and a clean capture. The layout case drags while the foreground editor also drags, then resizes and restores its window. The suite checks the receiving controls and the foreground text, sampled pixels, focus, pointer, display notifications and clipboard. It rejects incomplete observations, stale grants and leaked reservations. No other application or test repository is required.

The separate `DesktopProbe` test executable is excluded from the app bundle. Its host mode can create and remove a dedicated test display. Native input generation and window placement in the probe require a disposable macOS guest. The probe’s unattended test service is restricted to a guest.
