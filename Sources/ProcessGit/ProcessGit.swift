// ProcessGit.swift

import Foundation
import os

/// Identifies which output stream failed while being read.
public enum ProcessGitOutputStream: String, Equatable, Sendable {
    case standardOutput
    case standardError
}

/// Errors that can occur before or while executing a process.
public enum ProcessGitError: LocalizedError, Equatable, Sendable {
    case executableNotFound
    case invalidExecutablePath(String)
    case invalidWorkingDirectory(String)
    case processLaunchFailed(String)
    case outputReadFailed(stream: ProcessGitOutputStream, message: String)

    public var errorDescription: String? {
        switch self {
        case .executableNotFound:
            "Command executable not found. Please verify the command path."
        case let .invalidExecutablePath(path):
            "Invalid command executable path: \(path)"
        case let .invalidWorkingDirectory(path):
            "Invalid working directory: \(path)"
        case let .processLaunchFailed(message):
            "Failed to launch process: \(message)"
        case let .outputReadFailed(stream, message):
            "Failed to read \(stream.rawValue): \(message)"
        }
    }
}

/// Describes why the process terminated.
public enum ProcessGitTerminationReason: Equatable, Sendable {
    case exit
    case uncaughtSignal
}

/// The complete result of an executed process.
public struct ProcessGitResult: Equatable, Sendable {
    public let standardOutput: Data
    public let standardError: Data
    public let exitCode: Int32
    public let terminationReason: ProcessGitTerminationReason

    public init(
        standardOutput: Data,
        standardError: Data,
        exitCode: Int32,
        terminationReason: ProcessGitTerminationReason
    ) {
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.exitCode = exitCode
        self.terminationReason = terminationReason
    }
}

/// Executes one process and returns only after both output streams are drained.
///
/// Standard output and standard error are read concurrently so neither pipe can
/// block the child process. Cancelling the calling task terminates the child.
public struct ProcessGit: Sendable {
    public let executableURL: URL
    public let arguments: [String]
    public let currentDirectoryURL: URL?

    public init(
        executableURL: URL,
        arguments: [String] = [],
        currentDirectoryURL: URL? = nil
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.currentDirectoryURL = currentDirectoryURL
    }

    public init(
        command: String,
        arguments: [String] = [],
        currentDirectoryURL: URL? = nil
    ) {
        self.init(
            executableURL: URL(fileURLWithPath: command),
            arguments: arguments,
            currentDirectoryURL: currentDirectoryURL
        )
    }

    public func run() async throws -> ProcessGitResult {
        guard !executableURL.path.isEmpty else {
            throw ProcessGitError.executableNotFound
        }
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw ProcessGitError.invalidExecutablePath(executableURL.path)
        }

        if let currentDirectoryURL {
            var isDirectory: ObjCBool = false
            guard currentDirectoryURL.isFileURL,
                  FileManager.default.fileExists(
                      atPath: currentDirectoryURL.path,
                      isDirectory: &isDirectory
                  ),
                  isDirectory.boolValue
            else {
                throw ProcessGitError.invalidWorkingDirectory(currentDirectoryURL.path)
            }
        }

        let process = Process()
        let standardOutput = Pipe()
        let standardError = Pipe()
        let cancellation = ProcessCancellation()

        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectoryURL
        process.standardOutput = standardOutput
        process.standardError = standardError

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()

            do {
                try process.run()
            } catch {
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw ProcessGitError.processLaunchFailed(error.localizedDescription)
            }

            if cancellation.register(process) {
                cancellation.terminateRegisteredProcess()
            }
            defer { cancellation.finished() }

            do {
                async let outputData = Self.read(
                    standardOutput.fileHandleForReading,
                    stream: .standardOutput
                )
                async let errorData = Self.read(
                    standardError.fileHandleForReading,
                    stream: .standardError
                )
                async let termination: Void = Self.waitForTermination(process)

                let (output, error, _) = try await (
                    outputData,
                    errorData,
                    termination
                )
                try Task.checkCancellation()

                let terminationReason: ProcessGitTerminationReason
                switch process.terminationReason {
                case .exit:
                    terminationReason = .exit
                case .uncaughtSignal:
                    terminationReason = .uncaughtSignal
                @unknown default:
                    terminationReason = .uncaughtSignal
                }

                return ProcessGitResult(
                    standardOutput: output,
                    standardError: error,
                    exitCode: process.terminationStatus,
                    terminationReason: terminationReason
                )
            } catch {
                cancellation.terminateRegisteredProcess()
                throw error
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private static func read(
        _ handle: FileHandle,
        stream: ProcessGitOutputStream
    ) async throws -> Data {
        do {
            // FileHandle reads are blocking, so keep them off cooperative tasks.
            return try await Task.detached(priority: nil) {
                try handle.readToEnd() ?? Data()
            }.value
        } catch {
            throw ProcessGitError.outputReadFailed(
                stream: stream,
                message: error.localizedDescription
            )
        }
    }

    private static func waitForTermination(_ process: Process) async {
        // Foundation exposes only a blocking wait API.
        await Task.detached(priority: nil) {
            process.waitUntilExit()
        }.value
    }
}

private final class ProcessCancellation: Sendable {
    private struct State {
        var process: Process?
        var cancellationRequested = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Returns true when cancellation arrived before process registration.
    func register(_ process: Process) -> Bool {
        state.withLock { state in
            state.process = process
            return state.cancellationRequested
        }
    }

    func cancel() {
        let process = state.withLock { state in
            state.cancellationRequested = true
            return state.process
        }
        terminate(process)
    }

    func terminateRegisteredProcess() {
        let process = state.withLock { $0.process }
        terminate(process)
    }

    func finished() {
        state.withLock { $0.process = nil }
    }

    private func terminate(_ process: Process?) {
        guard let process, process.isRunning else { return }
        process.terminate()
    }
}
