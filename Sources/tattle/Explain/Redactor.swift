import Foundation
import SystemConfiguration

/// Replaces what would identify this Mac or its user before a prompt leaves the machine:
/// the home path, the username, private and local IP addresses, the machine's names,
/// Tailscale names, which identify the account, other accounts' folders, disk names,
/// email addresses and host names only this network resolves.
struct Redactor: Sendable {
    /// What a text is. An item's key and facts share one, so the same rules apply to both.
    enum Context {
        case host
        /// A process or a listening port.
        case program
        case launchItem
        /// Prompt instructions the user has edited.
        case instructions

        init(_ kind: Rule.Kind) {
            switch kind {
            case .host: self = .host
            case .process, .port: self = .program
            case .launchItem: self = .launchItem
            }
        }
    }

    var home: String
    var username: String
    var machineNames: [String]
    /// The mounted disks' names, which can hold spaces and brackets.
    var volumeNames: [String] = []
    /// The network's search domains: a host under one is a name this network gave.
    var searchDomains: [String] = []

    /// The machine's names come from the dynamic store and the kernel, never from a name
    /// lookup: macOS holds an app's reverse lookups of its own addresses, loopback included,
    /// behind the Local Network alert, and unanswered they fail after 35 s (measured on
    /// the test Mac, 2026-10-28). Host.current() makes those lookups.
    static var current: Redactor {
        var buffer = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        let hostName = gethostname(&buffer, buffer.count) == 0 ? String(cString: buffer) : nil
        let domains = SystemDNS.current.domains
        return Redactor(
            home: NSHomeDirectory(),
            username: NSUserName(),
            machineNames: machineNames(
                computerName: SCDynamicStoreCopyComputerName(nil, nil) as String?,
                localHostName: SCDynamicStoreCopyLocalHostName(nil) as String?,
                hostName: hostName, domains: domains),
            volumeNames: (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? [],
            searchDomains: domains)
    }

    /// The computer name, the Bonjour name bare and with .local, the hostname, and each host
    /// label under every search domain, which is how Tailscale and the router's DHCP name
    /// this Mac.
    ///
    /// Not covered: a name the router invents and no search domain carries, Tailscale's suffix for a name another device
    /// already has (`-1`), and a rename in Tailscale's admin console.
    static func machineNames(computerName: String?, localHostName: String?, hostName: String?, domains: [String]) -> [String] {
        let bare = [computerName, localHostName, localHostName.map { $0 + ".local" }, hostName].compactMap { $0 }
        let labels = [localHostName, hostName.map(firstLabel), computerName.map(tailscaleLabel)].compactMap { $0 }
        let names = bare + labels.flatMap { label in domains.map { label + "." + $0 } }
        var seen = Set<String>()
        return names.filter { name in
            let first = firstLabel(name).lowercased()
            return first != "" && first != "localhost" && seen.insert(name.lowercased()).inserted
        }
    }

    /// The label Tailscale's MagicDNS gives this Mac, which it takes from the computer name,
    /// not the local host name: its HostName is the computer name (measured on this Mac,
    /// 2026-10-28). A port of SanitizeHostname in tailscale/tailscale util/dnsname/dnsname.go,
    /// byte for byte, so a curly apostrophe vanishes.
    static func tailscaleLabel(_ computerName: String) -> String {
        var name = Array(computerName.utf8)
        for suffix in [".local", ".localdomain", ".lan"].map({ Array($0.utf8) }) where name.suffix(suffix.count).elementsEqual(suffix) {
            name.removeLast(suffix.count)
        }
        let upper = UInt8(ascii: "A")...UInt8(ascii: "Z")
        func isAlphanumeric(_ byte: UInt8) -> Bool {
            upper.contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
        }
        var label = name.prefix(63)
        while let byte = label.first, !isAlphanumeric(byte) { label.removeFirst() }
        while let byte = label.last, !isAlphanumeric(byte) { label.removeLast() }
        let dashes = Set("- .@_".utf8)
        let bytes = label.compactMap { byte -> UInt8? in
            if upper.contains(byte) { return byte + 32 }
            if isAlphanumeric(byte) { return byte }
            return dashes.contains(byte) ? UInt8(ascii: "-") : nil
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func firstLabel(_ name: String) -> String {
        String(name.prefix { $0 != "." })
    }

    /// Where an absolute path begins, for every pass that reads one: not inside a longer word
    /// or path, or straight after a disk's root, as in "/System/Volumes/Data/Users/x". A disk's
    /// name holds no slash and at most 255 characters.
    private static let pathStart = "(?:" + afterMark + "|(?<=/Volumes/[^/\\n]{1,255}))"
    private static let afterMark = "(?<![\\w.-])"

    /// `path` where an absolute path begins. Told first by what stands ahead: looking back for a
    /// disk's root tries every length a name can have, which at each character of a long text
    /// is nearly all the time a pass takes.
    private static func atPathStart(_ path: String) -> String {
        "(?=" + path + ")" + pathStart + path
    }

    /// A folder's or disk's name, and where one ends. A dot belongs to the name only with more
    /// of it after, so a sentence's period stays.
    private static let pathName = "[\\w.~@+%-]*[\\w~@+%-]"
    private static let pathEnd = "(?![\\w~@+%-]|\\.[\\w~@+%-])"

    /// A name that is all of a host, for every pass that reads one: no label, "_" or "-" joins
    /// it on either side. A dot that ends a sentence joins nothing.
    private static func wholeHost(_ name: String) -> String {
        "(?<![\\w.-])" + name + "(?![\\w-]|\\.[\\w-])"
    }

    /// An item's key as a prompt carries it. A startup item with no label is known by its
    /// plist's path, which is cut as a path. A host with no dot is a name only this network
    /// resolves; only the key is read so, since in a fact's text the same letters are a word.
    func redact(key: String, of kind: Rule.Kind) -> String {
        let sent = redact([kind == .launchItem && key.hasPrefix("/") ? .path(key) : .text(key)], as: Context(kind))
        let isBareName = !key.isEmpty && !key.contains(".") && !key.contains(":")
        return kind == .host && isBareName && sent == key ? "<private-host>" : sent
    }

    /// A value in parts as a prompt carries it: each path cut where it stands, then the whole
    /// redacted as any text.
    func redact(_ parts: [Fact.Part], as context: Context) -> String {
        // A path that was cut holds no name its ".." leads to, which its text alone would not
        // show. There ".." is written as a longer run of dots than any in the value: every pass
        // reads one as it reads the other. A value with a long run of its own is read as text, so
        // that it cannot make each ".." long.
        var dots = 0, longest = 2
        for byte in parts.lazy.flatMap(\.text.utf8) {
            dots = byte == UInt8(ascii: ".") ? dots + 1 : 0
            longest = max(longest, dots)
        }
        let up = longest < 16 ? String(repeating: ".", count: longest + 1) : ".."
        let text = parts.map { part in
            guard case .path(let path) = part, path.hasPrefix("/") else { return part.text }
            let sent = cut(path: path)
            guard sent.range(of: "/..", options: .literal) != nil else { return sent }
            return sent.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
                .map { $0.elementsEqual("..".utf8) ? up[...] : Substring($0) }.joined(separator: "/")
        }
        return redact(text.joined(), as: context, up: up).replacingOccurrences(of: up, with: "..")
    }

    /// macOS's own folders in a home folder, and in its Library: the same on every Mac.
    private static let homeFolders: Set<String> = [
        "Applications", "Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", "Public",
    ]
    private static let libraryFolders: Set<String> = [
        "Application Scripts", "Application Support", "Caches", "CloudStorage", "Containers", "Group Containers",
        "LaunchAgents", "Logs", "Mobile Documents", "Preferences", "Services",
    ]

    /// A whole path as a prompt carries it. Under a home folder, another account's or another
    /// disk, the folders are the user's own words (a client, a project, a cloud drive named
    /// with an email address): the path goes out as its root, macOS's own folders at its start
    /// and its last part, "<home>/Library/Application Support/<folders>/tool". Any other path
    /// is where software is installed and goes out whole.
    ///
    /// The path's parts are the file system's: a repeated or a trailing slash and a "." part
    /// name nothing. A path with a ".." part is cut as it is written, with ".." as a folder's
    /// name. One that would go out whole so is cut as where it leads:
    /// "/Applications/../Users/other/dev/x" is in an account, and one that leaves an account
    /// again for where software is installed goes out without the folders it went through.
    /// The last part of one cut as it is written is replaced where the path leads to an account,
    /// a disk or the home: "/Users/username/../other".
    func cut(path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        let parts = Self.parts(of: path)
        if let cut = cut(path, readAs: parts) {
            guard parts.contains(".."), let last = parts.last, cut.hasSuffix("/" + last), let name = nameLed(to: Self.follow(parts)) else { return cut }
            return cut.dropLast(last.count) + name
        }
        guard parts.contains("..") else { return path }
        var wasPersonal = false
        let followed = Self.follow(parts) { left in wasPersonal = wasPersonal || isPersonal(left) }
        if let cut = cut(path, readAs: followed) {
            // As it is written, a home that stands further in is still the home to the passes.
            let homeFolders = home.split(separator: "/")
            guard let last = followed.last, !homeFolders.isEmpty, followed.count >= homeFolders.count, cut.hasSuffix("/" + last),
                  zip(followed.suffix(homeFolders.count), homeFolders).allSatisfy(Self.isSame) else { return cut }
            return cut.dropLast(last.count) + "<user>"
        }
        guard wasPersonal else { return path }
        // The passes over text read a name by what is written before it, which is gone once the
        // path is followed: they read the path first. A folder whose own name holds the home's
        // placeholder is no home: it is written as a NUL, which no path holds, while the home is
        // looked for.
        let read = redactFolders(redactHome(path.replacingOccurrences(of: "<home>", with: "\0")))
        return ("/" + Self.follow(Self.parts(of: read), homeStays: true).joined(separator: "/")).replacingOccurrences(of: "\0", with: "<home>")
    }

    /// The placeholder for a path's last part where that is an account's, a disk's or the home's
    /// name. Those beside the home are accounts, wherever it is.
    private func nameLed(to parts: [Substring]) -> String? {
        guard let last = parts.last, last != ".." else { return nil }
        let parent = parts.dropLast().last.map { Self.anyCase($0) }
        let folder = "/" + parts.dropLast().map { $0 + "/" }.joined()
        func cut(_ name: Substring) -> String? { self.cut(folder + name, readAs: Self.parts(of: folder + name)) }
        let homeFolders = home.split(separator: "/")
        if let name = homeFolders.last, parent == homeFolders.dropLast().last.map({ Self.anyCase($0) }), cut(name)?.hasSuffix("<home>") == true {
            return Self.isSame(last, name) ? "<user>" : Self.isSame(last, "Shared") ? nil : Self.account
        }
        guard parent == "USERS" || parent == "VOLUMES" else { return nil }
        let sent = cut(last)
        return [Self.account, Self.disk].first { sent?.hasSuffix("/" + $0) == true }
    }

    private static func parts(of path: String) -> [Substring] {
        path.split(separator: "/").filter { $0 != "." }
    }

    /// The parts left of a path once each ".." is followed; nothing is above the top. `leaving`
    /// is given the folder each ".." leaves. In a path the passes over text have read
    /// (`homeStays`), the home's placeholder stands for several folders, so a ".." that leaves
    /// it stays, and so does one after that.
    private static func follow(_ parts: [Substring], homeStays: Bool = false, leaving: ([Substring]) -> Void = { _ in }) -> [Substring] {
        var followed: [Substring] = []
        for part in parts {
            guard part == ".." else { followed.append(part); continue }
            leaving(followed)
            if homeStays, let last = followed.last, last == ".." || last.contains("<home>") {
                followed.append(part)
            } else {
                _ = followed.popLast()
            }
        }
        return followed
    }

    /// Whether a path is under a home folder, another account's or another disk.
    private func isPersonal(_ parts: [Substring]) -> Bool {
        let homeParts = home.split(separator: "/")
        func isInHome(_ rest: ArraySlice<Substring>) -> Bool {
            !homeParts.isEmpty && rest.count >= homeParts.count && zip(rest, homeParts).allSatisfy(Self.isSame)
        }
        var rest = parts[...]
        if isInHome(rest) { return true }
        if rest.count >= 3, Self.isSame(rest[0], "System"), Self.isSame(rest[1], "Volumes") {
            rest = rest.dropFirst(3)
            if isInHome(rest) { return true }
        }
        guard rest.count >= 2, let first = rest.first else { return false }
        return Self.isSame(first, "Volumes") || Self.isSame(first, "Users")
    }

    /// One name for two folders, in any case, as APFS reads a path.
    private static func isSame(_ a: some StringProtocol, _ b: some StringProtocol) -> Bool {
        a.caseInsensitiveCompare(b) == .orderedSame
    }

    /// The path cut, read as going through `parts`, each one a piece of `path`. Nil where that
    /// is where software is installed.
    private func cut(_ path: String, readAs parts: [Substring]) -> String? {
        guard isPersonal(parts) else { return nil }
        let same = { (a: String, b: String) in Self.isSame(a, b) }
        let homeParts = home.split(separator: "/").map(String.init)
        let all = parts.map(String.init)
        var rest = all[...]
        // The path up to one of its parts, as it is written and as the file system reads it.
        func leads(to index: Int) -> [String] {
            [String(path[..<parts[index].startIndex]), "/" + all[..<index].map { $0 + "/" }.joined()]
        }
        // Whether the path goes on through the home folder, in any case, as APFS reads a path.
        func dropHome() -> Bool {
            guard !homeParts.isEmpty, rest.count >= homeParts.count, zip(rest, homeParts).allSatisfy(same) else { return false }
            rest = rest.dropFirst(homeParts.count)
            return true
        }
        var root = ""
        var isAccount = false
        if dropHome() {
            (root, isAccount) = ("<home>", true)
        } else {
            // A disk's root, then an account on it. The boot disk's own path keeps its name, and
            // every other disk is reached through it too ("/System/Volumes/Data/Volumes/x").
            if rest.count >= 3, same(rest[rest.startIndex], "System"), same(rest[rest.startIndex + 1], "Volumes") {
                // macOS's own name for the disk, unless the passes over text read another's there.
                root = "/System/Volumes/" + (nameRead(after: leads(to: rest.startIndex + 2)) ?? rest[rest.startIndex + 2])
                rest = rest.dropFirst(3)
            }
            var isHome = dropHome()
            if !isHome, rest.count >= 2, same(rest[rest.startIndex], "Volumes") {
                root += "/Volumes/<volume>"
                rest = rest.dropFirst(2)
                isHome = dropHome()
            }
            if isHome {
                (root, isAccount) = (root + "<home>", true)
            } else if rest.count >= 2, same(rest[rest.startIndex], "Users") {
                // /Users/Shared is no account, but what is in it is still the user's.
                root += same(rest[rest.startIndex + 1], "Shared") ? "/Users/Shared" : "/Users/<other-user>"
                rest = rest.dropFirst(2)
                isAccount = true
            }
        }
        var kept: [String] = []
        if isAccount, rest.count > 1, let first = rest.first, Self.homeFolders.contains(first) {
            kept.append(first)
            rest = rest.dropFirst()
            if first == "Library", rest.count > 1, let second = rest.first, Self.libraryFolders.contains(second) {
                kept.append(second)
                rest = rest.dropFirst()
            }
        }
        var tail = rest.count > 1 ? ["<folders>", rest[rest.endIndex - 1]] : Array(rest)
        // Straight inside a Users or a Volumes folder the last part is an account's or a
        // disk's name where the passes over text read one: when that folder stands straight
        // after the home, after a disk's own folder, or after a mark, which a second slash
        // is. The answer is the passes' own, about each way to read the path: with the home or
        // the disk where this found it, as it is written, which is how they would have met it,
        // and as the file system reads it. One yes replaces the part, whole and whatever it
        // holds. Inside any other folder of the name
        // ("api/users/server") the last part is the file's own name, and /Users/Shared is no
        // account.
        let isNamesFolder = all.count > 1 && ["USERS", "VOLUMES"].contains(Self.anyCase(all[all.count - 2]))
        if isNamesFolder, let last = rest.last {
            // The one that most often says yes first.
            let found = ["<home>", "<volume>"].filter(root.hasSuffix).map { _ in root + "/" + (kept + rest.dropLast()).map { $0 + "/" }.joined() }
            if let name = nameRead(after: found + leads(to: all.count - 1)), !(name == "<other-user>" && same(last, "Shared")) {
                // The root has taken the folder where it read it as a disk's or an account's name.
                let folder = rest.count > 1 ? (rest.count > 2 ? ["<folders>"] : []) + [rest[rest.endIndex - 2]] : []
                tail = folder + [name]
            }
        }
        return ([root] + kept + tail).joined(separator: "/")
    }

    /// Equal for any two names the passes match in any case, "ß" and "SS" too.
    private static func anyCase(_ name: some StringProtocol) -> String {
        name.lowercased().uppercased()
    }

    /// The placeholder the passes over text put for a name that stands straight after one of
    /// `leads`, each the start of a path up to a slash: an account's or a disk's, where they
    /// read one. The end of a lead nearly always tells, and the passes run only where it does
    /// not: whoever wrote a plist picks how many paths it watches.
    private func nameRead(after leads: [String]) -> String? {
        let homeFolder = home.split(separator: "/").last.map { Self.anyCase($0) }
        var asked: [String] = []
        for lead in leads where !asked.contains(lead) {
            asked.append(lead)
            switch endRead(of: lead, homeFolder: homeFolder) {
            case .name(let placeholder): return placeholder
            case .noName: continue
            case .unclear:
                let read = redactFolders(redactHome(lead) + "x")
                if let placeholder = ["<volume>", "<other-user>"].first(where: read.hasSuffix) { return placeholder }
            }
        }
        return nil
    }

    private enum EndRead {
        case name(String), noName, unclear
    }

    private static let mark = try! NSRegularExpression(pattern: afterMark)

    /// What the passes do with a name straight after `lead`, told from the lead's last folders.
    /// They replace one only inside a Volumes or a Users folder that starts a path. After a
    /// mark that folder does, whatever they replace before it: a placeholder ends in a mark
    /// too. After any other character it does in two cases. Where the home ends there, it is
    /// left to the passes. Where the folder it stands in is a disk's own, it is told here if
    /// the disk's name is short enough to stay within what the passes look back over with a
    /// placeholder in it, and no pass before could have replaced the Volumes folder the disk is
    /// in.
    private func endRead(of lead: String, homeFolder: String?) -> EndRead {
        // By scalars, as the passes read: a slash and an accent after it are one Character.
        let folders = lead.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).suffix(5).map { String($0) }
        guard folders.count >= 3, folders[folders.count - 1].isEmpty else { return .unclear }
        let name = Self.anyCase(folders[folders.count - 2])
        guard name == "VOLUMES" || name == "USERS" else { return .noName }
        let before = folders[folders.count - 3]
        if !home.isEmpty, homeFolder == nil || homeFolder == name || homeFolder == Self.anyCase(before) { return .unclear }
        let end = NSRange(location: (before as NSString).length, length: 0)
        if Self.mark.firstMatch(in: before, options: [.anchored, .withTransparentBounds], range: end) != nil {
            return .name(name == "VOLUMES" ? "<volume>" : "<other-user>")
        }
        guard folders.count >= 4, Self.anyCase(folders[folders.count - 4]) == "VOLUMES" else { return .noName }
        let disk = Self.anyCase(before)
        if !home.isEmpty, let homeFolder, homeFolder == "VOLUMES" || disk.unicodeScalars.starts(with: homeFolder.unicodeScalars) { return .unclear }
        guard folders.count == 5, Self.anyCase(folders[0]) != "VOLUMES", disk != "VOLUMES",
              (1...200).contains(before.unicodeScalars.count), !before.unicodeScalars.contains("\n") else { return .unclear }
        return .name(name == "VOLUMES" ? "<volume>" : "<other-user>")
    }

    func redact(_ text: String, as context: Context) -> String {
        redact(text, as: context, up: "..")
    }

    /// `up` is how a ".." is written in a path that was cut.
    private func redact(_ text: String, as context: Context, up: String) -> String {
        let captured = context != .instructions
        var out = text
        // Home path before username: the path contains the username.
        out = redactHome(out)
        // Before any name: a disk's or a folder's name can hold the login.
        if captured { out = redactFolders(out) }
        // Before the login: an address that starts with it would keep its domain.
        if captured { out = out.replacingOccurrences(of: Self.email, with: "<email>", options: .regularExpression) }
        out = redactMachineNames(out, in: context)
        // After the machine's names, so this Mac's own MagicDNS name reads as the machine. A
        // peer's is device.tailnet.ts.net, and the tailnet's name identifies the account. A
        // label can hold "_", which DNS allows outside host names.
        if captured {
            out = out.replacingOccurrences(
                of: Self.wholeHost("[a-z0-9_-]+(?:\\.[a-z0-9_-]+)*\\.ts\\.net"),
                with: "<tailnet-device>", options: [.regularExpression, .caseInsensitive])
        }
        if context == .host { out = redactPrivateHosts(out) }
        out = redactUsername(out, in: context)
        out = Self.redactAddresses(out, spelledWithHyphens: captured)
        // Last: it can only replace more than the passes before it did.
        return captured ? followed(out, up: up) : out
    }

    private static let account = "<other-user>", disk = "<volume>"

    /// A folder a path goes through.
    private struct Folder {
        /// The placeholder for a name straight in it, where accounts or disks can be.
        var names: String?
        /// Whether a Users or a Volumes folder in it can be macOS's own.
        var isTop = false
        /// Whether it is called Volumes. Wherever one is, the passes take a folder in it for a disk.
        var isVolumes = false
        /// How many of the home's folders lead here, itself one of them.
        var homeDepth = 0
    }

    /// The names a path leads to by "..", which the passes before take for names in a folder
    /// called "..". Each path is followed, and past a ".." a name straight in a folder that can
    /// hold accounts or disks is replaced, and so is each of the home's folders.
    ///
    /// A text does not show where a path in it starts. After a space or a punctuation mark one
    /// can start or go on, and it is read as both: an ordinary word is lost there sooner than a
    /// name is sent. Past a ".." written as `up`, another run of dots, nothing is replaced.
    private func followed(_ text: String, up: String) -> String {
        guard text.range(of: "..", options: .literal) != nil else { return text }
        let homeFolders = home.isEmpty ? ["Users", "<user>"] : home.split(separator: "/")
        var folders = [Folder(isTop: true)]
        // A path can start in the folder this deep, and in any that one is left for by "..".
        var start = 1
        var wentUp = false, hasGoneUp = false
        typealias Name = (range: Range<Substring.Index>, placeholder: String, isInHome: Bool)

        /// Goes into a folder. Returns what to replace of its name.
        func enter(_ part: Substring) -> Name? {
            let parent = folders[folders.count - 1]
            let word = Self.lastWord(of: part)
            let isOneWord = word.startIndex == part.startIndex
            let isTop = parent.isTop || parent.isVolumes || folders.count == start || !isOneWord
            let called = (5...9).contains(word.utf8.count) && "UuVv".utf8.contains(word.utf8.first ?? 0) ? Self.anyCase(word) : ""
            var folder = Folder(isTop: parent.isVolumes || parent.names != nil || Self.endsInMark(part), isVolumes: called == "VOLUMES")
            if isTop, !called.isEmpty { folder.names = called == "USERS" ? Self.account : called == "VOLUMES" ? Self.disk : nil }
            var homeEnd: Substring.Index?
            for depth in [parent.homeDepth, parent.isVolumes ? 1 : 0, 0] where homeEnd == nil && depth < homeFolders.count && (depth > 0 || isTop) {
                homeEnd = Self.end(of: homeFolders[depth], in: part)
                if homeEnd != nil { folder.homeDepth = depth + 1 }
            }
            let isHome = folder.homeDepth == homeFolders.count
            // The folders beside the home can be accounts, wherever it is.
            if folder.homeDepth > 0, folder.homeDepth == homeFolders.count - 1 { folder.names = folder.names ?? Self.account }
            folder.isTop = folder.isTop || isHome
            folders.append(folder)
            if !isOneWord { start = folders.count }

            if isOneWord, called == "USERS" || called == "VOLUMES" { return nil }
            if let homeEnd, isHome { return (part.startIndex..<homeEnd, "<user>", true) }
            if let names = parent.names {
                guard let range = name(in: part, isDisk: names == Self.disk),
                      names == Self.disk || !Self.isSame(part[range], "Shared") else { return nil }
                return (range, names, folder.homeDepth > 1)
            }
            return homeEnd.flatMap { folder.homeDepth > 1 ? (part.startIndex..<$0, "<folders>", true) : nil }
        }

        /// Goes where a part between two slashes leads.
        func step(_ part: Substring) -> Name? {
            switch part {
            case "": folders[folders.count - 1].isTop = true
            case ".": break
            case "..", up:
                wentUp = part == ".."
                if folders.count > 1 { folders.removeLast() }
                start = min(start, folders.count)
            default: return enter(part)
            }
            return nil
        }

        func enterHome() {
            _ = step("")
            for folder in homeFolders { _ = enter(folder) }
        }

        /// Goes into what a text holds between two slashes, or before the first one.
        func read(_ part: Substring, isFirst: Bool) -> Name? {
            let home = part.utf8.contains(UInt8(ascii: "<")) ? part.range(of: "<home>", options: [.backwards, .literal]) : nil
            let before = home.map { part[..<$0.lowerBound] } ?? part
            let word = Self.lastWord(of: before)
            let startsPath = isFirst || word.startIndex > part.startIndex
            let end = home == nil ? word : Self.lastWord(of: part)
            if end == ".." { wentUp = true }
            // A placeholder tells what the folder it stands in holds. It can itself stand for a
            // folder called Volumes, for one of the home's or, on a disk called Users, for one
            // that holds accounts.
            let isDisk = before.hasPrefix(Self.disk), isAccount = before.hasPrefix(Self.account)
            let parent = folders.count - 1
            let isOthersHome = startsPath && word.hasPrefix("~") && word != "~"
            if isDisk || isAccount || isOthersHome { folders[parent].names = isDisk ? Self.disk : Self.account }
            var name: Name?
            // The login can name any folder: it is the home's where the home can stand.
            if before == "<user>" { _ = step(username[...]) } else { name = step(before) }
            if isDisk || isAccount {
                (folders[parent + 1].isVolumes, folders[parent + 1].homeDepth) = (true, folders[parent].homeDepth + 1)
                if folders[parent].isTop { folders[parent + 1].names = Self.account }
            }
            if startsPath, word == "~" { enterHome() }
            if let home {
                enterHome()
                if end.startIndex > home.upperBound { start = folders.count }
            }
            return name
        }

        var out = ""
        for (index, bytes) in text.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).enumerated() {
            let part = Substring(bytes)
            let name = read(part, isFirst: index == 0)
            hasGoneUp = hasGoneUp || wentUp
            if index > 0 { out += "/" }
            // The home's own folders can stand before the ".." that leads to it.
            if index > 0, let name, wentUp || name.isInHome {
                out += part[..<name.range.lowerBound] + name.placeholder + part[name.range.upperBound...]
            } else {
                out += part
            }
        }
        return hasGoneUp ? out : text
    }

    /// Where the name of a folder or a disk ends in a part that starts with it, in any case.
    private static func end(of name: Substring, in part: Substring) -> Substring.Index? {
        // Most are told apart by a letter, many times faster. Only "s" and "k" have a case that
        // is not ASCII.
        func differ(_ a: UInt8, _ b: UInt8) -> Bool { a < 128 && a | 0x20 != b | 0x20 && (b < 128 || !"sSkK".utf8.contains(a)) }
        guard !part.isEmpty, !zip(name.utf8, part.utf8).contains(where: differ) else { return nil }
        if part == name { return part.endIndex }
        guard let end = part.range(of: name, options: [.anchored, .caseInsensitive])?.upperBound else { return nil }
        // A dot that ends a sentence is no part of the name.
        return part[end...].unicodeScalars.first { $0 != "." }.map(isInName) == true ? nil : end
    }

    /// The first word of a part, or the mounted disk's name it starts with. Nil where a pass
    /// before replaced it.
    private func name(in part: Substring, isDisk: Bool) -> Range<Substring.Index>? {
        if isDisk, let end = volumeNames.compactMap({ Self.end(of: $0[...], in: part) }).max() { return part.startIndex..<end }
        let scalars = part.unicodeScalars
        func isInWord(_ scalar: Unicode.Scalar) -> Bool { Self.isInName(scalar) || scalar == "<" || scalar == ">" }
        guard let first = scalars.firstIndex(where: { isInWord($0) || $0.properties.isWhitespace }) else { return nil }
        let word = scalars[first...].prefix(while: isInWord)
        // A dot that ends a sentence stays.
        guard let last = word.lastIndex(where: { $0 != "." }), word.first != "<" || word.firstIndex(of: ">") != last else { return nil }
        return first..<scalars.index(after: last)
    }

    /// What follows the last character of a part that a name rarely holds.
    private static func lastWord(of part: Substring) -> Substring {
        let scalars = part.unicodeScalars
        return part[(scalars.lastIndex { !isInName($0) }.map(scalars.index(after:)) ?? part.startIndex)...]
    }

    private static let lettersAndDigits = CharacterSet.alphanumerics

    /// Whether `pathName` holds a character.
    private static func isInName(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9", "_", ".", "-", "~", "@", "+", "%": true
        default: !scalar.isASCII && lettersAndDigits.contains(scalar)
        }
    }

    /// Whether a path can start straight after a part, as `afterMark` reads it.
    private static func endsInMark(_ part: Substring) -> Bool {
        part.unicodeScalars.last.map { !isInName($0) || "~@+%".unicodeScalars.contains($0) } ?? true
    }

    /// On a path boundary: home "/Users/u" must not take the front off "/Users/user/...".
    /// In any case, as APFS reads a path.
    private func redactHome(_ text: String) -> String {
        guard !home.isEmpty else { return text }
        let pattern = Self.atPathStart(NSRegularExpression.escapedPattern(for: home) + Self.pathEnd)
        return text.replacingOccurrences(of: pattern, with: "<home>", options: [.regularExpression, .caseInsensitive])
    }

    /// An email address, whoever's: a cloud drive names its folder with one. The domain's last
    /// label is letters and its first is not a number, so a package's version ("python@3.12",
    /// "pkg@1.2.3") and a login at a terminal ("user@ttys003") are not one. Whatever else has
    /// the shape is read as one ("pkg@latest.tgz").
    private static let email = "(?<![\\w.%+-])[\\w.%+-]+@(?!\\d+\\.)(?:[A-Za-z0-9-]+\\.)+[A-Za-z]{2,}(?![\\w-])"

    /// Where a text can say it is this Mac. A host is, only when all of it is one of the Mac's
    /// names: "dev.azure.com" is not the Mac called dev. A process's name is its author's, so
    /// a Mac's name in it is a coincidence. A launch item can be named for its Mac only as the
    /// author's part of its label. Edited instructions read as prose: the name matches as a
    /// word or a first label, so "Apple Development" and "pages.dev" stay whole on a Mac called
    /// dev and "dev.lan" reads <machine>.lan. Either apostrophe matches: macOS stores a curly
    /// one in the computer name, and other text often has a straight one.
    private func redactMachineNames(_ text: String, in context: Context) -> String {
        let bounded: (String) -> String
        switch context {
        case .program: return text
        case .host: bounded = Self.wholeHost
        case .launchItem: bounded = Self.authorPart
        case .instructions: bounded = { "(?<![A-Za-z0-9-])(?<![A-Za-z0-9-]\\.)" + $0 + "(?![A-Za-z0-9-])" }
        }
        var out = text
        for name in machineNames.sorted(by: { $0.count > $1.count }) {
            let escaped = NSRegularExpression.escapedPattern(for: name)
                .replacingOccurrences(of: "['’]", with: "['’]", options: .regularExpression)
            out = out.replacingOccurrences(of: bounded(escaped), with: "<machine>", options: [.regularExpression, .caseInsensitive])
        }
        return out
    }

    /// Endings no public name has: Bonjour's, the ones routers and private networks give, and
    /// the ones reserved for them.
    private static let privateEndings = ["local", "lan", "internal", "home.arpa", "home", "corp", "localdomain"]

    /// A host's name only this network resolves says what is on it ("payroll-db.corp.example.com",
    /// "users-nas.local"), and it can stand at a public address. Under a private ending the
    /// ending stays: it says what kind of network the name is from, and is the same on every
    /// one. A search domain names the network, so a name under one goes whole; the domain alone
    /// is not a host on it.
    private func redactPrivateHosts(_ text: String) -> String {
        let labels = "(?:[a-z0-9_-]+\\.)+"
        let endings = Self.privateEndings.map(NSRegularExpression.escapedPattern).joined(separator: "|")
        var out = text.replacingOccurrences(
            of: Self.wholeHost(labels + "(" + endings + ")"), with: "<private-host>.$1", options: [.regularExpression, .caseInsensitive])
        for domain in searchDomains.sorted(by: { $0.count > $1.count }) where !domain.isEmpty {
            out = out.replacingOccurrences(
                of: Self.wholeHost(labels + NSRegularExpression.escapedPattern(for: domain)),
                with: "<private-host>", options: [.regularExpression, .caseInsensitive])
        }
        return out
    }

    /// The author's part of a reverse-DNS name that is not a host: the label straight after a
    /// leading com, org, net or io, with another label following, as in "com.username.helper". Any
    /// other label is a product or an extension, so "at.obdev.x", "server.js" and
    /// "com.apple.mail.x" stay whole for a user called at, js or mail. A script's extension as
    /// the last label does not count as the one following: "io.server.js" is a file. A login
    /// item's id can carry macOS's number first ("8.com.username.helper"). The name is looked
    /// for before what stands in front of it, as in `atPathStart`.
    private static func authorPart(_ name: String) -> String {
        "(?=" + name + ")(?<=(?<![\\w.-])(?:\\d{1,10}\\.)?(?:com|org|net|io)\\.)" + name + "(?=\\.[\\w-])(?!\\." + scriptExtension + "(?![\\w.-]))"
    }

    private static let scriptExtension = "(?:sh|bash|zsh|ksh|csh|tcsh|command|py|pl|rb|php|js|mjs|cjs|ts|lua|tcl|exp|awk|scpt|applescript)"

    /// Another account's folder names that account, and a disk's name is the user's own words.
    /// /Users/Shared is no account. A mounted disk is found by its whole name; any other path
    /// under /Volumes loses one word, since text cannot show where a name with spaces ends.
    private func redactFolders(_ text: String) -> String {
        var out = text
        for name in volumeNames.sorted(by: { $0.count > $1.count }) {
            out = out.replacingOccurrences(
                of: "(?i)" + Self.atPathStart("/Volumes/" + NSRegularExpression.escapedPattern(for: name) + Self.pathEnd),
                with: "/Volumes/<volume>", options: .regularExpression)
        }
        return out
            .replacingOccurrences(
                of: "(?i)" + Self.atPathStart("/Volumes/" + Self.pathName), with: "/Volumes/<volume>", options: .regularExpression)
            .replacingOccurrences(
                of: "(?i)" + Self.atPathStart("/Users/(?!Shared" + Self.pathEnd + ")" + Self.pathName),
                with: "/Users/<other-user>", options: .regularExpression)
    }

    /// The login matches only as written, so the login "code" leaves the app "Code" alone.
    /// In a host it matches only as a whole name, so "mail.google.com" and
    /// "mail-attachment.example" stay whole for a user called mail. Elsewhere a label of a
    /// dotted name goes only as its author's part, and in edited instructions not at all. A
    /// dot that ends a sentence does not join a label.
    ///
    /// A login of one or two letters would match ordinary text ("-e"), so it goes only where
    /// a login stands: before an "@" ("e@ttys003"), first after the program in a process title
    /// ("postgres: u db") and as the author's part of a dotted name. Where it appears in a path
    /// the home replacement covers it; the facts built for a prompt never carry it as "you
    /// (u)" (UserName.describeForModel).
    private func redactUsername(_ text: String, in context: Context) -> String {
        guard !username.isEmpty else { return text }
        let login = NSRegularExpression.escapedPattern(for: username)
        var out = text
        if username.count >= 3 {
            let pattern = context == .host ? Self.wholeHost(login) : "(?<![\\w-]\\.)\\b" + login + "\\b(?!\\.[\\w-])"
            out = out.replacingOccurrences(of: pattern, with: "<user>", options: .regularExpression)
        } else if context != .instructions {
            out = out
                .replacingOccurrences(of: "(?<![\\w.+-])" + login + "(?=@)", with: "<user>", options: .regularExpression)
                .replacingOccurrences(of: "(?m)^([\\w.-]+: )" + login + "(?=\\s|$)", with: "$1<user>", options: .regularExpression)
        }
        if context == .program || context == .launchItem {
            out = out.replacingOccurrences(of: Self.authorPart(login), with: "<user>", options: .regularExpression)
        }
        return out
    }

    /// Replaces private and local IP addresses only. The hyphen spelling belongs to host names;
    /// in the user's own words the same digits are just numbers.
    static func redactAddresses(_ text: String, spelledWithHyphens: Bool = true) -> String {
        redactIPv6(redactIPv4(text, forms: spelledWithHyphens ? [ipv4, hyphenatedIPv4] : [ipv4]))
    }

    private static let ipv4 = try! NSRegularExpression(
        pattern: "\\b(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})\\b")

    /// An address spelled with hyphens in a host name ("ip-10-0-1-5.ec2.internal"): exactly
    /// four numbers, so a longer run of them is not read as one.
    private static let hyphenatedIPv4 = try! NSRegularExpression(
        pattern: "(?<!\\d)(?<!\\d-)(\\d{1,3})-(\\d{1,3})-(\\d{1,3})-(\\d{1,3})(?!-?\\d)")

    /// RFC 1918, loopback, link-local and CGNAT ranges.
    static func isPrivateIPv4(_ octets: [Int]) -> Bool {
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return false }
        switch (octets[0], octets[1]) {
        case (10, _), (127, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        case (100, 64...127): return true
        default: return false
        }
    }

    /// The value is written out once, piece by piece: whoever wrote it picks how many addresses
    /// it holds, and a copy of the whole for each would take time by their square.
    private static func redactIPv4(_ text: String, forms: [NSRegularExpression]) -> String {
        forms.reduce(text) { text, form in
            let ns = text as NSString
            var out = ""
            var end = 0
            for match in form.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let octets = (1...4).compactMap { Int(ns.substring(with: match.range(at: $0))) }
                guard isPrivateIPv4(octets) else { continue }
                out += ns.substring(with: NSRange(location: end, length: match.range.location - end)) + "<private-ip>"
                end = match.range.location + match.range.length
            }
            return end == 0 ? text : out + ns.substring(from: end)
        }
    }

    /// Link-local (fe80::/10), unique local (fc00::/7) and loopback (::1).
    private static let ipv6 = try! NSRegularExpression(
        pattern: "(?i)\\b(?:f[cd][0-9a-f]{2}|fe[89ab][0-9a-f])(?::[0-9a-f]{0,4}){1,7}(?:%[a-z0-9]+)?|(?<![0-9a-f:])::1\\b")

    private static func redactIPv6(_ text: String) -> String {
        ipv6.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: (text as NSString).length),
            withTemplate: "<private-ip>")
    }
}
