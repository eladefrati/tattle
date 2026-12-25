# Explain

Every detail in the four tabs has an explanation section. When the knowledge base has
a rule for the item, the section shows it with its provenance (`Tattle's rules · risk low ·
confidence high`). Otherwise it reads `No explanation yet.` with an `Explain` button, which
sends one redacted prompt to the provider command configured in Settings and stores the
answer as an unconfirmed rule (`Model answer, unconfirmed · ...`), for the code it was
given for: another program under the same name does not get it, confirmed or not. Code with
no publisher is known at one version: by its signature's own hash, or, for unsigned code and
scripts, by the file's content, read only when an answer is looked up or stored. A file that
cannot be read keeps no answer. A launch item whose line holds its code, or runs one of Apple's
installed programs, is known by the line; one whose line does not say where its code is keeps
none. With nothing to tell that code by, such as unnamed code, the
answer stays while the detail holds that code and is not kept. A host's prompt says nothing
of the program that connected, nor of why the connection has no name. Shipped rules about Apple's programs show only for Apple's own program
by that name: Apple-signed, where only macOS installs programs, and named for its own file. A
shipped rule with another publisher's name on it shows only for that publisher's program.
The provider command runs answering for itself, so it holds none of Tattle's privacy grants
(ADR-0004). The Claude Code preset keeps no transcript and starts none of the account's
connectors. The Codex preset keeps no transcript and does not send the home path.

## Sub-features

- `ex-three`: the explanation reads as three headed answers. `What is this` is the rule's
  purpose. `Why it is probably here` is the app's sentence from the facts, then the rule's
  `why`. `Should I care` is `Probably not.`, `Worth a look.` or `Yes.` from the risk (none
  when the rule has no risk or its confidence is low), then the rule's `care`.
- `ex-rule`: a shipped or stored rule shown without asking.
- `ex-apple-gate`: an impostor named after one of Apple's programs gets no shipped rule.
- `ex-ask`: `Explain` runs the provider and shows its answer.
- `ex-identity`: an answer shows only for the code it was given for; another program by
  the name can be asked about, and keeps its own answer.
- `ex-version`: an answer goes with one version of code that has no publisher: a script or
  unsigned file edited or replaced at its path, ad hoc code rebuilt there, even under its old
  modification date, and a launch item whose line or program changes.
- `ex-line`: a launch item's line alone says which code it is when it holds that code or runs
  one of Apple's installed programs; a line that does not say where its code is keeps no answer.
- `ex-unkept`: an answer about code nothing identifies, or whose file cannot be read, shows
  with no `Confirm` and is not stored; it goes when the row comes to hold other code.
- `ex-forget`: a kept answer, confirmed or not, has `Forget…`; pressed, it offers `Cancel`
  and `Forget answer`, which deletes the answer. The detail then reads as it would without
  it, and the item can be asked about again. A `First contact` row for the host follows:
  its line names a kept answer, and loses it when the answer is forgotten. A press on any
  button of the answer's row that follows a change of its buttons within the double-click
  interval does nothing, so a double press does what one press does.
- `ex-host`: a host's prompt carries the host, its address where the key is a name, its reach
  and where the name came from. It carries nothing of the one connection: not its direction,
  protocol, state or time, not who made it, and not why it has no name.
- `ex-publisher`: the shipped `claude` rule shows for Anthropic's program only.
- `ex-planted`: a row another process wrote into the database's rule table is no rule, unless
  it is a model's answer for the exact item, and the shipped rules do not depend on the
  database (ADR-0005).
- `ex-redaction`: the prompt carries the item and facts as one JSON line; the key and the
  facts share one redaction, set by what the item is. The default instructions go out as
  written, and edited ones lose the login, the Mac's names and addresses.
- `ex-no-grants`: the command is charged to itself, and cannot open what only Tattle's Full
  Disk Access opens.
- `ex-preset`: the Claude Code preset works from the app and leaves nothing per call. The
  Codex preset as saved by 2026.12.1 or earlier is moved to the current one once, by the
  `v3-codex-preset-flags` migration; an edited command, and the same text typed later, stay
  the user's. No other saved command is moved. A Codex that ends at a switch of the preset's
  it does not know gives an error that says so in plain words, with Codex's own message.
- `ex-login-path`: Settings says the command must work from a login shell, which does not
  read `~/.zshrc`.

## How to get to it (user POV)

- Click the eye, choose a tab, choose a row; the explanation is at the end of the detail.

## Driving it with tattle-verify

Preconditions:

- Open run; doctor all `ok`.
- For `ex-ask` and `ex-redaction`, the run's copy uses the fake provider, so no prompt
  leaves the Mac. Before launch, save the copy's `provider.command` setting and point it
  at `scripts/fake-provider` with a prompts folder under `build/verify/`:

      D="$HOME/Library/Application Support/Tattle Dev/tattle.sqlite"   # Tattle/ for a --release run
      sqlite3 "$D" "select value from setting where key='provider.command'" > provider-command-before.txt
      sqlite3 "$D" "insert into setting (key, value) values ('provider.command', '$PWD/.claude/skills/verify-tattle/scripts/fake-provider $PWD/build/verify/prompts') on conflict (key) do update set value = excluded.value"

  An `update` alone changes nothing when the copy never saved a provider, and `Explain`
  then stays disabled. After cleanup, write the saved value back with a parameter binding
  (it holds quotes), or delete the row if the saved file is empty, and delete the rules the
  run stored: `purpose = 'fake answer for the verify run'`.

- **Shipped rule.** `$V tab Ports`, `$V ax press --prefix "5353, mDNSResponder"`: `What
  is this` reads `The macOS name resolver: ...`, then the provenance line `Tattle's rules ·
  risk low · confidence high`.
- **Three answers.** `$V tab Ports`, `$V ax wait "5353, mDNSResponder" 10`, then press it:
  `Why it is probably here` reads `mDNSResponder listens on it, and anything on your network
  can connect. Every Mac runs it: ...` and `Should I care` reads `Probably not. It is part of
  macOS.` A `connect named` connection (Network, `<terminal>,`, then `example.com`) reads `No
  explanation yet.`, `Why it is probably here` `<terminal> opened it.` and no `Should I care`;
  the app page above it reads `It is running and has N connections open.` After `Explain`
  with the fake provider: `<terminal> opened it. fake why for the verify run` and `fake care
  for the verify run`, with no opening words, since its confidence is low. In Startup, a login
  item switched off in System Settings (`· off ·`) reads `It is switched off in System Settings,
  so it does not run.`; in Processes, an app's member whose parent is launchd reads `Its parent
  is launchd, and it is part of <app>.`
- **Apple gate.** Start impostors the run owns, then open each detail; each reads `No
  explanation yet.`:
  - a listener of your own built as `mDNSResponder` (Ports, row `<port>, mDNSResponder`);
  - `nohup zsh -c 'exec -a mDNSResponder /bin/sleep 900' &`, Apple-signed `/bin/sleep`
    under the name (Processes, filed under `<terminal>`, about 20 scroll pages down).
  The real `mDNSResponder` (pid of `/usr/sbin/mDNSResponder`, under `macOS`) still shows
  the shipped rule.
- **Ask and redaction.** Open a connection to a private address the run owns: a Python
  listener bound to this Mac's own en0 address and a client connecting to it. The row
  shows under `<terminal>`, `this network`. Press the row, `Explain`, `$V ax wait "fake answer"`.
  The recorded prompt's data line has `"item":{"key":"<private-ip>","kind":"host"}` and
  no address; the detail reads `Model answer, unconfirmed` with no `Confirm`, and `$V db
  "select count(*) from rule where pattern = '<address>'"` is 0: the model was not shown the
  address, so its answer is not kept for it.
- **What the prompt keeps back.** With the fake provider, start processes under a title
  (`nohup zsh -c "exec -a '<title>' /bin/sleep 900" &` from a script in Ghostty; Processes,
  row `Ghostty,`, then the title) and add plists, not loaded, to `~/Library/LaunchAgents`
  (Startup, `Refresh`, the label). Press `Explain` on each and read the recorded prompt:
  - title `postgres: <login> <machine name> [local] idle`: the row and the detail's
    `Process` show the title, and the prompt's key and `Process` read `postgres`; a child's
    `Parent` reads `postgres` too, and `$V db "select pattern from rule where source = 'llm'"`
    holds `postgres`, not the title. What the redaction does inside a title (the login, a
    disk's name, a one-letter login) no longer reaches a prompt and rests on unit tests;
  - the same title on a process no app holds, with a connection: a launch agent, loaded with
    `launchctl bootstrap gui/<uid> <plist>` from a plist outside `~/Library/LaunchAgents` and
    removed with `launchctl bootout`, running a script that pipes `connect named`'s request
    and a `sleep` into `(exec -a '<title>' /usr/bin/nc -G 5 example.com 80)`. Keep the command
    in the script: PlistBuddy drops its quotes. Network, row `<title>, 1 to the internet`
    (the `First contact` row starts `<title> to`), `Explain`: the detail keeps the title, the
    prompt's key reads `postgres` and so does the stored pattern; in Processes, row
    `<script's name>,` then the title, the detail shows that answer;
  - label `com.<login>.proof`: the key reads `com.<user>.proof` and `Plist`
    `<home>/Library/LaunchAgents/com.<user>.proof.plist`; label `com.<machine name>.proof` reads
    `com.<machine>.proof` in both; `org` and `net` read the same; label `dev.<login>.proof`
    stays whole;
  - a script `<dir>/com.<login>.tool.sh` run by `/bin/sh` (row `com.<login>.tool.sh`): the key
    and `Process` read `com.<user>.tool.sh`; scripts `io.<login>.sh` and `db.<login>.sh` stay
    whole;
  - a plist running `/Users/someone/bin/tool`: `Runs` reads `/Users/<other-user>/<folders>/tool
    (1 argument, not sent)`; through the firmlink, `/System/Volumes/Data/Users/someone/bin/tool`,
    reads `/System/Volumes/Data/Users/<other-user>/<folders>/tool`; `/Volumes/Spare Disk/Users/
    someone/bin/tool`, no such disk mounted, reads `/Volumes/<volume>/Users/<other-user>/
    <folders>/tool`; one running `/opt/app/users/tool` is unchanged, and
    `/opt/app/users/<login>/tool` reads `/opt/app/users/<user>/tool`; one running
    `/Volumes/Proof Disk/bin/tool`, the disk mounted or not, reads `/Volumes/<volume>/<folders>/
    tool (1 argument, not sent)`;
  - a plist in `~/Library/LaunchAgents` running `~/<a folder>/<another>/bin/tool` and watching
    `~/<a folder>/inbox` (`WatchPaths`): the panel shows each path whole; in the prompt `Runs`
    reads `<home>/<folders>/tool (1 argument, not sent)`, `When` `when <home>/<folders>/inbox
    changes`, and `Plist` `<home>/Library/LaunchAgents/<label>.plist`, macOS's own folders kept;
  - a plist watching `~/Volumes/<a name>` and `~/Users/<a name>`: `When` reads `when
    <home>/Volumes/<volume>, <home>/Users/<other-user> change`;
  - a plist watching `~/<a folder>//Volumes/<a name>` (a repeated slash), `~/Volumes/./<a
    name>/` and `~/<a folder>/api/users/server`: the panel shows each as it is written, and
    `When` reads `when <home>/<folders>/Volumes/<volume>, <home>/Volumes/<volume>,
    <home>/<folders>/server change`;
  - a plist running `/Users/<login>/../someone` and watching `/Volumes/Spare Disk/../Client
    NAS` and `/Applications/../Users/someone/../../opt/tool`: the panel shows each as it is
    written; `Runs` reads `<home>/<folders>/<other-user>`, and `When` `when
    /Volumes/<volume>/<folders>/<volume>, /opt/tool change`;
  - a plist with 16,000 `WatchPaths` under the home: `Explain` is answered within seconds,
    and the prompt's `When` is the first 500 characters of the cut paths and ` <cut>`;
  - a plist labelled `proof for name@example.com`: the key reads `proof for <email>`; one
    labelled `com.proof.tool@1.2.3` stays whole;
  - a plist whose label is 600 letters: the key is its first 500 and ` <cut>`, and the
    answer is kept under the whole label;
  - `prompt.instructions` saved with the Mac's name and the login in it: the prompt's first
    line has `<machine>` and `<user>`. Saved as `Steps 10-20-30-40 on 10.0.0.5 for <login> at
    /USERS/<LOGIN>/x and com.<login>.helper.`: it reads `Steps 10-20-30-40 on <private-ip> for
    <user> at <home>/x and com.<login>.helper.` With no row, it is the default text as written.
    Restore or delete the row after the run;
  - where the computer name has a curly apostrophe, edited instructions spelling it with a
    straight one read `<machine>`.

- **An answer goes with its code.** With the fake provider, load a launch agent running
  `/bin/sh <dir>/a/updater` (`while :; do sleep 5; done`). In Processes, press `updater,`:
  `No explanation yet.`; press `Explain`, then `Confirm`: `Model answer, confirmed by you`.
  Replace the agent with `/bin/sh <dir>/b/updater` and open its row: `No explanation yet.`;
  `Explain` stores a second answer. Put `a` back: `Model answer, confirmed by you`. `$V db
  "select pattern, identity, confirmed is not null from rule where source = 'llm'"`: two
  rows, `script:<dir>/a/updater` confirmed and `script:<dir>/b/updater` not.
- **Forgetting an answer.** With the fake provider, on the `connect named` row: `Explain`,
  `Confirm`; the detail reads `Model answer, confirmed by you` with `Forget…` as its one
  button. Press it and, with no pause, `Forget answer`: the row still reads `Cancel` and
  `Forget answer`, and the count below is still 1 (a double press). `Cancel` puts `Forget…` back and `$V db
  "select count(*) from rule where pattern = 'example.com'"` is still 1. `Forget…`, `Forget
  answer`: `No explanation yet.` with `Explain`, and the count is 0. `Explain` again stores a
  new unconfirmed answer: `Model answer, unconfirmed` on a line of its own, and under it
  `Forget…` at the left, `Ask again` and `Confirm` at the right. An answer that
  was not kept (no `Confirm`) has no `Forget…`. Where the connection is a first contact (an
  address the copy's history does not hold; a copy launched on a new data folder holds
  none), its row under `First contact` reads `<terminal> to example.com`, or `<terminal> to
  <address>` and `No name seen` with packet capture off; after `Explain`, `Confirm` and
  `Back` it reads `Model answer, confirmed by you`, and after `Forget…`, `Forget answer` and
  `Back` it reads as at first.
- **Rows another process wrote.** With `sqlite3`, put rows into the copy's `rule` table and
  open the detail each would answer for. For a process and for a listener, a `builtin` or
  `user` row carrying the program's own identity, a pattern row (`builtin` `*:*` for ports,
  `llm` `*:*` with a confirmed date), and an `llm` row whose `risk` is no level: each detail
  reads as it did without the row, `No explanation yet.` or the shipped rule, never the
  row's text. An `llm` row for the exact item with the program's identity does answer, as
  `Model answer, unconfirmed`, or `Model answer, confirmed by you` with a confirmed date.
  `drop table rule` with the copy running: the shipped rules still show, and `Explain` and
  `Confirm` fail with `no such table: rule`. On a fresh database, after a launch, `$V db
  "select count(*) from rule where source != 'llm'"` and `$V db "select count(*) from setting
  where key like 'seed.%'"` are both 0. A host's rows need a named connection: a `user` or
  `builtin` host row with the category `relay` or `ech-cover` leaves the Network row a plain
  destination, and an unreadable `llm` row for `mask.icloud.com` leaves it `relayed`.
- **An answer nothing can keep.** A launch agent running `/bin/sh -c "while :; do sleep 5;
  done"`, row `sh,`: `Signed by unnamed code`, `No explanation yet.` `Explain` shows the
  answer with no `Confirm`, and it is still there after the tab refreshes; `$V db "select
  count(*) from rule where pattern = 'sh' and source = 'llm'"` is 0.
- **One version of the code.** A launch agent running `/bin/sh <dir>/job.sh`. In Processes,
  `job.sh,`: `Explain`, `Confirm`. `$V db "select identity from rule where pattern =
  'job.sh'"` is `script:<dir>/job.sh:sha256:<hash>`. Append a line to the file and reopen the
  row: `No explanation yet.`; remove the line and reopen: `Model answer, confirmed by you`.
  With a program of your own in place of the script, ad hoc signed, the identity is
  `ad-hoc:<hash>:<path>`; unsigned (Intel only), `unsigned:<path>:sha256:<hash>`. Stop it,
  replace the file with another build, start it again: `No explanation yet.`
- **A file that cannot be read.** The same agent, then `chmod 000 <dir>/job.sh`: `Explain`
  shows the answer with no `Confirm`, and no rule is stored.
- **A launch item through a wrapper.** A plist, not loaded, with `/usr/bin/env <dir>/good`.
  In Startup, press `Refresh`, then its row: `Explain`, `Confirm`; the identity is
  `command:<hash>:sha256:<hash>`. Change the plist to `<dir>/evil`, `Refresh`, reopen: `Runs`
  names it and `No explanation yet.`; change it back: confirmed again. Then replace the file
  `good` itself: `No explanation yet.`
- **A program replaced under its old date.** A plist, not loaded, running an ad hoc program of
  your own. In Startup, `Refresh`, its row: `Explain`, `Confirm`; the identity is
  `command:<hash>:<hash>`. Copy another ad hoc build beside it, `touch -r` the old file's date
  onto the copy, `mv` it over. `Refresh`, reopen: `No explanation yet.`; put the first build
  back the same way: confirmed again.
- **One of Apple's programs, by its line.** A plist, not loaded, running `/bin/sleep 86400`:
  `Explain`, `Confirm`; the identity is `command:<hash>` with nothing after it. With a copy of
  `/bin/sleep` in a folder of your own, `command:<hash>:<hash>`.
- **A line that does not say where its code is.** Plists, not loaded, running `/usr/bin/env -S
  <dir>/tool`, `/bin/sh` with `StandardInPath`, and `/usr/bin/python3 -m http.server`: `Explain`
  shows the answer with no `Confirm`, and no rule is stored. `/bin/sh -c "echo proof"` offers
  `Confirm`, and its identity is `command:<hash>`.
- **An answer that was not kept goes with its code.** A row shared by two programs of one
  name (Network, below in `network-names.md`): `Explain` shows the answer with no `Confirm`.
  Stop one of the two and end its connection: when the row holds one program the detail reads
  `No explanation yet.`
- **A host's prompt.** With the fake provider, open a connection's detail and `Explain`. The
  panel shows `Process`, `App`, `Signed by`, `Destination` and `First contact`; the recorded
  prompt's `facts` hold only `Reach`, with `Address` and `Name from` once the host has a name.
- **The shipped `claude` rule.** Where a real Claude Code session runs, open the row holding
  it (`Herdr Core,` here), then `--prefix "claude, pid <pid>"` (`claude, pid N · Anthropic
  PBC`): `What is this` reads `Claude Code, Anthropic's coding agent ...`, then the provenance
  line `Tattle's rules · risk low · confidence high`. A script under the name, `/bin/sh <dir>/claude` started from
  a terminal app (its member row is `claude, pid N · bash script`), has `Signed by script,
  not signed` and `No explanation yet.`
- **The command holds none of Tattle's grants.** On a copy with Full Disk Access (the dev copy
  on the development Mac; check that Startup lists `Allowed in the background` with no `Login
  items need Full Disk Access`). Point `provider.command` at a script that records
  `responsibility_get_pid_responsible_for_pid($$)` (a few lines of C through `dlsym`, as in
  `ResponsibleProcess.swift`; `launchctl procinfo` needs root) and the result of `ls
  /private/var/db/com.apple.backgroundtaskmanagement/`, then prints the fake answer. Press
  `Explain` on the `connect named` row: the record says the shell is charged to `/bin/zsh` and
  `ls` fails with `Operation not permitted`. A build before the fix: charged to the copy's
  `tattle`, `ls` lists the `.btm` files.
- **The Claude Code preset, for real.** One real request; the item goes to Anthropic, so use
  the `connect named` row. Count `~/.claude/projects/*tattle-explain*`,
  `~/Library/Caches/claude-cli-nodejs/*tattle-explain*` and `tattle-explain` in `~/.claude.json`.
  `Explain` gives `Model answer, unconfirmed`,
  and the three counts do not change. Without `--no-session-persistence --strict-mcp-config --system-prompt ""`, a signed-in call adds a
  folder to each of the first two.
- **A Codex that does not know a switch.** With a command of the run's own, `echo "Error:
  Unknown feature flag: sleep_tool" >&2; exit 1`, `Explain` on any row shows `This version of
  Codex does not know a switch the Codex preset uses. Try updating Codex first. The provider
  failed (exit 1). Error: Unknown feature flag: sleep_tool` in red, in full, and stores nothing.
- **Settings.** `tattle-ax` reaches only the panel. Walk the app's `AXWindows` whose subrole
  is not `AXSystemDialog`, after `$V tab Network` and `$V ax press "Settings…"`. The `AXPopUpButton` reads `Claude Code` and the command field holds the current
  flags. Put another command's text in the row with the app quit, and relaunch: the row
  keeps it and the picker reads `Custom`. Setting the field's `AXValue` returns success but does
  not reach SwiftUI's binding, so the row is what to write. The footnote says `The command must
  work from a login shell`. Under the heading `Last prompt sent` the window holds `Nothing has
  been sent.` until the launch's first `Explain`, then the last prompt whole, as one static
  text that equals the file the provider recorded. It is below the part of the form shown
  when the window opens: the page button of the window's own scroll bar, the last
  `AXIncrementPage` in the tree, brings it into view for a capture; `AXScrollToVisible` on the
  heading returns success and moves nothing.

## Gotchas

- The answer's row ignores a press for the double-click interval (half a second unless the
  user changed it) after its buttons change: when an answer shows, and after `Forget…`,
  `Cancel`, `Confirm` and `Forget answer`. `ax wait` returns as soon as the label is there,
  so `sleep 1` before the next press in that row. A press sent sooner reports `pressed` and
  changes nothing.
- A database from before `why` and `care` has no columns for them. The shipped rules load
  all the same, since they are read from the app and not from the database, but the copy
  cannot write: `Explain` and `Confirm` fail with `no column named why`. Doctor still reads `ok`, since it
  checks migration names only. Launch with `--fresh`. The provider is read at launch, so to give the fresh
  database one, write `provider.command` during the run, `cleanup`, put the run's
  `fresh-data` in place of the data folder, and launch again.
- Three answers proven 2026-11-12 on the development Mac, dev copy at `3240fc4`, run
  `2026-11-12T103328`: the shipped rule, a switched-off and a running startup item, a process
  group, a member whose parent is launchd, and the fake provider's answer, with the prompt's
  contract asking for risk before `care`. A connection and its app page before any answer were
  proven 2026-11-11 in run `2026-11-11T160557`, on code these changes left alone there.

- Run each journey in one Bash call, from `$V tab` to the last read: between calls the
  panel has often closed (what closes it: [panel](panel.md)).
- A connection to this Mac's own LAN address is closed after about a minute (seen
  2026-10-27, cause unknown): open it in the same call that presses `Explain`.
- Copies of `/bin/sleep` and `/usr/bin/nc` are killed at launch (exit 137); build your own
  listener for the Ports impostor.
- A Network row shared by the real daemon and an impostor (a group merged by name) needs
  the real `mDNSResponder` to hold a connection at the same time. Its connections last 1
  to 2 s, and a 9-minute wait on 2026-10-27 never caught one: that case rests on the
  unit test.
- Startup reads its items once; going back to the tab does not read them again. Press
  `Refresh` after changing a plist, once the list is in: until the tab's first reading lands
  there is no button ([startup](./startup.md), Gotchas).
- A closed connection stays in its row as `closing` for about 30 s after its listener has
  gone (33 s measured), and the row counts it until then.
- A refused command cannot be driven in the app: both private calls work on every macOS here.
  `testARefusedCommandNeverRunsAndLeavesNoChild` covers the refusal on a suspended child.
- A kill can do nothing to a child that was started suspended: it wakes the child's thread
  and does not resume the child, and one that arrives before the thread has gone to sleep for
  the suspension leaves it asleep with the kill pending (read in the kernel's source, not
  traced). In a bare program on Apple silicon, macOS 26.7.2, under load: 28 of 400,000 kills
  sent as `posix_spawn` returned did nothing, none of 200,000 sent 0.5 ms later, and a second
  kill ended each. `ShellProvider.end` sends the kill every 10 ms until the child is reaped
  (400,000 of 400,000 in the same program, eight kills at most);
  `testAKillThatDoesNothingIsSentAgain` drops the first kill.
- Over plain ssh, `claude` reads `Not logged in` on the test Mac (seen 2026-11-08; inferred: the login
  keychain is not open to that session). `hc exec --on <test-mac>` and the test Mac's GUI session are
  signed in.
- To see what the CLI sends, set `ANTHROPIC_BASE_URL` to a local relay that writes the request
  body and never the headers (they hold the token). A relay that answers 400 sends nothing on.
- A file in Documents, Desktop or Downloads makes macOS ask (`"TattleDev" would like to access
  files in your Documents folder`) the first time an answer is stored or looked up for it,
  and the detail waits for the reply. Nothing is read just by opening a detail with no answer
  kept for that file. Seen 2026-11-08 on the test Mac, run `2026-11-08T123311`; `tccutil reset
  SystemPolicyDocumentsFolder <bundle id>` puts it back.
  A copy with Full Disk Access is not asked, so declining the prompt cannot be driven on
  it: on the development Mac, run `2026-12-23T202252`, `Explain` on `/bin/sh
  ~/Documents/<a folder>/job.sh` showed the answer within a second with `Confirm`, stored it
  as `script:<path>:sha256:<hash>`, and macOS's log had the copy's request granted as
  `kTCCServiceSystemPolicyAllFiles`. Declining rests on
  `testAFileThatCannotBeReadKeepsNoAnswer`.
- Proven 2026-10-27, run `2026-10-27T105938` (release build): shipped rule, Apple gate,
  ask and redaction.
- Shipped rule proven again 2026-11-07 on the test Mac (macOS 26.7.1, where Apple's binaries are
  signed `macOS Software Signing`), dev copy at `2e8cf87`, run `2026-11-07T180918`: the
  `5353, mDNSResponder` detail has `Signed by Apple` and the rule; again at `9b989de`, run
  `2026-11-07T195705`.
- An answer going with its code, and one nothing can keep, proven 2026-11-08 on the test Mac, dev
  copy at `8d52901`, run `2026-11-08T104732`, copied to `build/verify/runs/test-mac-2026-11-08/`.
- The `claude` rule proven 2026-11-08 on the development Mac, where a real session runs,
  dev copy at `8d52901`: the script under the name in run `2026-11-08T104814`, Anthropic's
  program in run `2026-11-08T105317`.
- One version of the code, a file that cannot be read and a host's prompt proven 2026-11-08 on
  the test Mac, dev copy at `5c51a9e`, run `2026-11-08T122412`; a launch item through a wrapper in run
  `2026-11-08T122957`; an unkept answer going with its code in run `2026-11-08T123157`. All
  copied to `build/verify/runs/test-mac-2026-11-08/`.
- A program replaced under its old date, one of Apple's programs by its line and a line that
  does not say where its code is proven 2026-11-08 on the test Mac, dev copy at `b35ef02`, run
  `2026-11-08T141229`, copied to `build/verify/runs/test-mac-2026-11-08/`.
- The command holding none of Tattle's grants and the `~/.zshrc` line in Settings proven
  2026-11-08 on the development Mac, where the dev copy has Full Disk Access: before the fix at
  `f74dca4`, run `2026-11-08T170503`; after it at `45c35c4`, run `2026-11-08T170728`.
- The Claude Code preset proven 2026-11-08 on the test Mac, dev copy at `45c35c4`: one real request
  in run `2026-11-08T170858`, Settings in run `2026-11-08T171037`, both copied to
  `build/verify/runs/test-mac-2026-11-08/`. Packet capture is off there, so the row was the
  connection's address.
- The suspended start and a one-shot migration of an earlier Claude Code preset, since
  removed (`9628b59`), proven 2026-11-08 on the development Mac,
  signed dev copy at `a6d4f50`, on a database holding the earlier preset: the migrated row,
  Settings and one real request in run `2026-11-08T174405`; the same text staying after a
  relaunch in run `2026-11-08T174445`; the command charged to `/bin/zsh` and refused the
  protected folder, with Startup listing login items, in run `2026-11-08T174453`.
- What the prompt keeps back proven 2026-11-08 at `7eed11c`: a process's title and capitals, the
  login and the Mac's name as a label's author, a script named for its author, another account's
  folder, a mounted disk's name and edited instructions on the test Mac, run `2026-11-08T185357`; a
  `users/` folder inside a path and the default instructions in run `2026-11-08T185610`, both
  copied to `build/verify/runs/test-mac-2026-11-08/`; a one-letter login and the apostrophe on the
  development Mac, the only one with either, run `2026-11-08T185833`. A host's whole-name rule, a
  tailnet name, an address spelled with hyphens and a public bound address rest on unit tests:
  `connect` reaches only its approved hosts, and neither Mac holds a public address.
- What the prompt leaves out and forgetting an answer proven 2026-11-20 on the test Mac, dev
  copy at the commit titled `fix(explain): put Forget… after Ask again and Confirm`, the
  three runs copied to `build/verify/runs/test-mac-2026-11-20/`.
  Run `2026-11-20T002532`, a titled process: the row and the detail kept the title, the
  prompt's key and `Process` read `postgres`, and the stored pattern was `postgres`; then
  `Confirm`, `Forget…`, `Cancel` (the row still stored), `Forget…`, `Forget answer` (`No
  explanation yet.`, no row) and `Explain` again (a new unconfirmed row; that build still
  had `Forget…` after `Ask again` and `Confirm`). In the same run, a startup item's program, watched
  path and plist, an email address in a label and a 600-letter label. Run
  `2026-11-20T002406`, a first contact: its row read `No name seen`, then `Model answer,
  confirmed by you` after `Confirm` and `Back`, then `No name seen` again after `Forget
  answer` and `Back`, with no row left. Packet capture was off there, so the row and the key
  were the address. Run `2026-11-20T002657`: a titled process's Network row and its detail
  kept the title, the prompt's key and the stored pattern read `postgres`, and the process's
  Processes detail showed that answer; a watched disk and account under the home read `when
  <home>/Volumes/<volume>, <home>/Users/<other-user> change`; and an item with 16,000
  watched paths was answered 3.3 s after `Explain`. A titled parent's `Parent`, a titled
  listener's key, another account's folder, a disk's, the hourly deletion of expired answers
  and an answer that was not kept standing in for the unconfirmed one asked again rest on
  unit tests; for the last, no row there carries a name under a search domain.
- The answer's row with `Forget…` at the left, and a press straight after its buttons
  change, proven 2026-11-20 on the test Mac, dev copy at the commit titled `perf(explain):
  write a value out once when replacing its private IPv4 addresses, not once for each`,
  both runs copied to `build/verify/runs/test-mac-2026-11-20/`, on a startup item. Run
  `2026-11-20T014140`:
  with no pause before it, `Confirm` pressed as soon as the answer showed, `Forget answer`
  after `Forget…` (on the unconfirmed answer and on the confirmed one) and `Explain` after
  `Forget answer` each left the stored answer and the prompts sent as they were. After a
  second's pause `Cancel`, `Confirm` and `Forget answer` acted. The run holds a screenshot
  of the row's four states: unconfirmed, confirmed, and each with `Forget…` pressed once.
  Run `2026-11-20T014841`: the press on `Confirm`, 0.4 s after the one on `Explain`,
  reported `pressed` and confirmed nothing; after a second's pause it confirmed.
- A watched path with a repeated slash, and the row's presses timed by the Mac's uptime,
  proven 2026-11-20 on the test Mac, dev copy at the commit titled `fix(explain): drop a
  path's "." parts, and ask the text passes whether a name stands inside a Users or Volumes
  folder, in the path as written and as the file system reads it`, run `2026-11-20T033016`,
  copied to `build/verify/runs/test-mac-2026-11-20/`. A startup item watching `~/mnt//Volumes/<a
  name>`, `~/dev//Users/<a name>`, `~/Volumes/./<a name>/` and `~/dev/api/users/server` read
  `when <home>/<folders>/Volumes/<volume>, <home>/<folders>/Users/<other-user>,
  <home>/Volumes/<volume>, <home>/<folders>/server change`. With no pause before it,
  `Confirm` as the answer showed, `Forget answer` 0.2 s after `Forget…` and `Explain` 0.2 s
  after `No explanation yet.` showed each left the stored answer and the prompts sent as
  they were; after a second's pause `Confirm` and `Forget answer` acted. A press timed before the change
  rests on the unit test (`testAPressStraightAfterTheRowsButtonsChangeDoesNotCount`).
- A host's prompt with where its name is from proven 2026-11-22 on the development Mac,
  where the broker serves the dev copy, at the commit titled `docs(verify): name the builds
  of three Explain proofs by their commits' titles`, run `2026-11-22T180711`: on a `connect
  named` connection the detail read `Name from`, `what the program asked for in its HTTP
  request`, and the recorded prompt's key was `example.com` and its `facts` `Address`,
  `Protocol`, `Reach`, `Since` and `Name from` with those words.
- A host name only the network resolves (`.local`, a search domain, no dot) going out as
  `<private-host>` and keeping no answer rests on unit tests
  (`testAHostNameOnlyThisNetworkResolvesIsReplaced`,
  `testAPrivateLookingHostAtAPublicAddressDoesNotGoOutAndItsAnswerIsNotKept`): the sniffer
  names no local-network destination, and `connect` reaches only its approved hosts, so no
  row in the app carries such a name.
- Rows another process wrote proven 2026-11-15 on the test Mac, for processes and ports:
  planted `builtin`, `user`, pattern and unreadable rows answered for nothing, only an exact
  `llm` row answered, the shipped rules showed after the rule table was dropped, `Explain` and
  `Confirm` worked and failed with `no such table: rule` after the drop, and a fresh database
  held no shipped row and no `seed.*` key. The host rows were not run in the app, since a named
  connection there waits for the test Mac's password, and rest on unit tests: the relay and
  cover kinds (`testAPlantedHostRowDoesNotMakeADestinationReadRelayed`) and
  `mask.icloud.com` with an unreadable row
  (`testAPlantedRowThatCannotBeReadDoesNotUnmakeARelay`), in `PlantedRuleTests`.
- The shared path and host rules proven 2026-11-08 on the test Mac at `62938d8`, run
  `2026-11-08T201245`, its prompts copied with it to `build/verify/runs/test-mac-2026-11-08/`: the
  firmlink, an unmounted disk, a mounted disk named for the login, a project's `users/<login>`
  folder, a disk's name in a title, the domain endings, script extensions and edited
  instructions. A numbered login item id, a host's edges next to `_` and a mounted disk's name
  before a period rest on unit tests: no login item without a bundle id is at hand, `connect`
  reaches only its approved hosts, and a plist's `Runs` puts text after the path. Every input
  from the two adversarial reviews is pinned in `testEveryInputFromBothReviews`.
- A script's facts name its interpreter, not its own path (`Runs with: bash (/bin/bash)`), so a
  folder name in a script's path cannot be read from a process's prompt: use a plist's `Runs`.
- A command that leaves its own process group proven 2026-11-15 on the test Mac, on the commits up
  to `7d20a02` before they were rebased: a custom command
  `exec perl -MPOSIX -e 'POSIX::setpgid(0, getpgrp(getppid())); sleep 600'` ended at the 120 s
  timeout and its process was gone. A tailnet name with an underscore label cannot be seen in
  the panel and rests on `testATailnetNameIsReplaced`.
- The fixes of December 2026 proven 2026-12-23 on the development Mac, dev copy at the commit
  titled `fix(identify): read a bun, deno, dotnet or lua process whose line starts with a title
  as the program, and deno's --import as taking a value`, with the fake provider behind a
  `sleep` whose length a file sets, so one command serves every case: `sleep $(cat <file>);
  <fake-provider> <folder>`. Runs `2026-12-23T165529`, `2026-12-23T172248` and
  `2026-12-23T173107`.
  - A host's prompt: on a `connect named` connection its `facts` were `Address`, `Reach` and
    `Name from`, with no `Protocol` or `Since`.
  - Back and reopen: `Explain` with an 8 s provider on a program of the run's own, `Back`, the
    row again. The busy mark showed before and after, one prompt was recorded, and the answer
    showed when it came.
  - `Confirm` during `Ask again`, 8 s provider: `Confirm` was dimmed beside the busy mark, a
    press on it left the answer unconfirmed, and once the new answer came a press confirmed
    it.
  - An unkept answer going with its process: a launch agent running `/bin/sh -c` with a
    connection, row `sh, 1 to the internet · unnamed code`. `Explain` showed the answer with
    `Ask again` alone and stored nothing. With that agent booted out and another `/bin/sh -c`
    started, the detail, still open, read `No explanation yet.` three seconds later.
  - `Quit` during `Explain`, 30 s provider: before it the provider's shell and its `sleep` ran
    under the copy and a `tattle-explain-<id>` folder was in the temporary folder; a second
    after `Quit` the copy, both processes and the folder were gone and no prompt was recorded.
  - A shell line that starts with a file's path: a plist in `~/Library/LaunchAgents`, not
    loaded, running `/bin/sh -c <dir>/job.sh`. `Explain`, `Confirm`; the identity is
    `command:<hash>:sha256:<the file's hash>`. A line appended to the file, `Refresh`: `No
    explanation yet.`; the file put back: `Model answer, confirmed by you`.
  - Two more paths in a startup item's prompt: plists, not loaded, running
    `/System/Volumes/Data/Volumes/Spare Disk/Client/bin/tool run` and
    `/Applications/../Users/someone/dev/acme/tool run`. The panel showed each whole; `Runs` in
    the prompts read `/System/Volumes/Data/Volumes/<volume>/<folders>/tool (1 argument, not
    sent)` and `/Users/<other-user>/<folders>/tool (1 argument, not sent)`.
  - Settings: with a command of the run's own the picker read `Custom`. `Codex` put its
    command in the field and in the stored row; `Custom` after it left the picker on `Custom`
    and the command as it was; the same after `Claude Code`. The picker's menu opens to the
    accessibility API only while the copy is the active app.
- Proven 2026-12-23 on the development Mac, dev copy at the commit titled `docs(broker): say
  how long a caller waits behind interrupted checks, and that behind three it times out`, run
  `2026-12-23T202252`, with a provider of the run's own that records each prompt as the fake
  provider does and answers with the risk and confidence a file beside it names.
  - Settings' last prompt: after `Explain` on a `connect named` connection, the text under
    `Last prompt sent` equalled the recorded `prompt-0.txt`, all 2,695 characters, and after
    two more prompts it equalled the last, `prompt-2.txt` (`l28-settings.ax.txt`,
    `l28-settings-last-prompt.png`). In the launch before, with no provider saved, it read
    `Nothing has been sent.`
  - An answer that was not kept, at medium risk and medium confidence: a launch agent running
    `/bin/sh -c "while :; do sleep 5; done"`, row `sh, 2 processes · bash, unnamed code`.
    `Should I care` opened `Worth a look.`, the row had `Ask again` alone and nothing was
    stored. The provenance did not fit beside `Ask again`: it stood on two lines, `Model
    answer, unconfirmed · risk medium ·` and `confidence medium`, 237 points wide
    (`l133-answer-white.png`).
  - The Claude Code preset's request, read through a relay on this Mac that kept each body and
    answered 400: CLI 2.1.357, the preset's command with `{schema}` filled in as the app
    fills it, a recorded prompt on standard input. Every request's `system` held two blocks, a
    billing line and `You are a Claude agent, built on Anthropic's Claude Agent SDK.`, and none
    of Claude Code's own prompt. Each request also carried a message with the role `system`
    naming the folder the command ran in (in the app, the `tattle-explain-<id>` folder), the
    platform, the shell, the OS version, the model and the date, and before the prompt a
    reminder holding the account's email address (`l298-system-prompt.txt`).
- The fixes of the second round proven 2026-12-24 on the development Mac, dev copy at
  the commit titled `fix(identify): read a node, perl, python, ruby or php process started with no arguments as reading its standard input, under a title too`, run `2026-12-24T124625`, with the fake provider and an empty data folder; five prompts
  were sent and answered, and a sixth was sent as the run was stopped.
  - A connection with no name: on a `connect garbage` connection the page read `No name
    the connection did not start with a TLS or HTTP handshake`, and the recorded prompt's
    `facts` held `Reach` alone (`r2-unnamed-explained`, `r2-prompt-unnamed.txt`).
  - A perl script under a title it set: the prompt's key was the title, its facts and the
    page held nothing of the agent's environment, and the answer showed with `Ask again`
    alone and was not stored (`r2-titled-perl-explained`, `r2-prompt-titled-perl.txt`).
  - A path that leaves an account by `..`: plists, not loaded, running
    `/Applications/../Users/someone/../../opt/tool run` and `/tmp/<home>/../../Users/someone/Client
    Acme/tool run`, the second through a folder whose own name is the home's placeholder.
    The panel showed each whole; `Runs` in the prompts read `/opt/tool (1 argument, not
    sent)` and `/Users/<other-user>/<folders>/tool (1 argument, not sent)`
    (`r2-prompt-dotdot.txt`, `r2-prompt-home-dotdot.txt`).
  - 16,000 watched paths under the home: the page opened 1.2 s after the row was pressed and
    the answer showed 0.5 s after `Explain`; the prompt's `When` was the first paths, cut,
    and ` <cut>`, 3,350 bytes in all (`r2-prompt-watch16k.txt`). `Confirm` kept it.
  - Not run: `Quit` during `Explain`, an `Explain` answered while the panel is closed,
    the `v3-codex-preset-flags` migration on a saved command, the presets as Settings shows
    them, and a request to a real provider.
- A path that leaves an account or a disk by `..`, and a Codex that does not know a switch,
  proven 2026-12-24 on the development Mac, dev copy at the commit titled `perf(network): hold history changes for up to 30 seconds and write them together, on quit and sleep too, keep them for the next write when the database fails, and refresh last-seen every five minutes`, run
  `2026-12-24T233240`, with a provider of the run's own that passes to the fake one or fails as Codex does.
  - A plist, not loaded, running `/Users/<login>/../someone/x` and watching `/Volumes/Spare
    Disk/../Client NAS`: the panel showed both as written; the recorded prompt's `Runs` read
    `<home>/<folders>/x` and `When` `when /Volumes/<volume>/<folders>/<volume> changes`, and
    neither the login's path, `someone`, `Spare Disk` nor `Client NAS` was in it
    (`prompt-0.txt`, `explain-dotdot-after`). The program is not there, so the answer had `Ask
    again` alone and was not stored.
  - The Codex error: in red under `No explanation yet.`, whole, on three lines, with `Explain`
    beside it to try again; nothing stored (`explain-codex-after`).
