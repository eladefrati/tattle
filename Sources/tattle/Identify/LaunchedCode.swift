import Foundation

/// The code a command line runs, read from its words: a program's own, a script file an
/// interpreter runs, or code the command line holds or does not name. Startup signs a job
/// by what it starts (`started`), and Processes names and marks a process by what it runs
/// (`running`).
///
/// The options each interpreter and wrapper takes come from its manual page, and a runtime's
/// (`runtimes`) from where its table says. An option the tables do not list counts as taking
/// no value.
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
    /// the line is a running process's own, which the process can have written over.
    static func running(executable: String, arguments: [String]?, identity: Identity, startedAs: String? = nil) -> LaunchedCode {
        let name = (executable as NSString).lastPathComponent
        if swiftTools.contains(identity.name.lowercased()) {
            guard let arguments else { return .unnamed(interpreter: name) }
            if let code = swift(name, arguments: arguments) { return code }
        } else if let grammar = grammar(of: identity.name, in: interpreters) {
            if grammar.isProgramUnderATitle, isTitle(startedAs, of: executable) { return .program(executable) }
            return interpreted(by: name, arguments: arguments, grammar)
        } else if let grammar = grammar(of: identity.name, in: runtimes) {
            if isTitle(startedAs, of: executable) { return .program(executable) }
            return hosted(by: executable, arguments: arguments, grammar)
        } else if identity.name.lowercased() == "vim" {
            return edited(by: executable, arguments: arguments, startedAs: startedAs)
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

    /// What a command line starts: through any wrappers (`nohup`, `caffeinate`, `env`) to
    /// the program they run, and through java to the jar it runs, then as `running` reads
    /// it. `arguments` follow argv[0].
    ///
    /// A program that is not Apple's runs its own code, whatever its name and arguments say:
    /// a command line through one reads as that program, unless it reaches a script, which
    /// reads as a script whoever starts it.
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
        case .program, .undetermined:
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
        if let grammar = grammar(of: identity.name, in: launchers) {
            return interpreted(by: URL(fileURLWithPath: program).lastPathComponent, arguments: arguments, grammar)
        }
        // xargs adds words from its standard input to the command it runs.
        if identity.name == "xargs" { return .undetermined }
        if identity.name == "open" { return opened(arguments, identify, search: search, depth: depth) }
        if identity.name == "find", let code = found(arguments, identify, search: search, depth: depth) { return code }
        // arch runs its operand only when the command line names an architecture and does not
        // ask for its usage (-h). Without one,
        // and whenever it runs under another file name, the architectures and the file that
        // runs come from ARCHPREFERENCE or an archSettings plist, which may name another file
        // than the operand, or none.
        let isArch = identity.name == "arch"
        if isArch, URL(fileURLWithPath: program).lastPathComponent != "arch" { return .undetermined }
        guard let grammar = grammar(of: identity.name, in: wrappers) else {
            return running(executable: program, arguments: arguments, identity: identity)
        }
        // Given no command, some wrappers run only their own code.
        let alone = grammar.runsItselfWithoutCommand ? LaunchedCode.program(program) : .undetermined
        switch scan(arguments, grammar) {
        case .operand(var index):
            if isArch, !archRunsItsOperand(arguments) { return .undetermined }
            var search = search
            if grammar.operandsBeforeCommand == .one { index += 1 }
            if grammar.operandsBeforeCommand == .assignments {
                while index < arguments.count, arguments[index].contains("=") {
                    if arguments[index].hasPrefix("PATH=") { search.path = String(arguments[index].dropFirst(5)) }
                    index += 1
                }
            }
            guard index < arguments.count else { return alone }
            guard let command = located(arguments[index], on: search) else { return .undetermined }
            return started(command, Array(arguments[(index + 1)...]), identify, search: search, depth: depth + 1)
        case .nothing: return alone
        case .code, .named, .file, .standardInput: return .undetermined
        }
    }

    /// Whether arch's options name an architecture (`-arm64`, `-arch arm64`, `-64`) and not
    /// `-h`, which prints the usage and runs nothing, from its manual page.
    private static func archRunsItsOperand(_ arguments: [String]) -> Bool {
        let options = wrappers["arch"]?.options ?? [:]
        var named = false
        var index = 0
        while index < arguments.count, arguments[index].hasPrefix("-") {
            switch arguments[index] {
            case "-h": return false
            case "-arch", "-32", "-64", "-i386", "-x86_64", "-x86_64h", "-arm64", "-arm64e": named = true
            default: break
            }
            index += options[arguments[index]] == .value ? 2 : 1
        }
        return named
    }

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
                if parts.count > 1, !openValueLetters.contains(letter) { return .undetermined }
                argument = "-\(letter)" + (parts.count > 1 ? parts[1] : "")
            }
            // Letters group, as getopt reads them ("-gR"); one that takes a value takes the rest
            // of the word, else the next.
            var letters = argument.dropFirst()
            while let letter = letters.popFirst() {
                switch letter {
                case "b", "u", "e", "t", "f", "R", "h": return .undetermined
                case _ where openValueLetters.contains(letter):
                    var value: String? = String(letters)
                    if letters.isEmpty {
                        value = index < arguments.count ? arguments[index] : nil
                        index += 1
                    }
                    if letter == "a" { app = value }
                    letters.removeAll()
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

    /// open's options from its usage (`open --help`): the letters that take a value, the long
    /// options and the letters they stand for, and the long options with a value and no letter.
    private static let openValueLetters: Set<Character> = ["a", "s", "i", "o"]
    private static let openLongOptions: [String: Character] = [
        "fresh": "F", "reveal": "R", "wait-apps": "W", "new": "n", "hide": "j", "background": "g", "header": "h",
        "url": "u", "stdin": "i", "stdout": "o",
    ]
    private static let openLongValues = ["stderr", "env", "arch"]

    private static func interpreted(by name: String, arguments: [String]?, _ grammar: Grammar) -> LaunchedCode {
        guard let arguments else { return .unnamed(interpreter: name) }
        switch scan(arguments, grammar) {
        case .file(let path): return scriptFile(path, interpreter: name)
        case .operand(let index) where grammar.operandIsScript: return scriptFile(arguments[index], interpreter: name)
        case .code(let next):
            return .inline(interpreter: name, calls: grammar.codeIsCommands ? calledFile(in: arguments, at: next) : nil)
        case .operand where grammar.operandIsCode: return .inline(interpreter: name)
        case .operand, .named: return .unnamed(interpreter: name)
        case .standardInput: return .standardInput(interpreter: name)
        case .nothing: return grammar.readsStandardInput ? .standardInput(interpreter: name) : .unnamed(interpreter: name)
        }
    }

    /// What a runtime that is also a program of its own runs (`runtimes`): a script file, code
    /// in the command line or its standard input, as an interpreter does. Otherwise its own
    /// code, as any program: for one of its commands, a package's script or a task by name, a
    /// package or a URL, and with nothing to run. What its arguments would name when they
    /// cannot be read is not known.
    private static func hosted(by executable: String, arguments: [String]?, _ grammar: Grammar) -> LaunchedCode {
        let name = (executable as NSString).lastPathComponent
        guard let arguments else { return .unnamed(interpreter: name) }
        switch scan(arguments, grammar) {
        case .code: return .inline(interpreter: name)
        case .standardInput: return .standardInput(interpreter: name)
        case .file(let path): return scriptFile(path, interpreter: name)
        case .operand(let index):
            let word = arguments[index]
            switch grammar.subcommands[word] {
            case .runs:
                var rest = grammar
                rest.subcommands = [:]
                return hosted(by: executable, arguments: Array(arguments[(index + 1)...]), rest)
            case .code: return .inline(interpreter: name)
            case nil: return grammar.isScriptFile(word) ? scriptFile(word, interpreter: name) : .program(executable)
            }
        case .named, .nothing: return .program(executable)
        }
    }

    /// The file a shell's code starts by running: the first word of the code at `index`, when
    /// it is an absolute path the shell takes as written. Nil for a word that holds anything a
    /// shell expands, quotes or ends a command at, for a folder, and when the word after the
    /// option is not the code (another option). What the rest of the code runs is not read.
    private static func calledFile(in arguments: [String], at index: Int) -> String? {
        guard index < arguments.count, let word = arguments[index].split(whereSeparator: \.isWhitespace).first else { return nil }
        let isLiteral = word.allSatisfy { $0.isLetter || $0.isNumber || "/._-+,:@%".contains($0) }
        guard word.hasPrefix("/"), isLiteral, case .script(let path, _) = scriptFile(String(word), interpreter: "") else { return nil }
        return path
    }

    /// The script file at `path`, which a folder is not: "node ." runs the package in its
    /// working directory, which the path does not name. Nor is the empty word a process leaves
    /// when it rewrites its own arguments (a node title).
    private static func scriptFile(_ path: String, interpreter: String) -> LaunchedCode {
        let isFolder = path.hasSuffix("/") || [".", ".."].contains(path.split(separator: "/").last ?? ".")
        return path.isEmpty || isFolder ? .unnamed(interpreter: interpreter) : .script(path: path, interpreter: interpreter)
    }

    // MARK: - Vim

    /// What Vim runs: its own code, as an editor of the files it is given, unless its line
    /// names or holds Vim script: a file it sources (`-S`) or takes keystrokes from (`-s`),
    /// commands (`-c`, `--cmd`, `+command`), or, in Ex mode, the commands on its standard
    /// input. `startedAs` is the name it was started under, which chooses the mode (`ex`).
    ///
    /// Options from its manual page. Letters group ("-nS"), and one that takes a value takes
    /// the next word, but for the few that take it in the same word.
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
                if vimLongValues.contains(word) { _ = next() }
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
                    case "i", "T", "u", "U", "W": _ = next()
                    case "t", "q":
                        if letters.isEmpty { _ = next() }
                        letters.removeAll()
                    case "w":
                        if letters.first?.isNumber != true { _ = next() }
                        letters.removeAll()
                    // "-o2", "-V9file", "-nb:host".
                    case "o", "O", "p", "V": letters.removeAll()
                    case "n" where letters.first == "b": letters.removeAll()
                    default: break
                    }
                }
            }
        }
        return isExMode ? .standardInput(interpreter: name) : .program(executable)
    }

    /// Vim's long options that take a value, in the next word.
    private static let vimLongValues: Set<String> = [
        "--startuptime", "--log", "--servername", "--socketid", "--windowid", "--gui-dialog-file", "--clientserver", "--role",
    ]

    // MARK: - Swift

    /// Apple's Swift tools, by signing identifier, and the stubs `/usr/bin/swift` and `swiftc`.
    private static let swiftTools: Set<String> = ["swift-frontend", "swift-driver", "swift", "swiftc"]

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
        switch scan(arguments, swiftOptions) {
        case .operand(let index): return scriptFile(arguments[index], interpreter: name)
        case .standardInput: return .standardInput(interpreter: name)
        case .code: return .inline(interpreter: name)
        case .named, .file, .nothing: return .unnamed(interpreter: name)
        }
    }

    /// "python3.14", "perl5.34" and "node25" are their interpreters too, and so is the
    /// "Python" in a Python framework's app.
    private static func grammar(of name: String, in table: [String: Grammar]) -> Grammar? {
        let name = name.lowercased()
        return table[name] ?? table[String(name.reversed().drop { $0.isNumber || $0 == "." }.reversed())]
    }

    // MARK: - Options

    private enum Takes {
        /// What runs is not the operand as given: code in the command line (inline, a command
        /// in the option's value), the operands run by a shell or a session (`sudo -s`,
        /// `screen -X`), a program found where the option says (`env -P`, `sudo -R`), or
        /// nothing, where the option only asks about the command (`sudo -l`).
        case code
        /// What runs is a module, a package's script or a server the option asks for, by name:
        /// code the command line does not hold.
        case named
        case standardInput
        /// The option's value is the file the code is in.
        case file
        /// The option takes a value, in the same word or the next.
        case value
        /// The option takes a value in the same word, or in the next when that is not an
        /// option (`deno --lock`).
        case valueIfNotAnOption
        /// The option takes a value only in the same word ("-i.bak"), if at all.
        case attachedValue
        /// The option takes octal digits in the same word ("-l012"), and the letters after
        /// them are options again ("-lne").
        case octal
        /// As `octal`, or "x" and hexadecimal digits ("-0777", "-0x1F").
        case octalOrHex
    }

    private enum OperandsBeforeCommand { case none, one, assignments }

    /// A runtime's first operand that is not what runs.
    private enum Subcommand {
        /// What runs is named after it, as without it (`deno run`, `dotnet exec`).
        case runs
        /// The words after it hold the code (`deno eval`).
        case code
    }

    private struct Grammar {
        var options: [String: Takes]
        /// Single letters group into one word ("-ec").
        var grouped = true
        /// A word that starts with "+" is options turned off ("+o posix"), as in shells.
        /// Elsewhere it is a file name.
        var plusOptions = false
        /// The first operand is a script file, not code (awk) or a class (java).
        var operandIsScript = true
        /// The first operand is the code itself (awk).
        var operandIsCode = false
        /// Without code named, the interpreter reads standard input; make reads the makefile
        /// in its working directory.
        var readsStandardInput = true
        /// The code the command line holds is a shell's commands, whose first word can name a
        /// file to run.
        var codeIsCommands = false
        /// A runtime's subcommands that run a script file or code.
        var subcommands: [String: Subcommand] = [:]
        /// Whether a runtime's first operand is a script file, and not one of its commands, a
        /// name or a URL.
        var isScriptFile: @Sendable (String) -> Bool = { _ in true }
        /// A running process of this interpreter whose line starts with a title (`isTitle`)
        /// reads as the program, as every runtime's does.
        var isProgramUnderATitle = false
        /// What comes before the command a wrapper runs: `script`'s transcript file, `login`'s
        /// user, `env`'s assignments.
        var operandsBeforeCommand = OperandsBeforeCommand.none
        /// A wrapper that, given no command, runs only its own code: it holds an assertion,
        /// prints the environment or the architecture, or its usage. The others start a shell
        /// the command line does not name (`script`, `login`, `screen`).
        var runsItselfWithoutCommand = false
    }

    private enum Found {
        /// Code in the command line, with the index of the word after the option's.
        case code(next: Int)
        case named, standardInput, file(String), operand(Int), nothing
    }

    /// The first option that decides what runs, else the first operand.
    private static func scan(_ arguments: [String], _ grammar: Grammar) -> Found {
        var operand: Int?
        var index = 0
        func value(attached: Substring?) -> String? {
            if let attached { return String(attached) }
            guard index < arguments.count else { return nil }
            index += 1
            return arguments[index - 1]
        }
        func taking(_ takes: Takes, attached: Substring?) -> Found? {
            switch takes {
            case .code: return .code(next: index)
            case .named: return .named
            case .standardInput: return .standardInput
            case .file: return value(attached: attached).map(Found.file) ?? Found.nothing
            case .value: _ = value(attached: attached); return nil
            case .valueIfNotAnOption:
                if attached == nil, index < arguments.count, !arguments[index].hasPrefix("-") { index += 1 }
                return nil
            case .attachedValue, .octal, .octalOrHex: return nil
            }
        }
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if argument == "--" {
                if index < arguments.count { operand = index }
                break
            }
            if argument == "-" { return .standardInput }
            let isOption = argument.count > 1 && (argument.hasPrefix("-") || (grammar.plusOptions && argument.hasPrefix("+")))
            guard isOption else {
                operand = index - 1
                break
            }
            if argument.hasPrefix("--") || !grammar.grouped {
                let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let takes = grammar.options[String(parts[0])] else { continue }
                if let found = taking(takes, attached: parts.count > 1 ? parts[1] : nil) { return found }
                continue
            }
            var letters = argument.dropFirst()
            while let letter = letters.popFirst() {
                guard let takes = grammar.options["-\(letter)"] else { continue }
                if takes == .octal || takes == .octalOrHex {
                    letters = takes == .octalOrHex && letters.first == "x"
                        ? letters.dropFirst().drop(while: \.isHexDigit)
                        : letters.drop { ("0"..."7").contains($0) }
                    continue
                }
                if let found = taking(takes, attached: letters.isEmpty ? nil : letters) { return found }
                if takes == .value || takes == .attachedValue { break }
            }
        }
        return operand.map(Found.operand) ?? Found.nothing
    }

    /// bash's `-O` takes a shell option; zsh's is a flag of its own (CORRECT_ALL).
    private static let bash = Grammar(options: [
        "-c": .code, "-s": .standardInput, "-o": .value, "-O": .value, "--rcfile": .value, "--init-file": .value,
    ], plusOptions: true, codeIsCommands: true)
    private static let zsh = Grammar(
        options: ["-c": .code, "-s": .standardInput, "-o": .value, "--emulate": .value], plusOptions: true, codeIsCommands: true)
    private static let shell = Grammar(options: ["-c": .code, "-s": .standardInput, "-o": .value], plusOptions: true, codeIsCommands: true)
    /// The swift driver's options, and the frontend's around a script it runs.
    private static let swiftOptions = Grammar(options: [
        "-e": .code, "-D": .value, "-F": .value, "-I": .value, "-L": .value, "-j": .value,
        "-module-name": .value, "-sdk": .value, "-target": .value, "-Xcc": .value, "-Xlinker": .value,
        "-Xfrontend": .value, "-swift-version": .value, "-enable-upcoming-feature": .value,
        "-plugin-path": .value, "-load-plugin-library": .value, "-load-plugin-executable": .value,
        "-load-resolved-plugin": .value, "-external-plugin-path": .value, "-in-process-plugin-server-path": .value,
        "-cas-plugin-path": .value,
    ], grouped: false)

    /// Interpreters: the code is a script file, inline, or standard input, never their own.
    private static let interpreters: [String: Grammar] = [
        "sh": bash, "bash": bash, "zsh": zsh, "ksh": shell, "csh": shell, "tcsh": shell, "dash": shell,
        "python": Grammar(options: ["-c": .code, "-m": .named, "-W": .value, "-X": .value, "--check-hash-based-pycs": .value]),
        "perl": Grammar(options: [
            "-e": .code, "-E": .code, "-I": .value, "-M": .value, "-m": .value,
            "-i": .attachedValue, "-l": .octal, "-0": .octalOrHex, "-C": .attachedValue,
            "-d": .attachedValue, "-D": .attachedValue, "-x": .attachedValue, "-V": .attachedValue,
        ]),
        "ruby": Grammar(options: [
            "-e": .code, "-I": .value, "-r": .value, "-C": .value, "-E": .value,
            "-x": .attachedValue, "-0": .attachedValue, "-K": .attachedValue, "-T": .attachedValue,
            "-W": .attachedValue, "-F": .attachedValue,
            "--encoding": .value, "--external-encoding": .value, "--internal-encoding": .value,
            "--enable": .value, "--disable": .value, "--dump": .value,
        ]),
        "php": Grammar(options: [
            "-r": .code, "-R": .code, "-B": .code, "-E": .code, "-S": .named, "-f": .file, "-F": .file,
            "-c": .value, "-d": .value, "-z": .value, "-t": .value,
        ]),
        "node": Grammar(options: [
            "-e": .code, "--eval": .code, "-p": .code, "--print": .code, "-pe": .code, "--run": .named,
            "-r": .value, "--require": .value, "--import": .value, "--loader": .value, "--experimental-loader": .value,
            "-C": .value, "--conditions": .value, "--input-type": .value, "--title": .value, "--env-file": .value,
        ], grouped: false),
        "osascript": Grammar(options: ["-e": .code, "-l": .value, "-s": .value]),
        // Options from `jsc --help`. One of its VM's holds its value ("--useJIT=false").
        "jsc": Grammar(options: ["-e": .code, "-f": .file, "-p": .value, "--strict-file": .file, "--module-file": .file], grouped: false),
        "tclsh": Grammar(options: ["-encoding": .value], grouped: false),
        "wish": Grammar(options: [
            "-encoding": .value, "-colormap": .value, "-display": .value, "-geometry": .value,
            "-name": .value, "-use": .value, "-visual": .value,
        ], grouped: false),
        "make": Grammar(options: [
            "-f": .file, "--file": .file, "--makefile": .file, "-C": .value, "--directory": .value,
            "-I": .value, "--include-dir": .value, "-o": .value, "--old-file": .value, "-W": .value, "--what-if": .value,
        ], operandIsScript: false, readsStandardInput: false),
        "expect": Grammar(options: ["-c": .code, "-f": .file, "-b": .file, "-D": .value], grouped: false),
        "awk": Grammar(options: ["-f": .file, "-v": .value, "-F": .value], operandIsScript: false, operandIsCode: true),
        // After `-e` code, lua also runs a script the line names: read as the code alone.
        "lua": Grammar(options: ["-e": .code, "-l": .value], isProgramUnderATitle: true),
    ]

    /// Runtimes that are also programs of their own: given a script file they run it as an
    /// interpreter does, and given one of their commands they run their own code (`hosted`).
    /// A running one whose line starts with a title (`isTitle`) reads as the program.
    private static let runtimes: [String: Grammar] = [
        // Options from Bun's own declarations (`src/runtime/cli/Arguments.rs`); one whose value
        // is optional takes it only after "=". Bun runs an absolute path or one that starts with
        // "./" as a file, and a name with a source file's extension too; after `run`, a script
        // of that name in package.json would run first, which the line does not show.
        "bun": Grammar(options: [
            "-e": .code, "--eval": .code, "-p": .code, "--print": .code, "--aot-program-file": .file, "-c": .attachedValue,
            "--env-file": .value, "--cwd": .value, "--main-fields": .value, "--extension-order": .value,
            "--tsconfig-override": .value, "-d": .value, "--define": .value, "--drop": .value, "--feature": .value,
            "-l": .value, "--loader": .value, "--jsx-factory": .value, "--jsx-fragment": .value, "--jsx-import-source": .value,
            "--jsx-runtime": .value, "--watch-kill-signal": .value, "-r": .value, "--preload": .value, "--require": .value,
            "--import": .value, "--cpu-prof-name": .value, "--cpu-prof-dir": .value, "--cpu-prof-interval": .value,
            "--heap-prof-name": .value, "--heap-prof-dir": .value, "--heap-prof-interval": .value, "--install": .value,
            "--port": .value, "-u": .value, "--origin": .value, "--conditions": .value, "--fetch-preconnect": .value,
            "--max-http-header-size": .value, "--dns-result-order": .value, "--redirect-warnings": .value,
            "--disable-warning": .value, "--title": .value, "--unhandled-rejections": .value, "--console-depth": .value,
            "--user-agent": .value, "--cron-title": .value, "--cron-period": .value, "--trace-event-categories": .value,
            "--trace-event-file-pattern": .value, "--stack-trace-limit": .value,
            "--network-family-autoselection-attempt-timeout": .value, "--tls-keylog": .value, "--aot-graph-fd": .value,
            "--aot-checked": .value, "--aot-decode-crash-report": .value, "-F": .value, "--filter": .value, "--shell": .value,
            "--elide-lines": .value,
        ], subcommands: ["run": .runs], isScriptFile: { word in
            word.hasPrefix("/") || word.hasPrefix("./")
                || ["js", "jsx", "ts", "tsx", "mjs", "cjs", "mts", "cts"].contains((word as NSString).pathExtension)
        }),
        // Options from `deno run --help` and `deno serve --help` (2.9); one shown as `[=VALUE]`
        // takes its value only in the same word. `--import` is `--preload` under a name the
        // help does not list. `deno run` runs a file, or else a task of that name, a package
        // or a URL: a word with a ":" or with neither a "/" nor an extension is not read as a
        // file.
        "deno": Grammar(options: [
            "--ext": .value, "--import-map": .value, "--node-modules-linker": .value, "-c": .value, "--config": .value,
            "--lock": .valueIfNotAnOption, "--cert": .value, "--min-dep-age": .value, "--inspect-publish-uid": .value,
            "--location": .value, "--seed": .value, "--preload": .value, "--import": .value, "--require": .value,
            "--conditions": .value,
            "-L": .value, "--log-level": .value, "--port": .value, "--host": .value,
            "-r": .attachedValue, "-P": .attachedValue, "-R": .attachedValue, "-W": .attachedValue, "-I": .attachedValue,
            "-N": .attachedValue, "-E": .attachedValue, "-S": .attachedValue,
        ], subcommands: ["run": .runs, "serve": .runs, "eval": .code], isScriptFile: { word in
            !word.contains(":") && (word.contains("/") || !(word as NSString).pathExtension.isEmpty)
        }),
        // Options from Microsoft's page for the `dotnet` command: it runs an application's
        // .dll, and any other first word is one of its commands.
        "dotnet": Grammar(options: [
            "--additionalprobingpath": .value, "--additional-deps": .value, "--fx-version": .value, "--roll-forward": .value,
            "--depsfile": .value, "--runtimeconfig": .value,
        ], grouped: false, subcommands: ["exec": .runs], isScriptFile: { ($0 as NSString).pathExtension.lowercased() == "dll" }),
    ]

    /// Interpreters only in a command line: a job run through java runs its jar, not Apple's
    /// `/usr/bin/java`. A running JVM keeps its own name and signer, as a program rather than
    /// a script.
    private static let launchers: [String: Grammar] = [
        "java": Grammar(options: [
            "-jar": .file, "-m": .named, "--module": .named,
            "-cp": .value, "-classpath": .value, "--class-path": .value, "-p": .value, "--module-path": .value,
            "--upgrade-module-path": .value, "--add-modules": .value, "--limit-modules": .value, "--source": .value,
        ], grouped: false, operandIsScript: false),
    ]

    /// Wrappers: they run the command in their operands, by replacing themselves with it or
    /// starting it as a child.
    private static let wrappers: [String: Grammar] = [
        "nohup": Grammar(options: [:]),
        "nice": Grammar(options: ["-n": .value], runsItselfWithoutCommand: true),
        "time": Grammar(options: ["-o": .value], runsItselfWithoutCommand: true),
        "caffeinate": Grammar(options: ["-t": .value, "-w": .value], runsItselfWithoutCommand: true),
        "sandbox-exec": Grammar(options: ["-f": .value, "-n": .value, "-p": .value, "-D": .value]),
        "arch": Grammar(options: ["-arch": .value, "-d": .value, "-e": .value], grouped: false, runsItselfWithoutCommand: true),
        // env's -P names where to look for the program, a search that is not followed.
        "env": Grammar(
            options: ["-u": .value, "-P": .code, "-C": .value, "-S": .code], operandsBeforeCommand: .assignments,
            runsItselfWithoutCommand: true),
        "script": Grammar(options: ["-t": .value, "-T": .value], operandsBeforeCommand: .one),
        "login": Grammar(options: ["-h": .value], operandsBeforeCommand: .one),
        "xcrun": Grammar(options: ["-sdk": .value, "--sdk": .value, "-toolchain": .value, "--toolchain": .value], grouped: false),
        // sudo's -R changes the root folder before it runs the command, so the file that runs
        // is the one at the command's path under that folder; -l runs nothing, and says
        // whether the command is allowed; -v, -K, -V and --help run no command either.
        "sudo": Grammar(options: [
            "-C": .value, "-D": .value, "-g": .value, "-h": .value, "-p": .value, "-R": .code, "-r": .value,
            "-T": .value, "-t": .value, "-U": .value, "-u": .value, "-e": .code, "-i": .code, "-l": .code, "-s": .code,
            "-v": .code, "-K": .code, "-V": .code, "--validate": .code, "--remove-timestamp": .code, "--version": .code, "--help": .code,
            "--close-from": .value, "--chdir": .value, "--group": .value, "--host": .value, "--prompt": .value,
            "--chroot": .code, "--command-timeout": .value, "--other-user": .value, "--user": .value,
            "--edit": .code, "--list": .code, "--login": .code, "--shell": .code,
        ], operandsBeforeCommand: .assignments),
        "screen": Grammar(options: [
            "-c": .value, "-e": .value, "-h": .value, "-p": .value, "-S": .value, "-s": .value,
            "-T": .value, "-t": .value, "-X": .code,
        ]),
    ]
}
