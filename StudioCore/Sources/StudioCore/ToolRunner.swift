import Darwin
import Foundation

public enum ToolError: Error, Equatable, LocalizedError {
    case notFound(String)
    /// Exited with a non-zero status; `output` holds its last lines.
    case failed(tool: String, status: Int32, output: [String])
    /// Killed by a signal it did not get from us.
    case crashed(tool: String, signal: Int32, output: [String])
    /// Printed no line that identifies its version.
    case unknownVersion(tool: String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let tool):
            "\(tool) is missing from the app. Outside the app, STUDIOCORE_COLMAP has to name one."
        case .failed(let tool, let status, let output):
            "\(tool) exited with status \(status).\n" + output.joined(separator: "\n")
        case .crashed(let tool, let signal, let output):
            "\(tool) was killed by signal \(signal).\n" + output.joined(separator: "\n")
        case .unknownVersion(let tool): "\(tool) did not print its version."
        }
    }
}

/// Runs command-line tools (COLMAP, later the trainer) as child processes.
enum ToolRunner {
    static let outputTailLength = 30

    /// The COLMAP the app ships, with every library it needs, in its resources (`tools/colmap/build.sh`
    /// makes it); outside the app, for tests and scripts, the one `STUDIOCORE_COLMAP` names. An
    /// installed COLMAP is never taken instead: it is slower, and changes when Homebrew upgrades.
    static func colmap(
        resources: URL? = Bundle.main.resourceURL, environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        let named = environment["STUDIOCORE_COLMAP"].map { URL(filePath: $0) }
        guard let colmap = named ?? resources?.appending(path: "colmap/bin/colmap"),
              FileManager.default.isExecutableFile(atPath: colmap.path(percentEncoded: false))
        else { throw ToolError.notFound("colmap") }
        return colmap
    }

    /// Runs `executable` and waits for it, appending its stdout and stderr to `log` and passing
    /// each output line to `onLine`, in order.
    ///
    /// The child leads its own process group (Foundation's `Process` does this on macOS), so
    /// cancelling the task sends SIGTERM to the whole group, then SIGKILL after `gracePeriod`
    /// if it is still there, and throws `CancellationError`.
    ///
    /// With `terminal`, the tool writes to a pseudo-terminal instead of a pipe, for tools that
    /// draw progress only on a terminal (brush-cli). Carriage returns then also end lines,
    /// escape sequences are removed, runs of spaces (padding of redrawn bars) become one, and
    /// the log gets each line once per change. The tool also gets `TERM=xterm-256color`: we own
    /// the terminal, and an app started from the Finder has no TERM, without which indicatif
    /// (brush-cli's bars) draws nothing. `environment` is added to the current environment and
    /// can override TERM.
    static func run(
        _ executable: URL, arguments: [String], log: URL, gracePeriod: Duration = .seconds(5),
        terminal: Bool = false, environment: [String: String] = [:],
        onLine: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws {
        try Task.checkCancellation()
        guard FileManager.default.createFile(atPath: log.path(percentEncoded: false), contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: log.path(percentEncoded: false)])
        }
        let logHandle = try FileHandle(forWritingTo: log)
        defer { try? logHandle.close() }

        let (reading, writing) = try terminal ? openTerminal() : { let pipe = Pipe(); return (pipe.fileHandleForReading, pipe.fileHandleForWriting) }()
        defer { try? reading.close() }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var childEnvironment = ProcessInfo.processInfo.environment
        if terminal { childEnvironment["TERM"] = "xterm-256color" }
        process.environment = childEnvironment.merging(environment) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = writing
        process.standardError = writing
        let (exits, exitContinuation) = AsyncStream<(Process.TerminationReason, Int32)>.makeStream()
        // Tells the reader of a terminal that the tool has exited (see below).
        let exited = terminal ? Pipe() : nil
        process.terminationHandler = {
            exitContinuation.yield(($0.terminationReason, $0.terminationStatus))
            exitContinuation.finish()
            try? exited?.fileHandleForWriting.write(contentsOf: Data([1]))
        }
        do {
            try process.run()
        } catch {
            try? writing.close()
            throw error
        }
        // Our copy of a pipe's write end would keep the read end from ever reaching EOF. A
        // terminal's secondary stays open until the tool has exited and its output is read:
        // macOS discards unread output when the last holder closes it.
        if !terminal { try? writing.close() }
        let group = process.processIdentifier

        let (tail, exit) = await withTaskCancellationHandler {
            let tail = await readLines(
                from: reading, exited: exited?.fileHandleForReading, to: logHandle, terminal: terminal, onLine: onLine)
            try? writing.close()
            var exit: (Process.TerminationReason, Int32)?
            for await value in exits { exit = value }
            return (tail, exit)
        } onCancel: {
            terminate(group: group, gracePeriod: gracePeriod)
        }

        try Task.checkCancellation()
        let tool = executable.lastPathComponent
        switch exit {
        case (.exit, 0)?: return
        case (.exit, let status)?: throw ToolError.failed(tool: tool, status: status, output: tail)
        case (_, let signal)?: throw ToolError.crashed(tool: tool, signal: signal, output: tail)
        case nil: throw ToolError.crashed(tool: tool, signal: 0, output: tail)
        }
    }

    /// A pseudo-terminal as (primary, secondary). `openpty`, not `posix_openpt`, whose
    /// descriptors are reported not to work on macOS. 200 columns, so bars are not truncated.
    private static func openTerminal() throws -> (FileHandle, FileHandle) {
        var primary: Int32 = -1
        var secondary: Int32 = -1
        var size = winsize(ws_row: 50, ws_col: 200, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&primary, &secondary, nil, nil, &size) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return (FileHandle(fileDescriptor: primary, closeOnDealloc: true),
                FileHandle(fileDescriptor: secondary, closeOnDealloc: true))
    }

    /// CSI sequences (colours, cursor moves, erase) and the two-byte escapes indicatif uses.
    nonisolated(unsafe) private static let escapes = /\u{1B}(\[[0-?]*[ -\/]*[@-~]|[78=>])/
    nonisolated(unsafe) private static let spaces = /\ {2,}/

    /// Reads until EOF, or with `exited` until it becomes readable and the output is drained, on a
    /// dedicated thread: blocking calls must stay off the Swift concurrency pool. Returns the last
    /// `outputTailLength` lines.
    private static func readLines(
        from handle: FileHandle, exited: FileHandle?, to log: FileHandle, terminal: Bool,
        onLine: @escaping @Sendable (String) -> Void
    ) async -> [String] {
        await withCheckedContinuation { continuation in
            DispatchQueue(label: "ToolRunner.output").async {
                var pending = Data()
                var tail: [String] = []
                var lastLogged: String?
                func emit(_ bytes: Data) {
                    var line = String(decoding: bytes, as: UTF8.self)
                    if terminal {
                        line = line.replacing(escapes, with: "").replacing(spaces, with: " ")
                        while line.last == " " { line.removeLast() }
                        guard !line.isEmpty else { return }
                        if line != lastLogged { try? log.write(contentsOf: Data((line + "\n").utf8)) }
                        lastLogged = line
                    }
                    onLine(line)
                    tail.append(line)
                    if tail.count > outputTailLength { tail.removeFirst() }
                }
                let isEnd = { (byte: UInt8) in byte == UInt8(ascii: "\n") || (terminal && byte == UInt8(ascii: "\r")) }
                // read(2) returns what is available; FileHandle.read(upToCount:) would wait for the
                // full count or EOF, delivering progress lines only when the tool exits.
                var buffer = [UInt8](repeating: 0, count: 1 << 16)
                var descriptors = [pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)]
                if let exited { descriptors.append(pollfd(fd: exited.fileDescriptor, events: Int16(POLLIN), revents: 0)) }
                var hasExited = false
                while true {
                    // Once the tool has exited, take what is left without waiting.
                    let ready = poll(&descriptors, nfds_t(hasExited ? 1 : descriptors.count), hasExited ? 0 : -1)
                    if ready < 0, errno == EINTR { continue }
                    guard ready > 0 else { break }
                    if !hasExited, descriptors.count > 1, descriptors[1].revents != 0 { hasExited = true }
                    guard descriptors[0].revents != 0 else { continue }
                    let count = buffer.withUnsafeMutableBytes { read(handle.fileDescriptor, $0.baseAddress, $0.count) }
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { break }
                    let chunk = Data(buffer[0..<count])
                    if !terminal { try? log.write(contentsOf: chunk) }
                    pending.append(chunk)
                    while let end = pending.firstIndex(where: isEnd) {
                        emit(pending[pending.startIndex..<end])
                        pending = Data(pending[(end + 1)...])
                    }
                }
                if !pending.isEmpty { emit(pending) }
                continuation.resume(returning: tail)
            }
        }
    }

    private static func terminate(group: pid_t, gracePeriod: Duration) {
        killpg(group, SIGTERM)
        let seconds = Double(gracePeriod.components.seconds) + Double(gracePeriod.components.attoseconds) * 1e-18
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
            // Signal 0 only checks whether the group still has members.
            if killpg(group, 0) == 0 { killpg(group, SIGKILL) }
        }
    }
}
