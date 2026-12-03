import XCTest
@testable import MCPKit

final class ProcessCLIRunnerTests: XCTestCase {
    func testCapturesLargeStdoutAndStderrWithoutPipeDeadlock() async throws {
        let runner = ProcessCLIRunner(executableURL: URL(fileURLWithPath: "/bin/sh"))
        let script = """
        cat
        python3 -c 'import sys; sys.stdout.write("A"*131072); sys.stderr.write("B"*131072)'
        """
        let output = try await runner.run(
            arguments: ["-c", script],
            stdin: Data("hello-stdin\n".utf8),
            timeout: 10
        )
        XCTAssertEqual(output.exitCode, 0)
        XCTAssertTrue(output.stdout.hasPrefix("hello-stdin\n"))
        XCTAssertEqual(output.stdout.count, "hello-stdin\n".count + 131_072)
        XCTAssertEqual(output.stderr.count, 131_072)
    }

    func testTimeoutTerminatesSlowSubprocess() async throws {
        let runner = ProcessCLIRunner(executableURL: URL(fileURLWithPath: "/bin/sh"))
        do {
            _ = try await runner.run(arguments: ["-c", "sleep 5"], stdin: nil, timeout: 0.3)
            XCTFail("Expected timeout")
        } catch let error as CLIRunnerError {
            guard case .timedOut = error else {
                return XCTFail("Expected timedOut, got \(error)")
            }
        }
    }
}
