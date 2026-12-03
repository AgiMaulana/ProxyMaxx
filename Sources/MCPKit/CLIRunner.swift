import Foundation

/// Output captured from a single `proxymaxx-cli` invocation.
public struct CLIOutput: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Errors produced when spawning or waiting for the CLI binary itself.
public enum CLIRunnerError: Error, LocalizedError, Equatable, Sendable {
    case timedOut(seconds: TimeInterval)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .timedOut(let seconds):
            return "proxymaxx-cli timed out after \(Int(seconds.rounded()))s"
        case .launchFailed(let message):
            return "failed to launch proxymaxx-cli: \(message)"
        }
    }
}

/// Abstraction over subprocess execution so MCP tool handlers can be tested deterministically
/// without spawning real binaries.
public protocol CLIRunning: Sendable {
    func run(arguments: [String], stdin: Data?, timeout: TimeInterval) async throws -> CLIOutput
}

public extension CLIRunning {
    func run(arguments: [String]) async throws -> CLIOutput {
        try await run(arguments: arguments, stdin: nil, timeout: 60)
    }
}

/// Spawns the `proxymaxx-cli` executable in isolation, draining stdout and stderr concurrently
/// to avoid pipe buffer deadlocks and keeping stdin detached from the MCP transport.
public struct ProcessCLIRunner: CLIRunning {
    public let executableURL: URL

    public init(executableURL: URL) {
        self.executableURL = executableURL
    }

    public func run(arguments: [String], stdin: Data? = nil, timeout: TimeInterval = 60) async throws -> CLIOutput {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = executableURL
                process.arguments = arguments

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let stdinPipe: Pipe?
                if stdin != nil {
                    let pipe = Pipe()
                    process.standardInput = pipe
                    stdinPipe = pipe
                } else {
                    // Never inherit the parent's stdin: `proxymaxx-cli mcp` owns it exclusively.
                    process.standardInput = FileHandle(forReadingAtPath: "/dev/null")
                    stdinPipe = nil
                }

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: CLIRunnerError.launchFailed(error.localizedDescription))
                    return
                }

                if let stdin, let stdinPipe {
                    DispatchQueue.global(qos: .userInitiated).async {
                        stdinPipe.fileHandleForWriting.write(stdin)
                        try? stdinPipe.fileHandleForWriting.close()
                    }
                }

                var stdoutData = Data()
                var stderrData = Data()
                let ioGroup = DispatchGroup()

                ioGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    ioGroup.leave()
                }

                ioGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    ioGroup.leave()
                }

                let exitGroup = DispatchGroup()
                exitGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    process.waitUntilExit()
                    exitGroup.leave()
                }

                if exitGroup.wait(timeout: .now() + timeout) == .timedOut {
                    process.terminate()
                    _ = exitGroup.wait(timeout: .now() + 2)
                    if process.isRunning {
                        kill(process.processIdentifier, SIGKILL)
                    }
                    _ = ioGroup.wait(timeout: .now() + 2)
                    continuation.resume(throwing: CLIRunnerError.timedOut(seconds: timeout))
                    return
                }

                ioGroup.wait()
                continuation.resume(returning: CLIOutput(
                    exitCode: process.terminationStatus,
                    stdout: String(decoding: stdoutData, as: UTF8.self),
                    stderr: String(decoding: stderrData, as: UTF8.self)
                ))
            }
        }
    }
}
