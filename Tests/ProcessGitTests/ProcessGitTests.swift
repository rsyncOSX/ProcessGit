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
