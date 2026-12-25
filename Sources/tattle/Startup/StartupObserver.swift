import Foundation
import Observation

/// Loads the Startup tab's snapshot off the main thread and caches signatures by path.
@MainActor @Observable
final class StartupObserver {
    private(set) var snapshot: StartupSnapshot?
    /// True while a reading runs or another is to follow it.
    private(set) var isLoading = false
    /// The last reading that began, running or done.
    private var reading: Task<Void, Never>?
    /// The reading that begins when that one is done, and answers every refresh asked for until then.
    private var following: Task<Void, Never>?
    private let signatures = SignatureCache()
    private let read: @Sendable (SignatureCache) -> StartupSnapshot

    /// `read` makes one reading, reading each file's signature with what it is given.
    init(read: @escaping @Sendable (SignatureCache) -> StartupSnapshot = { StartupObserver.readSystem(signatures: $0) }) {
        self.read = read
    }

    /// Readings never overlap, so an older one cannot land after a newer one. A refresh asked
    /// for during a reading gets another after it: what it was asked for, a job that was loaded
    /// or unloaded, may have changed since that reading read it.
    func refresh() async {
        isLoading = true
        let next = following ?? Task { [reading] in
            await reading?.value
            self.reading = following
            following = nil
            await makeReading()
            isLoading = following != nil
        }
        following = next
        await next.value
    }

    private func makeReading() async {
        let (signatures, read) = (signatures, read)
        snapshot = await Task.detached(priority: .userInitiated) { read(signatures) }.value
    }

    nonisolated private static func readSystem(signatures: SignatureCache) -> StartupSnapshot {
        let launchd = LaunchdReader().read()
        var loginItems: [LoginItem] = []
        var loginItemsError: String?
        var needsFullDiskAccess = false
        do {
            loginItems = try LoginItemsDatabase.readCurrent().items
        } catch LoginItemsDatabase.ReadError.cannotList(let reason) {
            loginItemsError = "Login items need Full Disk Access: \(reason)"
            needsFullDiskAccess = true
        } catch {
            loginItemsError = "Login items could not be read: \(error)"
        }
        if let loginItemsError { Log.app.error("\(loginItemsError, privacy: .public)") }
        let state = LaunchctlState.read(pathsOf: launchd.labels(with: loginItems))
        var snapshot = StartupSnapshot.build(
            launchd: launchd, loginItems: loginItems, state: state, signature: signatures.signature(at:))
        snapshot.loginItemsError = loginItemsError
        snapshot.loginItemsNeedFullDiskAccess = needsFullDiskAccess
        return snapshot
    }
}

/// Signature reads cost up to a second or two for a large app, so each path is read once per
/// version of what its reading rests on: the path, and the files and folders the reading names.
///
/// A process's signature is its file's only while the file is the code it runs
/// (`signature(of:at:)`), which is checked once per process, code and version of the file.
final class SignatureCache: @unchecked Sendable {
    private struct Entry {
        var files: [String]
        var versions: [FileVersion?]
        var signature: CodeSignature
    }

    /// Whether a process ran what its file held, for the code the kernel said it ran and the
    /// versions of the files the signature was read from.
    private struct Verdict {
        var code: RunningCode.State
        var versions: [FileVersion?]
        var matches: Bool
    }

    private let lock = NSLock()
    private var cache: [String: Entry] = [:]
    private var verdicts: [Int32: Verdict] = [:]
    /// How many verdicts are kept before those of processes that have ended are dropped.
    private var verdictLimit = 1024
    private let files: @Sendable (String) -> [String]
    private let read: @Sendable (String) -> CodeSignature.Reading
    private let running: @Sendable (Int32) -> RunningCode.State?
    private let matchesFile: @Sendable (Int32) -> Bool
    private let holds: @Sendable (String, Data) -> Bool

    /// `holds` says whether the file at a path holds code of a hash in any of its slices.
    init(
        files: @escaping @Sendable (String) -> [String] = { CodeSignature.files(readAt: $0) },
        read: @escaping @Sendable (String) -> CodeSignature.Reading = { CodeSignature.reading(path: $0) },
        running: @escaping @Sendable (Int32) -> RunningCode.State? = { RunningCode.state(of: $0) },
        matchesFile: @escaping @Sendable (Int32) -> Bool = { RunningCode.matchesFile($0) },
        holds: @escaping @Sendable (String, Data) -> Bool = { RunningCode.isCode($1, ofFileAt: $0) }
    ) {
        self.files = files
        self.read = read
        self.running = running
        self.matchesFile = matchesFile
        self.holds = holds
    }

    func signature(at path: String) -> CodeSignature? { reading(at: path).entry.signature }

    /// A process's signature as read. Not settled when the file or the process changed while
    /// they were read: the signature may not be the file's as it now is, and where nothing
    /// could say whether the file is the code the process runs there is none. The next
    /// reading may differ, so this one is not to be kept.
    struct ProcessReading: Sendable {
        var signature: CodeSignature?
        var isSettled = true
        /// The file was checked and is not the code the process runs, while the kernel holds
        /// that code as it was signed: the file changed on disk since the process started. It
        /// is why the reading has no signature, not that none was read or that the reading did
        /// not settle. Not set for code changed in memory, which has no signature either.
        var differsFromFile = false
    }

    /// The signature of the process `pid`, whose executable the kernel names as `path`: the
    /// file's, or nil when the file does not vouch for the process, because it is not the code
    /// the process runs. Only a file that names a signer or carries a code hash is checked,
    /// and only outside the folders macOS alone installs into, where no one else can change a
    /// file: anywhere else a running program can rename a signed file over its own, and would
    /// read as its signer, or as the code an answer was kept for under that hash. An app
    /// updated in place fails the same way until it is started again. Two unsigned files have
    /// nothing to tell them apart by, nor has unsigned code from a file that names no signer.
    func signature(of pid: Int32, at path: String) -> CodeSignature? { reading(of: pid, at: path).signature }

    func reading(of pid: Int32, at path: String) -> ProcessReading { reading(of: pid, at: path, lastSeen: nil) }

    /// `lastSeen` is what the kernel held of the process's code when the caller last saw it
    /// running, for a process that has ended by now: a short-lived one is often gone before
    /// its signature is read, and a file renamed over its path would speak for it. With
    /// nothing seen of it, a process that has ended reads as its file.
    func reading(of pid: Int32, at path: String, lastSeen: RunningCode.State?) -> ProcessReading {
        let (entry, isSettled) = reading(at: path)
        guard entry.signature.namesSigner || entry.signature.codeHash != nil, !ApplesProgram.isInstalled(at: path) else {
            return ProcessReading(signature: entry.signature, isSettled: isSettled)
        }
        guard let runs = runs(pid, entry, isSettled: isSettled, at: path, lastSeen: lastSeen) else { return ProcessReading(isSettled: false) }
        // A process that has ended is read whether or not the file's reading settled.
        return ProcessReading(signature: runs == .itsFile ? entry.signature : nil, isSettled: isSettled, differsFromFile: runs == .anotherFile)
    }

    /// What a process runs, against the file at its path.
    private enum Runs {
        case itsFile
        /// The code of another file: unsigned code, or code the kernel holds as it was signed.
        case anotherFile
        /// Code the kernel no longer holds as it was signed.
        case changedInMemory

        init(matches: Bool, _ code: RunningCode.State) {
            self = matches ? .itsFile : code.isInvalid ? .changedInMemory : .anotherFile
        }
    }

    /// The signature at `path`, with the files it rests on and their versions from before it
    /// was read. Not settled when they changed while it was read.
    private func reading(at path: String) -> (entry: Entry, isSettled: Bool) {
        if let hit = lock.withLock({ cache[path] }), hit.versions == Self.versions(of: path, hit.files) { return (hit, true) }
        // Looked at again at every reading, since the folder's own dates do not say when the
        // FIFO in it has gone.
        guard Self.opensNothingThatWaits(at: path) else {
            lock.withLock { cache[path] = nil }
            return (Entry(files: [], versions: Self.versions(of: path, []), signature: CodeSignature(signer: .unsigned)), true)
        }
        // The versions are taken before the read and again after it, of the files named before
        // it: a reading is kept only when it names the same files and none of them changed in
        // between, since what changed while it was read may not be what was read.
        let files = files(path).filter { $0 != path }
        let versions = Self.versions(of: path, files)
        let reading = read(path)
        let entry = Entry(files: files, versions: versions, signature: reading.signature)
        let isSettled = reading.files.filter { $0 != path } == files && versions == Self.versions(of: path, files)
        lock.withLock { cache[path] = isSettled ? entry : nil }
        return (entry, isSettled)
    }

    /// Whether the process runs the code `entry` was read from, nil when the file or the
    /// process changed while they were read. The answer is about the pair,
    /// the running code and the file: after a rename over the path the pid, its start time and
    /// its code are as they were and only the file differs, and a process that starts another
    /// program keeps its pid. So it is kept for the code the kernel says the process runs
    /// together with the versions of the files, and counts only when neither changed while the
    /// check was made: what changed meanwhile may not be what was checked. A process that has
    /// ended runs nothing to check: it is read by what was last seen of it (`ran`).
    private func runs(_ pid: Int32, _ entry: Entry, isSettled: Bool, at path: String, lastSeen: RunningCode.State?) -> Runs? {
        guard let code = running(pid) else { return ran(lastSeen, entry, at: path) }
        guard isSettled, code.path == path else { return nil }
        // A file that names no signer has only its code's hash to lend: the kernel's hash for
        // the process says whether it is that code, and where it differs the check says
        // whether the process runs another slice of the file. Without the kernel's hash
        // nothing says it is not, and the kernel holds none for unsigned code: a universal
        // file as a compiler leaves it is signed in its arm64 slice alone, and its x86_64
        // slice runs unsigned from the file as it is.
        if !entry.signature.namesSigner {
            guard let hash = code.hash else { return .itsFile }
            if hash.map({ String(format: "%02x", $0) }).joined() == entry.signature.codeHash { return .itsFile }
        }
        // Unsigned code is not a file that names a signer, and with no hash for it a check
        // would be made every time.
        if code.isUnsigned { return .anotherFile }
        // Without the kernel's hash nothing says the code is the code last checked.
        if code.hash != nil, let kept = lock.withLock({ verdicts[pid] }), kept.code == code, kept.versions == entry.versions {
            return Runs(matches: kept.matches, code)
        }
        // The check opens the file at the path. One put there since the signature was read
        // is not the file that was read, whatever the check would say of it.
        guard Self.versions(of: path, entry.files) == entry.versions else { return nil }
        let matches = matchesFile(pid)
        guard let after = running(pid) else { return ran(code, entry, at: path) }
        guard after == code, Self.versions(of: path, entry.files) == entry.versions else { return nil }
        if code.hash != nil { keep(Verdict(code: code, versions: entry.versions, matches: matches), for: pid) }
        return Runs(matches: matches, code)
    }

    /// What a process that has ended ran, against the file at its path, given what the kernel
    /// held of its code when it was last seen running. Its file, unless that says otherwise:
    /// unsigned code is not a file that names a signer, and code of a hash the file holds in
    /// none of its slices is another file's. Code the kernel no longer held as it was signed
    /// reads as it would have while the process ran. Where nothing was seen of the process, or
    /// it then ran from another path, or the kernel gave no hash for its code, nothing says the
    /// file is not what it ran.
    private func ran(_ seen: RunningCode.State?, _ entry: Entry, at path: String) -> Runs {
        guard let seen, seen.path == path else { return .itsFile }
        if seen.isUnsigned { return entry.signature.namesSigner ? .anotherFile : .itsFile }
        guard let hash = seen.hash else { return .itsFile }
        if hash.map({ String(format: "%02x", $0) }).joined() == entry.signature.codeHash { return seen.isInvalid && entry.signature.namesSigner ? .changedInMemory : .itsFile }
        // The other slices are read from the file as it is now: one that changed since its
        // signature was read is not the file the signature is of.
        guard Self.versions(of: path, entry.files) == entry.versions, holds(path, hash),
              Self.versions(of: path, entry.files) == entry.versions else { return .anotherFile }
        return seen.isInvalid ? .changedInMemory : .itsFile
    }

    private func keep(_ verdict: Verdict, for pid: Int32) {
        lock.withLock {
            verdicts[pid] = verdict
            guard verdicts.count > verdictLimit else { return }
            verdicts = verdicts.filter { running($0.key) != nil }
            verdictLimit = max(verdictLimit, 2 * verdicts.count)
        }
    }

    /// Whether nothing that can make a reading wait stands where this looks. macOS
    /// opens what it reads with no time limit: a FIFO opened for reading waits for a writer
    /// that need never come, and a device can hold an open or a read as long. Looked at are the
    /// path, a bundle's executable, a bundle's `Contents/CodeResources` and its
    /// `_CodeSignature/CodeEntitlements`, each through any link. Which file is the executable is the bundle's to say, so nothing in the folder
    /// that holds it may be a FIFO or a device. Code with one there cannot be opened, and
    /// reads as code that cannot be: unsigned. Anything else is opened at once or not at all,
    /// a socket an app keeps beside its executable included. A FIFO put there after this look
    /// still holds the reading, and so does one in the places not looked at, which the design
    /// lists (Processes).
    private static func opensNothingThatWaits(at path: String) -> Bool {
        func kind(_ path: String) -> mode_t? {
            var info = stat()
            return stat(path, &info) == 0 ? info.st_mode & S_IFMT : nil
        }
        func waits(_ path: String) -> Bool { kind(path).map { $0 == S_IFIFO || $0 == S_IFCHR || $0 == S_IFBLK } ?? false }
        guard !waits(path) else { return false }
        var bundle = (path as NSString).deletingLastPathComponent
        if kind(path) == S_IFDIR {
            bundle = path
            // A bundle with no `Contents` has its executable at the top.
            let folder = kind("\(path)/Contents") == S_IFDIR ? "\(path)/Contents/MacOS" : path
            let held = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            guard !held.contains(where: { waits("\(folder)/\($0)") }) else { return false }
        } else if bundle.hasSuffix("/Contents/MacOS") {
            bundle = ((bundle as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        }
        // The entitlements a signature keeps in a file of their own, in the folder a bundle's
        // signature is in: beside its `Contents` or in it, or in a framework's current version.
        let folder = kind(path) == S_IFDIR ? path : (path as NSString).deletingLastPathComponent
        let signed = [folder, "\(folder)/Contents", "\(folder)/Versions/Current", (folder as NSString).deletingLastPathComponent]
        guard !signed.contains(where: { waits("\($0)/_CodeSignature/CodeEntitlements") }) else { return false }
        return !waits("\(bundle)/Contents/CodeResources")
    }

    private static func versions(of path: String, _ files: [String]) -> [FileVersion?] {
        ([path] + files).map { FileVersion(path: $0) }
    }
}
