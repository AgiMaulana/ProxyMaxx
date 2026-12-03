import Foundation
@testable import MCPKit

final class MockCLIRunner: CLIRunning, @unchecked Sendable {
    struct Call: Equatable {
        let arguments: [String]
        let stdin: Data?
        let timeout: TimeInterval
    }

    private let lock = NSLock()
    private(set) var calls: [Call] = []
    var handler: @Sendable ([String], Data?, TimeInterval) async throws -> CLIOutput

    init(handler: @escaping @Sendable ([String], Data?, TimeInterval) async throws -> CLIOutput) {
        self.handler = handler
    }

    func run(arguments: [String], stdin: Data?, timeout: TimeInterval) async throws -> CLIOutput {
        lock.lock()
        calls.append(Call(arguments: arguments, stdin: stdin, timeout: timeout))
        lock.unlock()
        return try await handler(arguments, stdin, timeout)
    }
}
