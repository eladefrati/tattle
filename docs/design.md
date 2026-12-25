# Tattle design

How Tattle is built. What it is for, who it serves and how it behaves is in the
[PRD](PRD.md); each decision that changed either is an [ADR](adr/).

## One engine, one question

Every surface runs the same pipeline on a different source:

1. **Observe**: collect raw items from the system.
2. **Identify**: attach deterministic facts: process, responsible app, code signer.
3. **Explain**: match the item against the knowledge base; if nothing matches and the user
   clicks, ask the LLM and keep the answer.

## Sources

### Network

- The socket table with owning pid, for all users, without root, from the same `sysctl`
  (`net.inet.tcp.pcblist_n`, `net.inet.udp.pcblist_n`) that `netstat -anv` reads.
- Bytes in and out per interface, from `getifaddrs`, for the menu bar and the resources
  line. There are no per-process byte counts.
- A BPF sniffer that reads these and nothing else: this Mac's own TCP SYNs, which say that it
  opened a connection, and its SYN-ACKs, which say that a peer did; its DNS queries on port 53
  and the replies to them, to build an IP-to-name map from the replies that answer a query;
  the TLS ClientHello on TCP, for the Server Name Indication; the QUIC
  Initial packet, which carries the same ClientHello under a key derivable from the packet
  itself; and the Host header of a plaintext HTTP request. A name from the wire wins; the DNS map is a fallback
  ([ADR-0001](adr/0001-sniffer-coverage.md)). The namer holds a query until its reply
  comes or it is ten seconds old, and nothing of it past its next pass over its tables,
  about once a second; the capture's read buffer holds the packets last read, a query
  among them, until a later read overwrites them. A query is never shown, logged or stored
  ([ADR-0006](adr/0006-dns-replies-matched-to-queries.md)). When a capture opens and at
  each check of the interface, the sniffer reads the gateway's hardware address from the
  system's neighbour table: a frame from this Mac's hardware address to a broadcast or
  multicast one is not read as sent, since another host can send it, except where the
  gateway answers at such an address and everything sent past the link goes to one
  ([ADR-0006](adr/0006-dns-replies-matched-to-queries.md)). The sniffer gets its
  capture descriptor from the broker (Privileges).

### Processes

The process list and parent pids from the `KERN_PROC_ALL` `sysctl`; paths from
`proc_pidpath`; CPU time and memory for sorting from `proc_pid_rusage`, and from `/bin/ps`
for the processes that call will not describe; the working directory from `proc_pidinfo`.

Code signature via `SecCodeCopySigningInformation`: Apple, a Team ID with the organization
name read from the leaf certificate, or unsigned. Apple's signature reads as Apple's only on
a file where only macOS installs programs (the system volume's folders, `/Library/Apple`
and the two cryptexes Safari and WebKit run from, each only where it is root's, closed to
writing by others and flagged against being unlinked);
on a file anywhere else it reads as Apple's outside macOS, and its process is not part of
the macOS row. A universal file holds a program for each architecture, each with its own
signature, and `arch` or Rosetta runs the ones that are not this Mac's: the file names a
signer only when every one of them is validly that signer's (`kSecCSCheckAllArchitectures`),
and otherwise reads as an invalid signature. The check costs about what the reading costs,
once per version of the file: a millisecond for most universal files, a second for an
executable of 500 MB (macOS 26.7, Apple silicon). A program macOS closes to reading (`sudo`) has no signature Tattle can read:
on the root volume, mounted read-only, where only macOS puts a file, it reads as Apple's.
macOS opens what it reads with no time limit: a FIFO opened for reading waits for a writer,
and a device can hold an open or a read as long. So no signature is read where the path,
anything in the folder that holds a bundle's executable, a bundle's
`Contents/CodeResources` or its `_CodeSignature/CodeEntitlements` is a FIFO or a device,
through any link: that code reads as
unsigned, as code that cannot be opened does. Anything else there is opened at once or not at
all, a socket an app keeps beside its executable included, and changes no reading
(`SignatureCache`).

That look has limits. A FIFO beside a signed bundle's executable makes the bundle read as
unsigned, whether or not macOS would open it. A FIFO still holds a reading, which has no time
limit, when it is:

- put in one of those places between the look and the reading;
- a bundle's executable in a subfolder of `Contents/MacOS`;
- another file in the `_CodeSignature` of a bundle whose executable is a script or unsigned.

Of a framework only the entitlements were tried, and the app's other reads by path, such as
`Info.plist` and icons, were not examined for this.

The signature is read from the file at the process's path, so it counts for the process only
while that file is the code it runs. For a file that names a signer, outside those folders,
macOS is asked for the running code by pid (`SecCodeCopyGuestWithAttributes`) and to check it
against the file (`SecCodeCheckValidity`), once per process, running code and version of the
file. A file that names no signer and carries a code hash (ad hoc signed) is the process's
code when the kernel holds that hash for the process; where the hashes differ the same check
is made, since the process may run another slice of the file. Where the kernel holds no hash
for the process the file is taken as its code: that is so of unsigned code, which the
x86_64 slice of a universal file is when only the linker signed the file, in its arm64
slice. Two unsigned files have nothing to tell them apart by.
Where the lookup or the check fails, the file says nothing of the process, which shows
no signer and takes no identity for the knowledge base from it: a program that renamed a
signed file over its own path, and an app updated in place until it is started again. Its
row in Processes says it changed on disk since it started, where a deleted executable's says
it is no longer on disk. The row of an app that loses its signer for such a file says the
same, unless the bundle also holds a file its signer did not sign; a signature that was not
read, or read while the file or the process changed, says nothing. The check fails too for
code the kernel no longer holds as it was signed, such as a program that changed its own
code in memory, though its file is untouched: that row says nothing of the disk. What
says the running code is still the code last checked is the kernel's hash of it and its
code-signing status, read with `csops`, which is in libSystem and in no SDK header: it is
resolved at run time. Without it every reading makes the check, and a process on its way
out, which nothing then tells from one whose file is gone, shows no signer where it would
read as its file (`Identify/RunningCode.swift`).

A process that has ended runs nothing to check. Network reads what the kernel holds of an
owner's code with its line, while it runs, and a short-lived owner that has ended by the time
its signature is read is judged by that: unsigned code is not a file that names a signer, and
code whose hash the file holds in none of its slices is another file's, so a program that
renames a signed file over its own path, connects and exits has no signer. A process that
ends while it is checked is judged the same way, by what was read of it before the check.
With nothing seen of it, as in Processes and Ports for a process that ends between the table
and its signature, it reads as its file.

Helpers are attributed to their app by
walking the parent chain and by path containment (`Slack Helper (GPU)` lives inside
`Slack.app`). A service launchd started for an app has neither, so it is filed under the
"responsible process" macOS tracks for TCC, which only a private call reads
([ADR-0004](adr/0004-process-responsibility-private-calls.md)).

### Ports

Listening TCP and UDP sockets with owning pid, from the same `sysctl` as Network.

### Startup

`~/Library/LaunchAgents`, `/Library/LaunchAgents`, `/Library/LaunchDaemons`, `launchctl`
state for each, and the login-items database
(`/private/var/db/com.apple.backgroundtaskmanagement/BackgroundItems-v*.btm`), which needs
Full Disk Access ([ADR-0002](adr/0002-login-items-full-disk-access.md)), is undocumented,
and is a keyed archive with more than one schema version in the wild; it is decoded with a
generic record class in place of the private ones (`Startup/LoginItems.swift`).

## Panel

The panel is drawn on the system's glass (`Panel/PanelStyle.swift`): rows lie on the window,
text takes the system's label colours, the tabs have nothing behind them but a pill on the
selected one, and the readings have no box around them. Nothing is laid over the glass. In
Ports and Startup a line sets each group of rows apart from the one above, and a group's
title folds its rows away until the app quits; what a group holds is its title's tooltip
and accessibility value. Each list's summary is a few words at the
bottom of the panel, with the whole line as their tooltip and accessibility label. An error
from packet access stays above the Network list. So does a line that says why the connection
history is not being saved, until a write succeeds, or that it could not be read when
Tattle started, which stays until Tattle quits. A reading that failed in Network,
Processes or Ports leaves the older list on screen with a line at its top that says so and
gives the time it is from. Tooltips open a third of a second after the pointer comes to
rest (`NSInitialToolTipDelay`, set in `App/TattleApp.swift`).

Closing the panel keeps its views alive, so they read everything they show from one object
(`Panel/PanelState.swift`), which holds each reading as it was at the close until the panel
opens again. The observers behind it are private to it.

## Knowledge base

The seed knowledge base ships in the repo as JSON files, one per source. They are copied
into the app bundle and read from it into memory at every launch. None is read from the
database, which any process of the user can write: its rule table holds the model's answers,
and only those are read from it
([ADR-0005](adr/0005-shipped-rules-from-the-app.md)).

## LLM presets

The commands, and why each flag is there, are `ShellProvider.presets` in
`Sources/tattle/Explain/Provider.swift`.

## Privileges

The only privileged piece is packet access for the sniffer. `/dev/bpf*` stays root-only. A
descriptor broker, a small root launch daemon written in C, opens one BPF device read-only
on a request over XPC, binds it to the requested interface, returns the descriptor in the
reply, and keeps no descriptor. It answers only a sender that runs as the installing user,
carries Tattle's signature, and cannot be steered by another process of that user. The
checks, and how install verifies the build before root runs it, are in
[ADR-0003](adr/0003-bpf-descriptor-broker.md). Installing and removing it goes through the
standard macOS administrator password dialog. The Packet access screen shows the exact
plist first; the Startup tab's Remove does not. Everything else runs as the user: the socket table, the login-items database (with Full Disk Access),
signatures, and launch agents need no root on current macOS. There is no `sudo`.

## Storage

SQLite through GRDB: typed records and migrations. The tabs read in-memory `@Observable`
snapshots, not the database. Tables: `connection` (history), `rule` (the model's answers),
`setting`.

A transaction writes the whole of every page it changed, so history is not written at each
reading. The Network observer holds what readings and flow events change, in the order it came,
and writes it in one transaction 30 seconds after the first change. When the open connections were
last seen is written every five minutes. A normal quit, and the Mac going to sleep, write what is
held; a normal quit also writes when the open connections were last seen. A crash or a force quit
loses up to 30 seconds of history, and a connection open then can be recorded as ended up to five
minutes early.

A write is made whole or not at all, a damaged page aside. When the database itself fails
(another process holds it, the disk is full or cannot be read or written, the file cannot be
changed or opened) everything stays held, in order, and is tried again every 30 seconds with what
has come since. The line above the Network list says why, from the first write that fails until
one succeeds. A crash, or a quit that cannot write either, then loses everything since the last
write that succeeded. A write waits a quarter of a second for another process, since the main
actor waits with it and it is tried again; the last one, at quit, waits five seconds, as the
launch does. A change that fails for a reason of its own is left out and logged and the rest are
made; the line says so too when it was a connection's row. A damaged page is such a reason, but
SQLite commits nothing of a transaction that met one, so each change of that write is then made
in a transaction of its own. The hourly pruning waits as short, and until no write is left to be
tried again. Opening a row first ends one still open for the same socket, at its last-seen time,
so a close that was lost cannot end it with a later connection.

The write is made on the main actor, so what is held is written early at 256 changes, about three
for each connection that opens and closes. A write of 256 took 95 ms in the middle and 168 ms at
worst (debug build, Intel, other work running, a history of 1,000,000 rows, 20 writes); the time
grows with the number of changes. One reading's changes are written together however many.

While writes fail, up to 4,096 changes are kept, some 20 minutes of 85,000 connections a day.
When there are more the write is tried again without waiting for its time, at most once a second,
and only if it fails again do the oldest go; the log says how many. One refresh of last-seen is
kept, the latest, since each covers every open connection. The write that succeeds at last makes
them all at once, 1.4 s for 4,096 in the same measurement, which is what the bound is for.

## Third-party data and licenses

| Data | Source | License | Handling |
|---|---|---|---|
| IP block owner (later) | iptoasn.com | PDDL 1.0 | not built yet; to be bundled |
| Domain category and owner | DuckDuckGo Tracker Radar | CC BY-NC-SA 4.0 | separate file under its own license, shipped with no rules; the app runs without it; non-commercial forks only |
| MAC vendor (later) | IEEE OUI registry | no copyright asserted | bundled |
| Apple hosts | Apple, "Use Apple products on enterprise networks" (support.apple.com/101555) | Apple copyright | the seed file ships with no rules; facts to be transcribed into it, with the source URL and transcription date; partial and enterprise-oriented, re-checked each macOS release |
| App intent (later) | `InternetAccessPolicy.plist` in app bundles | app's own | not built yet; to be read from disk at runtime, only from validly signed bundles; rare (2 of 63 apps on the development machine) |

The app is MIT. The knowledge base is split-licensed by source file so the ShareAlike data
never contaminates the rest.

## Stack

Swift, SwiftUI `MenuBarExtra`, macOS 26 or later. Swift Package Manager with a Makefile target
(`make app`) that assembles the app bundle (Info.plist with `LSUIElement`) and signs it and the broker with
the hardened runtime: with the first Apple Development identity in the keychain, or ad hoc
without one; no Xcode project
unless something forces one. GitHub Actions on `macos-latest` runs the tests and `make app`
on every push to `main` and every pull request.

The version and build number are committed in `Resources/Info.plist`; each build records its
commit, shown in Settings as `<version> (<commit>)`. Pushing a `v<version>` tag starts the release workflow.

The app icon is an eye, drawn in `Resources/AppIcon.svg`. `make icon` redraws
`Resources/AppIcon.icns` from it with `sips` and `iconutil`; the `.icns` is committed, so a
build does not depend on either. The menu bar item shows the same eye in one colour, drawn
in code (`MenuBarGlyph`) as a template image, and struck through when Tattle failed to start.
