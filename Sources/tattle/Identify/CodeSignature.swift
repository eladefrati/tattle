import Foundation
import Security

/// Who signed a binary or bundle, read from its code signature.
struct CodeSignature: Equatable, Sendable {
    enum Signer: Equatable, Sendable {
        /// Apple's own code, as macOS is: signed by Apple itself (`anchor apple`).
        case apple
        /// Apple's signature on a file that is not where only macOS installs programs
        /// (`located`). It says who made the file and not that the file is part of macOS: a
        /// copy of one of Apple's binaries keeps it anywhere, and a copy of one of Apple's
        /// tools can be made to load other code. A running program that moves such a file over
        /// its own does not read as this: it has no signer (`SignatureCache.signature(of:at:)`).
        case appleElsewhere
        case appStore
        /// Developer ID: the name on the certificate is the publisher.
        case developerID(name: String)
        /// A development certificate: built locally by a developer. Its name is the
        /// developer's Apple account, usually an email address, so it is not kept.
        case development
        /// Signed without any certificate.
        case adHoc
        case unsigned
        /// A script an interpreter runs, from a file or its standard input, whose signature,
        /// if it has one, is not read; the interpreter's says nothing about it.
        case script
        /// Code the command line does not name as a file: inline, a module, class or package
        /// by name, in arguments that cannot be read, or what one of Apple's developer tools is
        /// told to run. Whose code it is cannot be known.
        case unnamed
        /// A launch item that is not Apple's, running one of Apple's programs where macOS
        /// installs them, named here unless its plist changes the root folder, when the path
        /// would not say which file runs. No one signs the plist that says what the program is
        /// told to do, so Apple's signature on the program vouches for nothing the item does. A
        /// copy elsewhere reads as `appleElsewhere`, unless the plist changes the root folder.
        case launchItem(applesProgram: String?)
        /// Signed, but the signature does not match the binary, or the file holds a program
        /// for another architecture that is not the same signer's.
        case invalid
        /// Signed with a certificate Apple did not issue. Anyone can make one, with any name.
        case notIssuedByApple
        /// Some other certificate Apple issued.
        case other(String)
    }

    var signer: Signer
    var identifier: String?
    var teamIdentifier: String?
    /// The code directory hash: which version of the code this is, whoever signed it.
    var codeHash: String?

    /// One or two words for a row: Apple, App Store, the publisher, or unsigned.
    var summary: String {
        switch signer {
        case .apple: "Apple"
        case .appleElsewhere: "Apple, outside macOS"
        case .appStore: "App Store"
        case .developerID(let name), .other(let name): name
        case .development: teamIdentifier.map { "Apple Development (\($0))" } ?? "Apple Development"
        case .adHoc: "ad hoc signed"
        case .unsigned: "unsigned"
        case .script: "script, not signed"
        case .unnamed: "unnamed code"
        case .launchItem: "launch item, not signed"
        case .invalid: "invalid signature"
        case .notIssuedByApple: "certificate not issued by Apple"
        }
    }

    /// Whether the signature names someone as the signer: Apple, the App Store, or the holder
    /// of a certificate Apple issued. The others say only that no one is named.
    var namesSigner: Bool {
        switch signer {
        case .apple, .appleElsewhere, .appStore, .developerID, .development, .other: true
        case .adHoc, .unsigned, .script, .unnamed, .launchItem, .invalid, .notIssuedByApple: false
        }
    }

    /// The same signer, whichever of its programs each signature is on.
    func isSameSigner(as other: CodeSignature?) -> Bool {
        signer == other?.signer && teamIdentifier == other?.teamIdentifier
    }

    /// Whether `other` is this signer's code, as a bundle's own executable is its bundle's:
    /// Apple's or the same team's, which a signature proves. Code with no team has no signer
    /// to share, so only the very same code counts.
    func owns(_ other: CodeSignature?) -> Bool {
        if signer == .apple || signer == .appleElsewhere { return isSameSigner(as: other) }
        if let teamIdentifier { return teamIdentifier == other?.teamIdentifier }
        return codeHash != nil && codeHash == other?.codeHash
    }

    /// This signature, read from the file at `path`, as a row shows it: Apple's stays Apple's
    /// only where only macOS installs programs (`ApplesProgram.isInstalled`). `path` has its
    /// links resolved.
    func located(at path: String?) -> CodeSignature {
        guard signer == .apple, path.map(ApplesProgram.isInstalled(at:)) != true else { return self }
        var elsewhere = self
        elsewhere.signer = .appleElsewhere
        return elsewhere
    }

    /// How a launch item reads, from the code its command line runs (`LaunchedCode.started`):
    /// the program's signature, through any of Apple's wrappers, or the first program's on the
    /// way that is not Apple's; "script" when an interpreter runs a script, whatever file the
    /// command line names as the script, and "unnamed code" when it runs code the command line
    /// does not name as a file; nil when Apple's programs lead to one the command line does
    /// not locate, and for a program that is not Apple's when the plist changes the root
    /// folder. Startup lists only items that are not Apple's (its own, under
    /// /System/Library, are counted), so a program of Apple's reads as `launchItem`, and a
    /// copy of one elsewhere as `appleElsewhere` unless the plist changes the root folder.
    ///
    /// A script file's signature is not read: a script rarely carries one, and no interpreter
    /// runs a signed binary as its script, so a signed file in the script's place is an
    /// argument read there by mistake.
    static func read(
        program: String, arguments: [String], environmentPath: String? = nil, asRoot: Bool = false,
        account: LaunchedCode.Account? = nil, root: LaunchdItem.Root = .own, reading: (String) -> CodeSignature? = { read(path: $0) }
    ) -> CodeSignature? {
        started(program: program, arguments: arguments, environmentPath: environmentPath, asRoot: asRoot, account: account,
                root: root, reading: reading).signature
    }

    /// How the launch item reads (`read`), and what says which version of its code this is:
    /// under another root folder nothing does, unless the line holds the code.
    ///
    /// Under this Mac's root folder by another path, the file read is the one that runs. Its
    /// version is still said as it was when any such path counted as another root folder,
    /// where that said one: answers are kept under the identities that gives.
    ///
    /// `runsNamedFile` is false when no file the line names runs, as this Mac's root folder has
    /// it: under another root folder, or by sudo's options (`sudoRunsNoNamedFile`). What
    /// macOS's record says of such a file is then not about the code that runs.
    static func started(
        program: String, arguments: [String], environmentPath: String? = nil, asRoot: Bool = false,
        account: LaunchedCode.Account? = nil, root: LaunchdItem.Root = .own, reading: (String) -> CodeSignature? = { read(path: $0) }
    ) -> (signature: CodeSignature?, version: LaunchedVersion, runsNamedFile: Bool) {
        var last: (path: String, identity: LaunchedCode.Identity)?
        let identify = { (path: String) in
            let identity = LaunchedCode.Identity(path: path, signature: reading(path), realPath: URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
            last = (path, identity)
            return identity
        }
        let code = LaunchedCode.started(
            program: program, arguments: arguments, environmentPath: environmentPath, asRoot: asRoot, account: account, identify: identify)
        let (signature, version) = read(code, root: root, reading: reading)
        var runsNamedFile = root != .another
        // A line that sudo's options stop at leads to nothing, with sudo the last program on the way.
        if code == .undetermined, let last, last.identity.isApples, last.identity.name == "sudo",
           sudoRunsNoNamedFile(at: last.path, in: [program] + arguments) { runsNamedFile = false }
        return (signature, version, runsNamedFile)
    }

    private static func read(
        _ code: LaunchedCode, root: LaunchdItem.Root, reading: (String) -> CodeSignature?
    ) -> (signature: CodeSignature?, version: LaunchedVersion) {
        switch code {
        case .program(let path):
            let signature = launchItem(running: path, signature: reading(path), changesRoot: root == .another)
            if root == .another { return (signature, .unknown) }
            return (signature, root == .own ? .of(program: path, signature: signature) : .file(path))
        case .script(let path, _): return (CodeSignature(signer: .script), root == .another ? .unknown : .file(path))
        case .inline(_, let calls):
            // The file the code starts by running says its version as a program's does. Under
            // another root folder its path names another file.
            let version = root != .own ? nil : calls.map { LaunchedVersion.of(program: $0, signature: reading($0)) }
            return (CodeSignature(signer: .unnamed), version ?? .line)
        case .standardInput: return (CodeSignature(signer: .script), .unknown)
        case .unnamed: return (CodeSignature(signer: .unnamed), .unknown)
        case .undetermined: return (nil, .unknown)
        }
    }

    /// Whether the sudo at `path`, one of the words of `line`, has an option by which it runs no
    /// file named after it: it changes the root folder first (`-R`), lists (`-l`) or edits
    /// (`-e`), or runs no command (`-v`, `-K`, `-V`, `--help`). Only the words up to the command
    /// are sudo's. From its manual page.
    private static func sudoRunsNoNamedFile(at path: String, in line: [String]) -> Bool {
        line.indices.contains { index in
            guard line[index] == path || path.hasSuffix("/" + line[index]) else { return false }
            var words = line[(index + 1)...]
            while let word = words.popFirst(), word != "--" {
                if word.hasPrefix("--") {
                    let parts = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    if sudoLongStops.contains(parts[0]) { return true }
                    guard sudoLongValues.contains(parts[0]) else { continue }
                    let value = parts.count > 1 ? parts[1] : words.popFirst()
                    if parts[0] == "--chroot", LaunchdItem.Root(at: value) == .another { return true }
                } else if word.hasPrefix("-") {
                    var letters = word.dropFirst()
                    while let letter = letters.popFirst() {
                        if "leKVv".contains(letter) { return true }
                        guard "CDRTUghpu".contains(letter) else { continue }
                        let value = letters.isEmpty ? words.popFirst() : String(letters)
                        if letter == "R", LaunchdItem.Root(at: value) == .another { return true }
                        break
                    }
                } else if !word.contains("=") {
                    return false
                }
            }
            return false
        }
    }

    private static let sudoLongStops: Set<String> = ["--list", "--edit", "--validate", "--remove-timestamp", "--version", "--help"]
    private static let sudoLongValues: Set<String> = [
        "--chdir", "--chroot", "--close-from", "--command-timeout", "--group", "--host", "--other-user", "--prompt", "--user",
    ]

    /// `signature`, the signature of `program`, as a launch item that is not Apple's shows it.
    /// A copy of one of Apple's programs outside the folders macOS installs into reads as
    /// Processes reads it, as Apple's outside macOS: signed, by Apple, and not part of macOS.
    /// Under another root folder the path names another file, whose signature was not read:
    /// Apple's program reads as a launch item that names none and has no hash, and anyone
    /// else's as no signer's, since the one read did not sign the file that runs.
    static func launchItem(running program: String, signature: CodeSignature?, changesRoot: Bool = false) -> CodeSignature? {
        guard let signature, signature.signer == .apple else { return changesRoot ? nil : signature }
        if changesRoot { return CodeSignature(signer: .launchItem(applesProgram: nil)) }
        // A plist's path is as written: a link, or ".." out of a system folder. A copy of
        // Apple's binary keeps Apple's signature under any name.
        let path = URL(fileURLWithPath: program).resolvingSymlinksInPath().path
        let located = signature.located(at: path)
        guard located.signer == .apple else { return located }
        return CodeSignature(signer: .launchItem(applesProgram: URL(fileURLWithPath: path).lastPathComponent), codeHash: signature.codeHash)
    }

    /// A signature as read, with the files and folders the reading rests on
    /// (`files(readWith:at:)`), so that what keeps it can tell when to read it again.
    struct Reading: Sendable {
        var signature: CodeSignature
        var files: [String] = []
    }

    /// Reads and validates the signature at `path`. Resources are not validated: that
    /// takes seconds on a large app and the question here is who signed it.
    ///
    /// Apple's own code is known by its chain alone (`anchor apple`): Apple has signed it
    /// under more than one subject ("Software Signing", "macOS Software Signing"). Every
    /// other kind is read from the leaf certificate's subject, which is whatever its maker
    /// wrote, so it counts only when the chain shows Apple issued it (`anchor apple generic`).
    ///
    /// A universal file holds a program for each architecture, each signed by itself, and
    /// the signature read is this Mac's: the file names a signer only when the others are
    /// that signer's too (`isEverySlice`), since `arch` or Rosetta runs them. A file that
    /// names none reads by this Mac's slice alone.
    ///
    /// A program macOS closes to reading (sudo) is Apple's with no signature read, and so
    /// with no identifier: it is on the sealed system volume, where only macOS puts a file.
    static func read(path: String) -> CodeSignature { reading(path: path).signature }

    static func reading(path: String) -> Reading {
        if isClosedProgramOfMacOS(path) { return Reading(signature: CodeSignature(signer: .apple), files: files(readAt: path)) }
        var staticCode: SecStaticCode?
        let url = URL(fileURLWithPath: path) as CFURL
        guard SecStaticCodeCreateWithPath(url, [], &staticCode) == errSecSuccess, let code = staticCode else {
            return Reading(signature: CodeSignature(signer: .unsigned), files: files(readWith: nil, at: path))
        }
        var error: Unmanaged<CFError>?
        let validity = SecStaticCodeCheckValidityWithErrors(code, SecCSFlags(rawValue: kSecCSDoNotValidateResources), nil, &error)
        // Taken whatever the verdict: the error is this caller's to release.
        _ = error?.takeRetainedValue()
        // Asked of unsigned and invalid code too, which it still names the main executable of.
        let info = information(of: code, SecCSFlags(rawValue: kSecCSSigningInformation))
        return Reading(signature: signature(of: code, validity: validity, info: info), files: files(readWith: mainExecutable(in: info), at: path))
    }

    /// Whether `path` leads to a regular file this user may not open for reading, where only
    /// macOS installs programs and on the root volume, mounted read-only: some folders there
    /// are kept on the data volume (printer drivers'), where others install files.
    private static func isClosedProgramOfMacOS(_ path: String) -> Bool {
        guard let resolved = realpath(path, nil) else { return false }
        defer { free(resolved) }
        let real = String(cString: resolved)
        var status = stat()
        var volume = statfs()
        guard ApplesProgram.isInstalled(at: real), stat(real, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              access(real, R_OK) != 0, errno == EACCES, statfs(real, &volume) == 0 else { return false }
        return volume.f_flags & UInt32(MNT_ROOTFS | MNT_RDONLY) == UInt32(MNT_ROOTFS | MNT_RDONLY)
    }

    /// The files `reading(path:)` would name, asked without validating anything: what keeps a
    /// reading notes them before the read as well as after it.
    static func files(readAt path: String) -> [String] {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &staticCode) == errSecSuccess, let code = staticCode else {
            return files(readWith: nil, at: path)
        }
        return files(readWith: mainExecutable(in: information(of: code, [])), at: path)
    }

    private static func information(of code: SecStaticCode, _ flags: SecCSFlags) -> [String: Any]? {
        var info: CFDictionary?
        return SecCodeCopySigningInformation(code, flags, &info) == errSecSuccess ? info as? [String: Any] : nil
    }

    private static func mainExecutable(in info: [String: Any]?) -> String? {
        (info?[kSecCodeInfoMainExecutable as String] as? URL)?.path
    }

    /// The files and folders a reading of the code at `path` rests on, given its main
    /// executable, whether or not each is there: one that arrives later changes the reading
    /// as much as one written over. Code in a bundle is read with the bundle's Info.plist and
    /// what `_CodeSignature` holds, whether the path read is the bundle or the executable, and
    /// writing over one of them leaves the bundle folder's own dates as they were. They are
    /// beside the executable, or beside its `MacOS` folder in a bundle with `Contents`. The
    /// folders between them are named too: a folder renamed over another brings files with the
    /// dates they had, and only the folder that holds it shows the change.
    static func files(readWith executable: String?, at path: String) -> [String] {
        guard let executable else {
            // Code that cannot be opened names no executable. A folder may be an app still
            // being put in place, whose files arrive in `Contents`.
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { return [] }
            return ["\(path)/Contents", "\(path)/Contents/MacOS", "\(path)/Contents/Info.plist"]
        }
        let folder = (executable as NSString).deletingLastPathComponent
        let hasContents = folder.hasSuffix("/Contents/MacOS")
        let bundle = hasContents ? (folder as NSString).deletingLastPathComponent : folder
        let info = "\(bundle)/Info.plist"
        // A file with no Info.plist beside it is no bundle until one arrives.
        guard hasContents || FileManager.default.fileExists(atPath: info) else { return [executable, info] }
        let seal = "\(bundle)/_CodeSignature"
        let sealed = ((try? FileManager.default.contentsOfDirectory(atPath: seal)) ?? []).sorted().map { "\(seal)/\($0)" }
        return [executable, info, seal] + sealed + [bundle] + (hasContents ? [folder, (bundle as NSString).deletingLastPathComponent] : [])
    }

    private static func signature(of code: SecStaticCode, validity: OSStatus, info: [String: Any]?) -> CodeSignature {
        if validity == errSecCSUnsigned { return CodeSignature(signer: .unsigned) }
        if validity != errSecSuccess { return CodeSignature(signer: .invalid) }
        guard let info else { return CodeSignature(signer: .invalid) }
        let identifier = info[kSecCodeInfoIdentifier as String] as? String
        let team = info[kSecCodeInfoTeamIdentifier as String] as? String
        let flags = info[kSecCodeInfoFlags as String] as? UInt32 ?? 0
        let codeHash = (info[kSecCodeInfoUnique as String] as? Data)?.map { String(format: "%02x", $0) }.joined()
        let certificates = info[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []

        if flags & SecCodeSignatureFlags.adhoc.rawValue != 0 || certificates.isEmpty {
            return CodeSignature(signer: .adHoc, identifier: identifier, codeHash: codeHash)
        }
        if satisfies(code, "anchor apple") {
            guard isEverySlice(of: code, SliceRequirement(isApplesOwn: true, team: team)) else { return CodeSignature(signer: .invalid) }
            return CodeSignature(signer: .apple, identifier: identifier, teamIdentifier: team, codeHash: codeHash)
        }
        guard satisfies(code, "anchor apple generic") else {
            return CodeSignature(signer: .notIssuedByApple, identifier: identifier, codeHash: codeHash)
        }
        guard isEverySlice(of: code, SliceRequirement(isApplesOwn: false, team: team)) else { return CodeSignature(signer: .invalid) }
        let signer = classify((SecCertificateCopySubjectSummary(certificates[0]) as String?) ?? "")
        return CodeSignature(signer: signer, identifier: identifier, teamIdentifier: team, codeHash: codeHash)
    }

    private static func satisfies(_ code: SecStaticCode, _ requirement: String) -> Bool {
        compiled(requirement).map { satisfies(code, $0) } ?? false
    }

    private static func compiled(_ requirement: String) -> SecRequirement? {
        var compiled: SecRequirement?
        return SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess ? compiled : nil
    }

    private static func satisfies(_ code: SecStaticCode, _ requirement: SecRequirement, everySlice: Bool = false) -> Bool {
        let flags = kSecCSDoNotValidateResources | (everySlice ? kSecCSCheckAllArchitectures : 0)
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: flags), requirement) == errSecSuccess
    }

    /// What every architecture slice of a universal file has to meet to be the same signer's
    /// as the one that was read.
    enum SliceRequirement: Equatable {
        /// Signed by Apple itself.
        case applesOwn
        /// Signed under a certificate Apple issued to this team.
        case team(String)
        /// The same program by the read signature's own designated requirement: all there is
        /// to ask for where the signature names no team.
        case designated

        init(isApplesOwn: Bool, team: String?) {
            // A team identifier is letters and digits; anything else is not put in a requirement.
            if isApplesOwn {
                self = .applesOwn
            } else if let team, !team.isEmpty, team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                self = .team(team)
            } else {
                self = .designated
            }
        }
    }

    /// Whether every architecture slice of the code is validly signed and meets
    /// `requirement`. True of a file with one slice, which was read.
    private static func isEverySlice(of code: SecStaticCode, _ requirement: SliceRequirement) -> Bool {
        switch requirement {
        case .applesOwn:
            return compiled("anchor apple").map { satisfies(code, $0, everySlice: true) } ?? false
        case .team(let team):
            // The App Store's certificate names no team, though its signature does: that one is
            // asked for as designated.
            guard let ofTeam = compiled("anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""), satisfies(code, ofTeam) else {
                return isEverySlice(of: code, .designated)
            }
            return satisfies(code, ofTeam, everySlice: true)
        case .designated:
            var designated: SecRequirement?
            guard SecCodeCopyDesignatedRequirement(code, [], &designated) == errSecSuccess, let designated else { return false }
            return satisfies(code, designated, everySlice: true)
        }
    }

    /// Maps the leaf certificate's subject to a signer kind other than Apple's own. A subject
    /// issued to a team ends in its parenthesised id, which is dropped: the team comes from
    /// the signing information, where it is authoritative.
    static func classify(_ subject: String) -> Signer {
        if subject == "Apple Mac OS Application Signing" { return .appStore }
        for prefix in ["Developer ID Application: "] where subject.hasPrefix(prefix) {
            return .developerID(name: stripId(subject.dropFirst(prefix.count)))
        }
        for prefix in ["Apple Development: ", "Mac Developer: ", "iPhone Developer: "] where subject.hasPrefix(prefix) {
            return .development
        }
        return .other(stripId(Substring(subject)))
    }

    private static func stripId(_ name: Substring) -> String {
        var name = String(name)
        if name.hasSuffix(")"), let open = name.lastIndex(of: "(") {
            name = String(name[..<open]).trimmingCharacters(in: .whitespaces)
        }
        return name
    }
}
