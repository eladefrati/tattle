# Panel open and closed

Closing the panel keeps its views, so an open detail or a running Explain is still there when
it reopens, and stops their work: Processes and Ports stop reading, and the sampler and the
network readings, which keep running for the menu bar label and the history, stop reaching
the panel. On reopening, the resources line and the Network tab show the latest readings at
once; Processes and Ports show what they last read until their first sweep lands, a fraction
of a second later. Whether the panel is showing follows its window being on screen, not its
key status.

## Sub-features

- `pv-stop`: with the panel closed, a Time Profiler trace has no `PortsObserver.sweep`,
  `ProcessesObserver.refresh`, `ProcessUsageFallback`, `PanelView.body` or `ResourcesLine.body`.
- `pv-reopen`: a connection opened or a port bound while the panel was closed is in the panel
  on reopening.
- `pv-baseline`: the first Processes reading after the list was off screen, from a close or
  another tab, shows CPU as `–`, in the rows and as a `CPU –` row in a detail, so the detail
  keeps its layout. A list sorted by CPU keeps its order. The next reading follows about a
  second later and shows CPU again. A reading more than ten seconds after the previous one,
  as after a real sleep, shows `–` too.
- `pv-detail`: a detail open at the close is still open on reopening.

## How to get to it (user POV)

- Click the eye to open the panel; click the eye again or click outside the panel to close it.

## Driving it with tattle-verify

Preconditions:

- Open run; doctor all `ok`. `pv-reopen`'s connection needs packet access only for its name.

- **Baseline.** `$V tab Processes`, `$V ax wait "apps and programs" 20`, `$V ax press CPU`, wait
  8 s, `$V save before`. `$V ax close`, wait 10 s, `$V ax open`, and read at once: the rows read
  `..., <memory>, –`, in the order they had. About two seconds after opening they carry a
  percentage again. `$V ax text` is slow for this: sample the accessibility tree in a loop to
  see the `–` reading land.
- **Detail.** On Processes, `$V ax press --prefix "macOS,"`, `$V ax close`, wait, `$V ax open`:
  `$V ax text` still has `Back` and the row's name.
- **Network on reopening.** `$V tab Network`, `$V ax close`, `$V connect named --hold 30`, wait 4 s,
  `$V ax open`. The heading's count has risen. The connection is under the terminal's app row
  (`Herdr Core` on the development Mac), as `example.com, <address>:80 · TCP · connected · nc`.
- **Ports on reopening.** `$V tab Ports`, `$V ax close`, `nc -l 49917 &`, wait 7 s, `$V ax open`,
  `$V ax wait 49917 4`. Kill that `nc` by its pid afterwards.
- **How it looks over a window.** `$V save` shoots the panel's window alone, which shows
  nothing of what lies behind the glass. For the panel as it is on screen, capture its
  rectangle (`$V ax frame`) with `screencapture -x -R<x>,<y>,<w>,<h>`, over a window of the
  run's own placed behind it: one at window level 100 stays under the panel, which is at 101,
  and over every app's windows.
- **Tooltips and the pointer.** A tooltip opens only while the copy is the active app, and an
  accessibility press on the menu bar item opens the panel with the terminal still active:
  set the app's `AXFrontmost` attribute first. Move the pointer with real mouse-moved events
  to the middle of the element's accessibility frame, rest a second, and capture the
  rectangle with `-C` for the pointer. The gear's tooltip reads `Settings`; a group title's,
  in Ports and Startup, is the group's sentence; a row under the pointer is lit and shows its
  arrow.
- **Light.** Settings, `Appearance`, `Light` (a segment in the Settings window, pressed as in
  [explain](./explain.md)'s Settings recipe) changes the panel at once; put `System` back
  after.
- **Work stops.** Close the panel on Processes, on Ports and on Network, at the tab's root and
  with a detail pushed. For each, `xctrace record
  --template 'Time Profiler' --attach <pid> --time-limit 30s --output t.trace`, export with
  `xctrace export --input t.trace --xpath
  '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]'`, and search the XML for
  the symbols in `pv-stop`: none is there.

## Gotchas

- Proven 2026-11-09. On the development Mac, commit `cfe9a63`: the reopening journeys in run
  `2026-11-09T131240`, and `pv-stop` in six closed traces (Ports and Processes, three runs). On
  the test Mac, commit `a6cf0e0`, runs `2026-11-09T161254` and `2026-11-09T162043`: every path below,
  `pv-stop` closed on a Processes or Ports detail and on Network's root and a detail, the menu
  bar label moving while closed, and an Explain answered while closed or reopened mid-answer
  (one prompt each, the answer shown). On the test Mac, commit `3ff2933`, run `2026-11-09T164024`:
  `pv-baseline` by a timeline of the accessibility tree and a 30-second `pv-stop` trace closed on
  Processes. Copies in this Mac's `build/verify/runs/test-mac-2026-11-09/`.
- `pv-baseline` and `pv-stop` proven again 2026-12-23 on the development Mac, dev copy at the
  commit titled `fix(identify): read a bun, deno, dotnet or lua process whose line starts with a
  title as the program, and deno's --import as taking a value`, run `2026-12-23T165529`. The
  panel closed for 10 s on Processes sorted by CPU and opened again, the accessibility tree
  read every 0.2 s (`baseline-timeline.txt`): the old figures at 0.04 s, `–` in all 22 rows
  on screen from 0.27 s to 1.21 s, in the order they had, and figures again from 1.42 s. Three
  25-second Time Profiler traces (`trace-*.txt`): closed on Ports and closed on Processes held
  none of `PortsObserver.sweep`, `ProcessesObserver.refresh`, `ProcessUsageFallback`,
  `PanelView.body` and `ResourcesLine.body`; open on Ports held `PortsObserver.sweep`,
  `PanelView.body` and `ResourcesLine.body`.
- Key status does not follow the panel: another app activated without a click (`open -a Finder`)
  or Settings opened over the panel with Command-comma takes key from the panel and leaves it on
  screen, while the window's occlusion state stays visible. A click outside closes it. Escape
  does nothing. Opening and closing through the status item (accessibility press and a real
  click), a click outside, the `Settings...` button and five rapid cycles matched occlusion and
  `tattle-ax status`.
- On the test Mac a real Command-Tab and the administrator dialog, up and cancelled, leave the panel
  on screen and updating. Display sleep with the session locked and a move to a full-screen
  Space take it off screen; it comes back by itself, updating, on wake and on the move back.
- Not driven: a real system sleep (the test Mac's is off) and a swipe between ordinary desktops.
  The ten-second limit rests on `testAReadingLongAfterThePreviousHasNoCPU`.
  Nothing can force a missed occlusion change, so the re-read on attach and on becoming key is
  proven only not to disturb the paths above.
- The views are given `PanelState` alone, which holds every reading while the panel is closed.
  `ClosedPanelTests` hosts the panel on each tab and each page, and fails when a new reading
  draws one again while the panel is closed; a new page is added to it.
  `PanelVisibilityTests` covers what is held and what opening shows. What tells `PanelState`
  that the panel opened or closed, and the loops stopping, rest on the runs above.
- The first click on the eye while the Settings window is open does not open the panel; the
  next one does. Seen on `main` too.
- What each view says, seen 2026-11-12 on the development Mac in the dev copy, runs
  `2026-11-12T105819` to `2026-11-12T113852` (from `2026-11-12T112604` at `58b901e` or later),
  in the opaque look the panel had then, which is removed, so the runs do not show how a view
  is drawn now: in dark, the Network list, an app's page, a connection's page, the Processes
  list, an app's process page with `Force Quit…` armed, the Ports list, a port's page with and
  without an explanation, the Startup list, a login item's page and Packet access; in light, the
  Processes list and an app's process page; a first contact with no explanation as one line,
  and as `No name seen` when it has no name. On a listener the run started (`nc -l 127.0.0.1
  54999`), with the fake provider behind `sleep 6`: the spinner while asking, the answer with
  `Ask again` and `Confirm`, `Model answer, confirmed by you`, and `No longer listening` with
  the sentence in the past tense once the listener was killed; with `/usr/bin/false` as the
  provider, `The provider failed (exit 1).` under the questions. A `connect named` connection
  read `Closed` on its page once it ended. `Reading processes` showed before the first
  reading. With a file that is not a database in the copy's data folder, the panel is `Tattle
  could not start.` with SQLite's error and `Quit Tattle` (`2026-11-12-failed-start/`). Not
  driven: the lists without packet access or Full Disk Access, and a process, an app's
  connections or a startup item gone under its open page.
- The panel draws on the system's glass: the lists' rows lie on the window and light up under
  the pointer, which also shows their arrow; the tabs are one capsule; the readings have no
  boxes (resources.md); Processes sorts by its column titles (processes.md); the Back button
  is a chevron, labelled `Back`. Seen 2026-11-16 on the development Mac in the dev copy at
  `93f6151`, run `2026-11-16T174432`: the four tabs, Processes sorted by Memory and by CPU,
  the macOS row's page, a port's page and Packet access, in dark, and the same views captured
  in light. Seen again 2026-11-22 on the test Mac (macOS 26.7.1) in the dev copy, once the
  look before macOS 26 was removed: the four tabs, Processes sorted by Memory and by CPU, the
  macOS row's page, Back from it and Packet access, in dark, at `ca1112d` before the removal
  (run `2026-11-22T192204`) and at `d6c5505` after it (run `2026-11-22T192404`). The
  accessibility trees have the same elements, but for one connection that had closed, and the
  screenshots differ only in what the Mac was doing: the readings, a row's figures, and the
  order of the Network and Processes rows; Packet access is the same pixel for pixel. Copies
  in this Mac's `build/verify/runs/test-mac-2026-11-22/`. Not captured again in light.
- The look since `v2026.12.1` seen 2026-12-23 on the development Mac, dev copy at the commit
  titled `docs(broker): say how long a caller waits behind interrupted checks, and that
  behind three it times out`, runs `2026-12-23T201102` and `2026-12-23T202252`, captured as
  the screen shows it over a white window of the run's own.
  - In dark and in light: the four tabs, an app's page and a connection's page in Network,
    Packet access, an app's page in Processes, a port's page and a startup item's page
    (`dark-*-white.png`, `light-*-white.png`).
  - With the pointer resting, in dark and in light: the gear's tooltip `Settings`; the
    tooltip of the Ports title `Reachable from your network`, `Bound to every interface or to
    a network address: anything on your network can connect.`; a Ports row lit, with its arrow
    (`*-tooltip-gear.png`, `*-tooltip-group-title.png`, `*-hover-row.png`). With the terminal
    the active app the gear lit under the pointer and no tooltip came.
  - A disabled button: with no provider saved, a port's page had `Explain` dimmed and
    disabled to the accessibility API, over `Choose a provider in Settings to ask a model.`
    (`*-disabled-explain-white.png`).
  - Text against the panel's background, from the captures (`contrast.txt`): over the white
    window the dark panel's background was `#717171`, a row's name 4.6 to 1 against it and
    its second line, a group's title and the bottom bar's summary 3.0 to 1; over a dark
    terminal window the same panel was `#1e1e1e`, 15.4 and 7.9 to 1. The light panel over
    white was `#fbfbfb`, 20.3 and 3.8 to 1.
  - Not reached: the bottom bar's `Packet access off`, `Allow packet access` and its access
    error. The broker served the copy, so the first two need the broker removed or a capture
    that fails, and the error comes only from `Install`, `Install again` or `Remove`, which
    the run did not press.
- Wakeups with the panel closed, counted 2026-12-23 in the same dev copy, run
  `2026-12-23T202252` (`wakeups.txt`): `proc_pid_rusage`'s interrupt wakeups over ten minutes
  with `Show network in and out next to the icon` on, then ten with it off, the capture
  running through the broker in both. On: 4,447, or 7.4 a second. Off: 1,841, or 3.1 a
  second. A release build of the same commit running beside it, with the setting off
  throughout, counted 2.9 and 3.0 a second over the same two windows, so the traffic of the
  two windows (319 and 179 packets a second on the capture interface) does not account for
  the difference.
- `PanelState` seen in the app 2026-12-24 on the development Mac, dev copy at
  the commit titled `fix(identify): read a node, perl, python, ruby or php process started with no arguments as reading its standard input, under a title too`, run `2026-12-24T124625`.
  - `pv-reopen`: a `connect named` opened with the panel closed was in its app's page on
    reopening, and over three more closes of 5 s the rows and the summary were in the
    accessibility tree at the first read, 0.15 s after opening. `nc -l 127.0.0.1 49917`
    started with the panel closed on Ports was listed on reopening (`r2-reopen-network`,
    `r2-reopen-ports`).
  - `pv-detail`: closed on the macOS row's page in Processes for 6 s, the panel reopened on
    it (`r2-reopen-detail`).
  - `pv-baseline`: closed for 10 s on Processes sorted by CPU, three times, the tree read
    in a loop (`r2-baseline-timeline-*.txt`): `–` in all 22 rows on
    screen from the first read to 0.4 s after opening, in the third until 1.3 s, with
    figures again at 1.5 s.
  - `pv-stop`, read with `/usr/bin/sample <pid> 20` in place of a Time Profiler trace:
    closed on Ports, on Processes and on Network, each at the tab's list, the sample held
    none of `PortsObserver.sweep`, `ProcessesObserver.refresh`, `ProcessUsageFallback`,
    `PanelView.body` and `ResourcesLine.body`, and no view's `body` at all; open on Ports
    it held `PortsObserver.sweep`, `PanelView.body` and `ResourcesLine.body`
    (`r2-sample-*.txt`). Not sampled closed on a detail.
  - `Quit` from a process's page and from a port's, `Load`, `Unload` and `Refresh`: each
    page followed the change within a second (processes.md, ports.md, startup.md).
  - Not run: the menu bar figures moving with the panel closed, an `Explain` answered
    while closed, packet access `Install` and `Remove` with the panel closed during the
    dialog and a failed `Remove`'s error, which need the password, and the provider set or
    cleared before reopening on a detail.
- While a person uses the Mac a click anywhere else closes the panel, at any moment of a
  journey (seen 2026-12-24: open for 1.3 to 4.7 s in three of four tries). Check `ax
  status` and reopen before each read and press; the panel comes back on the page it was
  on. A window capture made within about 0.2 s of opening showed the headings with no rows,
  twice, while the accessibility tree already had them: wait a second before `save`.
- In three starts on an empty data folder, where `Show network in and out next to the
  icon` is on, the panel opened in the first seconds closed within about 5 s, and
  `launch` stopped at `the Network tab did not load`; in one start with the setting off
  it stayed open. Clicks elsewhere were closing the panel during that run, so the cause is
  not established. The app was running each time: write `run.txt` and go on.
