import Foundation

/// One run of a program that comes with macOS, for what it prints. It takes no longer than its
/// limit, so whoever waits for it is not held by a program that hangs.
enum SystemCommand {
    struct TimedOut: Error {}

    /// Far longer than a program that only reports takes, under a second on a busy Mac.
    static let limit: TimeInterval = 10

    /// Waits on the calling thread. A program still running at the limit is killed, and the run
    /// throws `TimedOut`.
    static func run(_ path: String, _ arguments: [String], limit: TimeInterval = limit) throws -> (status: Int32, stdout: Data, stderr: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        let deadline = DispatchTime.now() + limit
        try process.run()
        // It can close its outputs and run on, so its exit is waited for as well.
        guard let printed = read([out.fileHandleForReading, err.fileHandleForReading], until: deadline),
              exited.wait(timeout: deadline) == .success else {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            throw TimedOut()
        }
        return (process.terminationStatus, printed[0], printed[1])
    }

    /// What is written to each pipe until all are closed, nil when the deadline passes first.
    /// They are read as they fill: a program waits for room in a full one, and would wait for
    /// good if another were read to its end before it.
    private static func read(_ pipes: [FileHandle], until deadline: DispatchTime) -> [Data]? {
        var data = pipes.map { _ in Data() }
        var open = pipes.map { pollfd(fd: $0.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        var buffer = [UInt8](repeating: 0, count: 65536)
        // poll skips a negative descriptor, which stands for a pipe that is closed.
        while open.contains(where: { $0.fd >= 0 }) {
            let now = DispatchTime.now()
            guard now < deadline else { return nil }
            let milliseconds = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1
            guard poll(&open, nfds_t(open.count), Int32(clamping: milliseconds)) > 0 else { continue }
            for index in open.indices where open[index].fd >= 0 && open[index].revents != 0 {
                let count = Darwin.read(open[index].fd, &buffer, buffer.count)
                if count > 0 {
                    data[index].append(contentsOf: buffer[..<count])
                } else if count == 0 || errno != EINTR {
                    open[index].fd = -1
                }
            }
        }
        return data
    }
}
