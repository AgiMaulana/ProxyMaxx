import XCTest
@testable import MCPKit

final class MCPServerProtocolTests: XCTestCase {
    private func makeServer(
        handler: @escaping @Sendable ([String], Data?, TimeInterval) async throws -> CLIOutput = { _, _, _ in
            CLIOutput(exitCode: 0, stdout: "{}", stderr: "")
        }
    ) -> (MCPServer, MockCLIRunner) {
        let runner = MockCLIRunner(handler: handler)
        let server = MCPServer(runner: runner, serverVersion: "1.2.3")
        return (server, runner)
    }

    private func send(_ server: MCPServer, _ json: String) async throws -> JSONValue? {
        guard let data = await server.handleMessageData(Data(json.utf8)) else {
            return nil
        }
        return try JSONValue.decode(from: data)
    }

    func testInitializeNegotiatesSupportedVersionAndAdvertisesCapabilities() async throws {
        let (server, _) = makeServer()
        let response = try await send(
            server,
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","clientInfo":{"name":"test","version":"1.0"}}}"#
        )
        let object = try XCTUnwrap(response?.objectValue)
        XCTAssertEqual(object["jsonrpc"]?.stringValue, "2.0")
        XCTAssertEqual(object["id"]?.intValue, 1)

        let result = try XCTUnwrap(object["result"]?.objectValue)
        XCTAssertEqual(result["protocolVersion"]?.stringValue, "2024-11-05")
        XCTAssertEqual(result["serverInfo"]?.objectValue?["name"]?.stringValue, "proxymaxx")
        XCTAssertEqual(result["serverInfo"]?.objectValue?["version"]?.stringValue, "1.2.3")
        XCTAssertNotNil(result["capabilities"]?.objectValue?["tools"])
        XCTAssertNotNil(result["capabilities"]?.objectValue?["resources"])
    }

    func testInitializeFallsBackToDefaultVersionForUnknownProtocolVersion() async throws {
        let (server, _) = makeServer()
        let response = try await send(
            server,
            #"{"jsonrpc":"2.0","id":"req-1","method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#
        )
        let object = try XCTUnwrap(response?.objectValue)
        XCTAssertEqual(object["id"]?.stringValue, "req-1")
        XCTAssertEqual(object["result"]?.objectValue?["protocolVersion"]?.stringValue, MCPProtocol.defaultVersion)
    }

    func testNotificationsProduceNoResponse() async throws {
        let (server, _) = makeServer()
        let initNotification = try await send(
            server,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
        )
        XCTAssertNil(initNotification)

        let cancelledNotification = try await send(
            server,
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#
        )
        XCTAssertNil(cancelledNotification)
    }

    func testPingReturnsEmptyObject() async throws {
        let (server, _) = makeServer()
        let response = try await send(server, #"{"jsonrpc":"2.0","id":42,"method":"ping"}"#)
        XCTAssertEqual(response?.objectValue?["id"]?.intValue, 42)
        XCTAssertEqual(response?.objectValue?["result"]?.objectValue, [:])
    }

    func testJSONRPCErrorCodesForMalformedAndUnknownRequests() async throws {
        let (server, _) = makeServer()

        let parseError = try await send(server, "{not valid json")
        XCTAssertEqual(parseError?.objectValue?["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.parseError)

        let invalidRequest = try await send(server, #"{"jsonrpc":"1.0","id":1,"method":"ping"}"#)
        XCTAssertEqual(invalidRequest?.objectValue?["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidRequest)

        let methodNotFound = try await send(server, #"{"jsonrpc":"2.0","id":2,"method":"prompts/get"}"#)
        XCTAssertEqual(methodNotFound?.objectValue?["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.methodNotFound)

        let unknownTool = try await send(
            server,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"does_not_exist","arguments":{}}}"#
        )
        XCTAssertEqual(unknownTool?.objectValue?["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidParams)

        let unknownResource = try await send(
            server,
            #"{"jsonrpc":"2.0","id":4,"method":"resources/read","params":{"uri":"proxymaxx://missing"}}"#
        )
        XCTAssertEqual(unknownResource?.objectValue?["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidParams)
    }

    func testToolsListHasValidSchemasAndRequiredKeys() async throws {
        let (server, _) = makeServer()
        let response = try await send(server, #"{"jsonrpc":"2.0","id":10,"method":"tools/list"}"#)
        let tools = try XCTUnwrap(response?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue)
        XCTAssertGreaterThanOrEqual(tools.count, 19)

        var names = Set<String>()
        for entry in tools {
            let tool = try XCTUnwrap(entry.objectValue)
            let name = try XCTUnwrap(tool["name"]?.stringValue)
            XCTAssertFalse(name.isEmpty)
            XCTAssertTrue(names.insert(name).inserted, "Duplicate tool name \(name)")
            XCTAssertFalse((tool["description"]?.stringValue ?? "").isEmpty)

            let schema = try XCTUnwrap(tool["inputSchema"]?.objectValue)
            XCTAssertEqual(schema["type"]?.stringValue, "object")
            let properties = try XCTUnwrap(schema["properties"]?.objectValue)
            if let required = schema["required"]?.arrayValue {
                for key in required {
                    let keyName = try XCTUnwrap(key.stringValue)
                    XCTAssertNotNil(properties[keyName], "Tool \(name) lists required field '\(keyName)' missing from properties")
                }
            }
        }
    }

    func testResourcesListAndRead() async throws {
        let (server, runner) = makeServer { args, _, _ in
            switch args {
            case ["status"]:
                return CLIOutput(exitCode: 0, stdout: #"{"running":false}"#, stderr: "")
            case ["paths"]:
                return CLIOutput(exitCode: 0, stdout: "rule file /tmp/rules.json\n", stderr: "")
            default:
                return CLIOutput(exitCode: 0, stdout: "ok", stderr: "")
            }
        }

        let listResponse = try await send(server, #"{"jsonrpc":"2.0","id":1,"method":"resources/list"}"#)
        let resources = try XCTUnwrap(listResponse?.objectValue?["result"]?.objectValue?["resources"]?.arrayValue)
        XCTAssertEqual(resources.count, 4)

        let readResponse = try await send(
            server,
            #"{"jsonrpc":"2.0","id":2,"method":"resources/read","params":{"uri":"proxymaxx://status"}}"#
        )
        let contents = try XCTUnwrap(readResponse?.objectValue?["result"]?.objectValue?["contents"]?.arrayValue)
        XCTAssertEqual(contents.first?.objectValue?["mimeType"]?.stringValue, "application/json")
        XCTAssertEqual(contents.first?.objectValue?["text"]?.stringValue, #"{"running":false}"#)
        XCTAssertEqual(runner.calls.last?.arguments, ["status"])
    }

    func testBatchRequestsAndNotifications() async throws {
        let (server, _) = makeServer()
        let response = try await send(
            server,
            """
            [
              {"jsonrpc":"2.0","method":"notifications/initialized"},
              {"jsonrpc":"2.0","id":1,"method":"ping"},
              {"jsonrpc":"2.0","id":2,"method":"tools/list"}
            ]
            """
        )
        let batch = try XCTUnwrap(response?.arrayValue)
        XCTAssertEqual(batch.count, 2)
        XCTAssertEqual(batch[0].objectValue?["id"]?.intValue, 1)
        XCTAssertEqual(batch[1].objectValue?["id"]?.intValue, 2)
    }

    func testStdioFramingOverPipesWritesOnlyJSONLinesToStdout() async throws {
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        let runner = MockCLIRunner { args, _, _ in
            XCTAssertEqual(args, ["status"])
            return CLIOutput(exitCode: 0, stdout: #"{"running":true,"httpPort":9090}"#, stderr: "")
        }
        let server = MCPServer(
            runner: runner,
            serverVersion: "0.9.0",
            outputHandle: stdoutPipe.fileHandleForWriting,
            errorHandle: stderrPipe.fileHandleForWriting
        )

        let task = Task {
            await server.runStdio(inputHandle: stdinPipe.fileHandleForReading)
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
        }

        let requests = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"proxy_status","arguments":{}}}"#,
        ].joined(separator: "\n") + "\n"

        stdinPipe.fileHandleForWriting.write(Data(requests.utf8))
        try stdinPipe.fileHandleForWriting.close()
        await task.value

        let stdoutText = String(decoding: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let lines = stdoutText.split(whereSeparator: \.isNewline).map(String.init)
        XCTAssertEqual(lines.count, 2)

        let first = try JSONValue.decode(from: lines[0]).objectValue
        XCTAssertEqual(first?["id"]?.intValue, 1)
        XCTAssertEqual(first?["result"]?.objectValue?["protocolVersion"]?.stringValue, "2025-03-26")

        let second = try JSONValue.decode(from: lines[1]).objectValue
        XCTAssertEqual(second?["id"]?.intValue, 2)
        XCTAssertEqual(second?["result"]?.objectValue?["isError"]?.boolValue, false)

        let stderrText = String(decoding: stderrPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(stderrText.contains("[proxymaxx-mcp]"))
    }
}
