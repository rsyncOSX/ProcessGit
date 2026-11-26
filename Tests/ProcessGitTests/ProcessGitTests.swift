import Darwin
import Foundation
@testable import ProcessGit
import Testing

@Suite("ProcessGit", .serialized)
struct ProcessGitTests {
    @Test("Captures stdout, stderr, and exit status separately")
    func capturesCompleteResult() async throws {
        let result = try await ProcessGit(
            command: "/bin/sh",
            arguments: [
                "-c",
                "printf stdout-data; printf stderr-data >&2; exit 7",
            ]
        ).run()

        #expect(String(decoding: result.standardOutput, as: UTF8.self) == "stdout-data")
        #expect(String(decoding: result.standardError, as: UTF8.self) == "stderr-data")
        #expect(result.exitCode == 7)
        #expect(result.terminationReason == .exit)
    }

    @Test("Reports uncaught-signal termination")
    func reportsSignalTermination() async throws {
        let result = try await ProcessGit(
            command: "/bin/sh",
            arguments: ["-c", "kill -TERM $$"]
        ).run()

        #expect(result.exitCode == SIGTERM)
        #expect(result.terminationReason == .uncaughtSignal)
    }

    @Test("Uses a working directory containing spaces")
    func usesWorkingDirectory() async throws {
        let directory = try makeTemporaryDirectory(prefix: "Process Git ")
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await ProcessGit(
            command: "/bin/pwd",
            currentDirectoryURL: directory
        ).run()

        let output = String(decoding: result.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(canonicalPath(URL(fileURLWithPath: output)) == canonicalPath(directory))
        #expect(result.standardError.isEmpty)
        #expect(result.exitCode == 0)
    }

    @Test("Uses an explicitly configured environment")
    func usesConfiguredEnvironment() async throws {
        let result = try await ProcessGit(
            command: "/bin/sh",
            arguments: ["-c", "printf '%s' \"$PROCESS_GIT_VALUE\""],
            environment: ["PROCESS_GIT_VALUE": "configured"]
        ).run()

        #expect(String(decoding: result.standardOutput, as: UTF8.self) == "configured")
    }

    @Test("Accepts an empty argument array")
    func acceptsEmptyArguments() async throws {
        let result = try await ProcessGit(command: "/usr/bin/true").run()

        #expect(result.standardOutput.isEmpty)
        #expect(result.standardError.isEmpty)
        #expect(result.exitCode == 0)
    }

    @Test("Runs repeated sequential commands without stalling")
    func runsRepeatedSequentialCommands() async throws {
        for index in 0..<100 {
            let expected = "value-\(index)"
            let result = try await ProcessGit(
                command: "/usr/bin/printf",
                arguments: [expected]
            ).run(timeout: .seconds(2))
            #expect(String(decoding: result.standardOutput, as: UTF8.self) == expected)
        }
    }

    @Test("Drains large stdout and stderr streams concurrently")
    func drainsBothStreamsConcurrently() async throws {
        let result = try await ProcessGit(
            command: "/bin/sh",
            arguments: [
                "-c",
                """
                index=0
                while [ "$index" -lt 20000 ]; do
                    printf 'standard-output-%s\\n' "$index"
                    printf 'standard-error-%s\\n' "$index" >&2
                    index=$((index + 1))
                done
                """,
            ]
        ).run(timeout: .seconds(10))

        #expect(result.standardOutput.split(separator: 0x0a).count == 20_000)
        #expect(result.standardError.split(separator: 0x0a).count == 20_000)
        #expect(result.exitCode == 0)
    }

    @Test("Rejects an invalid working directory")
    func rejectsInvalidWorkingDirectory() async {
        let missingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)

        await #expect(
            throws: ProcessGitError.invalidWorkingDirectory(missingDirectory.path)
        ) {
            try await ProcessGit(
                command: "/usr/bin/true",
                currentDirectoryURL: missingDirectory
            ).run()
        }
    }

    @Test("Timeout terminates the complete process group")
    func timeoutTerminatesProcessGroup() async throws {
        let fixture = try makeProcessTreeFixture(prefix: "ProcessGitTimeout-")
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        do {
            _ = try await treeProcess(fixture).run(timeout: .milliseconds(300))
            Issue.record("Expected ProcessGitError.timedOut")
        } catch let ProcessGitError.timedOut(duration) {
            #expect(duration == .milliseconds(300))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        try await expectProcessTreeTerminated(fixture)
    }

    @Test("Caller cancellation terminates the complete process group")
    func cancellationTerminatesProcessGroup() async throws {
        let fixture = try makeProcessTreeFixture(prefix: "ProcessGitCancellation-")
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let process = treeProcess(fixture)
        let task = Task { try await process.run() }

        try await waitUntil(timeout: .seconds(2)) {
            FileManager.default.fileExists(atPath: fixture.childPID.path)
        }
        task.cancel()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        try await expectProcessTreeTerminated(fixture)
    }

    @Test("Does not leak the caller's file descriptors to the command")
    func doesNotLeakFileDescriptors() async throws {
        let original = open("/etc/hosts", O_RDONLY)
        try #require(original >= 0)
        defer { close(original) }
        // Use a high descriptor so the probe itself cannot reuse the number.
        let descriptor = fcntl(original, F_DUPFD, 64)
        try #require(descriptor >= 64)
        defer { close(descriptor) }

        let result = try await ProcessGit(
            command: "/bin/test",
            arguments: ["-e", "/dev/fd/\(descriptor)"]
        ).run(timeout: .seconds(5))

        #expect(result.exitCode == 1, "descriptor \(descriptor) was inherited")
    }

    @Test("Connects standard input to /dev/null")
    func standardInputIsDevNull() async throws {
        let result = try await ProcessGit(
            command: "/bin/sh",
            arguments: ["-c", "[ /dev/fd/0 -ef /dev/null ] && printf yes"]
        ).run(timeout: .seconds(5))

        #expect(String(decoding: result.standardOutput, as: UTF8.self) == "yes")
    }

    @Test("A long-running command does not delay concurrent short commands")
    func concurrentCommandsDoNotSharePipes() async throws {
        let slow = Task {
            try await ProcessGit(command: "/bin/sleep", arguments: ["3"]).run()
        }
        defer { slow.cancel() }

        let durations = try await withThrowingTaskGroup(of: Duration.self) { group in
            for _ in 0..<40 {
                group.addTask {
                    try await measure {
                        _ = try await ProcessGit(command: "/usr/bin/true").run()
                    }
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }

        #expect(durations.allSatisfy { $0 < .seconds(1) })
    }

    @Test("Timeouts fire on time with many concurrent commands")
    func concurrentTimeoutsFireOnTime() async throws {
        let elapsed = try await measure {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<(ProcessInfo.processInfo.activeProcessorCount * 2) {
                    group.addTask {
                        _ = try? await ProcessGit(command: "/bin/sleep", arguments: ["5"])
                            .run(timeout: .milliseconds(300))
                    }
                }
            }
        }

        #expect(elapsed < .seconds(2))
    }

    @Test("Timeout returns when a detached process keeps the output pipe open")
    func timeoutIgnoresDetachedPipeHolder() async throws {
        let process = ProcessGit(
            command: "/bin/sh",
            arguments: [
                "-c",
                "/usr/bin/perl -e 'use POSIX; setsid(); sleep 5' & exit 0",
            ]
        )

        let elapsed = try await measure {
            await #expect(throws: ProcessGitError.timedOut(.milliseconds(300))) {
                try await process.run(timeout: .milliseconds(300))
            }
        }

        #expect(elapsed < .seconds(2))
    }

    @Test("Escalates to SIGKILL when the command ignores SIGTERM")
    func escalatesToKill() async throws {
        let directory = try makeTemporaryDirectory(prefix: "ProcessGitKill-")
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidFile = directory.appendingPathComponent("pid")

        await #expect(throws: ProcessGitError.timedOut(.milliseconds(300))) {
            try await ProcessGit(
                command: "/usr/bin/perl",
                arguments: [
                    "-e",
                    "$SIG{TERM} = 'IGNORE'; open(my $f, '>', $ARGV[0]); print $f $$; close $f; sleep 30",
                    pidFile.path,
                ]
            ).run(timeout: .milliseconds(300))
        }

        let processID = try processID(in: pidFile)
        try await waitUntil(timeout: .seconds(2)) { !processExists(processID) }
    }

    @Test("Resolves a bare command name through PATH")
    func resolvesCommandThroughPath() async throws {
        let process = ProcessGit(
            command: "printf",
            arguments: ["found"],
            environment: ["PATH": "/nonexistent:/usr/bin"]
        )

        #expect(process.executableURL.path == "/usr/bin/printf")
        let result = try await process.run(timeout: .seconds(5))
        #expect(String(decoding: result.standardOutput, as: UTF8.self) == "found")
    }

    @Test("Reports a command name that is not on PATH")
    func reportsMissingCommand() async {
        await #expect(throws: ProcessGitError.executableNotFound) {
            try await ProcessGit(
                command: "process-git-no-such-command",
                environment: ["PATH": "/usr/bin:/bin"]
            ).run()
        }
        await #expect(throws: ProcessGitError.executableNotFound) {
            try await ProcessGit(command: "").run()
        }
    }

    @Test("Rejects a directory as the executable")
    func rejectsDirectoryExecutable() async {
        await #expect(throws: ProcessGitError.invalidExecutablePath("/bin")) {
            try await ProcessGit(command: "/bin").run()
        }
    }

    @Test("Rejects arguments containing a NUL byte")
    func rejectsNULArgument() async {
        await #expect(throws: ProcessGitError.self) {
            try await ProcessGit(command: "/bin/echo", arguments: ["a\0b"]).run()
        }
    }

    private struct ProcessTreeFixture {
        let directory: URL
        let script: URL
        let parentPID: URL
        let childPID: URL
    }

    private func makeProcessTreeFixture(prefix: String) throws -> ProcessTreeFixture {
        let directory = try makeTemporaryDirectory(prefix: prefix)
        let script = directory.appendingPathComponent("process-tree.sh")
        let parentPID = directory.appendingPathComponent("parent.pid")
        let childPID = directory.appendingPathComponent("child.pid")
        let contents = """
        echo $$ > "$1"
        trap '' TERM
        /bin/sleep 30 &
        child=$!
        echo "$child" > "$2"
        wait "$child"
        """
        try contents.write(to: script, atomically: true, encoding: .utf8)
        return ProcessTreeFixture(
            directory: directory,
            script: script,
            parentPID: parentPID,
            childPID: childPID
        )
    }

    private func treeProcess(_ fixture: ProcessTreeFixture) -> ProcessGit {
        ProcessGit(
            command: "/bin/sh",
            arguments: [
                fixture.script.path,
                fixture.parentPID.path,
                fixture.childPID.path,
            ]
        )
    }

    private func expectProcessTreeTerminated(
        _ fixture: ProcessTreeFixture
    ) async throws {
        let parentPID = try processID(in: fixture.parentPID)
        let childPID = try processID(in: fixture.childPID)
        try await waitUntil(timeout: .seconds(2)) {
            !processExists(parentPID) && !processExists(childPID)
        }
    }

    private func makeTemporaryDirectory(prefix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        return directory
    }

    private func canonicalPath(_ url: URL) -> String {
        let resolvedPath = url.path.withCString { realpath($0, nil) }
        guard let resolvedPath else { return url.standardizedFileURL.path }
        defer { free(resolvedPath) }
        return String(cString: resolvedPath)
    }

    private func processID(in url: URL) throws -> pid_t {
        let contents = try String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return try #require(pid_t(contents))
    }

    private func processExists(_ processID: pid_t) -> Bool {
        kill(processID, 0) == 0 || errno == EPERM
    }

    private func measure(
        _ operation: () async throws -> Void
    ) async rethrows -> Duration {
        let clock = ContinuousClock()
        let start = clock.now
        try await operation()
        return start.duration(to: clock.now)
    }

    private func waitUntil(
        timeout: Duration,
        condition: () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < deadline else {
                Issue.record("Condition was not satisfied before timeout")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
