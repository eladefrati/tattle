# Version in Settings

Settings' last row, `Version`, shows `<version> (<commit>)`: the version committed in
`Resources/Info.plist` and the commit `make app` recorded when it built the copy, with
`-dirty` when the tree had changes, untracked files included. A build from a source archive
(GitHub's Download ZIP) records the commit the archive was packed from, and never `-dirty`.

## Sub-features

- `ver-label`: `<version> (<commit>)`, as `2026.1.1 (abc1234)`.
- `ver-dirty`: `-dirty` after the commit when the build's tree had a changed or untracked file.
- `ver-none`: a version of another form than `YYYY.M.N`, such as the placeholder `0.0.0`,
  reads as none, and the row shows the commit alone.

## How to get to it (user POV)

- Click the eye, then `Settings…`; the row is at the bottom of the window.

## Driving it with tattle-verify

Preconditions:

- Open run; doctor all `ok`. Packet access is not needed.

- **Read.** `$V tab Network`, `$V ax press "Settings…"`. `tattle-ax` reaches only the panel:
  walk the app's `AXWindows` whose subrole is not `AXSystemDialog`, as for Settings in
  [explain](./explain.md). The static text `Version` is followed by one holding the label.
  Compare it with `plutil -p build/TattleDev.app/Contents/Info.plist` (`CFBundleShortVersionString`,
  `TattleSourceCommit`) and `git rev-parse --short HEAD`.
- **Each state is its own launch**, since `launch` builds the copy: the tree as committed;
  with an untracked file at the repo root; with `CFBundleShortVersionString` and
  `CFBundleVersion` set to a release's numbers in `Resources/Info.plist`, uncommitted. Put the
  tree back afterwards, and check `git status` is empty after a clean build: the build itself
  never makes the tree dirty.

## Gotchas

- The row is below the part of Settings' form shown when the window opens, so a screenshot
  of the window does not show it; the accessibility text is the evidence.
- On the test Mac, the first two launches after `Resources/Info.plist`'s numbers changed failed
  with `has no menu bar item` (runs `2026-11-28T211405` and `2026-11-28T211429`). A plain
  `open` of the same build then showed the item within a second, and the next `launch`
  worked. Cause not known.
- Proven 2026-11-28 on the test Mac, dev copy at the commit that became `1637f82`, whose app
  code is the same, runs in `test-mac-2026-11-28/`. `<commit>` is the built commit's short hash:
  as committed, `<commit>` (run `2026-11-28T211334`, the placeholder `0.0.0` read as none,
  `git status` empty after the build); with an untracked file, `<commit>-dirty` (run
  `2026-11-28T211350`); with `2026.11.23` and build number `1` in `Info.plist`,
  `2026.11.23 (<commit>-dirty)` (run `2026-11-28T211531`).
- A source archive proven 2026-12-23 on the development Mac: `git archive` of the commit
  titled `fix(identify): read a bun, deno, dotnet or lua process whose line starts with a title
  as the program, and deno's --import as taking a value`, unpacked in a folder outside any
  repo, and `make dev-app` there. Its `Info.plist` held that commit as `TattleSourceCommit`,
  and Settings read `2026.12.1 (<commit>)`, with no `-dirty`. The helper needs a git checkout,
  so the copy was opened by hand and driven with the accessibility tool by its pid; the
  window's text is in `build/verify/prove-2026-12-23/archive-settings.ax.txt`. `make app`
  there would build the release's bundle id, which runs on the release copy's data.
