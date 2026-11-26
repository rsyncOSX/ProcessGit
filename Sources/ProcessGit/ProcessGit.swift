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
    case processWaitFailed(String)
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
        case let .processWaitFailed(message):
            "Failed to wait for process: \(message)"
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
/// Every command runs in a dedicated process group with standard input
/// connected to `/dev/null`. Only standard input, output, and error are
/// passed to the command; no other file descriptor of the calling process is
/// inherited. Cancellation and timeout terminate both the command and any
/// child processes it has spawned in its process group.
public struct ProcessGit: Sendable {
    public let executableURL: URL
    public let arguments: [String]
    public let currentDirectoryURL: URL?

    /// Environment passed to the command, or `nil` to inherit the environment
    /// when ``run(timeout:)`` is called.
    public let environment: [String: String]?

    /// Set when `init(command:)` was given a name that could not be resolved.
    private let unresolvedCommand: String?

    public init(
        executableURL: URL,
        arguments: [String] = [],
        currentDirectoryURL: URL? = nil,
        environment: [String: String]? = nil
    ) {
        self.init(
            executableURL: executableURL,
            unresolvedCommand: nil,
            arguments: arguments,
            currentDirectoryURL: currentDirectoryURL,
            environment: environment
        )
    }

    /// Creates a process from a command path or name.
    ///
    /// A command containing `/` is used as a path. A bare name such as `git`
    /// is looked up in the `PATH` of `environment`, or of the current process
    /// when `environment` is `nil`. If it cannot be found, ``run(timeout:)``
    /// throws ``ProcessGitError/executableNotFound``.
    public init(
        command: String,
        arguments: [String] = [],
        currentDirectoryURL: URL? = nil,
        environment: [String: String]? = nil
    ) {
        let resolvedURL: URL?
        if command.isEmpty {
            resolvedURL = nil
        } else if command.contains("/") {
            resolvedURL = URL(fileURLWithPath: command)
        } else {
            let searchPath = (environment ?? ProcessInfo.processInfo.environment)["PATH"]
                ?? "/usr/bin:/bin:/usr/sbin:/sbin"
            resolvedURL = Self.locate(command, searchPath: searchPath)
        }

        self.init(
            executableURL: resolvedURL ?? URL(fileURLWithPath: "/\(command)"),
            unresolvedCommand: resolvedURL == nil ? command : nil,
            arguments: arguments,
            currentDirectoryURL: currentDirectoryURL,
            environment: environment
        )
    }

    private init(
        executableURL: URL,
        unresolvedCommand: String?,
        arguments: [String],
        currentDirectoryURL: URL?,
        environment: [String: String]?
    ) {
        self.executableURL = executableURL
        self.unresolvedCommand = unresolvedCommand
        self.arguments = arguments
        self.currentDirectoryURL = currentDirectoryURL
        self.environment = environment
    }

    /// Runs the command with an optional deadline.
    ///
    /// Cancelling the calling task throws `CancellationError`. Reaching the
    /// deadline throws ``ProcessGitError/timedOut(_:)``. Both paths terminate
    /// the complete process group and stop reading output before returning,
    /// even if a process outside the group still holds the output pipes.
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

    // MARK: - Validation

    private func validateConfiguration() throws {
        guard unresolvedCommand == nil, !executableURL.path.isEmpty else {
            throw ProcessGitError.executableNotFound
        }
        guard Self.isRunnableFile(atPath: executableURL.path) else {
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

        // C strings end at the first NUL byte, which would silently truncate.
        if arguments.contains(where: Self.containsNUL) {
            throw ProcessGitError.processLaunchFailed("An argument contains a NUL byte.")
        }
        let environmentHasNUL = environment?.contains {
            Self.containsNUL($0.key) || Self.containsNUL($0.value)
        } ?? false
        if environmentHasNUL {
            throw ProcessGitError.processLaunchFailed(
                "An environment variable contains a NUL byte."
            )
        }
    }

    private static func containsNUL(_ string: String) -> Bool {
        string.utf8.contains(0)
    }

    private static func isRunnableFile(atPath path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }

    private static func locate(_ name: String, searchPath: String) -> URL? {
        for directory in searchPath.split(separator: ":") where directory.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: String(directory), isDirectory: true)
                .appendingPathComponent(name)
            if isRunnableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    // MARK: - Execution

    private func execute() async throws -> ProcessGitResult {
        let controller = try ProcessController()

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()

            var descriptors = DescriptorSet()
            let processID: pid_t
            let output: (read: Int32, write: Int32)
            let errorOutput: (read: Int32, write: Int32)
            do {
                output = try descriptors.makePipe()
                errorOutput = try descriptors.makePipe()
                guard !controller.isAborted else { throw CancellationError() }
                processID = try spawn(
                    environment: environment ?? ProcessInfo.processInfo.environment,
                    standardOutput: output.write,
                    standardError: errorOutput.write
                )
            } catch {
                descriptors.closeAll()
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw error
            }

            // The parent must close its writer copies so readers receive EOF.
            descriptors.close(output.write)
            descriptors.close(errorOutput.write)
            controller.attach(processID: processID)

            return try await withCheckedThrowingContinuation { continuation in
                // Waiting is done on a dedicated thread so that no blocking
                // call ever occupies a thread of the cooperative pool.
                let thread = Thread {
                    continuation.resume(with: ProcessMonitor.run(
                        processID: processID,
                        standardOutput: output.read,
                        standardError: errorOutput.read,
                        controller: controller
                    ))
                }
                thread.name = "ProcessGit \(processID)"
                thread.start()
            }
        } onCancel: {
            controller.abort()
        }
    }

    private func spawn(
        environment: [String: String],
        standardOutput: Int32,
        standardError: Int32
    ) throws -> pid_t {
        var fileActions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?

        try checkSpawnAction(posix_spawn_file_actions_init(&fileActions))
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        try checkSpawnAction(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }

        // Both pipe ends are above the standard descriptors, so the dup2
        // actions below never overwrite each other. POSIX_SPAWN_CLOEXEC_DEFAULT
        // closes everything else in the child.
        try checkSpawnAction(posix_spawn_file_actions_addopen(
            &fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0
        ))
        try checkSpawnAction(posix_spawn_file_actions_adddup2(
            &fileActions, standardOutput, STDOUT_FILENO
        ))
        try checkSpawnAction(posix_spawn_file_actions_adddup2(
            &fileActions, standardError, STDERR_FILENO
        ))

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
                    | POSIX_SPAWN_CLOEXEC_DEFAULT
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
}

// MARK: - File descriptors

/// Tracks descriptors created for one launch so that failures close them all.
private struct DescriptorSet {
    private var open: Set<Int32> = []

    /// Creates a close-on-exec pipe whose ends are both above stderr.
    mutating func makePipe() throws -> (read: Int32, write: Int32) {
        var descriptors: [Int32] = [-1, -1]
        guard pipe(&descriptors) == 0 else {
            throw ProcessGitError.processLaunchFailed(String(cString: strerror(errno)))
        }
        open.insert(descriptors[0])
        open.insert(descriptors[1])
        return try (read: secure(descriptors[0]), write: secure(descriptors[1]))
    }

    mutating func close(_ descriptor: Int32) {
        if open.remove(descriptor) != nil {
            _ = Darwin.close(descriptor)
        }
    }

    mutating func closeAll() {
        open.forEach { _ = Darwin.close($0) }
        open.removeAll()
    }

    /// Marks `descriptor` close-on-exec, moving it above the standard descriptors
    /// when the caller has closed one of them.
    private mutating func secure(_ descriptor: Int32) throws -> Int32 {
        if descriptor > STDERR_FILENO {
            guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) != -1 else {
                throw ProcessGitError.processLaunchFailed(String(cString: strerror(errno)))
            }
            return descriptor
        }
        let moved = fcntl(descriptor, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
        let moveError = errno
        close(descriptor)
        guard moved != -1 else {
            throw ProcessGitError.processLaunchFailed(String(cString: strerror(moveError)))
        }
        open.insert(moved)
        return moved
    }
}

// MARK: - Cancellation

/// Shared between the caller, its cancellation handler, and the monitor
/// thread.
///
/// Signals are only sent while the process has not been reaped. Until then
/// its PID, and therefore its process group ID, cannot be reused by an
/// unrelated process.
private final class ProcessController: Sendable {
    private struct State {
        var processID: pid_t?
        var aborted = false
        var reaped = false
    }

    static let wakeIdentifier: UInt = 0
    static let escalationIdentifier: UInt = 1

    let eventQueue: Int32
    private let state = OSAllocatedUnfairLock(initialState: State())

    init() throws {
        eventQueue = kqueue()
        guard eventQueue != -1 else {
            throw ProcessGitError.processLaunchFailed(String(cString: strerror(errno)))
        }
        var wake = kevent(
            ident: Self.wakeIdentifier,
            filter: Int16(EVFILT_USER),
            flags: UInt16(EV_ADD | EV_CLEAR),
            fflags: 0,
            data: 0,
            udata: nil
        )
        guard kevent(eventQueue, &wake, 1, nil, 0, nil) != -1 else {
            let message = String(cString: strerror(errno))
            close(eventQueue)
            throw ProcessGitError.processLaunchFailed(message)
        }
    }

    deinit {
        close(eventQueue)
    }

    var isAborted: Bool {
        state.withLock { $0.aborted }
    }

    func attach(processID: pid_t) {
        state.withLock { state in
            state.processID = processID
            if state.aborted {
                _ = kill(-processID, SIGTERM)
            }
        }
    }

    /// Sends `SIGTERM` to the group and wakes the monitor thread.
    func abort() {
        state.withLock { state in
            guard !state.aborted, !state.reaped else { return }
            state.aborted = true
            if let processID = state.processID {
                _ = kill(-processID, SIGTERM)
            }
            var wake = kevent(
                ident: Self.wakeIdentifier,
                filter: Int16(EVFILT_USER),
                flags: 0,
                fflags: UInt32(NOTE_TRIGGER),
                data: 0,
                udata: nil
            )
            _ = kevent(eventQueue, &wake, 1, nil, 0, nil)
        }
    }

    func escalate() {
        state.withLock { state in
            guard !state.reaped, let processID = state.processID else { return }
            _ = kill(-processID, SIGKILL)
        }
    }

    /// Whether any process other than the exited, unreaped group leader is
    /// still running in the group. `kill(-group, 0)` cannot answer this,
    /// because it also succeeds for the zombie leader.
    var groupHasLiveMembersBesidesLeader: Bool {
        state.withLock { state in
            guard !state.reaped, let processID = state.processID else { return false }
            var members = [pid_t](repeating: 0, count: 256)
            let byteCount = members.withUnsafeMutableBytes { buffer in
                proc_listpgrppids(processID, buffer.baseAddress, Int32(buffer.count))
            }
            // When the group cannot be listed or is too large to list,
            // assume it is alive and let the escalation timer decide.
            guard byteCount >= 0,
                  Int(byteCount) < members.count * MemoryLayout<pid_t>.stride
            else { return true }

            let memberCount = Int(byteCount) / MemoryLayout<pid_t>.stride
            return members.prefix(memberCount).contains { member in
                guard member != processID, member > 0 else { return false }
                var info = proc_bsdinfo()
                let size = Int32(MemoryLayout<proc_bsdinfo>.size)
                guard proc_pidinfo(member, PROC_PIDTBSDINFO, 0, &info, size) == size else {
                    return false
                }
                return info.pbi_status != UInt32(SZOMB)
            }
        }
    }

    /// Called immediately before the process is reaped. No signal is sent
    /// afterwards.
    func markReaped() {
        state.withLock { $0.reaped = true }
    }
}

// MARK: - Monitoring

/// Drains both pipes and waits for the process on one dedicated thread,
/// using a kqueue so that cancellation can interrupt every wait.
private struct ProcessMonitor: ~Copyable {
    private struct Reader {
        let descriptor: Int32
        let stream: ProcessGitOutputStream
        var data = Data()
        var isOpen = true
        var failure: String?
    }

    private static let escalationDelayMilliseconds = 250
    private static let bufferSize = 64 * 1024

    private let processID: pid_t
    private let controller: ProcessController
    private var readers: [Reader]
    private var exited = false
    private var aborting = false
    private var escalationDone = false
    private var monitorFailure: ProcessGitError?
    private let buffer = UnsafeMutableRawBufferPointer.allocate(
        byteCount: bufferSize,
        alignment: 1
    )

    static func run(
        processID: pid_t,
        standardOutput: Int32,
        standardError: Int32,
        controller: ProcessController
    ) -> Result<ProcessGitResult, any Error> {
        var monitor = ProcessMonitor(
            processID: processID,
            standardOutput: standardOutput,
            standardError: standardError,
            controller: controller
        )
        monitor.register()
        monitor.waitForCompletion()
        return monitor.finish()
    }

    private init(
        processID: pid_t,
        standardOutput: Int32,
        standardError: Int32,
        controller: ProcessController
    ) {
        self.processID = processID
        self.controller = controller
        readers = [
            Reader(descriptor: standardOutput, stream: .standardOutput),
            Reader(descriptor: standardError, stream: .standardError)
        ]
    }

    deinit {
        buffer.deallocate()
    }

    private var queue: Int32 {
        controller.eventQueue
    }

    private mutating func register() {
        var registrations = readers.map {
            kevent(
                ident: UInt($0.descriptor),
                filter: Int16(EVFILT_READ),
                flags: UInt16(EV_ADD),
                fflags: 0,
                data: 0,
                udata: nil
            )
        }
        if kevent(queue, &registrations, Int32(registrations.count), nil, 0, nil) == -1 {
            monitorFailure = .processWaitFailed(String(cString: strerror(errno)))
        }

        var exitRegistration = kevent(
            ident: UInt(processID),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil
        )
        if kevent(queue, &exitRegistration, 1, nil, 0, nil) == -1 {
            // ESRCH: the process has already exited. Any other failure falls
            // back to the blocking waitpid in finish(), which runs on this
            // dedicated thread.
            exited = true
        }
    }

    private mutating func waitForCompletion() {
        var events = Array(
            repeating: kevent(ident: 0, filter: 0, flags: 0, fflags: 0, data: 0, udata: nil),
            count: 8
        )

        while monitorFailure == nil {
            if !aborting, controller.isAborted {
                beginAbort()
            }
            if isComplete { return }

            let count = kevent(queue, nil, 0, &events, Int32(events.count), nil)
            if count == -1 {
                if errno == EINTR { continue }
                monitorFailure = .processWaitFailed(String(cString: strerror(errno)))
                return
            }
            for event in events.prefix(Int(count)) {
                handle(event)
            }
        }
    }

    private mutating func beginAbort() {
        aborting = true
        // Output is discarded, and a process outside the group may hold the
        // pipes open indefinitely, so stop reading now.
        closeAllReaders()
        var timer = kevent(
            ident: ProcessController.escalationIdentifier,
            filter: Int16(EVFILT_TIMER),
            flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: 0,
            data: Self.escalationDelayMilliseconds,
            udata: nil
        )
        if kevent(queue, &timer, 1, nil, 0, nil) == -1 {
            controller.escalate()
            escalationDone = true
        }
    }

    private mutating func checkEscalationNeeded() {
        if exited, !escalationDone, !controller.groupHasLiveMembersBesidesLeader {
            escalationDone = true
        }
    }

    private var isComplete: Bool {
        mutating get {
            guard aborting else {
                return exited && readers.allSatisfy { !$0.isOpen }
            }
            checkEscalationNeeded()
            return exited && escalationDone
        }
    }

    private mutating func handle(_ event: kevent) {
        switch Int32(event.filter) {
        case EVFILT_READ:
            readAvailableData(from: Int32(event.ident))
        case EVFILT_PROC:
            exited = true
        case EVFILT_TIMER:
            controller.escalate()
            escalationDone = true
        default:
            // EVFILT_USER: the abort flag is checked before each wait.
            break
        }
    }

    private mutating func readAvailableData(from descriptor: Int32) {
        guard let index = readers.firstIndex(where: {
            $0.descriptor == descriptor && $0.isOpen
        }) else { return }

        let readCount = read(descriptor, buffer.baseAddress, buffer.count)
        if readCount > 0 {
            readers[index].data.append(
                buffer.baseAddress!.assumingMemoryBound(to: UInt8.self),
                count: readCount
            )
        } else if readCount == 0 {
            closeReader(at: index)
        } else if errno != EINTR, errno != EAGAIN {
            readers[index].failure = String(cString: strerror(errno))
            closeReader(at: index)
        }
    }

    private mutating func closeReader(at index: Int) {
        guard readers[index].isOpen else { return }
        close(readers[index].descriptor)
        readers[index].isOpen = false
    }

    private mutating func closeAllReaders() {
        for index in readers.indices {
            closeReader(at: index)
        }
    }

    private consuming func finish() -> Result<ProcessGitResult, any Error> {
        closeAllReaders()
        if monitorFailure != nil {
            // Without a working event loop, make sure the blocking wait
            // below terminates.
            controller.abort()
            controller.escalate()
        }

        controller.markReaped()
        var status: Int32 = 0
        while waitpid(processID, &status, 0) == -1 {
            if errno != EINTR {
                return .failure(
                    monitorFailure ?? .processWaitFailed(String(cString: strerror(errno)))
                )
            }
        }

        if let monitorFailure {
            return .failure(monitorFailure)
        }
        if aborting {
            return .failure(CancellationError())
        }
        if let failed = readers.first(where: { $0.failure != nil }) {
            return .failure(ProcessGitError.outputReadFailed(
                stream: failed.stream,
                message: failed.failure ?? ""
            ))
        }

        let signal = status & 0x7F
        return .success(ProcessGitResult(
            standardOutput: readers[0].data,
            standardError: readers[1].data,
            exitCode: signal == 0 ? (status >> 8) & 0xFF : signal,
            terminationReason: signal == 0 ? .exit : .uncaughtSignal
        ))
    }
}
