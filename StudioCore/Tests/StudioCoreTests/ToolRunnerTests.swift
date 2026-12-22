import Foundation
import Synchronization
import Testing
@testable import StudioCore

/// Collects output lines from the runner's reading thread.
final class Lines: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    func append(_ line: String) { lines.withLock { $0.append(line) } }
}

struct ToolRunnerTests {
    let shell = URL(filePath: "/bin/sh")

    @Test func streamsStdoutAndStderrLinesAndLogsThem() async throws {
        let sandbox = try Sandbox()
        let log = sandbox.folder.appending(path: "tool.log")
        let lines = Lines()
        try await ToolRunner.run(
            shell, arguments: ["-c", "echo one; echo two >&2; printf 'three\\nno newline'"], log: log,
            onLine: lines.append)
        #expect(lines.all == ["one", "two", "three", "no newline"])
        #expect(try String(contentsOf: log, encoding: .utf8) == "one\ntwo\nthree\nno newline")
    }

    @Test func environmentIsAddedToTheCurrentOne() async throws {
        let sandbox = try Sandbox()
        let lines = Lines()
        try await ToolRunner.run(
            shell, arguments: ["-c", "echo \"$STUDIOCORE_TEST_VALUE\"; test -n \"$PATH\" && echo path"],
            log: sandbox.folder.appending(path: "tool.log"), environment: ["STUDIOCORE_TEST_VALUE": "on"],
            onLine: lines.append)
        #expect(lines.all == ["on", "path"])
    }

    @Test func terminalModeGivesTheToolATerminal() async throws {
        let sandbox = try Sandbox()
        let script = "if [ -t 1 ] && [ -t 2 ]; then echo terminal; else echo pipe; fi"
        for (terminal, expected) in [(false, "pipe"), (true, "terminal")] {
            let lines = Lines()
            try await ToolRunner.run(
                shell, arguments: ["-c", script], log: sandbox.folder.appending(path: "tool.log"), terminal: terminal,
                onLine: lines.append)
            #expect(lines.all == [expected])
        }
    }

    @Test func terminalModeSetsTERMUnlessTheCallerDoes() async throws {
        // indicatif draws no bars without TERM, and an app started from the Finder has none.
        let sandbox = try Sandbox()
        let inherited = ProcessInfo.processInfo.environment["TERM"] ?? ""
        let cases: [(terminal: Bool, environment: [String: String], expected: String)] = [
            (true, [:], "xterm-256color"), (true, ["TERM": "vt100"], "vt100"), (false, [:], inherited),
        ]
        for (terminal, environment, expected) in cases {
            let lines = Lines()
            try await ToolRunner.run(
                // printenv, not $TERM: sh sets an unexported TERM=dumb when there is none.
                shell, arguments: ["-c", "echo \"TERM=$(printenv TERM)\""], log: sandbox.folder.appending(path: "tool.log"),
                terminal: terminal, environment: environment, onLine: lines.append)
            #expect(lines.all == ["TERM=\(expected)"])
        }
    }

    @Test func terminalModeKeepsTheOutputOfToolsThatExitAtOnce() async throws {
        // macOS discards a terminal's unread output when its last holder closes it, so a tool
        // that exits before the reader starts must still be heard (lost under load before).
        let sandbox = try Sandbox()
        for _ in 0..<100 {
            let lines = Lines()
            try await ToolRunner.run(
                shell, arguments: ["-c", "printf 'first\\nlast\\n'"], log: sandbox.folder.appending(path: "tool.log"),
                terminal: true, onLine: lines.append)
            #expect(lines.all == ["first", "last"])
        }
    }

    @Test func terminalModeSplitsRedrawsAndStripsEscapes() async throws {
        let sandbox = try Sandbox()
        let log = sandbox.folder.appending(path: "tool.log")
        let lines = Lines()
        // A progress bar as indicatif draws it: carriage returns, erase-line and colour codes,
        // padding spaces (collapsed).
        let script = #"printf '\033[?25l 1/3 Steps\r\033[2K\033[36m 2/3\033[0m Steps\r 2/3 Steps     \r\033[2K 3/3      Steps\nINFO done\n'"#
        try await ToolRunner.run(shell, arguments: ["-c", script], log: log, terminal: true, onLine: lines.append)
        #expect(lines.all == [" 1/3 Steps", " 2/3 Steps", " 2/3 Steps", " 3/3 Steps", "INFO done"])
        // The log keeps one copy of each redraw.
        #expect(try String(contentsOf: log, encoding: .utf8) == " 1/3 Steps\n 2/3 Steps\n 3/3 Steps\nINFO done\n")
    }

    @Test func terminalModeReportsFailureWithTheLastLines() async throws {
        let sandbox = try Sandbox()
        let error = await #expect(throws: ToolError.self) {
            try await ToolRunner.run(
                self.shell, arguments: ["-c", "echo first; echo last >&2; exit 4"],
                log: sandbox.folder.appending(path: "tool.log"), terminal: true)
        }
        #expect(error == .failed(tool: "sh", status: 4, output: ["first", "last"]))
    }

    @Test func failureCarriesStatusAndLastLines() async throws {
        let sandbox = try Sandbox()
        let script = "for i in $(seq 1 40); do echo line $i; done; exit 3"
        let error = await #expect(throws: ToolError.self) {
            try await ToolRunner.run(self.shell, arguments: ["-c", script], log: sandbox.folder.appending(path: "tool.log"))
        }
        guard case .failed(let tool, let status, let output)? = error else {
            Issue.record("unexpected \(String(describing: error))")
            return
        }
        #expect(tool == "sh")
        #expect(status == 3)
        #expect(output.count == ToolRunner.outputTailLength)
        #expect(output.last == "line 40")
    }

    @Test func cancellationKillsTheWholeProcessGroup() async throws {
        let sandbox = try Sandbox()
        let pidFile = sandbox.folder.appending(path: "child.pid")
        // A grandchild in the background, as a tool with helper processes would have.
        let script = "sleep 60 & echo $! > '\(pidFile.path(percentEncoded: false))'; echo started; wait"
        let started = AsyncStream<Void>.makeStream()
        let run = Task {
            try await ToolRunner.run(self.shell, arguments: ["-c", script], log: sandbox.folder.appending(path: "tool.log")) {
                if $0 == "started" { started.continuation.yield() }
            }
        }
        for await _ in started.stream { break }
        let clock = ContinuousClock()
        let cancelledAt = clock.now
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(clock.now - cancelledAt < .seconds(2))

        let grandchild = try #require(pid_t(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        try await Task.sleep(for: .milliseconds(100))
        #expect(kill(grandchild, 0) == -1 && errno == ESRCH)
    }

    @Test func toolIgnoringSIGTERMIsKilledAfterTheGracePeriod() async throws {
        let sandbox = try Sandbox()
        // An ignored signal stays ignored across exec, so sleep ignores SIGTERM too.
        let script = "trap '' TERM; echo started; sleep 60"
        let started = AsyncStream<Void>.makeStream()
        let run = Task {
            try await ToolRunner.run(
                self.shell, arguments: ["-c", script], log: sandbox.folder.appending(path: "tool.log"),
                gracePeriod: .milliseconds(300)
            ) {
                if $0 == "started" { started.continuation.yield() }
            }
        }
        for await _ in started.stream { break }
        let clock = ContinuousClock()
        let cancelledAt = clock.now
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        let elapsed = clock.now - cancelledAt
        #expect(elapsed >= .milliseconds(300) && elapsed < .seconds(3))
    }

    @Test func alreadyCancelledTaskDoesNotLaunch() async throws {
        let sandbox = try Sandbox()
        let marker = sandbox.folder.appending(path: "ran")
        let run = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await ToolRunner.run(
                self.shell, arguments: ["-c", "touch '\(marker.path(percentEncoded: false))'"],
                log: sandbox.folder.appending(path: "tool.log"))
        }
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(!FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)))
    }

    @Test func colmapIsTheOneInTheAppUnlessTheEnvironmentNamesAnother() throws {
        let sandbox = try Sandbox()
        #expect(throws: ToolError.notFound("colmap")) { try ToolRunner.colmap(resources: sandbox.folder, environment: [:]) }
        #expect(throws: ToolError.notFound("colmap")) { try ToolRunner.colmap(resources: nil, environment: [:]) }

        let bundled = sandbox.folder.appending(path: "colmap/bin/colmap")
        try FileManager.default.createDirectory(at: bundled.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write("#!/bin/sh\n", to: bundled)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundled.path(percentEncoded: false))
        #expect(try ToolRunner.colmap(resources: sandbox.folder, environment: ["PATH": "/bin"]).path() == bundled.path())
        #expect(try ToolRunner.colmap(resources: sandbox.folder, environment: ["STUDIOCORE_COLMAP": "/bin/sh"]).path() == "/bin/sh")
        #expect(throws: ToolError.notFound("colmap")) {
            try ToolRunner.colmap(resources: sandbox.folder, environment: ["STUDIOCORE_COLMAP": "/no/such/colmap"])
        }
    }
}
