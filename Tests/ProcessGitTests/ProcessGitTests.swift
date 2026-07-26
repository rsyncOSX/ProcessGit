// ProcessGitTests.swift

import Foundation
@testable import ProcessGit
import Testing

@Suite("ProcessGit Tests")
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

        #expect(result.exitCode == 15)
        #expect(result.terminationReason == .uncaughtSignal)
    }

    @Test("Uses the configured working directory")
    func usesWorkingDirectory() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Process Git \(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await ProcessGit(
            command: "/bin/pwd",
            currentDirectoryURL: directory
        ).run()

        let output = String(decoding: result.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(
            URL(fileURLWithPath: output).resolvingSymlinksInPath()
                == directory.resolvingSymlinksInPath()
        )
        #expect(result.standardError.isEmpty)
        #expect(result.exitCode == 0)
    }

    @Test("Accepts an empty argument array")
    func acceptsEmptyArguments() async throws {
        let result = try await ProcessGit(command: "/usr/bin/true").run()

        #expect(result.standardOutput.isEmpty)
        #expect(result.standardError.isEmpty)
        #expect(result.exitCode == 0)
    }

    @Test("Drains large stdout and stderr streams concurrently")
    func drainsBothStreamsConcurrently() async throws {
        let result = try await ProcessGit(
            command: "/bin/sh",
            arguments: [
                "-c",
                """
                index=0
                while [ "$index" -lt 10000 ]; do
                    printf 'standard-output-%s\\n' "$index"
                    printf 'standard-error-%s\\n' "$index" >&2
                    index=$((index + 1))
                done
                """,
            ]
        ).run()

        #expect(result.standardOutput.count > 100_000)
        #expect(result.standardError.count > 100_000)
        #expect(result.exitCode == 0)
    }

    @Test("Rejects an invalid working directory")
    func rejectsInvalidWorkingDirectory() async {
        let missingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)

        await #expect(
            throws: ProcessGitError.invalidWorkingDirectory(
                missingDirectory.path
            )
        ) {
            try await ProcessGit(
                command: "/usr/bin/true",
                currentDirectoryURL: missingDirectory
            ).run()
        }
    }

    @Test("Cancellation terminates the child process")
    func cancellationTerminatesProcess() async throws {
        let task = Task {
            try await ProcessGit(
                command: "/bin/sleep",
                arguments: ["10"]
            ).run()
        }

        try await Task.sleep(for: .milliseconds(100))
        task.cancel()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
    }
}
