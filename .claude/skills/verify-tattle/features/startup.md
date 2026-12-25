# Startup items

The Startup tab lists what starts on its own, grouped: `Open at login`, `Allowed in the
background`, your agents (`~/Library/LaunchAgents`), agents for every user
(`/Library/LaunchAgents`), daemons (`/Library/LaunchDaemons`), and `App extensions`, then
one `Apple N system jobs` row. Each row says when it runs, its state (`running, pid N`,
`not running`, `not running, last exit N`, `not loaded`, `login window only`, `ssh sessions
only`, `login window and ssh only`, `disabled`, `on`, `off`, `empty file, nothing runs`, `could
not be read`, `could not be listed`, `state not known`) and who signed it. A detail adds facts,
an explanation, and controls.

## Sub-features

- `st-groups`: group headings with their one-line descriptions.
- `st-row`: `"<name>, <when> · <state> · <signer>"`; the name is the one macOS's
  background-items record gives (`CometUpdater`), which Tattle reads only with Full Disk
  Access; otherwise, and for an agent macOS has not registered, the launchd label.
- `st-schedule`: a calendar entry with a month and no day, or with a weekday beside a day or a
  month, is listed as it is set and claims no start: `set for January, 03:00`, `set for
  January, day 1, Mondays, 03:00`; with no minute `hour 3`, with no hour `minute 15`, with
  neither no time. `Why it is probably here` opens `It is set for January, 03:00.`, or `It
  runs at login, and is set for January, 03:00.` beside another trigger. Any other entry says
  when it starts (`daily at 10:30`, `yearly on January 1 at 03:00`). With a month and no day,
  and with a day and a weekday, seen in the app; the rest unit-tested only
  (`testACalendarEntryLaunchdDoesNotFollowIsListedAsSet`,
  `testWhyHereClaimsNoStartForAListedSchedule`).
- `st-detail`: under the name, `Signed by <signer>`, with `· Team <id>` when the signature
  has a team; facts `Runs`, `When`, `State`, `Reason` (a plist or folder that could not be
  read or listed, a state not known, or an agent limited to sessions Tattle cannot read),
  `Runs Apple's` when a launch item that is not Apple's runs one of Apple's programs, `Team`
  when no signature was read but macOS's record names a team, `Developer` and `Part of` from
  macOS's record, `Plist` with the path (`Folder` for a folder that could not be listed), and
  `Label held by` (`st-shared`);
  `Explain`, `Reveal Plist`, `Login Items Settings`.
- `st-control`: `Load` / `Unload` for agents, in the domain the agent loads in. `Load` only
  on a row `not loaded` whose label no other plist's job holds and whose plist does not limit
  it to sessions other than `Aqua` and `Background` (`LoginWindow`, `StandardIO`). `Unload` acts
  only when `launchctl print` says the label's job came from the row's plist; otherwise it says
  `launchd's job for this label was not loaded from this plist but from <path>; nothing was
  unloaded` and the job stays. `Loading or unloading a daemon needs root` for daemons,
  `Remove` only on Tattle's broker.
- `st-state`: what launchd has loaded reads as running or not running, whatever the plist's
  `Disabled` or an override says. Each job reads its own domain's state: a daemon the system
  domain, an agent `gui/<uid>`, or `user/<uid>` when its plist's session types have
  `Background` and not `Aqua`; with both, or neither, both are read. An agent whose plist
  limits it to `LoginWindow` alone, neither loaded nor disabled, reads `login window only`,
  with the `Reason` `It loads only at the login window, where Tattle cannot see whether it is
  running`, and says where it loads in place of `at login`, in the row, `When` and `Why it is
  probably here`: `at the login window, kept running`, `It runs at the login window, kept
  running.` With `StandardIO` alone it reads `ssh sessions only` (`in ssh sessions`), and with
  both `login window and ssh only` (`at the login window and in ssh sessions`). An agent its app
  registered reads the same in place of `on` (`at the login window, by its app`), and `off`
  when it is turned off. One launchd has loaded says `at login`. The three limits seen in the
  app on plists in `~/Library/LaunchAgents`; an agent its app registered, one turned off and
  one launchd has loaded unit-tested only
  (`testAnAgentLimitedToSessionsTattleCannotSeeSaysSo`,
  `testARegisteredAgentLimitedToSessionsTattleCannotSeeSaysSo`,
  `testAnAgentLimitedToOtherSessionsSaysWhereItRuns`).
- `st-shared`: a row is identified by its plist's path, also when only macOS's record names the
  plist, or, for any other login item, by the identifier of macOS's record, so two plists
  carrying one label are two rows.
  launchd's job of a label goes only to the row of the plist `launchctl print` says it was
  loaded from, compared as launchd reports it; that plist can be another row's or outside the
  folders. A row whose label another plist's job has is held: `not loaded` (or
  `disabled`), the fact `Label held by <path>`, the note `Another plist's job holds this label,
  so launchd will not load this one` and no `Load`. One limited to `LoginWindow`,
  `StandardIO` or both keeps the fact, reads as `st-state` says and has no note. When launchd
  does not say which plist, rows that share the label (an empty plist does not count) read
  `state not known` with that Reason, and a row alone with it takes the job as its own. `Label
  held by` is shown on the page and left out of the Explain prompt.
- `st-unreadable`: a plist Tattle cannot read is a row of its group, `<file name>, unknown ·
  could not be read`; the detail has `Reason` and `Reveal Plist`, and no `Explain`. With Full
  Disk Access the row takes macOS's record of the plist: its name, `Runs`, signer and
  `Explain`, still in its group, still `could not be read`.
- `st-unlisted`: a folder Tattle cannot list is a row of its group, `<folder>, unknown ·
  could not be listed`, with `Reason`, `Folder` and `Reveal Folder`. A missing folder is not.
- `st-fda`: without Full Disk Access, `Login items need Full Disk Access: ...` and `Open
  Full Disk Access Settings`.
- `st-gone`: the list is read again each time the panel opens on it. An item that left it
  while its detail was open reads `No longer installed` there, with no controls. macOS keeps its
  record of a deleted plist for about a minute: the record is no row unless launchd still has
  a job of its label, and none either when the plist launchd says that job came from has a row of
  its own. The row reads `running, pid N`, or `not running` when the job is idle, whatever System
  Settings allows, only when no other row shows that job: a listed plist of the label comes
  first, then an item an app registered under it, and of two deleted plists' records the one
  launchd names, or else the first. A job from a plist that has no row, as when the deleted
  plist was a link, shows in the record's. It runs
  `at login` (a daemon `at boot`), with no `by its app`. A running job's row, of a deleted
  plist and of a deleted link to one, seen in the app; the rest unit-tested only
  (`testTheRecordOfADeletedPlistReadsAsItsRunningJob`,
  `testTheRecordOfADeletedPlistReadsAsItsIdleJob`,
  `testOneRowAtMostShowsTheJobOfALabelDeletedPlistsHad`,
  `testADeletedPlistsRecordGoesOnlyWhenTheJobsPlistHasARow`,
  `testTheJobOfADeletedPlistThatWasReachedThroughALinkHasARow`).
- `st-refresh`: a refresh asked for while a reading runs, as `Load`, `Unload` and `Remove` do
  when they end, gets one more reading after it (seen in the app for `Load` and `Unload`, and
  `testARefreshAskedForDuringAReadingReadsAgainAfterIt`).

## How to get to it (user POV)

- Click the eye, choose `Startup`, choose a row.

## Driving it with tattle-verify

Preconditions:

- Open run; doctor all `ok`.

- **List.** `$V tab Startup`, `$V ax wait "Your agents"`, `$V save startup-list`. Each
  group heading present on this Mac is there, ending with `Apple` and `N system jobs`.
  The rows under `Your agents` match the plists in `~/Library/LaunchAgents/` one for one.
- **Detail.** Pick a row under your agents, for example `CometUpdater, every hour · not
  running · Perplexity AI Inc.`: `$V ax press --prefix "CometUpdater,"`, `$V ax wait
  "Reveal Plist"`, `$V save startup-detail`. Facts: `When every hour`, `State not
  running`, `Plist ~/Library/LaunchAgents/ai.perplexity.CometUpdater.wake.plist`; a loaded
  job has `Unload`.
- **Cross-check.** The label is the plist's file name. `launchctl print gui/$(id
  -u)/<label>` agrees: `state = not running`, `run interval = 3600 seconds`. For a row
  `not loaded` (`GoogleUpdater`), `launchctl print` fails and the detail has `Load`.
- **Broker row.** Under `Daemons`, `io.github.eladefrati.tattle.capture-broker, on demand
  · running, pid N · ...`; its detail has `Remove` (driving it is packet-access.md's
  journey; do not press it here).
- **Signer of a command line.** On the test Mac: write these plists in `~/Library/LaunchAgents/`
  (unloaded agents are listed too; the `zsh -c` one is Processes' loaded probe), with an
  ad-hoc-signed copy of `/bin/sleep` as `agent`, and a `probe.sh` and `probe.pl` in a
  folder of the run's. Each row and its `Signed by` fact read the code that runs, never
  the interpreter or wrapper:
  - `/bin/zsh -c <code> /usr/bin/true`: `unnamed code`;
  - `/usr/bin/nohup <dir>/agent 600`: `ad hoc signed`;
  - `Program` `/bin/sh` with `ProgramArguments` `/bin/sh <dir>/probe.sh`: `Runs /bin/sh
    <dir>/probe.sh`, argv[0] not repeated, and `script, not signed`;
  - `/usr/bin/perl5.34 <dir>/probe.pl`: `script, not signed`;
  - `/bin/sh <binary>`, where the binary is a Developer ID app's (Ghostty's on the test Mac):
    `script, not signed`, not the app's signer;
  - `<dir>/nohup /bin/ls`, where `nohup` is a copy of `agent`: `ad hoc signed`, its own
    signer, not Apple's `ls`;
  - `<dir>/env <binary>`, with `env` a copy of `agent` and the Developer ID binary above,
    and `<dir>/nohup agent`, which names nothing on the PATH: `ad hoc signed`, their own;
  - `<dir>/h -c <code>`, where `h` is a symlink to `/bin/zsh`: `unnamed code`;
  - `/usr/bin/nohup bin/ls` with `WorkingDirectory` `<dir>`: no `Signed by`;
  - `/usr/bin/nohup sleep 600`: `launch item, not signed`, `/bin/sleep` found on the PATH;
  - `/usr/bin/open -a /System/Applications/Utilities/Terminal.app <dir>/probe.command` and
    `/usr/bin/open <dir>/probe.command`: no `Signed by`;
  - `/usr/bin/xargs /usr/bin/open -a /System/Applications/Utilities/Terminal.app`, with
    `StandardInPath` a file naming `<dir>/probe.command`, and `/usr/bin/xargs
    /usr/bin/find <dir> -maxdepth 0`: no `Signed by`;
  - `/Library/Developer/CommandLineTools/usr/bin/swift <dir>/loop.swift` (the toolchain's
    `swift`, a symlink to `swift-frontend`) and `/usr/bin/swift <dir>/loop.swift`:
    `script, not signed`;
  - `-frontend -sdk <sdk> <dir>/loop.swift -interpret` through `/usr/bin/swift` and the
    toolchain's `swift-frontend`, `/usr/bin/swiftc -frontend -interpret <dir>/loop.swift`,
    and `/usr/bin/swiftc -wmo -typecheck -sdk <sdk> -Xfrontend -interpret
    <dir>/loop.swift`: `script, not signed`;
  - Apple's developer tools otherwise, whatever their arguments: `unnamed code`. With the
    Command Line Tools: `/usr/bin/swiftc -sdk <sdk> -c <dir>/input.swift -o
    <dir>/input.o`, loaded (Processes' compile job), `/usr/bin/swiftc -o <dir>/out
    <dir>/a.swift`, the toolchain's `swift-frontend -frontend -c <dir>/a.swift -Xllvm
    -load=<dir>/evil.dylib`, and `/usr/bin/git -C <dir> status`. With Xcode, on the development
    Mac, where macOS names each of these rows `Xcode`: Xcode's toolchain's `swiftc`, the
    same compile job through it, loaded, `xcodebuild -version` from its developer folder,
    and its `lldb-rpc-server` (in `Contents/SharedFrameworks`); Xcode's own
    `Contents/MacOS/Xcode` reads `App Store`, its signer. Copies of the Command Line
    Tools' `clang`, `ld` and `swift-frontend` in `<dir>/bin`, which keep their signing
    identifiers: `clang -c <dir>/input.c -o <dir>/input.o`, loaded, `clang
    -fplugin=<dir>/evil.dylib -c <dir>/a.c`, `ld -lto_library <dir>/evil.dylib <dir>/a.o`,
    and `swift-frontend -frontend -c <dir>/a.swift -load-plugin-library
    <dir>/evil.dylib`;
  - `/usr/bin/open -t`, `-R`, `-gR`, `--reveal`, `--rev` and `--header` with
    `/System/Applications/Calculator.app`: no `Signed by`; `/usr/bin/open -ga` with it:
    `launch item, not signed`;
  - `/usr/bin/find <dir> -name none -exec <dir>/agent {} ;`: `ad hoc signed`;
  - `/bin/zsh -O <dir>/probe.sh /bin/ls`: `script, not signed`;
  - `/usr/bin/perl -lne /bin/ls /bin/ls`: `unnamed code`; `/usr/bin/python3 +run.py
    /bin/ls`: `script, not signed`;
  - `~/.local/node/bin/node --diagnostic-dir /usr/bin/true <dir>/evil.js`: `script, not
    signed`.
  Delete the plists and the folder afterwards.
- **A launch item running Apple's program.** On the test Mac, in `~/Library/LaunchAgents/`:
  `/usr/bin/sqlite3 -cmd '.shell sleep 1197' :memory:` and `/bin/ls /`, both loaded. Each row
  reads `launch item, not signed`, not `Apple`; the detail has `Signed by launch item, not
  signed` and `Runs Apple's sqlite3` (`ls`). Apple's own jobs, under `/System/Library`, are
  counted, not listed. A helper with no plist keeps its signer: `PasswordsMenuBarExtra`
  reads `Apple`. With `RootDirectory` in the plist (`/bin/ls /`, not loaded) the row reads
  the same and the detail has no `Runs Apple's`: the path does not say which file runs.
  A copy of `/bin/ls` named `softwareupdated`, run directly, through `/usr/bin/nohup` and by
  a path out of `/usr` (`/usr/..<dir>/softwareupdated`), not loaded: the row reads `Apple,
  outside macOS`, as Processes reads the file; the detail has the grey slashed shield beside
  `Signed by Apple, outside macOS` and no `Runs Apple's`. A link to `/bin/ls` named
  `SafariUpdater`: `Runs Apple's ls`. Afterwards `launchctl bootout` the two loaded agents and
  delete the plists.
- **A launch agent running a copy of Apple's program.** In `~/Library/LaunchAgents/`, no
  `sudo`: a plist running a copy of `/bin/sleep` in a folder of the home directory
  (`~/tattle-verify/sleep 600`). Its row, under `Your agents`, reads `Apple, outside macOS`,
  not `launch item, not signed`; the detail has the grey slashed shield beside `Signed by
  Apple, outside macOS`, no `Team` and no `Runs Apple's`. Loaded or not, it reads the same:
  the row is the plist's and the file's, not the process's. Afterwards `launchctl bootout` it
  if loaded, and delete the plist and the folder.
- **xcrun.** On the test Mac, not loaded: `<dir>/lldb /bin/ls -b -s <dir>/cmds`, where `lldb` is a
  symlink to `/usr/bin/xcrun`, and `/usr/bin/xcrun ls`: `unnamed code`. `/usr/bin/xcrun swift
  <dir>/a.swift`: `script, not signed`. Delete the plists and the folder afterwards.
- **A registered item among the developer tools.** On the development Mac:
  `ProvisoningProfileQuicklookExtension.appex` (in `Xcode.app/Contents/PlugIns`) and
  `uuid.mdimporter` (in `Xcode.app/Contents/Library/Spotlight`), both signed by Apple inside
  an App Store Xcode, read `unnamed code`.
- **A job launchd has loaded.** On the test Mac, in `~/Library/LaunchAgents/`: a plist with
  `Disabled` true running `/bin/sleep 1700`, then `launchctl enable gui/$(id -u)/<label>`,
  `launchctl bootstrap` and `launchctl kickstart`. The row and `State` read `running, pid N`;
  the detail has `Unload`. Afterwards `launchctl bootout` it and delete the plist.
- **A plist that cannot be read.** On the test Mac, in `~/Library/LaunchAgents/`: a valid plist with
  mode 000, and a file holding `junk`. Each row reads `<file name>, unknown · could not be
  read`; `Reason` is `Tattle has no permission to read this file` and `it is not a launchd
  job`, and neither detail has `Explain`. Afterwards delete both.
- **A plist macOS has a record of.** With Full Disk Access, on the development Mac: a plist
  the run writes to `~/Library/LaunchAgents/`, bootstrapped. Refresh until its detail has
  `Login Items Settings` (macOS named the row `sleep`), `chmod 000` it, Refresh. The row,
  under `Your agents`, reads `sleep, unknown · could not be read · launch item, not signed`;
  the detail has `Runs /bin/sleep`, `Reason`, `Explain` and `Login Items Settings`. Afterwards
  restore the mode, `launchctl bootout` it and delete it.
- **A folder that cannot be listed.** On the test Mac: `chmod 000 ~/Library/LaunchAgents`, press
  `Refresh`. `LaunchAgents, unknown · could not be listed`, with `Reason Tattle has no
  permission to list this folder`, `Folder` and `Reveal Folder`, no `Explain`. Restore the
  mode at once.
- **An agent in the Background session.** On the test Mac: a plist with `LimitLoadToSessionType`
  `Background` and `RunAtLoad`, `launchctl bootstrap user/$(id -u)`. The row reads `running,
  pid N`. `Unload` removes it from `user/<uid>` and the row reads `not loaded`; `Load` puts
  it back. Afterwards `launchctl bootout` it and delete the plist.
- **A daemon's controls.** Under `Daemons`, a third party's (AlDente's helper on the test Mac): `Loading
  or unloading a daemon needs root`.
- **A login item that is off.** With Full Disk Access. A helper, or an agent its app
  registered, whose record has the allowed bit and not the enabled one reads `off`, and `Why
  it is probably here` in its detail opens `Its app has not turned it on, so it does not
  run.`; one with the enabled bit and not the allowed one reads `off` too, and opens `It is
  switched off in System Settings, so it does not run.` The bits are the record's
  `disposition` (1 enabled, 2 allowed) in the newest `BackgroundItems-v*.btm` in
  `/private/var/db/com.apple.backgroundtaskmanagement/`, a keyed archive a terminal with Full
  Disk Access can read. The rows are under `Allowed in the background`: `$V ax scroll down`
  until the row is in `$V ax text`, then press it.
- **Full Disk Access.** If `startup-list.txt` has `Login items need Full Disk Access`, the
  `Open at login` and background groups are missing: record that precondition as unmet.

## Gotchas

- `Load` and `Unload` only on an agent the run created and removes again (SKILL.md, Stop and
  ask).
- `Refresh` is the round arrow at the end of the list. `$V ax press Refresh` reaches it
  wherever the list is scrolled, once the list is in: while the tab's first reading of a
  launch runs there is no list and no button, and the press fails with `nothing pressable
  labelled "Refresh"`. `$V ax wait "system jobs" 30` first. The button is disabled while a
  reading runs or another is to follow it.
- The dev copy has its own Full Disk Access grant, separate from the release app's;
  granted on the development Mac 2026-10-25 (run `2026-10-25T223546` listed the login items). On
  any other Mac (the test Mac) it has none until granted there. On 2026-12-23 it was found
  switched off there, and the user switched it on again: check `startup-list.txt` before
  relying on it.
- With Full Disk Access a launch item's row is named by macOS's record, mostly for its
  program (`sleep`, `sudo`), so plists that run one program in one way read alike and
  `ax press` reaches only the first: give each its own `StartInterval`, which shows in the
  row (`every 2 h`).
- `Login Items Settings` and `Open Full Disk Access Settings` open System Settings, which
  takes the screen; avoid in unattended runs.
- Proven 2026-10-25, run `2026-10-25T224119` (list, detail, cross-check, broker row);
  Load and Unload not exercised.
- Signer of a command line proven 2026-11-07 on the test Mac, run `2026-11-07T180918` (commit
  `2e8cf87`); on `504145c`, run `2026-11-07T175830`, all four rows read `macOS Software
  Signing` and the Program row read `Runs /bin/sh /bin/sh ...`. Copies in this Mac's
  `build/verify/runs/test-mac-2026-11-07/`.
- All of the signer journey proven again 2026-11-07 on the test Mac, run `2026-11-07T195705`
  (commit `9b989de`). Run `2026-11-07T195527` is the same on `c22b821`: the copy named
  `nohup`, the symlink, the relative path, `open` with a document, `find`, `zsh -O`, `perl
  -lne`, `python3 +run.py` and the node decoy all read `Apple`, and `nohup sleep` read
  `unsigned`.
- All of the signer journey proven again 2026-11-07 on the test Mac, run `2026-11-07T224519`
  (commit `6ba465f`). Run `2026-11-07T224338` is the same on `ca9c9bd`: both xargs rows
  read `Apple`, the `sh` and `env` decoys `Mitchell Hashimoto` (Ghostty's signer), the
  script files `unsigned`, the toolchain's `swift` `Apple`, `open` with a document
  `unsigned`, and `nohup agent` had no `Signed by`.
- The swift and `open` rows proven 2026-11-07 on the test Mac, run `2026-11-07T235929` (commit
  `01c81a3`). Run `2026-11-07T235754` is the same on `e63b36d`: the `-frontend`, `swiftc`
  stub, plugin and `open -t`, `-R` and `-gR` rows read `Apple`, and the toolchain's
  `swiftc`, `swift-symbolgraph-extract` and `swift-api-digester` `script, not signed`.
- Apple's developer tools, the `-Xfrontend -interpret` script and `open`'s long options
  proven 2026-11-08 on the test Mac, run `2026-11-08T011100` (commit `7a5c92a`). Run
  `2026-11-08T010801` is the same on `bf96992`: every row `Apple` but `/usr/bin/swift
  <dir>/loop.swift`'s. The Xcode rows proven on the development Mac, run `2026-11-08T010935`
  (`7a5c92a`); in run `2026-11-08T010824` (`bf96992`) the four that are not Xcode itself
  read `Apple`. The copies of `clang`, `ld` and `swift-frontend` proven on the test Mac, run
  `2026-11-08T014224` (`2ef6051`); in run `2026-11-08T013916` (`3890265`) all four read
  `Apple`. Copies of the test Mac's in this Mac's `build/verify/runs/test-mac-2026-11-08/`.
  Inline code as `unnamed code` (the `zsh -c`, `h -c` and `perl -lne` rows) is unit-tested
  only.
- The launch item rule and xcrun proven 2026-11-08 on the test Mac, run `2026-11-08T090736` (commit
  `86fac7c`). In run `2026-11-08T090623` (`21d3d3a`) the `sqlite3`, `ls` and two xcrun rows
  read `Apple`. The registered items proven on the development Mac, run `2026-11-08T090639`
  (`86fac7c`); in run `2026-11-08T090557` (`21d3d3a`) they read `Apple`. The `open -ga` row
  is unit-tested at this reading, not run again. `RootDirectory` proven on the test Mac, run
  `2026-11-08T092645` (`d9b027c`); in run `2026-11-08T092551` (`bd67b54`) its detail had
  `Runs Apple's ls`.
  The copy, the link and the path out of `/usr` proven on the test Mac, run `2026-11-08T100408`
  (`8dc3922`); in run `2026-11-08T100308` (`95b3b1e`) they had `Runs Apple's softwareupdated`
  and `Runs Apple's SafariUpdater`. The copies read `launch item, not signed` then; that they
  read `Apple, outside macOS` is unit-tested only
  (`testALaunchItemRunningACopyOfApplesProgramReadsAsApplesOutsideMacOS`).
- A launch agent running a copy of Apple's program proven 2026-11-15 on the test Mac (commit
  `2ddd3c6`): a user agent running a copy of `/bin/sleep` read `<label>, at login · not
  running · Apple, outside macOS`, its detail `Signed by Apple, outside macOS` and `Runs
  <copy> 600`, with no `Team` and no `Runs Apple's`; macOS killed the copy as it started.
  Publishers' agents read as on `main`. The shield beside it was not looked at.
- The loaded job, the plists that cannot be read and the daemon's words proven 2026-11-08 on
  the test Mac, run `2026-11-08T210232` (commit `353c9b6`); copy in this Mac's
  `build/verify/runs/test-mac-2026-11-08/`. An agent and a daemon sharing a label rest on the unit test
  (`testEachDomainAnswersForItsOwnJobs`).
- A folder that cannot be listed and the Background agent, its `Unload` and `Load` included,
  proven 2026-11-08 on the test Mac, run `2026-11-08T221748` (commit `1e7f3b8`); copy in the development Mac's
  `build/verify/runs/test-mac-2026-11-08/`. A plist macOS has a record of proven 2026-11-08 on
  the development Mac, run `2026-11-08T222028` (`1e7f3b8`). A record of a kind Tattle does not
  list rests on the unit test (`testARecordOfAnUnknownKindDoesNotHideAnUnreadablePlist`).
- `st-gone` proven 2026-11-10 on the test Mac, dev copy at `a4bce6b`, run `2026-11-10T191945`: an
  agent's plist, not loaded, deleted under its open detail; the panel closed and opened, with
  no `Refresh`: `No longer installed.` and `Load` gone. Copy in the development Mac's
  `build/verify/runs/test-mac-2026-11-10/`. Not driven: the broker's row after `Remove`.
- The refutation fixes proven 2026-11-15 on the test Mac, on the commits up to `7d20a02` before
  they were rebased; no run folder was copied to this Mac. `/usr/bin/arch` with no architecture
  flag and with `-x86_64 -h` showed no signer, with `-x86_64` the program's; 40 `/usr/bin/nohup`
  words before a program showed no signer and Startup stayed up, 30 showed the program's; a
  running agent labelled with a space read `running, pid N`; an agent whose PATH starts with a
  folder it cannot search showed the file found later on the PATH; every other row read as on
  `main`. Unit-tested only: the daemon half of the PATH case and launchctl failing or listing
  no jobs (`state not known` with its Reason), since a root-only daemon plist needs the test
  Mac's password and launchctl cannot be made to fail under the app
  (`testADaemonsProgramIsFoundAsRootFindsIt`,
  `testAJobInADomainLaunchctlCouldNotReadHasNoKnownState`).
- Two user agents with one label proven 2026-11-16 on the test Mac, run `2026-11-16T195038`
  (on the commit that became `beab456` when rebased); copy in the development Mac's
  `build/verify/runs/test-mac-2026-11-16/`.
  Each row opened its own plist (`Plist ~/Library/LaunchAgents/tattle-verify-dup-a.plist`,
  then `-b`), and `Unload` on the loaded one left both rows `not loaded` and `launchctl print`
  with no such service. Both rows read the one loaded job's `running, pid N`, as before
  `3bfe1f3`, when a job's state was found by its label alone; since then only the row of the
  plist launchd loaded it from does (next entry).
- A shared label's job on the plist it was loaded from proven 2026-11-16 on the test Mac, run
  `2026-11-16T200018` (on the commit that became `3bfe1f3` when rebased), with the same two
  agents; copy in the development Mac's `build/verify/runs/test-mac-2026-11-16/`. With `a`
  loaded, its row read `running, pid N` and `b`'s `not loaded` with `Label held by` `a`'s
  path, the note `Another plist's job holds this label, so launchd will not load this one` and
  no `Load`. `Unload` on `a` freed the label
  and `b` offered `Load`; loaded, `b` read `not running` (`launchctl print` path `b`) and `a`
  was held by `b`. `Unload` on `b` left both `not loaded`. The check that refuses `Unload` when
  the label's job was swapped for the other plist's rests on the unit test
  (`testLoadAndUnloadInUserDomain`).
- The review fixes proven 2026-11-16 on the test Mac with the panel on glass, runs
  `2026-11-16T201929`, `2026-11-16T202035` and `2026-11-16T202110` (commit `587fad4`);
  copies in the development
  Mac's `build/verify/runs/test-mac-2026-11-16/`. The held row showed `Label held by` and its
  note. `Unload` on an agent whose label's job was loaded from a plist outside the folders
  said `launchd's job for this label was not loaded from this plist but from <path>; nothing
  was unloaded`, and the job stayed. `Unload` on a job booted out after the list was read said
  launchctl's `Could not find service ...`. An empty plist named for a loaded job's label left
  that job `running, pid N`. launchd reports the real path it loaded, links resolved (a link in
  `LaunchAgents`, a link elsewhere, `/tmp`, a relative path; macOS 26.7.1).
- The fixes of December 2026 proven 2026-12-23 on the development Mac with Full Disk Access,
  dev copy at the commit titled `fix(identify): read a bun, deno, dotnet or lua process whose
  line starts with a title as the program, and deno's --import as taking a value`, run
  `2026-12-23T173107`, with plists in `~/Library/LaunchAgents` that were never loaded and were
  deleted after.
  - An open app under `Open at login` read `at login · running, pid N`, the pid `ps` gives for
    it; one not open read `on`.
  - `/usr/bin/caffeinate -s`: `launch item, not signed`, `Runs Apple's caffeinate`.
    `/usr/bin/nohup ls` with a `PATH` whose first folder holds a folder named `ls`, and
    `/usr/bin/sudo -u root /bin/ls`: the same with `Runs Apple's ls`. `/usr/bin/sudo -R <dir>
    /bin/ls`: no signer in the row, no `Signed by` and no `Runs Apple's`.
  - `RootDirectory` `<dir>` with a Developer ID app's binary (Ghostty's): the detail has no
    `Signed by` and no `Team`; the row still ends with the developer's name and the detail has
    `Developer`, both from macOS's record. With `RootDirectory` `/`: `Signed by Mitchell
    Hashimoto · Team 24VZTF6M5V`.
  - `LimitLoadToSessionType` `LoginWindow`: `not loaded`, with `Explain`, `Reveal Plist` and
    `Login Items Settings` and no `Load`.
  - A label held from outside the folders: the plist in `LaunchAgents` not loaded, and a plist
    with its label in another folder bootstrapped. The row read `not loaded`, with `Label
    held by <the other plist>`, the note `Another plist's job holds this label, so launchd
    will not load this one` and no `Load`.
  - A deleted plist: a row whose detail had `Login Items Settings`, so macOS held a record of
    it; the plist deleted and `Refresh` pressed seconds later: no row for it in any group,
    and one item fewer in the summary. It had not been loaded.
  - Not run: a registered agent that runs (none on the Mac did: its launchers are switched
    off, and one loaded but not running read `on`), a folder that cannot be listed under an
    open detail, since that changes the mode of the user's `LaunchAgents`, and a second
    account.
- Shared labels, unit-tested only, not driven in the app: launchd not saying which plist a
  shared label's job came from (`state not known`), and `Label held by` left out of the prompt
  (`testOnlyThePlistLaunchdLoadedFromReadsAsLoaded`); `Unload` refused when the label's job
  was swapped for the other plist's (`testLoadAndUnloadInUserDomain`); a file at launchd's
  path that has since become a link to the row's plist
  (`testLaunchdsPathIsComparedAsReportedAndTheRowsResolved`); a label whose line break makes
  a second `path` line (`testAJobsPathIsItsOneFirstLevelPathLine`).
- A login item that is off, and `Refresh`, proven 2026-12-23 on the development Mac with Full
  Disk Access, dev copy at the commit titled `docs(broker): say how long a caller waits
  behind interrupted checks, and that behind three it times out`, runs `2026-12-23T201102`
  and `2026-12-23T202252`.
  - `SpotifyLauncher, at login, by its app · off · Spotify`, an agent its app registered whose
    record has the allowed bit alone: `Its app has not turned it on, so it does not run. It
    belongs to Spotify.`, `State off`, with `Explain` and `Login Items Settings`
    (`startup-allowed-only-item`). `StartUpHelper, at login · off · Spotify`, a helper whose
    record has the enabled bit alone: `It is switched off in System Settings, so it does not
    run.` (`startup-not-allowed-item`). The two background refresh records on the Mac have
    the enabled bit alone and read `in the background · off`. The Mac holds no record of a
    daemon an app registered, and none of an extension, a Spotlight importer or a Dock tile
    plug-in with a bit clear, so how those read is still unseen.
  - `Refresh`, with the list in: pressed with the list at its top, where the button is about
    2,700 points below the panel's lower edge, and again scrolled to its end. Each time the
    button read disabled within about 0.1 s of the press and enabled again 0.06 to 0.07 s
    later (`refresh-watch-1.txt`, `refresh-watch-2.txt`). Straight after the tab was first
    chosen in a launch, two presses failed with `nothing pressable labelled "Refresh"`; the
    button was there about 3 s after the tab was chosen, and the press then went through
    (`refresh-watch-first-open.txt`).
- The fixes of the second round proven 2026-12-24 on the development Mac with Full Disk Access,
  dev copy at the commit titled `fix(identify): read a node, perl, python, ruby or php process started with no arguments as reading its standard input, under a title too`, run `2026-12-24T124625`, on an empty data folder, with
  plists in `~/Library/LaunchAgents` that were deleted after; none was loaded but the one
  for `Load`. macOS's record named each row for its program.
  - `RootDirectory` `<dir>` with a Developer ID app's binary (Ghostty's): the row read
    `Ghostty, every 2 h · not loaded`, with no developer's name, and the detail had no
    `Signed by`, `Team` or `Developer`, with `Login Items Settings` there, so macOS held
    a record of it (`r2-startup-rootdir-elsewhere`). The run of 2026-12-23 above showed the
    developer's name in the row and `Developer` on the page. With `RootDirectory` `/..`,
    and with a link to `/`: `· Mitchell Hashimoto` in the row, `Signed by Mitchell
    Hashimoto · Team 24VZTF6M5V` and `Developer` (`r2-startup-rootdir-dotdot`,
    `r2-startup-rootdir-link`).
  - `/usr/bin/sudo -R <dir> <that binary>`, `sudo -l /bin/ls` and `sudo -v /bin/ls`: no
    signer in the row, and no `Signed by`, `Developer`, `Team` or `Runs Apple's` on the
    page (`r2-startup-sudo-r`, `-l`, `-v`); `sudo -u root /bin/ls` beside them read
    `launch item, not signed`. Whether macOS's record of a sudo line names a developer was
    not read, so only the signer's absence is shown.
  - `/usr/bin/caffeinate -x /bin/ls`, an option caffeinate does not have: no signer and no
    `Runs Apple's`; `caffeinate -i /bin/ls`: `launch item, not signed`, `Runs Apple's ls`.
  - node before a script with `--max-old-space-size=64`, and with
    `--max_old_space_size=64`: `script, not signed`; with `--not-a-node-option`:
    `unnamed code`.
  - An agent its app registered, loaded and idle: `Updater, at login, by its app · not
    running · Raycast Technologies Inc`, `State not running`, where `launchctl print` read
    its job `state = not running` (`r2-startup-registered-idle`).
  - `Load`, `Unload` and `Refresh`: an agent of the run's running `/usr/bin/perl
    <dir>/loadme.pl` with `RunAtLoad`. `Load` on its page gave `State running, pid N` and
    `Unload`, with launchd's job from that plist; `Unload` gave `not loaded` and `Load`,
    with no such service left; `Refresh` was pressed after (`r2-load-*`).
- The review fixes proven 2026-12-24 on the development Mac with Full Disk Access, dev copy at
  the commit titled `perf(network): hold history changes for up to 30 seconds and write them together, on quit and sleep too, keep them for the next write when the database fails, and refresh last-seen every five minutes`, run `2026-12-24T233240`, with agents of the run's own, each running a
  script that sleeps.
  - A month and no day: `set for January, 03:00` in the row and `When`, `It is set for January,
    03:00.` under `Why it is probably here` (`startup-month`); with `RunAtLoad` beside it `at
    login, set for January, 03:00` and `It runs at login, and is set for January, 03:00.`
    (`startup-month-login`). A day and a weekday: `set for day 1, Mondays, 03:00`
    (`startup-day-weekday`).
  - `LimitLoadToSessionType` `LoginWindow`, `StandardIO` and both: `login window only`, `ssh
    sessions only` and `login window and ssh only`, with where each loads in the row, `When`,
    `Reason` and `Why it is probably here`, and no `Load` (`startup-loginwindow`,
    `startup-stdio`, `startup-both`).
  - `Load` and `Unload` pressed on the agent's page as the panel opened on it, which reads the
    list: four of each. Every time the page ended as launchd had the job, `running, pid N` with
    `Unload` or `not loaded` with `Load`. The copy's `launchctl` runs, timed for six of the
    eight, show two readings one after the other, the second 45 to 71 ms after the action
    ended (`look-notes.txt`, `load-children.txt`).
  - Two running agents, one from a plist and one from a link in `LaunchAgents`, and both files
    taken away: each kept one row, under `Allowed in the background`, `at login · running, pid
    N`, with no `Load` or `Unload` on its page, in two readings over the next 17 s
    (`deleted-after-1-rows.txt`, `deleted-page-*`). Three minutes after, with both jobs still
    running, neither had a row (`deleted-after-3-rows.txt`): once macOS drops its record,
    nothing in this tab shows the job. That the record was gone is inferred, not read.
  - `/usr/sbin/taskpolicy -b`, `/usr/bin/stdbuf -oL` and `/bin/launchctl asuser <uid>` before a
    script: `unsigned`, the script's own state, with no `Runs Apple's`; `/bin/sh - <script>`:
    `script, not signed`. `Runs` holds the script's path. The row and the page are still
    titled `taskpolicy`, `stdbuf`, `launchctl` and `sh`: that name is macOS's record's
    (`st-row`), and before macOS had one it was the label (`startup-installed-rows.txt`,
    `startup-named-rows.txt`). In Processes the same jobs are named for their scripts.
  - Not seen: an app under `Open at login` whose launchd label ends in a UUID. The one app that
    had such a label was not a login item; the open ones that were had labels of two numbers.
    It rests on the unit tests.
