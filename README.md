# ProcessGit

`ProcessGit` is a small Swift package for asynchronously executing command-line
processes on macOS.

It provides the process behavior needed by Git clients:

- configurable working directory
- separate standard-output and standard-error data
- exit status and termination reason
- empty argument arrays
- concurrent draining of both output pipes
- structured-concurrency cancellation that terminates the child process

## Usage

```swift
import ProcessGit

let process = ProcessGit(
    command: "/usr/bin/git",
    arguments: ["status", "--short"],
    currentDirectoryURL: repositoryURL
)

let result = try await process.run()
let output = String(decoding: result.standardOutput, as: UTF8.self)
let errorOutput = String(decoding: result.standardError, as: UTF8.self)

print(result.exitCode)
print(result.terminationReason)
```

`run()` returns only after the process has terminated and both output streams
have been completely drained. Cancelling the task running `run()` sends
termination to the child and throws `CancellationError`.
