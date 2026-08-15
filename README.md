# ProcessGit

`ProcessGit` is a small Swift package for asynchronously executing command-line
processes on macOS.

It provides the process behavior needed by Git clients:

- configurable working directory
- separate standard-output and standard-error data
- exit status and termination reason
- empty argument arrays
- concurrent draining of both output pipes
- optional command environment and timeout
- structured-concurrency cancellation that terminates the complete process group
- `SIGTERM` to `SIGKILL` escalation for processes that ignore cancellation

## Usage

```swift
import ProcessGit

let process = ProcessGit(
    command: "/usr/bin/git",
    arguments: ["status", "--short"],
    currentDirectoryURL: repositoryURL,
    environment: ProcessInfo.processInfo.environment.merging(
        ["GIT_TERMINAL_PROMPT": "0"],
        uniquingKeysWith: { _, configuredValue in configuredValue }
    )
)

let result = try await process.run(timeout: .seconds(30))
let output = String(decoding: result.standardOutput, as: UTF8.self)
let errorOutput = String(decoding: result.standardError, as: UTF8.self)

print(result.exitCode)
print(result.terminationReason)
```

`run(timeout:)` returns only after the process has terminated and both output
streams have been completely drained. A `nil` environment inherits the caller's
environment. Cancelling the task running `run(timeout:)` terminates the process
group and throws `CancellationError`. A deadline terminates the same process
group and throws `ProcessGitError.timedOut`.
