// ProcessGit.swift

import Darwin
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
    case timedOut(Duration)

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
        case let .timedOut(duration):
            "Process timed out after \(duration)."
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

/// Executes one process and returns after both output streams are drained.
///
/// Every command runs in a dedicated process group. Cancellation and timeout
/// terminate both the command and any child processes it has spawned.
public struct ProcessGit: Sendable {
    public let executableURL: URL
    public let arguments: [String]
    public let currentDirectoryURL: URL?

    /// Environment passed to the command, or `nil` to inherit the environment
    /// when ``run(timeout:)`` is called.
    public let environment: [String: String]?

    public init(
        executableURL: URL,
        arguments: [String] = [],
        currentDirectoryURL: URL? = nil,
        environment: [String: String]? = nil
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.currentDirectoryURL = currentDirectoryURL
        self.environment = environment
    }

    public init(
        command: String,
        arguments: [String] = [],
        currentDirectoryURL: URL? = nil,
        environment: [String: String]? = nil
    ) {
        self.init(
            executableURL: URL(fileURLWithPath: command),
            arguments: arguments,
            currentDirectoryURL: currentDirectoryURL,
            environment: environment
        )
    }

    /// Runs the command with an optional deadline.
    ///
    /// Cancelling the calling task throws `CancellationError`. Reaching the
    /// deadline throws ``ProcessGitError/timedOut(_:)``. Both paths terminate
    /// the complete process group before returning.
    public func run(timeout: Duration? = nil) async throws -> ProcessGitResult {
        try validateConfiguration()

        guard let timeout else {
            return try await execute()
        }

        enum Outcome: Sendable {
            case completed(ProcessGitResult)
            case timedOut
        }

        return try await withThrowingTaskGroup(of: Outcome.self) { group in
            group.addTask {
                .completed(try await execute())
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return .timedOut
            }

            guard let first = try await group.next() else {
                throw ProcessGitError.processLaunchFailed(
                    "The process did not return a result."
                )
            }
            group.cancelAll()

            switch first {
            case let .completed(result):
                return result
            case .timedOut:
                throw ProcessGitError.timedOut(timeout)
            }
        }
    }

    private func validateConfiguration() throws {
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
    }

    private func execute() async throws -> ProcessGitResult {
        let standardOutput = Pipe()
        let standardError = Pipe()
        let cancellation = ProcessCancellation()

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()

            let processID: pid_t
            do {
                processID = try spawn(
                    environment: environment ?? ProcessInfo.processInfo.environment,
                    standardOutput: standardOutput,
                    standardError: standardError
                )
            } catch {
                Self.closeAllHandles(standardOutput)
                Self.closeAllHandles(standardError)
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw error
            }

            // The parent must close its writer copies so readers receive EOF.
            try? standardOutput.fileHandleForWriting.close()
            try? standardError.fileHandleForWriting.close()

            if cancellation.register(processGroupID: processID) {
                cancellation.terminateRegisteredProcessGroup()
            }
            defer { cancellation.finished() }

            do {
                async let output = Self.read(
                    standardOutput.fileHandleForReading,
                    stream: .standardOutput
                )
                async let errorOutput = Self.read(
                    standardError.fileHandleForReading,
                    stream: .standardError
                )
                async let termination = Self.waitForProcess(processID)

                let (outputData, errorData, status) = try await (
                    output,
                    errorOutput,
                    termination
                )
                try Task.checkCancellation()

                return ProcessGitResult(
                    standardOutput: outputData,
                    standardError: errorData,
                    exitCode: status.exitCode,
                    terminationReason: status.reason
                )
            } catch {
                cancellation.cancel()
                throw error
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func spawn(
        environment: [String: String],
        standardOutput: Pipe,
        standardError: Pipe
    ) throws -> pid_t {
        var fileActions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?

        try checkSpawnAction(posix_spawn_file_actions_init(&fileActions))
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        try checkSpawnAction(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }

        let outputRead = standardOutput.fileHandleForReading.fileDescriptor
        let outputWrite = standardOutput.fileHandleForWriting.fileDescriptor
        let errorRead = standardError.fileHandleForReading.fileDescriptor
        let errorWrite = standardError.fileHandleForWriting.fileDescriptor

        try checkSpawnAction(posix_spawn_file_actions_adddup2(
            &fileActions, outputWrite, STDOUT_FILENO
        ))
        try checkSpawnAction(posix_spawn_file_actions_adddup2(
            &fileActions, errorWrite, STDERR_FILENO
        ))
        try checkSpawnAction(posix_spawn_file_actions_addclose(&fileActions, outputRead))
        try checkSpawnAction(posix_spawn_file_actions_addclose(&fileActions, errorRead))
        if outputWrite != STDOUT_FILENO {
            try checkSpawnAction(posix_spawn_file_actions_addclose(&fileActions, outputWrite))
        }
        if errorWrite != STDERR_FILENO {
            try checkSpawnAction(posix_spawn_file_actions_addclose(&fileActions, errorWrite))
        }

        if let currentDirectoryURL {
            try currentDirectoryURL.path.withCString { path in
                if #available(macOS 26.0, *) {
                    try checkSpawnAction(posix_spawn_file_actions_addchdir(
                        &fileActions,
                        path
                    ))
                } else {
                    try checkSpawnAction(posix_spawn_file_actions_addchdir_np(
                        &fileActions,
                        path
                    ))
                }
            }
        }

        var defaultSignals = sigset_t()
        var emptySignalMask = sigset_t()
        sigfillset(&defaultSignals)
        sigemptyset(&emptySignalMask)
        try checkSpawnAction(posix_spawnattr_setsigdefault(
            &attributes,
            &defaultSignals
        ))
        try checkSpawnAction(posix_spawnattr_setsigmask(
            &attributes,
            &emptySignalMask
        ))
        try checkSpawnAction(posix_spawnattr_setflags(
            &attributes,
            Int16(
                POSIX_SPAWN_SETPGROUP
                    | POSIX_SPAWN_SETSIGDEF
                    | POSIX_SPAWN_SETSIGMASK
            )
        ))
        try checkSpawnAction(posix_spawnattr_setpgroup(&attributes, 0))

        let argumentStrings = [executableURL.path] + arguments
        let environmentStrings = environment
            .map { "\($0.key)=\($0.value)" }
            .sorted()
        var processID: pid_t = 0

        let result = executableURL.path.withCString { executablePath in
            Self.withCStringArray(argumentStrings) { argumentPointers in
                Self.withCStringArray(environmentStrings) { environmentPointers in
                    posix_spawn(
                        &processID,
                        executablePath,
                        &fileActions,
                        &attributes,
                        argumentPointers,
                        environmentPointers
                    )
                }
            }
        }
        try checkSpawnAction(result)
        return processID
    }

    private func checkSpawnAction(_ result: Int32) throws {
        guard result == 0 else {
            throw ProcessGitError.processLaunchFailed(String(cString: strerror(result)))
        }
    }

    private static func withCStringArray<Result>(
        _ strings: [String],
        operation: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> Result
    ) rethrows -> Result {
        let pointers = strings.map { strdup($0) }
        defer { pointers.forEach { free($0) } }

        var optionalPointers: [UnsafeMutablePointer<CChar>?] = pointers
        optionalPointers.append(nil)
        return try optionalPointers.withUnsafeMutableBufferPointer { buffer in
            try operation(buffer.baseAddress!)
        }
    }

    private static func read(
        _ handle: FileHandle,
        stream: ProcessGitOutputStream
    ) async throws -> Data {
        do {
            // The detached task is limited to this blocking syscall.
            return try await Task.detached {
                try handle.readToEnd() ?? Data()
            }.value
        } catch {
            throw ProcessGitError.outputReadFailed(
                stream: stream,
                message: error.localizedDescription
            )
        }
    }

    private static func waitForProcess(_ processID: pid_t) async throws -> ProcessStatus {
        // waitpid is blocking; cancellation terminates the registered group.
        try await Task.detached {
            var status: Int32 = 0
            while waitpid(processID, &status, 0) == -1 {
                if errno != EINTR {
                    throw ProcessGitError.processLaunchFailed(
                        String(cString: strerror(errno))
                    )
                }
            }

            if status & 0x7f == 0 {
                return ProcessStatus(
                    exitCode: (status >> 8) & 0xff,
                    reason: .exit
                )
            }
            return ProcessStatus(
                exitCode: status & 0x7f,
                reason: .uncaughtSignal
            )
        }.value
    }

    private static func closeAllHandles(_ pipe: Pipe) {
        try? pipe.fileHandleForWriting.close()
        try? pipe.fileHandleForReading.close()
    }
}

private struct ProcessStatus: Sendable {
    let exitCode: Int32
    let reason: ProcessGitTerminationReason
}

private final class ProcessCancellation: Sendable {
    private struct State {
        var processGroupID: pid_t?
        var cancellationRequested = false
        var pendingEscalations: Set<pid_t> = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func register(processGroupID: pid_t) -> Bool {
        state.withLock { state in
            state.processGroupID = processGroupID
            return state.cancellationRequested
        }
    }

    func cancel() {
        let processGroupID = state.withLock { state in
            state.cancellationRequested = true
            return state.processGroupID
        }
        terminate(processGroupID)
    }

    func terminateRegisteredProcessGroup() {
        terminate(state.withLock { $0.processGroupID })
    }

    func finished() {
        state.withLock { $0.processGroupID = nil }
    }

    private func terminate(_ processGroupID: pid_t?) {
        guard let processGroupID else { return }

        let shouldSchedule = state.withLock { state in
            state.pendingEscalations.insert(processGroupID).inserted
        }
        guard shouldSchedule else { return }

        _ = kill(-processGroupID, SIGTERM)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + .milliseconds(250)
        ) { [self] in
            let wasPending = state.withLock { state in
                state.pendingEscalations.remove(processGroupID) != nil
            }
            if wasPending, kill(-processGroupID, 0) == 0 {
                _ = kill(-processGroupID, SIGKILL)
            }
        }
    }
}
