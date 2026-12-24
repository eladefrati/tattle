import Foundation

/// The code a command line runs, read from its words: a program's own, a script file an
/// interpreter runs, or code the command line holds or does not name. Startup signs a job
/// by what it starts (`started`), and Processes names and marks a process by what it runs
/// (`running`).
///
/// Every program a line is read by is in a table (`programs`, and `applesLaunchers` for those
/// followed only as macOS's own), with the options it takes written as its getopt string
/// (`Options`). A line is not read past an option its table does not list: an interpreter's
/// then runs unnamed code, and a wrapper's command is not followed.
enum LaunchedCode: Equatable, Sendable {
    /// A program that runs its own code.
    case program(String)
    /// An interpreter running a script file, at the path the command line gives.
    case script(path: String, interpreter: String)
    /// An interpreter running code the command line holds (`-c`, `-e`, awk's program). `calls`
    /// is the file a shell's code starts by running (`calledFile`), nil when it names none.
    case inline(interpreter: String, calls: String? = nil)
    /// An interpreter running code the command line neither holds nor names as a file: a
    /// module, class or server by name, a package by its folder, or in arguments that cannot
    /// be read; or one of Apple's developer tools, which runs code from where it is told.
    case unnamed(interpreter: String)
    /// An interpreter reading its code from standard input: a pipe, a file launchd opens
    /// for it, or someone typing.
    case standardInput(interpreter: String)
    /// A program the command line does not locate: at a path relative to the working
    /// directory, found nowhere on the PATH, an app by name or bundle identifier, a document
    /// and whatever app opens it, a command inside an option's value, or one that xargs
    /// completes from its standard input.
    case undetermined
    /// No file the command line names runs: a wrapper's option has it run no command, or
    /// the file at the command's path under another root folder (`Wrapper.Stop`, `Before`).
    case noNamedFile

    /// Who a program is, for reading its command line. Apple's programs are known by their
    /// signing identifier, which a symlink, another name or another case leaves as it is, and
    /// one whose signature could not be read for an identifier by the file a link leads to;
    /// anyone else's by file name, which says nothing about what the file holds.
    struct Identity: Equatable, Sendable {
        /// The name the option tables know it by.
        var name: String
        var isApples: Bool
        /// One of Apple's developer tools: in a toolchain, an Xcode or the Command Line Tools,
        /// one of the stubs in `/usr/bin` that run them, or Apple's Swift tools, clang or ld
        /// wherever they are. A compiler loads the plugins and passes it is told to, a linker
        /// the libraries, a debugger the scripts, git a repository's hooks.
        var isDeveloperTool: Bool

        /// `realPath` is `path` with its links resolved, which the kernel already does for a
        /// process's executable.
        init(path: String, signature: CodeSignature?, realPath: String? = nil) {
            let file = (path as NSString).lastPathComponent
            isApples = signature?.signer == .apple
            let identifier = isApples ? signature?.identifier : nil
            if let identifier, !Self.stubs.contains(identifier), let last = identifier.split(separator: ".").last {
                name = String(last)
            } else if isApples, identifier == nil {
                name = ((realPath ?? path) as NSString).lastPathComponent
            } else {
                name = file
            }
            isDeveloperTool = isApples
                && (identifier.map { Self.developerStubs.contains($0) || Self.developerIdentifiers.contains($0) } == true
                    || Self.isInDeveloperFolder(realPath ?? path))
        }

        /// A toolchain is a `.xctoolchain` folder wherever it is installed. An Xcode is an app
        /// with a developer folder, whatever it is called; its debugger's server is outside
        /// that folder.
        private static func isInDeveloperFolder(_ path: String) -> Bool {
            if path.hasPrefix("/Library/Developer/CommandLineTools/") { return true }
            if path.split(separator: "/").contains(where: { $0.hasSuffix(".xctoolchain") }) { return true }
            let path = path + "/"  // an app's own bundle counts
            guard let end = path.range(of: ".app/") else { return false }
            let developer = String(path[..<end.lowerBound]) + ".app/Contents/Developer"
            return path.hasPrefix(developer + "/") || FileManager.default.fileExists(atPath: developer)
        }

        /// Apple's stubs that run the developer tool their own file name chooses, from the
        /// Xcode or the Command Line Tools xcode-select chose (`/usr/bin/python3`, `swift`,
        /// `git`, `xcodebuild`, `devicectl`), and xcrun, which does under another name.
        private static let developerStubs: Set<String> = [
            "com.apple.dt.xcode_select.tool-shim-public", "com.apple.dt.xcode_select.xtool-shim-public",
            "com.apple.dt.xcode_select.libdevtool-shim-public", "com.apple.xcrun",
        ]
        /// They, and `/usr/bin/java`, which runs a Java runtime's: all are known by file name.
        private static let stubs = developerStubs.union(["com.apple.servertool"])
        /// Apple's Swift tools, clang and ld, which a copy keeps outside the toolchain.
        private static let developerIdentifiers: Set<String> = [
            "com.apple.swift-frontend", "com.apple.swift-driver", "com.apple.swift-package", "com.apple.swift-build-tool",
            "com.apple.swift-plugin-server", "com.apple.swift-help", "com.apple.swift-demangle", "com.apple.swift-format",
            "com.apple.swift-stdlib-tool", "com.apple.sourcekit-lsp", "com.apple.clang", "com.apple.ld", "com.apple.ld-classic",
        ]
    }

    /// What a running process runs: its executable's code, unless the executable is an
    /// interpreter, a runtime given a script, Vim given Vim script, or one of Apple's
    /// developer tools. A wrapper has
    /// by then replaced itself with the program or started it as a process of its own.
    /// `arguments` follow argv[0], nil when they cannot be read. `startedAs` is argv[0] where
    /// the line is a running process's own, which the process can have written over, and
    /// `startedFrom` the path the kernel was given to start it from, which it cannot.
    static func running(
        executable: String, arguments: [String]?, identity: Identity, startedAs: String? = nil, startedFrom: String? = nil
    ) -> LaunchedCode {
        let name = (executable as NSString).lastPathComponent
        switch kind(of: identity) {
        case .swift:
            guard let arguments else { return .unnamed(interpreter: name) }
            if let code = swift(name, arguments: arguments) { return code }
        case .interpreter(let interpreter):
            if isTitle(startedAs, of: executable) {
                if interpreter.isProgramUnderATitle { return .program(executable) }
                // A line of one word is read as it stands: the process was started with no
                // arguments, by the kernel's count, and no word follows the title to be read.
                if interpreter.writesItsTitle, arguments?.isEmpty != true, !isName(startedAs, ofFile: startedFrom) {
                    return .unnamed(interpreter: name)
                }
            }
            return interpreted(by: executable, arguments: arguments, interpreter)
        case .runtime(let runtime):
            if isTitle(startedAs, of: executable) { return .program(executable) }
            return hosted(by: executable, arguments: arguments, runtime)
        case .vim: return edited(by: executable, arguments: arguments, startedAs: startedAs)
        case .launcher, .wrapper, .subcommands, .su, .open, .find, .xargs, nil: break
        }
        return identity.isDeveloperTool ? .unnamed(interpreter: name) : .program(executable)
    }

    /// Whether the first word of a running process's line is not the name its executable is
    /// started under, its file name give or take a version ("lua" for lua5.4), in any folder:
    /// the process has set its title, or was started under a name of the starter's choosing.
    /// A title is written over the arguments, and where it is as long as they were the kernel
    /// gives what follows them in their place, the first of the process's environment. So
    /// what comes after such a word is not known to be an argument, and no path read there
    /// is a script's.
    private static func isTitle(_ first: String?, of executable: String) -> Bool {
        guard let first else { return false }
        func program(_ path: String) -> String {
            String((path as NSString).lastPathComponent.lowercased().reversed().drop { $0.isNumber || $0 == "." }.reversed())
        }
        return program(first) != program(executable)
    }

    /// Whether the first word of a running process's line is the name of the file it was
    /// started from, as whoever starts a program gives it: the path itself, or its last part,
    /// which a shell gives a command found on the PATH. A link to an interpreter under another
    /// name ("nodejs", "node-22") is started so, and its line is as it was started.
    private static func isName(_ first: String?, ofFile startedFrom: String?) -> Bool {
        guard let first, let startedFrom, !first.isEmpty else { return false }
        return first == startedFrom || first == (startedFrom as NSString).lastPathComponent
    }

    /// What a command line starts: through any wrappers (`nohup`, `caffeinate`, `env`) to
    /// the program they run, through su to the login shell it starts, and through java to the
    /// jar it runs, then as `running` reads it. `arguments` follow argv[0].
    ///
    /// A program that is not Apple's runs its own code, whatever its name and arguments say:
    /// a command line through one reads as that program, unless it reaches a script, which
    /// reads as a script whoever starts it, but for the names in `applesLaunchers`.
    ///
    /// launchd finds a program named without a path on `standardPath`; a wrapper finds one on
    /// the job's PATH, `environmentPath` when the plist sets it. `asRoot` is for a daemon: the
    /// search is root's, or that of the `account` its plist names, which this user's view of
    /// the folders cannot always tell.
    static func started(
        program: String, arguments: [String], environmentPath: String? = nil, asRoot: Bool = false, account: Account? = nil,
        identify: (String) -> Identity
    ) -> LaunchedCode {
        let searcher = asRoot ? Searcher(account) : .user
        guard let program = located(program, on: Search(path: standardPath, searcher: searcher)) else { return .undetermined }
        return started(program, arguments, identify, search: Search(path: environmentPath ?? standardPath, searcher: searcher), depth: 0)
    }

    /// The account a daemon's plist has it run as (`UserName`), which launchd honours only
    /// for a daemon.
    struct Account: Equatable, Sendable {
        var name: String
        /// The plist sets the job's groups itself (`GroupName`, or `InitGroups` false), so
        /// they are not the account's own.
        var setsGroups = false
    }

    /// Whose search for a program it is.
    private enum Searcher {
        /// The user Tattle runs as, who is the one an agent runs as.
        case user
        case root
        /// Another account, with its groups, nil when the plist sets them or they are too many
        /// to list.
        case account(uid: uid_t, groups: Set<gid_t>?)
        /// An account the system does not know: launchd cannot start the job.
        case unknown

        init(_ account: Account?) {
            guard let account else { self = .root; return }
            guard let entry = getpwnam(account.name)?.pointee else { self = .unknown; return }
            guard entry.pw_uid != 0 else { self = .root; return }
            guard !account.setsGroups else { self = .account(uid: entry.pw_uid, groups: nil); return }
            var count = Int32(256)
            var groups = [Int32](repeating: 0, count: Int(count))
            let fits = getgrouplist(account.name, Int32(bitPattern: entry.pw_gid), &groups, &count) == 0
            self = .account(uid: entry.pw_uid, groups: fits ? Set(groups.prefix(Int(count)).map { gid_t(bitPattern: $0) }) : nil)
        }
    }

    /// How many programs a command line is followed through, the first included. Past it, what
    /// runs is not read: a plist can hold any number of wrappers, and each is a call deeper.
    private static let wrapperDepthLimit = 32

    /// launchd's `_PATH_STDPATH`, which is also the PATH a job runs with unless its plist
    /// sets one.
    static let standardPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    /// Where execvp looks when the environment has no PATH (`_PATH_DEFPATH`).
    private static let defaultPath = "/usr/bin:/bin"

    /// Where execvp looks for a program named without a path, and whose search it is.
    private struct Search {
        var path: String
        var searcher: Searcher
    }

    /// The file a command runs: an absolute path as it is, a bare name where execvp finds it
    /// on the search path. Nil for a path relative to the working directory, which the command
    /// line does not give, for a search that would look there (an empty or relative entry),
    /// for a name found nowhere, and, in a search that is not this user's, for a folder this
    /// user cannot look in while the searcher can: what it finds there is not known. Nil too
    /// where what another account may run turns on groups its plist sets, and for an account
    /// that is not there.
    private static func located(_ command: String, on search: Search) -> String? {
        if command.hasPrefix("/") { return command }
        guard !command.isEmpty, !command.contains("/") else { return nil }
        for directory in search.path.split(separator: ":", omittingEmptySubsequences: false) {
            guard directory.hasPrefix("/") else { return nil }
            let candidate = "\(directory)/\(command)"
            switch search.searcher {
            case .user:
                // A folder this user can search counts as executable, and execvp goes past it.
                if FileVersion(path: candidate)?.isRegularFile == true, FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            case .root:
                // Root may run a regular file with any execute bit, in any folder it reaches.
                var status = stat()
                if stat(candidate, &status) == 0 {
                    if status.st_mode & S_IFMT == S_IFREG, status.st_mode & 0o111 != 0 { return candidate }
                } else if errno != ENOENT && errno != ENOTDIR {
                    return nil
                }
            case .account(let uid, let groups):
                guard let runs = runs(candidate, uid: uid, groups: groups) else { return nil }
                if runs { return candidate }
            case .unknown: return nil
            }
        }
        return nil
    }

    /// Whether the account runs the file at `path`: a regular file it may execute, through
    /// folders it may search, by the mode bits of each, as execvp finds them; access control
    /// lists are not read. A link is followed, and the folders that lead to its file count
    /// too. Nil when that cannot be told: this user cannot look in a folder the account can,
    /// or the answer turns on the account's groups and `groups` is nil.
    private static func runs(_ path: String, uid: uid_t, groups: Set<gid_t>?) -> Bool? {
        func allows(_ status: stat) -> Bool? {
            if status.st_uid == uid { return status.st_mode & S_IXUSR != 0 }
            let (group, other) = (status.st_mode & S_IXGRP != 0, status.st_mode & S_IXOTH != 0)
            if let groups { return groups.contains(status.st_gid) ? group : other }
            return group == other ? other : nil
        }
        var status = stat()
        var folder = ""
        for name in path.split(separator: "/").dropLast() {
            folder += "/\(name)"
            guard stat(folder, &status) == 0 else { return errno == ENOENT || errno == ENOTDIR ? false : nil }
            guard status.st_mode & S_IFMT == S_IFDIR else { return false }
            guard allows(status) == true else { return allows(status) }
        }
        guard stat(path, &status) == 0 else { return errno == ENOENT || errno == ENOTDIR ? false : nil }
        guard status.st_mode & S_IFMT == S_IFREG else { return false }
        guard allows(status) == true else { return allows(status) }
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        let real = String(cString: resolved)
        return real == path ? true : runs(real, uid: uid, groups: groups)
    }

    /// `search` is how a wrapper finds a program named without a path; `depth` counts the
    /// programs before this one.
    private static func started(
        _ program: String, _ arguments: [String], _ identify: (String) -> Identity, search: Search, depth: Int
    ) -> LaunchedCode {
        guard depth < wrapperDepthLimit else { return .undetermined }
        let identity = identify(program)
        let code = followed(program, arguments, identity, identify, search: search, depth: depth)
        switch code {
        case .script, .inline, .unnamed, .standardInput: return code
        case .program, .undetermined, .noNamedFile:
            // A table can follow a developer tool only to a script: xcrun looks for what it
            // names in a developer folder before the PATH.
            if identity.isDeveloperTool { return .unnamed(interpreter: URL(fileURLWithPath: program).lastPathComponent) }
            return identity.isApples ? code : .program(program)
        }
    }

    /// What `program` starts, read by the name `identity` gives it.
    private static func followed(
        _ program: String, _ arguments: [String], _ identity: Identity, _ identify: (String) -> Identity, search: Search,
        depth: Int
    ) -> LaunchedCode {
        let file = URL(fileURLWithPath: program).lastPathComponent
        var arguments = arguments
        let wrapper: Wrapper
        switch kind(of: identity) {
        case .launcher(let interpreter): return interpreted(by: program, arguments: arguments, interpreter)
        case .xargs: return .undetermined
        case .open: return opened(arguments, identify, search: search, depth: depth)
        case .find:
            if let code = found(arguments, identify, search: search, depth: depth) { return code }
            return running(executable: program, arguments: arguments, identity: identity)
        case .su: return switched(arguments, identify, search: search, depth: depth)
        case .interpreter, .runtime, .swift, .vim, nil: return running(executable: program, arguments: arguments, identity: identity)
        case .wrapper(let known): wrapper = known
        case .subcommands(let known):
            // Given any other command it runs its own code.
            guard let first = arguments.first, let command = known[first] else { return .program(program) }
            wrapper = command
            arguments.removeFirst()
        }
        // arch runs its operand only when the command line names an architecture and does not
        // ask for its usage (-h). Without one,
        // and whenever it runs under another file name, the architectures and the file that
        // runs come from ARCHPREFERENCE or an archSettings plist, which may name another file
        // than the operand, or none.
        if wrapper.choosesAnArchitecture, file != "arch" { return .undetermined }
        // Given no command, some wrappers run only their own code.
        let alone = wrapper.runsItselfWithoutCommand ? LaunchedCode.program(program) : .undetermined
        var search = search
        var (isFollowed, runsNoNamedFile, runsItself) = (true, false, false)
        var (end, start) = (End.nothing, 0)
        if wrapper.firstWordCanBeAnIncrement, let first = arguments.first, first.hasPrefix("-"), !first.hasPrefix("-+"),
           Int(first.dropFirst()) != nil {
            start = 1
        }
        while true {
            end = scan(arguments, wrapper.options, from: start) { option, value, _ in
                switch wrapper.stops[option] {
                case .runsNoNamedFile: runsNoNamedFile = true
                case .changesRoot: (isFollowed, runsNoNamedFile) = (false, LaunchdItem.Root(at: value) == .another)
                case .notFollowed: isFollowed = false
                case .runsItself: runsItself = true
                case nil: break
                }
                if wrapper.dropsPath.contains(option), value == nil || value == "PATH" { search.path = defaultPath }
                return runsNoNamedFile || runsItself
            }
            guard wrapper.before == .assignmentsAmongOptions, case .operand(let word) = end, arguments[word].contains("=") else { break }
            if arguments[word].hasPrefix("PATH=") { search.path = String(arguments[word].dropFirst(5)) }
            start = word + 1
        }
        if runsNoNamedFile { return .noNamedFile }
        if runsItself { return .program(program) }
        guard isFollowed else { return .undetermined }
        switch end {
        case .operand(var index):
            if wrapper.choosesAnArchitecture, !archRunsItsOperand(arguments, wrapper.options) { return .undetermined }
            if wrapper.before == .rootFolder, LaunchdItem.Root(at: arguments[index]) == .another { return .noNamedFile }
            if wrapper.before == .oneOperand || wrapper.before == .rootFolder { index += 1 }
            if wrapper.before == .assignments {
                while index < arguments.count, arguments[index].contains("=") {
                    if arguments[index].hasPrefix("PATH=") { search.path = String(arguments[index].dropFirst(5)) }
                    index += 1
                }
            }
            guard index < arguments.count else { return alone }
            guard let command = located(arguments[index], on: search) else { return .undetermined }
            return started(command, Array(arguments[(index + 1)...]), identify, search: search, depth: depth + 1)
        case .nothing: return alone
        case .stopped, .standardInput, .unlisted: return .undetermined
        }
    }

    /// Whether arch's options name an architecture (`-arm64`, `-arch arm64`, `-64`) and not
    /// `-h`, which prints the usage and runs nothing, from its manual page.
    private static func archRunsItsOperand(_ arguments: [String], _ options: Options) -> Bool {
        var (named, asksUsage) = (false, false)
        _ = scan(arguments, options) { option, _, _ in
            if option == "-h" { asksUsage = true }
            if option == "-arch" || archNames.contains(option) { named = true }
            return false
        }
        return named && !asksUsage
    }

    /// What `su` starts: the login shell of the account its first operand names, root's without
    /// one, which it hands the words after the account. With `-m`, unless `-l` or "-" comes after
    /// it, the shell is the caller's own.
    private static func switched(_ arguments: [String], _ identify: (String) -> Identity, search: Search, depth: Int) -> LaunchedCode {
        var keepsShell = false
        let end = scan(arguments, suOptions) { option, _, _ in
            if option == "-m" { keepsShell = true }
            if option == "-l" || option == "-" { keepsShell = false }
            return false
        }
        let account: String?, rest: ArraySlice<String>
        switch end {
        case .operand(let index): (account, rest) = (arguments[index], arguments[(index + 1)...])
        case .nothing: (account, rest) = (nil, [])
        case .stopped, .standardInput, .unlisted: return .undetermined
        }
        let entry: UnsafeMutablePointer<passwd>?
        if !keepsShell {
            entry = getpwnam(account ?? "root")
        } else {
            switch search.searcher {
            case .user: entry = getpwuid(getuid())
            case .root: entry = getpwuid(0)
            case .account(let uid, _): entry = getpwuid(uid)
            case .unknown: entry = nil
            }
        }
        // su refuses an account the system does not know, and starts nothing.
        guard let entry, let field = entry.pointee.pw_shell else { return .undetermined }
        let shell = String(cString: field)
        guard let shell = located(shell.isEmpty ? "/bin/sh" : shell, on: search) else { return .undetermined }
        return started(shell, Array(rest), identify, search: search, depth: depth + 1)
    }

    /// su's options, from its manual page: "-" alone is `-l`.
    private static let suOptions = Options("flm", dash: .option)

    /// What `find` starts: the program its one `-exec`, `-execdir`, `-ok` or `-okdir` runs,
    /// with the words up to ";" or "+". Nil without one, when find runs only its own code;
    /// with more than one, what runs is not one program.
    private static func found(_ arguments: [String], _ identify: (String) -> Identity, search: Search, depth: Int) -> LaunchedCode? {
        let runs = arguments.indices.filter { ["-exec", "-execdir", "-ok", "-okdir"].contains(arguments[$0]) }
        guard let run = runs.first else { return nil }
        guard runs.count == 1, run + 1 < arguments.count, let command = located(arguments[run + 1], on: search) else { return .undetermined }
        let words = arguments[(run + 2)...].prefix { $0 != ";" && $0 != "+" }
        return started(command, Array(words), identify, search: search, depth: depth + 1)
    }

    /// What `open` starts: the app `-a` names, or the one app it is given. Its operands are
    /// files and URLs, not commands, and an app runs the documents it opens as it likes: with
    /// a document, what runs is not named. With `-e`, `-t`, `-f`, `-R` or `-h`, another app
    /// opens what it is given: TextEdit, the default text editor, Finder, a header's app.
    private static func opened(_ arguments: [String], _ identify: (String) -> Identity, search: Search, depth: Int) -> LaunchedCode {
        var app: String?
        var operands: [String] = []
        var index = 0
        while index < arguments.count {
            var argument = arguments[index]
            index += 1
            if argument == "--args" { break }  // the rest is the app's
            if argument == "--" {  // the rest are files
                operands += arguments[index...]
                break
            }
            guard argument.count > 1, argument.hasPrefix("-") else {
                operands.append(argument)
                continue
            }
            if argument.hasPrefix("--") {
                // A long option, by its name or a prefix of only one name ("--rev"), with a
                // value after "=" or in the next word, reads as its letter, as getopt_long reads
                // it. open refuses any other, and opens nothing.
                let parts = argument.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let names = (Array(openLongOptions.keys) + openLongValues).filter { $0.hasPrefix(parts[0]) }
                guard let name = names.first(where: { $0 == parts[0] }) ?? (names.count == 1 ? names.first : nil) else {
                    return .undetermined
                }
                guard let letter = openLongOptions[name] else {
                    if parts.count == 1 { index += 1 }
                    continue
                }
                if parts.count > 1, openOptions.letters[letter] != .required { return .undetermined }
                argument = "-\(letter)" + (parts.count > 1 ? parts[1] : "")
            }
            // Letters group, as getopt reads them ("-gR"); one that takes a value takes the rest
            // of the word, else the next.
            var letters = argument.dropFirst()
            while let letter = letters.popFirst() {
                switch letter {
                case "b", "u", "e", "t", "f", "R", "h": return .undetermined
                case _ where openOptions.letters[letter] == .required:
                    var value: String? = String(letters)
                    if letters.isEmpty {
                        value = index < arguments.count ? arguments[index] : nil
                        index += 1
                    }
                    if letter == "a" { app = value }
                    letters.removeAll()
                // A letter open does not have: it refuses the line.
                case _ where openOptions.letters[letter] == nil: return .undetermined
                default: continue
                }
            }
        }
        let opened: String?
        if let app {
            opened = operands.isEmpty ? app : nil
        } else {
            opened = operands.count == 1 && URL(fileURLWithPath: operands[0]).pathExtension == "app" ? operands[0] : nil
        }
        guard let opened, opened.hasPrefix("/") else { return .undetermined }
        return started(opened, [], identify, search: search, depth: depth + 1)
    }

    /// open's options from its usage (`open --help`): its letters, the long options and the
    /// letters they stand for, and the long options with a value and no letter.
    private static let openOptions = Options("a:b:efFghi:jno:Rs:tu:W")
    private static let openLongOptions: [String: Character] = [
        "fresh": "F", "reveal": "R", "wait-apps": "W", "new": "n", "hide": "j", "background": "g", "header": "h",
        "url": "u", "stdin": "i", "stdout": "o",
    ]
    private static let openLongValues = ["stderr", "env", "arch"]

    private static func interpreted(by executable: String, arguments: [String]?, _ interpreter: Interpreter) -> LaunchedCode {
        let name = (executable as NSString).lastPathComponent
        guard let arguments else { return .unnamed(interpreter: name) }
        var decided: LaunchedCode?
        let end = scan(arguments, interpreter.options) { option, value, next in
            if value == "-", interpreter.dashIsInput.contains(option) {
                decided = .standardInput(interpreter: name)
                return true
            }
            switch interpreter.decides[option] {
            case .code:
                // The code is the option's value, or for a shell's `-c`, which takes none, the next word.
                let code = value ?? (next < arguments.count ? arguments[next] : nil)
                decided = .inline(interpreter: name, calls: interpreter.codeIsCommands ? code.flatMap(calledFile) : nil)
            case .named: decided = .unnamed(interpreter: name)
            case .standardInput: decided = .standardInput(interpreter: name)
            case .file: decided = value.map { scriptFile($0, interpreter: name) }
            case nil: return false
            }
            return true
        }
        switch end {
        case .stopped where decided != nil: return decided ?? .unnamed(interpreter: name)
        case .operand(let index):
            switch interpreter.operand {
            case .script: return scriptFile(arguments[index], interpreter: name)
            case .code: return .inline(interpreter: name)
            case .name: return .unnamed(interpreter: name)
            }
        case .standardInput: return .standardInput(interpreter: name)
        case .unlisted: return .unnamed(interpreter: name)
        // With nothing to run, or a file option without its file.
        case .nothing where interpreter.isItselfWithoutCode: return .program(executable)
        case .nothing, .stopped: return interpreter.readsStandardInput ? .standardInput(interpreter: name) : .unnamed(interpreter: name)
        }
    }

    /// What a runtime that is also a program of its own runs (`Kind.runtime`): a script file,
    /// code in the command line or its standard input, as an interpreter does. Otherwise its
    /// own code, as any program: for one of its commands, a package's script or a task by
    /// name, a package or a URL, and with nothing to run. What its arguments would name when
    /// they cannot be read, or when one is an option its table does not list, is not known.
    private static func hosted(by executable: String, arguments: [String]?, _ runtime: Runtime) -> LaunchedCode {
        let name = (executable as NSString).lastPathComponent
        guard let arguments else { return .unnamed(interpreter: name) }
        var decided: LaunchedCode?
        let end = scan(arguments, runtime.options) { option, value, _ in
            switch runtime.decides[option] {
            case .code: decided = .inline(interpreter: name)
            case .standardInput: decided = .standardInput(interpreter: name)
            case .file: decided = value.map { scriptFile($0, interpreter: name) }
            case .named: decided = .program(executable)
            case nil: return false
            }
            return true
        }
        switch end {
        case .stopped: return decided ?? .program(executable)
        case .standardInput: return .standardInput(interpreter: name)
        case .unlisted: return .unnamed(interpreter: name)
        case .operand(let index):
            let word = arguments[index]
            switch runtime.subcommands[word] {
            case .runs:
                var rest = runtime
                rest.subcommands = [:]
                return hosted(by: executable, arguments: Array(arguments[(index + 1)...]), rest)
            case .code: return .inline(interpreter: name)
            case nil: return runtime.isScriptFile(word) ? scriptFile(word, interpreter: name) : .program(executable)
            }
        case .nothing: return .program(executable)
        }
    }

    /// The file a shell's code starts by running: the first word of `code`, when it is an
    /// absolute path the shell takes as written. Nil for a word that holds anything a
    /// shell expands, quotes or ends a command at, for a folder, and when the word after the
    /// option is not the code (another option). What the rest of the code runs is not read.
    private static func calledFile(_ code: String) -> String? {
        guard let word = code.split(whereSeparator: \.isWhitespace).first else { return nil }
        let isLiteral = word.allSatisfy { $0.isLetter || $0.isNumber || "/._-+,:@%".contains($0) }
        guard word.hasPrefix("/"), isLiteral, case .script(let path, _) = scriptFile(String(word), interpreter: "") else { return nil }
        return path
    }

    /// The script file at `path`, which a folder is not: "node ." runs the package in its
    /// working directory, which the path does not name. Nor is the empty word a process leaves
    /// when it rewrites its own arguments (a node title), nor what the interpreter was started
    /// with open, as a shell gives it for `<(...)`: "/dev/fd/63" is another thing in each process.
    private static func scriptFile(_ path: String, interpreter: String) -> LaunchedCode {
        if ["/dev/stdin", "/dev/fd/0"].contains(path) { return .standardInput(interpreter: interpreter) }
        let isFolder = path.hasSuffix("/") || [".", ".."].contains(path.split(separator: "/").last ?? ".")
        let isDescriptor = path.hasPrefix("/dev/fd/")
        return path.isEmpty || isFolder || isDescriptor ? .unnamed(interpreter: interpreter) : .script(path: path, interpreter: interpreter)
    }

    // MARK: - Vim

    /// What Vim runs: its own code, as an editor of the files it is given, unless its line
    /// names or holds Vim script: a file it sources (`-S`) or takes keystrokes from (`-s`),
    /// commands (`-c`, `--cmd`, `+command`), or, in Ex mode, the commands on its standard
    /// input. `startedAs` is the name it was started under, which chooses the mode (`ex`).
    ///
    /// Options from its manual page (`vimOptions`). Letters group ("-nS"), and one that takes
    /// a value takes the next word, but for the few that take it in the same word.
    private static func edited(by executable: String, arguments: [String]?, startedAs: String?) -> LaunchedCode {
        let name = (executable as NSString).lastPathComponent
        // What another account's editor was given is not known: it reads as the editor.
        guard let arguments else { return .program(executable) }
        var isExMode = ["ex", "exim"].contains(((startedAs ?? executable) as NSString).lastPathComponent.lowercased())
        var index = 0
        func next() -> String? {
            guard index < arguments.count else { return nil }
            index += 1
            return arguments[index - 1]
        }
        // Without a file, `-S` sources Session.vim in the working directory.
        func file() -> LaunchedCode { next().map { scriptFile($0, interpreter: name) } ?? .unnamed(interpreter: name) }
        while let word = next(), word != "--" {
            if word.hasPrefix("+") {
                // "+", "+12" and "+/word" place the cursor; any other is a command.
                let command = word.dropFirst()
                if !command.allSatisfy(\.isNumber), !command.hasPrefix("/") { return .inline(interpreter: name) }
            } else if word.hasPrefix("--") {
                if word == "--cmd" { return .inline(interpreter: name) }
                // What follows these goes to another Vim, a server.
                if word.hasPrefix("--remote") { return .program(executable) }
                guard let takes = vimOptions.words[word] else { return .unnamed(interpreter: name) }
                if takes == .required { _ = next() }
            } else if word.hasPrefix("-"), word.count > 1 {
                var letters = word.dropFirst()
                while let letter = letters.popFirst() {
                    switch letter {
                    case "c": return .inline(interpreter: name)
                    case "S": return file()
                    // In Ex mode `-s` is silence; elsewhere it names a file of keystrokes.
                    case "s" where !isExMode: return file()
                    case "e", "E": isExMode = true
                    case "v": isExMode = false
                    case "t", "q":
                        if letters.isEmpty { _ = next() }
                        letters.removeAll()
                    case "w":
                        if letters.first?.isNumber != true { _ = next() }
                        letters.removeAll()
                    case "n" where letters.first == "b": letters.removeAll()
                    default:
                        switch vimOptions.letters[letter] {
                        case .required: _ = next()
                        // "-o2", "-V9file".
                        case .attached: letters.removeAll()
                        case nil: return .unnamed(interpreter: name)
                        default: break
                        }
                    }
                }
            }
        }
        return isExMode ? .standardInput(interpreter: name) : .program(executable)
    }

    /// Vim's options but those `edited` reads by name, from its manual page.
    private static let vimOptions = Options(
        "AbCdDfFgHhi:lLmMnNo::O::p::rRsT:u:U:V::W:xXyYZ?",
        words: """
                --clean --echo-wid --help --literal --nofork --noplugin --not-a-term --ttyfail --version --serverlist
                --startuptime: --log: --servername: --socketid: --windowid: --gui-dialog-file: --clientserver: --role:
                """)

    // MARK: - Swift

    /// The script a Swift tool named `name` runs, nil when the command line names none. The
    /// frontend runs one in immediate mode, `-interpret` anywhere in its line or passed on to
    /// it (`-Xfrontend -interpret`); the `swift` driver runs the file it is given, by replacing
    /// itself with the frontend, or a program beside it. The toolchain's `swift` is a link to
    /// the frontend, which acts as the driver its file name says.
    private static func swift(_ name: String, arguments: [String]) -> LaunchedCode? {
        let isDriver = name.lowercased() == "swift"
        guard isDriver || arguments.contains("-interpret") else { return nil }
        // A first word without a "." or "/" names another program beside the driver: `swift
        // build` runs swift-build.
        if isDriver, let first = arguments.first, !first.hasPrefix("-"), !first.contains("."), !first.contains("/") {
            return .unnamed(interpreter: name)
        }
        switch scan(arguments, swiftOptions, each: { option, _, _ in option == "-e" }) {
        case .operand(let index): return scriptFile(arguments[index], interpreter: name)
        case .standardInput: return .standardInput(interpreter: name)
        case .stopped: return .inline(interpreter: name)
        case .unlisted, .nothing: return .unnamed(interpreter: name)
        }
    }

    /// The swift driver's options, and the frontend's before a script it runs, from
    /// `swift --help` and the line the driver gives the frontend.
    private static let swiftOptions = Options(
        words: """
                -e: -D: -F: -I: -L: -j: -l: -module-name: -sdk: -target: -Xcc: -Xlinker: -Xfrontend: -Xllvm: -swift-version:
                -enable-upcoming-feature: -enable-experimental-feature: -plugin-path: -load-plugin-library:
                -load-plugin-executable: -load-resolved-plugin: -external-plugin-path: -in-process-plugin-server-path:
                -cas-plugin-path: -resource-dir: -module-cache-path: -framework: -working-directory: -strict-concurrency:
                -frontend -interpret -g -gnone -v -O -Onone -Ounchecked -Osize -suppress-warnings -warnings-as-errors
                -parse-as-library -enable-bare-slash-regex -enable-testing -color-diagnostics -no-color-diagnostics
                -enable-objc-interop -stack-check -static-stdlib -disable-implicit-concurrency-module-import
                -disable-implicit-string-processing-module-import -wmo -whole-module-optimization -typecheck -parse -c -o:
                -emit-module -emit-object -emit-executable -emit-library -emit-sil -emit-ir -emit-assembly -static
                -D* -j* -I/* -L/* -F/*
                """,
        isGrouped: false)

    // MARK: - Programs

    /// What a program is to a command line that runs it.
    private enum Kind {
        /// The code is a script file, inline, or standard input, never its own.
        case interpreter(Interpreter)
        /// An interpreter only in a command line: a job run through java runs its jar, not
        /// Apple's `/usr/bin/java`. A running JVM keeps its own name and signer, as a program
        /// rather than a script.
        case launcher(Interpreter)
        /// A runtime that is also a program of its own: given a script file it runs it as an
        /// interpreter does, and given one of its commands it runs its own code (`hosted`). A
        /// running one whose line starts with a title (`isTitle`) reads as the program.
        case runtime(Runtime)
        /// It runs the command in its operands, by replacing itself with it or starting it as
        /// a child.
        case wrapper(Wrapper)
        /// A wrapper only when its first word is one of these commands, each with options and
        /// operands of its own; with any other it runs its own code.
        case subcommands([String: Wrapper])
        /// It starts an account's login shell (`switched`).
        case su
        /// Apple's Swift tools, by signing identifier, and the stubs `/usr/bin/swift` and
        /// `swiftc` (`swift`).
        case swift
        /// An editor that runs the Vim script it is given (`edited`).
        case vim
        /// It starts the app it names (`opened`).
        case open
        /// It runs the program after its `-exec` (`found`).
        case find
        /// It adds words from its standard input to the command it runs, which is then not
        /// the one in its line.
        case xargs
    }

    /// The kind of the program an identity names, nil for one that runs only its own code.
    /// "python3.14", "perl5.34" and "node25" are their interpreters too, and so is the
    /// "Python" in a Python framework's app.
    private static func kind(of identity: Identity) -> Kind? {
        let name = identity.name.lowercased()
        if identity.isApples, let launcher = applesLaunchers[name] { return launcher }
        return programs[name] ?? programs[String(name.reversed().drop { $0.isNumber || $0 == "." }.reversed())]
    }

    /// What an interpreter's option says of the code it runs.
    private enum Decides {
        /// The command line holds the code (`-c`, `-e`).
        case code
        /// What runs is a module, a package's script or a server the option asks for, by name:
        /// code the command line does not hold.
        case named
        case standardInput
        /// The option's value is the file the code is in.
        case file
    }

    private struct Interpreter {
        var options: Options
        var decides: [String: Decides]
        /// The options that read the code from the standard input when "-" is their value.
        var dashIsInput: Set<String> = []
        /// What the first operand is: a script file, the code itself (awk), or the name of
        /// what runs, a class (java) or a target (make).
        var operand = Operand.script
        /// Without code named, the interpreter reads standard input; make reads the makefile
        /// in its working directory.
        var readsStandardInput = true
        /// Without code named, the line reads as the program itself: only its file name says it
        /// is this interpreter, and nothing on the line that another publisher's program of the
        /// name would not have.
        var isItselfWithoutCode = false
        /// The code the command line holds is a shell's commands, whose first word can name a
        /// file to run.
        var codeIsCommands = false
        /// A running process of this interpreter whose line starts with a title (`isTitle`)
        /// reads as the program, as every runtime's does.
        var isProgramUnderATitle = false
        /// A script of this interpreter can write a title over its process's line (node's
        /// `process.title`, perl's and ruby's `$0`, php's `cli_set_process_title`, Python's
        /// setproctitle), and the interpreter runs no code of its own. A running process of it
        /// whose line starts with a title (`isTitle`) and has a word after it runs code the
        /// line no longer names.
        var writesItsTitle = false

        enum Operand { case script, code, name }
    }

    private struct Runtime {
        var options: Options
        var decides: [String: Decides]
        /// The first operands that are not what runs.
        var subcommands: [String: Subcommand]
        /// Whether the first operand is a script file, and not one of the runtime's commands,
        /// a name or a URL.
        var isScriptFile: @Sendable (String) -> Bool

        enum Subcommand {
            /// What runs is named after it, as without it (`deno run`, `dotnet exec`).
            case runs
            /// The words after it hold the code (`deno eval`).
            case code
        }
    }

    private struct Wrapper {
        var options: Options
        /// The options with which the command is not followed: what runs is not the operand
        /// as given.
        var stops: [String: Stop] = [:]
        /// The options that take the PATH from the command's environment, with no value or with
        /// "PATH" as theirs (env's `-i` and `-u PATH`).
        var dropsPath: Set<String> = []
        /// What comes before the command: `script`'s transcript file, `login`'s user, `env`'s
        /// assignments, or sudo's, which it takes among its options, or the root folder `chroot`
        /// runs the command under: another one has another file at the command's path.
        var before = Before.nothing
        /// Given no command, the wrapper runs only its own code: it holds an assertion, prints
        /// the environment or the architecture, or its usage. The others start a shell the
        /// command line does not name (`script`, `login`, `screen`, `chroot`).
        var runsItselfWithoutCommand = false
        /// arch: it runs its operand only under its own file name, and when the command line
        /// names an architecture (`archRunsItsOperand`).
        var choosesAnArchitecture = false
        /// nice: its first word can be the increment itself, a number after a dash with its
        /// own sign ("-10", "--10"). Anywhere else it is an option nice does not have.
        var firstWordCanBeAnIncrement = false

        enum Before { case nothing, oneOperand, assignments, assignmentsAmongOptions, rootFolder }

        enum Stop {
            /// What runs is not known: a command in the option's value, the operands run by a
            /// shell or a session (`sudo -s`, `screen -X`), or a program found where the option
            /// says (`env -P`).
            case notFollowed
            /// No command runs: the option only asks about the command, or does something
            /// else (`sudo -l`, `-v`, `-e`).
            case runsNoNamedFile
            /// The option has the wrapper do something of its own instead, whatever its operands:
            /// change a running process (`taskpolicy -p`).
            case runsItself
            /// The option's value is the root folder the command runs under (`sudo -R`):
            /// another one has another file at the command's path, and in this Mac's the
            /// command is still not followed.
            case changesRoot
        }
    }

    // MARK: - Options

    /// The options a program takes, written as its getopt(3) string: each letter, followed by
    /// ":" when it takes a value, in the rest of its word or in the next word, or by "::"
    /// when it takes one only in the rest of its word. `words` are the options that are a
    /// whole word, separated by spaces: long options, and the options of a program whose
    /// letters do not group. Each has the same marks, its value after "=" or in the next word;
    /// one that ends in "*" stands for every option that starts so and is whole in its word
    /// ("-Dname=value").
    ///
    /// From each program's manual page, usage or source, as its table says. An option no
    /// table lists is not known to take a value, or to leave what runs as it is: a command
    /// line is not read past one (`End.unlisted`).
    private struct Options {
        enum Value {
            case none
            /// In the rest of the word, or after "=", else the next word.
            case required
            /// Only in the rest of the word, or after "=".
            case attached
            /// As `attached`, else the next word when that is not an option (`deno --lock`).
            case nextUnlessAnOption
            /// As `nextUnlessAnOption`, but for a word with a JavaScript or TypeScript file's
            /// extension: some releases of the program take no value in the next word, and there
            /// it is the script.
            case nextUnlessAScript
            /// Octal digits in the same word ("-l012"), and the letters after them are options
            /// again ("-lne").
            case octal
            /// As `octal`, or "x" and hexadecimal digits ("-0777", "-0x1F").
            case octalOrHex
        }

        var letters: [Character: Value] = [:]
        var words: [String: Value] = [:]
        var prefixes: [String] = []
        /// A word that starts with "+" is options turned off ("+o posix"), as in shells.
        /// Elsewhere it is a file name.
        var plusOptions = false
        /// Any long option that holds its value ("--useJIT=false") is one, listed or not.
        var anyWithValue = false
        /// The options of an engine the program hands on to it (node's V8), by name without
        /// the dashes, each with whether it takes a value: read as the engine reads them
        /// (`V8Options`).
        var engine: [String: Bool] = [:]
        /// An underscore in an option's name reads as a dash ("--max_old_space_size").
        var underscoresAreDashes = false
        /// What "-" alone is.
        var dash = Dash.standardInput
        /// An option is the same in either case and after one dash or two ("-File", "--file"):
        /// `words` has it in lower case, after one.
        var isCaseless = false
        /// Each long option is one after a single dash too ("-norc"), where no option of
        /// letters stands before it; after one, the word is letters.
        var longOptionsTakeOneDash = false

        enum Dash {
            /// The program reads its standard input.
            case standardInput
            /// An option of its own (env's, for `-i`).
            case option
            /// The end of the options, as "--" is: the shells'. A script that begins
            /// "#!/bin/sh -" has its path after one.
            case endOfOptions
            /// An operand like any other, a file of that name (csh).
            case operand
        }

        /// `special` gives the options whose value no mark says, by name ("-l", "--lock").
        /// A program whose letters do not group (`isGrouped` false) has them in `words`.
        init(_ letters: String = "", words: String = "", special: [String: Value] = [:], plusOptions: Bool = false,
             anyWithValue: Bool = false, engine: [String: Bool] = [:], underscoresAreDashes: Bool = false,
             dash: Dash = .standardInput, longOptionsTakeOneDash: Bool = false, isCaseless: Bool = false,
             isGrouped: Bool = true) {
            precondition(isGrouped || letters.isEmpty)
            var rest = Substring(letters)
            // A leading "+" has getopt stop at the first operand, as every reading here does.
            if rest.hasPrefix("+") { rest.removeFirst() }
            while let letter = rest.popFirst() {
                let colons = rest.prefix { $0 == ":" }.count
                rest.removeFirst(colons)
                self.letters[letter] = colons == 0 ? Value.none : colons == 1 ? .required : .attached
            }
            for var word in words.split(whereSeparator: \.isWhitespace) {
                if word.hasSuffix("*") {
                    prefixes.append(String(word.dropLast()))
                    continue
                }
                let takes: Value = word.hasSuffix("::") ? .attached : word.hasSuffix(":") ? .required : .none
                while word.hasSuffix(":") { word.removeLast() }
                self.words[String(word)] = takes
            }
            for (option, takes) in special {
                if self.words[option] != nil || option.count != 2 { self.words[option] = takes } else { self.letters[option.last!] = takes }
            }
            self.plusOptions = plusOptions
            self.anyWithValue = anyWithValue
            self.engine = engine
            self.underscoresAreDashes = underscoresAreDashes
            self.dash = dash
            self.longOptionsTakeOneDash = longOptionsTakeOneDash
            self.isCaseless = isCaseless
        }

        /// The whole-word option `argument` is, with the value it holds after "=".
        func word(_ argument: String) -> (name: String, takes: Value, attached: Substring?)? {
            var argument = argument
            if isCaseless { argument = (argument.hasPrefix("--") ? String(argument.dropFirst()) : argument).lowercased() }
            if underscoresAreDashes {
                let name = argument.prefix { $0 != "=" }
                argument = name.replacingOccurrences(of: "_", with: "-") + argument.dropFirst(name.count)
            }
            if let takes = words[argument] { return (argument, takes, nil) }
            if let equals = argument.firstIndex(of: "=") {
                let name = String(argument[..<equals])
                let value = argument[argument.index(after: equals)...]
                if let takes = words[name] { return (name, takes, value) }
                if anyWithValue, name.hasPrefix("--") { return (name, .attached, value) }
            }
            if let prefix = prefixes.first(where: { argument.hasPrefix($0) }) { return (prefix, .none, nil) }
            return engineOption(argument)
        }

        /// The option of the engine `argument` is, after one dash or two, with the value it
        /// holds after "="; a switch can have "no-" or "no" before its name.
        private func engineOption(_ argument: String) -> (name: String, takes: Value, attached: Substring?)? {
            guard !engine.isEmpty else { return nil }
            let word = argument.dropFirst(argument.hasPrefix("--") ? 2 : 1)
            let name = String(word.prefix { $0 != "=" })
            let value = name.count < word.count ? word.dropFirst(name.count + 1) : nil
            if let takesValue = engine[name] { return ("--" + name, takesValue ? .attached : .none, value) }
            let isOff = ["no-", "no"].contains { name.hasPrefix($0) && engine[String(name.dropFirst($0.count))] == false }
            return isOff ? ("--" + name, .none, nil) : nil
        }
    }

    /// Where the options of a command line end.
    private enum End {
        /// At the first operand, the word at this index.
        case operand(Int)
        /// At "-", where it stands for the standard input.
        case standardInput
        /// At an option the table does not list.
        case unlisted
        /// With the command line.
        case nothing
        /// Where the caller stopped, at an option that decides.
        case stopped
    }

    /// Reads the options before the first operand, from the word at `start`. `each` is given
    /// every option by its name ("-c", "--eval"), the value it takes if the line has it, and
    /// the index of the word after the two; it returns true to stop there.
    private static func scan(
        _ arguments: [String], _ options: Options, from start: Int = 0, each: (_ option: String, _ value: String?, _ next: Int) -> Bool
    ) -> End {
        var index = start
        var lettersRead = false
        func value(_ takes: Options.Value, attached: Substring?) -> String? {
            if let attached { return takes == .none ? nil : String(attached) }
            switch takes {
            case .required: break
            case .nextUnlessAnOption, .nextUnlessAScript:
                guard index < arguments.count, !arguments[index].hasPrefix("-") else { return nil }
                if takes == .nextUnlessAScript, isJavaScriptFile(arguments[index]) { return nil }
            case .none, .attached, .octal, .octalOrHex: return nil
            }
            guard index < arguments.count else { return nil }
            index += 1
            return arguments[index - 1]
        }
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            let rest = index < arguments.count ? End.operand(index) : .nothing
            if argument == "--" { return rest }
            if argument == "-" {
                switch options.dash {
                case .standardInput: return .standardInput
                case .endOfOptions: return rest
                case .operand: return .operand(index - 1)
                case .option:
                    if each(argument, nil, index) { return .stopped }
                    continue
                }
            }
            let isPlus = options.plusOptions && argument.hasPrefix("+")
            guard argument.count > 1, argument.hasPrefix("-") || isPlus else { return .operand(index - 1) }
            let afterOneDash = options.longOptionsTakeOneDash && !lettersRead && !argument.hasPrefix("--")
            if !isPlus, let word = options.word(argument) ?? (afterOneDash ? options.word("-" + argument) : nil) {
                if each(word.name, value(word.takes, attached: word.attached), index) { return .stopped }
                continue
            }
            guard !argument.hasPrefix("--") else { return .unlisted }
            lettersRead = true
            var letters = argument.dropFirst()
            while let letter = letters.popFirst() {
                guard let takes = options.letters[letter] else { return .unlisted }
                switch takes {
                case .octal: letters = letters.drop { ("0"..."7").contains($0) }
                case .octalOrHex:
                    letters = letters.first == "x" ? letters.dropFirst().drop(while: \.isHexDigit) : letters.drop { ("0"..."7").contains($0) }
                case .none:
                    if each("-\(letter)", nil, index) { return .stopped }
                case .required, .attached, .nextUnlessAnOption, .nextUnlessAScript:
                    let taken = value(takes, attached: letters.isEmpty ? nil : letters)
                    if each("-\(letter)", taken, index) { return .stopped }
                    letters.removeAll()
                }
            }
        }
        return .nothing
    }

    /// Whether a word is the name of a JavaScript or TypeScript file, by its extension.
    private static func isJavaScriptFile(_ word: String) -> Bool {
        ["js", "jsx", "ts", "tsx", "mjs", "cjs", "mts", "cts"].contains((word as NSString).pathExtension)
    }

    // MARK: - Tables

    private static let shellDecides: [String: Decides] = ["-c": .code, "-s": .standardInput]

    /// bash's letters are those of its `set`, and its own; `-O` takes a shell option. `-I`,
    /// `--debug` and `--protected` are in no manual page: macOS's bash (3.2) takes them, and
    /// runs its script. It takes each long option after one dash as well, before its letters.
    private static let bash = Interpreter(
        options: Options(
            "abefhkmnptuvxBCEHIPTcilrsDo:O:",
            words: """
                --debug --debugger --dump-po-strings --dump-strings --help --init-file: --rcfile: --login --noediting
                --noprofile --norc --posix --protected --restricted --verbose --version
                """,
            plusOptions: true, dash: .endOfOptions, longOptionsTakeOneDash: true),
        decides: shellDecides, codeIsCommands: true)

    /// Every letter is one of zsh's options (zshoptions, "Single letter options"; `-O` is a
    /// flag of its own, CORRECT_ALL), and every long option the name of one.
    private static let zsh = Interpreter(
        options: Options(
            "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghiklmnprstuvwxyo:", words: "--emulate: --help --version --*",
            plusOptions: true, dash: .endOfOptions),
        decides: shellDecides, codeIsCommands: true)

    /// Every program a command line is read by, under the name its identity gives. Each one's
    /// options are from its manual page, unless its entry says where else.
    private static let programs: [String: Kind] = [
        "sh": .interpreter(bash), "bash": .interpreter(bash), "zsh": .interpreter(zsh),
        // Options from ksh's own manual (`ksh --man`), where a long option is the name of one
        // of its options, with "no" before it to turn it off ("--globstar", "--noglob").
        "ksh": .interpreter(Interpreter(
            options: Options("abcefhiklmnprstuvxBCDEGHo:R:T:", words: "--*", plusOptions: true, dash: .endOfOptions),
            decides: shellDecides, codeIsCommands: true)),
        "csh": .interpreter(tcsh), "tcsh": .interpreter(tcsh),
        "dash": .interpreter(Interpreter(
            options: Options("aCefnuvxIimqVEbclso:", plusOptions: true, dash: .endOfOptions), decides: shellDecides,
            codeIsCommands: true)),
        // Options from fish's own table (`src/bin/fish.rs`, 4.10). It opens a file named "-".
        "fish": .interpreter(Interpreter(
            options: Options(
                "hPilNnvc:C:p:d:f:D:o:",
                words: """
                --command: --init-command: --features: --debug: --debug-output: --debug-stack-frames: --interactive --login
                --no-config --no-execute --print-rusage-self --print-debug-categories --profile: --profile-startup:
                --private --help --version
                """,
                dash: .operand),
            decides: ["-c": .code, "--command": .code], isItselfWithoutCode: true, codeIsCommands: true)),
        "pwsh": .interpreter(powerShell),
        // Letters from CPython's getopt string (`Python/getopt.c`).
        "python": .interpreter(Interpreter(
            options: Options(
                "bBc:dEhiIJm:OPqRsStuvVW:xX:?", words: "--check-hash-based-pycs: --help --help-all --help-env --help-xoptions --version"),
            decides: ["-c": .code, "-m": .named], writesItsTitle: true)),
        // Options from PyPy's own table (`pypy/interpreter/app_main.py`), for Python 3 and 2.7.
        "pypy": .interpreter(Interpreter(
            options: Options(
                "3bBc:dEhiIm:OPqQ:RsStuUvVW:X:?", words: "--check-hash-based-pycs: --help --info --jit: --version -funroll-loops"),
            decides: ["-c": .code, "-m": .named], isItselfWithoutCode: true, writesItsTitle: true)),
        "perl": .interpreter(Interpreter(
            options: Options("acC::d::D::e:E:fF::ghi::I:m:M:npsStTuUvV::wWx::X", special: ["-l": .octal, "-0": .octalOrHex]),
            decides: ["-e": .code, "-E": .code], writesItsTitle: true)),
        "ruby": .interpreter(Interpreter(
            options: Options(
                "0::aC:cde:E:F::hi::I:K::lnpr:sST::UvwW::x::y",
                words: """
                --copyright --debug --verbose --version --help --yydebug --jit --yjit --rjit --mjit --encoding:
                --external-encoding: --internal-encoding: --enable: --disable: --dump: --backtrace-limit: --parser:
                --crash-report: --enable-* --disable-* --jit-* --yjit-* --rjit-* --mjit-*
                """),
            decides: ["-e": .code], writesItsTitle: true)),
        // Options from `php --help`.
        "php": .interpreter(Interpreter(
            options: Options("ac:nd:ef:hilmr:B:R:F:E:HS:t:svwz:qC", words: "--ini --rf: --rc: --re: --rz: --ri: --help --version"),
            decides: ["-r": .code, "-R": .code, "-B": .code, "-E": .code, "-S": .named, "-f": .file, "-F": .file], writesItsTitle: true)),
        // Options from `node --help` (26), where a boolean has a `--no-` form too, with the
        // options of V8 (`V8Options`), and the ones with a value that earlier releases had.
        // Node reads an underscore in any option's name as a dash. Its manual page has the path
        // of `--config-file` only after "=". Under its older name, `--experimental-config-file`,
        // some releases take it in the next word too (24.11, 26.0) and later ones do not, and
        // from 19 on `--experimental-specifier-resolution` takes no next word either.
        "node": .interpreter(Interpreter(
            options: Options(
                words: """
                --abort-on-uncaught-exception --addons --allow-addons --allow-child-process --allow-ffi --allow-fs-read:
                --allow-fs-vfs --allow-fs-write: --allow-inspector --allow-net --allow-openssl-store --allow-wasi
                --allow-worker --async-context-frame --bench --bench-isolation: --bench-name-pattern: --bench-reporter:
                --bench-reporter-destination: --bench-samples: --bench-warmup: --build-sea: --build-snapshot
                --build-snapshot-config: --check --completion-bash --conditions: --config-file:: --cpu-prof
                --cpu-prof-dir: --cpu-prof-interval: --cpu-prof-name: --debug-port: --deprecation --diagnostic-dir:
                --disable-proto: --disable-sigusr1 --disable-warning: --disable-wasm-trap-handler
                --disallow-code-generation-from-strings --dns-result-order: --enable-etw-stack-walking --enable-fips
                --enable-fips-indicator-events --enable-network-family-autoselection --enable-source-maps --entry-url
                --env-file: --env-file-if-exists: --eval: --experimental-addon-modules --experimental-bench
                --experimental-default-config-file --experimental-detect-module
                --experimental-eventsource --experimental-ffi --experimental-global-navigator
                --experimental-import-meta-resolve --experimental-import-text --experimental-inspector-network-resource
                --experimental-loader: --experimental-network-inspection --experimental-package-map:
                --experimental-print-required-tla --experimental-repl-await --experimental-require-module
                --experimental-sea-config: --experimental-sqlite --experimental-storage-inspection
                --experimental-stream-iter --experimental-strip-types --experimental-test-coverage
                --experimental-test-isolation: --experimental-test-module-mocks --experimental-test-tag-filter:
                --experimental-vfs --experimental-vm-modules --experimental-web-worker --experimental-websocket
                --experimental-webstorage --experimental-worker-inspection --expose-gc --extra-info-on-fatal-exception
                --force-async-hooks-checks --force-context-aware --force-fips::
                --force-node-api-uncaught-exceptions-policy --frozen-intrinsics --global-search-paths --heap-prof
                --heap-prof-dir: --heap-prof-interval: --heap-prof-name: --heapsnapshot-near-heap-limit:
                --heapsnapshot-signal: --help --icu-data-dir: --import: --input-type: --insecure-http-parser --inspect::
                --inspect-brk:: --inspect-port: --inspect-publish-uid: --inspect-wait:: --interactive
                --interpreted-frames-native-stack --jitless --loader: --localstorage-file: --max-http-header-size:
                --max-old-space-size-percentage: --network-family-autoselection
                --network-family-autoselection-attempt-timeout: --node-memory-debug --node-snapshot --openssl-config:
                --openssl-legacy-provider --openssl-shared-config --pending-deprecation --permission --permission-audit
                --preserve-symlinks --preserve-symlinks-main --print: --process-timeout: --prof --prof-process
                --redirect-warnings: --report-compact --report-dir: --report-directory: --report-exclude-env
                --report-exclude-network --report-filename: --report-on-fatalerror --report-on-process-timeout
                --report-on-signal --report-signal: --report-uncaught-exception --require: --require-module --run:
                --secure-heap: --secure-heap-min: --snapshot-blob: --strip-types --test --test-concurrency:
                --test-coverage-branches: --test-coverage-exclude: --test-coverage-functions:
                --test-coverage-include-all --test-coverage-include: --test-coverage-lines: --test-force-exit
                --test-global-setup: --test-isolation: --test-name-pattern: --test-only --test-random-seed:
                --test-randomize --test-reporter: --test-reporter-destination: --test-rerun-failures: --test-shard:
                --test-skip-pattern: --test-timeout: --test-update-snapshots --throw-deprecation --title:
                --tls-cipher-list: --tls-keylog: --tls-max-v1.2 --tls-max-v1.3 --tls-min-v1.0 --tls-min-v1.1
                --tls-min-v1.2 --tls-min-v1.3 --trace-deprecation --trace-env --trace-env-js-stack
                --trace-env-native-stack --trace-event-categories: --trace-event-file-pattern: --trace-exit
                --trace-promises --trace-require-module: --trace-sigint --trace-sync-io --trace-tls --trace-uncaught
                --trace-warnings --track-heap-objects --unhandled-rejections: --use-bundled-ca --use-env-proxy
                --use-largepages: --use-openssl-ca --use-system-ca --v8-options --v8-pool-size: --version --vfs-load:
                --warnings --watch --watch-kill-signal: --watch-path: --watch-preserve-output --webstorage
                --worker-snapshot --zero-fill-buffers -C: -c -e: -h -i -p: -pe: -r: -v --no-*
                --max-old-space-size:: --max-semi-space-size:: --stack-size:: --stack-trace-limit:: --perf-basic-prof
                --perf-basic-prof-only-functions --perf-prof --perf-prof-unwinding-info --harmony*
                --experimental-default-type:
                --experimental-policy: --policy-integrity: --experimental-permission --experimental-modules
                --experimental-json-modules --experimental-wasm-modules --experimental-fetch --experimental-global-webcrypto
                --experimental-global-customevent --experimental-network-imports --experimental-top-level-await
                --experimental-shadow-realm --experimental-transform-types --experimental-test-snapshots
                --experimental-wasi-unstable-preview1 --experimental-worker --experimental-report --experimental-watch
                """,
                special: [
                    "--experimental-config-file": .nextUnlessAScript, "--experimental-specifier-resolution": .nextUnlessAScript,
                    "--es-module-specifier-resolution": .nextUnlessAScript,
                ],
                engine: V8Options.takesValue, underscoresAreDashes: true, isGrouped: false),
            decides: ["-e": .code, "--eval": .code, "-p": .code, "--print": .code, "-pe": .code, "--run": .named], writesItsTitle: true)),
        // `-i` has it ask for its script a line at a time. `-P` is in no manual page: it
        // takes it, and runs its script.
        "osascript": .interpreter(Interpreter(options: Options("l:is:e:P"), decides: ["-e": .code, "-i": .standardInput])),
        // Options from `jsc --help`. Any other with a value is one of its VM's ("--useJIT=false").
        "jsc": .interpreter(Interpreter(
            options: Options(
                words: """
                -d -s -e: -f: -h --help -i -m -p: -x --signal-expected --sample --test262-async --strict-file::
                --module-file:: --exception:: --ignoreUncaughtExceptions --watchdog-exception-ok --dumpException --footprint
                --options --dumpOptions --crash-vm:: --destroy-vm --can-block-is-false --singleStringSubArgList::
                --wasm-debugger::
                """,
                anyWithValue: true, isGrouped: false),
            decides: ["-e": .code, "-f": .file, "--strict-file": .file, "--module-file": .file])),
        "tclsh": .interpreter(Interpreter(options: Options(words: "-encoding:", isGrouped: false), decides: [:])),
        "wish": .interpreter(Interpreter(
            options: Options(words: "-encoding: -colormap: -display: -geometry: -name: -sync -use: -visual:", isGrouped: false),
            decides: [:])),
        // `-j` and `-l` take a number in the next word, when it is there. `-N` is macOS's.
        "make": .interpreter(Interpreter(
            options: Options(
                "bBC:deEf:hiI:j::kl::LmnN:o:pqrRsStvwW:",
                words: """
                --always-make --directory: --debug:: --environment-overrides --file: --makefile: --ignore-errors
                --include-dir: --jobs:: --keep-going --load-average:: --max-load:: --check-symlink-times --just-print
                --dry-run --recon --old-file: --assume-old: --print-data-base --question --no-builtin-rules
                --no-builtin-variables --silent --quiet --no-keep-going --stop --touch --version --print-directory
                --no-print-directory --what-if: --new-file: --assume-new: --warn-undefined-variables --help
                --NeXT-option:
                """,
                special: ["-j": .nextUnlessAnOption, "-l": .nextUnlessAnOption]),
            decides: ["-f": .file, "--file": .file, "--makefile": .file], dashIsInput: ["-f", "--file", "--makefile"],
            operand: .name, readsStandardInput: false)),
        "expect": .interpreter(Interpreter(
            options: Options("b:c:dD:f:inNv"), decides: ["-c": .code, "-f": .file, "-b": .file], dashIsInput: ["-f", "-b"])),
        "awk": .interpreter(Interpreter(
            options: Options("f:F:v:d::", words: "-safe -version --version --csv"), decides: ["-f": .file], dashIsInput: ["-f"],
            operand: .code)),
        // After `-e` code, lua also runs a script the line names: read as the code alone.
        "lua": .interpreter(Interpreter(options: Options("e:il:vEW"), decides: ["-e": .code], isProgramUnderATitle: true)),

        // With the old names Java 8's launcher turns into today's ("-mx512m" for "-Xmx512m"),
        // some of which later launchers still take.
        "java": .launcher(Interpreter(
            options: Options(
                words: """
                -jar: -cp: -classpath: --class-path: -p: --module-path: --upgrade-module-path: --add-modules:
                --enable-native-access: --limit-modules: --source: -m: --module: -d: --describe-module: --add-reads:
                --add-exports: --add-opens: --patch-module: --finalization: --illegal-native-access:
                --sun-misc-unsafe-memory-access: -version -showversion --version --show-version
                --show-module-resolution -? -h -help --help -X --help-extra --dry-run --validate-modules --list-modules
                --enable-preview -ea -da -esa -dsa -enableassertions -disableassertions -enablesystemassertions
                -disablesystemassertions -verbose -server -client -D* -X* -ea:* -da:* -enableassertions:*
                -disableassertions:* -agentlib:* -agentpath:* -javaagent:* -splash:* -verbose:*
                --disable-@files --illegal-access:: -noverify -verify -verifyremote -verbosegc -noclassgc -t -tm
                -debug -ss* -oss* -ms* -mx*
                """,
                isGrouped: false),
            decides: ["-jar": .file, "-m": .named, "--module": .named], operand: .name)),

        // Options from Bun's own declarations (`src/runtime/cli/Arguments.rs`); one whose value
        // is optional takes it only after "=". Bun runs an absolute path or one that starts with
        // "./" as a file, and a name with a source file's extension too; after `run`, a script
        // of that name in package.json would run first, which the line does not show.
        "bun": .runtime(Runtime(
            options: Options(
                "F:bc::d:e:hil:p:r:u:v",
                words: """
                --all --aot --aot-allow-code-from-disk --aot-build-id --aot-checked: --aot-decode-crash-report:
                --aot-graph-fd: --aot-huge-heap --aot-program-file: --breakpoint-resolve: --bun --check --conditions:
                --config:: --console-depth: --cpu-prof --cpu-prof-dir: --cpu-prof-interval: --cpu-prof-md
                --cpu-prof-name: --cron-period: --cron-title: --cwd: --debug-aot --define: --disable-warning:
                --disallow-code-generation-from-strings:: --dns-result-order: --drop: --elide-lines: --env-file: --eval:
                --experimental-http2-fetch --experimental-http3-fetch --experimental-stream-iter --expose-gc
                --expose-internals --extension-order: --feature: --fetch-preconnect: --filter: --heap-prof
                --heap-prof-dir: --heap-prof-interval: --heap-prof-md --heap-prof-name: --help --hot --if-present
                --ignore-dce-annotations --import: --insecure-http-parser --inspect:: --inspect-brk:: --inspect-wait::
                --install: --interactive --jsx-factory: --jsx-fragment: --jsx-import-source: --jsx-runtime:
                --jsx-side-effects --loader: --main-fields: --max-http-header-size:
                --network-family-autoselection-attempt-timeout: --no-addons --no-clear-screen --no-deprecation
                --no-env-file --no-exit-on-error --no-ffi-cc --no-install --no-macros --no-orphans --no-warnings
                --origin: --parallel --pending-deprecation --port: --prefer-latest --prefer-offline --preload:
                --preserve-symlinks --preserve-symlinks-main --print: --redirect-warnings: --redis-preconnect --require:
                --revision --runExternalCode --sequential --shell: --silent --smol --sql-preconnect --stack-trace-limit:
                --throw-deprecation --title: --tls-keylog: --trace-deprecation --trace-env --trace-env-js-stack
                --trace-env-native-stack --trace-event-categories: --trace-event-file-pattern: --trace-events-enabled
                --trace-exit --trace-warnings --tsconfig-override: --unhandled-rejections: --use-bundled-ca
                --use-openssl-ca --use-system-ca --user-agent: --version --watch --watch-kill-signal: --workspaces
                --zero-fill-buffers
                """),
            decides: ["-e": .code, "--eval": .code, "-p": .code, "--print": .code, "--aot-program-file": .file],
            subcommands: ["run": .runs],
            isScriptFile: { word in
                word.hasPrefix("/") || word.hasPrefix("./") || isJavaScriptFile(word)
            })),
        // Options from `deno run --help`, `deno serve --help` and `deno eval --help` (2.9); one
        // shown as `[=VALUE]` takes its value only in the same word. `--import` is `--preload`
        // under a name the help does not list. `deno run` runs a file, or else a task of that
        // name, a package or a URL: a word with a ":" or with neither a "/" nor an extension is
        // not read as a file.
        "deno": .runtime(Runtime(
            options: Options(
                "AE::I::L:N::P::R::S::VW::c:h::qr::",
                words: """
                --allow-all --allow-env:: --allow-ffi:: --allow-import:: --allow-net:: --allow-read:: --allow-run::
                --allow-scripts:: --allow-sys:: --allow-write:: --cached-only --cert: --check:: --conditions: --config:
                --coverage:: --deny-env:: --deny-ffi:: --deny-import:: --deny-net:: --deny-read:: --deny-run::
                --deny-sys:: --deny-write:: --env-file:: --ext: --frozen-lockfile:: --frozen:: --help:: --hmr --host:
                --ignore-env:: --ignore-read:: --import-map: --import: --inspect:: --inspect-brk:: --inspect-publish-uid:
                --inspect-wait:: --location: --lock --log-level: --min-dep-age: --no-check:: --no-clear-screen
                --no-code-cache --no-config --no-lock --no-npm --no-prompt --no-remote --node-modules-dir::
                --node-modules-linker: --open --parallel --permission-set:: --port: --preload: --quiet --reload::
                --require: --seed: --unsafely-ignore-certificate-errors:: --use-env-proxy --v8-flags:: --vendor::
                --version --watch:: --watch-exclude:: --watch-hmr:: --unstable*
                """,
                special: ["--lock": .nextUnlessAnOption]),
            decides: [:],
            subcommands: ["run": .runs, "serve": .runs, "eval": .code],
            isScriptFile: { word in !word.contains(":") && (word.contains("/") || !(word as NSString).pathExtension.isEmpty) })),
        // Options from Microsoft's page for the `dotnet` command: it runs an application's
        // .dll, and any other first word is one of its commands.
        "dotnet": .runtime(Runtime(
            options: Options(
                words: """
                --additionalprobingpath: --additional-deps: --fx-version: --roll-forward: --depsfile: --runtimeconfig:
                -d --diagnostics -h --help --info --list-runtimes --list-sdks --version
                """,
                isGrouped: false),
            decides: [:], subcommands: ["exec": .runs],
            isScriptFile: { ($0 as NSString).pathExtension.lowercased() == "dll" })),

        "swift-frontend": .swift, "swift-driver": .swift, "swift": .swift, "swiftc": .swift,
        "vim": .vim, "open": .open, "find": .find, "xargs": .xargs,

        "nohup": .wrapper(Wrapper(options: Options())),
        "nice": .wrapper(Wrapper(options: Options("n:"), runsItselfWithoutCommand: true, firstWordCanBeAnIncrement: true)),
        "time": .wrapper(Wrapper(options: Options("ahlo:p"), runsItselfWithoutCommand: true)),
        "caffeinate": .wrapper(Wrapper(options: Options("dimsut:w:"), runsItselfWithoutCommand: true)),
        "sandbox-exec": .wrapper(Wrapper(options: Options("f:n:p:D:"))),
        "arch": .wrapper(Wrapper(
            options: Options(words: "-arch: -d: -e: -c -h " + archNames.joined(separator: " "), isGrouped: false),
            runsItselfWithoutCommand: true, choosesAnArchitecture: true)),
        // env's -P names where to look for the program, a search that is not followed, and
        // -S holds the command in its value.
        "env": .wrapper(Wrapper(
            options: Options("+0C:iP:S:u:v", dash: .option), stops: ["-P": .notFollowed, "-S": .notFollowed],
            dropsPath: ["-i", "-", "-u"], before: .assignments,
            runsItselfWithoutCommand: true)),
        "script": .wrapper(Wrapper(options: Options("adeFkpqrt:T:"), before: .oneOperand)),
        "login": .wrapper(Wrapper(options: Options("fh:lpq"), before: .oneOperand)),
        "xcrun": .wrapper(Wrapper(options: Options(
            words: """
                -sdk: --sdk: -toolchain: --toolchain: -v --verbose -n --no-cache -k --kill-cache -l --log -f --find -r --run
                --show-sdk-path --show-sdk-version --show-sdk-build-version --show-sdk-platform-path
                --show-sdk-platform-version --show-toolchain-path -h --help --version
                """,
            isGrouped: false))),
        // Letters from sudo's getopt string (`src/parse_args.c`); `-h` is a host when one
        // follows it. -R changes the root folder before sudo runs the command, so the file
        // that runs is the one at the command's path under that folder; -e, -i and -s run an
        // editor or a shell; -l runs nothing, and says whether the command is allowed; -v,
        // -K, -V and --help run no command either.
        "sudo": .wrapper(Wrapper(
            options: Options(
                "+Aa:BbC:c:D:Eeg:Hh::iKklNnPp:R:r:SsT:t:U:u:Vv",
                words: """
                --askpass --auth-type: --background --bell --close-from: --login-class: --chdir: --preserve-env:: --edit
                --group: --set-home --help --host: --login --remove-timestamp --reset-timestamp --list --non-interactive
                --no-update --preserve-groups --prompt: --chroot: --role: --stdin --shell --type: --command-timeout:
                --other-user: --user: --version --validate
                """,
                special: ["-h": .nextUnlessAnOption]),
            stops: [
                "-R": .changesRoot, "--chroot": .changesRoot,
                "-i": .notFollowed, "-s": .notFollowed, "--login": .notFollowed, "--shell": .notFollowed,
                "-e": .runsNoNamedFile, "-l": .runsNoNamedFile, "-v": .runsNoNamedFile, "-K": .runsNoNamedFile, "-V": .runsNoNamedFile,
                "--edit": .runsNoNamedFile, "--list": .runsNoNamedFile, "--validate": .runsNoNamedFile,
                "--remove-timestamp": .runsNoNamedFile, "--version": .runsNoNamedFile, "--help": .runsNoNamedFile,
            ],
            before: .assignmentsAmongOptions)),
        // -X sends a command to a session that is running.
        "screen": .wrapper(Wrapper(
            options: Options("aAc:dDe:fh:ilLmOp:qrRs:S:t:T:UvxX", words: "-ls -list -wipe -ln -fn -fa"), stops: ["-X": .notFollowed])),
    ]

    /// The launchers followed only as macOS's own. Another publisher's program of such a name
    /// runs its own code, whatever its line reaches.
    private static let applesLaunchers: [String: Kind] = [
        "stdbuf": .wrapper(Wrapper(options: Options("e:i:o:"), runsItselfWithoutCommand: true)),
        // `-x` and `-X` are in its usage, not its manual page.
        "taskpolicy": .wrapper(Wrapper(
            options: Options("aBbc:d:g:j:l:m:P:p:S:st:Xx"), stops: ["-p": .runsItself], runsItselfWithoutCommand: true)),
        "chroot": .wrapper(Wrapper(options: Options("G:g:u:"), before: .rootFolder)),
        // `asuser` takes a uid, and the word after it is the program, whatever it is.
        "launchctl": .subcommands(["asuser": Wrapper(options: Options(), before: .oneOperand, runsItselfWithoutCommand: true)]),
        "su": .su,
    ]

    private static let tcsh = Interpreter(
        options: Options("bcdD::efFilmnqstvVxX", words: "--help --version", dash: .operand), decides: shellDecides, codeIsCommands: true)

    /// PowerShell's switches and the shortest form it takes each in, from its own parser
    /// (`CommandLineParameterParser.cs`, 7.7), in the order it tries them: "-f" is `-File`, and
    /// "-e" `-EncodedCommand`. What follows `-Command` is the code, all of it.
    private static let powerShell: Interpreter = {
        let switches = """
            version/v help/h ?/? login/l noexit/noe noprofile/nop nologo/nol noninteractive/noni socketservermode/so
            v2socketservermode/v2so servermode/s namedpipeservermode/nam sshservermode/sshs
            noprofileloadtime/noprofileloadtime interactive/i configurationfile/configurationfile: configurationname/config:
            custompipename/cus: commandwithargs/commandwithargs: cwa/cwa: command/c: windowstyle/w: file/f: isswait/isswait
            outputformat/o: of/o: inputformat/inp: if/if: executionpolicy/ex: ep/ep: encodedcommand/e: ec/e:
            encodedarguments/encodeda: ea/ea: settingsfile/settings: sta/sta mta/mta workingdirectory/wo: wd/wd:
            removeworkingdirectorytrailingcharacter/removeworkingdirectorytrailingcharacter token/to: utctimestamp/utc:
            """
        let decidedBy: [Substring: Decides] = [
            "file": .file, "command": .code, "commandwithargs": .code, "cwa": .code, "encodedcommand": .code, "ec": .code,
        ]
        var words: [String: String] = [:]
        var decides: [String: Decides] = [:]
        var dashIsInput: Set<String> = []
        for item in switches.split(whereSeparator: \.isWhitespace) {
            let parts = item.split(whereSeparator: { "/:".contains($0) })
            let (name, shortest) = (parts[0], parts[1])
            for count in shortest.count...name.count {
                let option = "-" + name.prefix(count)
                guard words[option] == nil else { continue }
                words[option] = option + (item.hasSuffix(":") ? ":" : "")
                decides[option] = decidedBy[name]
                if ["file", "command", "commandwithargs", "cwa"].contains(name) { dashIsInput.insert(option) }
            }
        }
        return Interpreter(
            options: Options(words: words.values.joined(separator: " "), isCaseless: true, isGrouped: false), decides: decides,
            dashIsInput: dashIsInput, isItselfWithoutCode: true, codeIsCommands: true)
    }()

    /// The options of arch that name an architecture, from its manual page.
    private static let archNames = ["-32", "-64", "-i386", "-x86_64", "-x86_64h", "-arm64", "-arm64e"]
}
