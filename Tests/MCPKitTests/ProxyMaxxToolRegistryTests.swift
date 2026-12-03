import XCTest
@testable import MCPKit

final class ProxyMaxxToolRegistryTests: XCTestCase {
    func testProxyStartMapsFlagsAndHandlesAlreadyRunningExitCode3() async throws {
        let runner = MockCLIRunner { args, _, _ in
            if args.first == "serve" {
                return CLIOutput(exitCode: 3, stdout: "", stderr: "[proxymaxx-cli] proxy already running")
            }
            return CLIOutput(exitCode: 0, stdout: #"{"running":true,"owner":"app","pid":777,"httpPort":9090}"#, stderr: "")
        }
        let registry = ProxyMaxxToolRegistry(runner: runner, defaultRulesPath: "/tmp/r.json", defaultSessionLogPath: "/tmp/s.ndjson")

        let result = try await registry.callTool(name: "proxy_start", arguments: [
            "port": 9091,
            "socks_port": 8990,
            "http2": false,
            "client_h2": true,
        ])

        XCTAssertFalse(result.isError)
        XCTAssertEqual(runner.calls.count, 2)
        XCTAssertEqual(runner.calls[0].arguments, [
            "serve", "--detach", "--port", "9091", "--socks-port", "8990",
            "--rules", "/tmp/r.json", "--out", "/tmp/s.ndjson", "--no-http2", "--client-h2",
        ])
        XCTAssertEqual(runner.calls[1].arguments, ["status"])

        guard case .text(let text) = result.content.first else {
            return XCTFail("Expected text content")
        }
        let decoded = try JSONValue.decode(from: text).objectValue
        XCTAssertEqual(decoded?["alreadyRunning"]?.boolValue, true)
        XCTAssertEqual(decoded?["pid"]?.intValue, 777)
    }

    func testFlowsListParsesNDJSONAndAppliesDefaultLimit() async throws {
        let ndjson = """
        {"id":"1","method":"GET","url":"https://example.com/a","status":200}
        {"id":"2","method":"POST","url":"https://example.com/b","status":500}
        """
        let runner = MockCLIRunner { _, _, _ in
            CLIOutput(exitCode: 0, stdout: ndjson, stderr: "")
        }
        let registry = ProxyMaxxToolRegistry(runner: runner, defaultSessionLogPath: "/tmp/session.ndjson")

        let result = try await registry.callTool(name: "flows_list", arguments: [
            "host": "example.com",
            "errors_only": true,
            "flow_mode": "full",
        ])

        XCTAssertFalse(result.isError)
        XCTAssertEqual(runner.calls[0].arguments, [
            "flows", "--host", "example.com", "--errors-only",
            "--limit", "50", "--flow-mode", "full", "--out", "/tmp/session.ndjson",
        ])

        guard case .text(let text) = result.content.first else {
            return XCTFail("Expected text content")
        }
        let decoded = try JSONValue.decode(from: text).objectValue
        XCTAssertEqual(decoded?["count"]?.intValue, 2)
        XCTAssertEqual(decoded?["flows"]?.arrayValue?.count, 2)
    }

    func testFlowsDiffTreatsIdenticalExitCode1WithEmptyStderrAsSuccess() async throws {
        let runner = MockCLIRunner { _, _, _ in
            CLIOutput(exitCode: 1, stdout: "--- left\n+++ right\n", stderr: "")
        }
        let registry = ProxyMaxxToolRegistry(runner: runner)

        let identical = try await registry.callTool(name: "flows_diff", arguments: [
            "id_a": "aaa",
            "id_b": "bbb",
            "format": "unified",
        ])
        XCTAssertFalse(identical.isError)
        XCTAssertEqual(runner.calls[0].arguments, ["flows", "diff", "aaa", "bbb", "--format", "unified"])

        let missingRunner = MockCLIRunner { _, _, _ in
            CLIOutput(exitCode: 1, stdout: "", stderr: "[proxymaxx-cli] error: no flow matching 'missing'")
        }
        let missingRegistry = ProxyMaxxToolRegistry(runner: missingRunner)
        let missing = try await missingRegistry.callTool(name: "flows_diff", arguments: [
            "id_a": "missing",
            "id_b": "bbb",
        ])
        XCTAssertTrue(missing.isError)
    }

    func testComposeSendFormatsSortedHeadersAndViaProxy() async throws {
        let runner = MockCLIRunner { _, _, _ in
            CLIOutput(exitCode: 0, stdout: #"{"id":"flow-1","status":200}"#, stderr: "")
        }
        let registry = ProxyMaxxToolRegistry(runner: runner)

        let result = try await registry.callTool(name: "compose_send", arguments: [
            "url": "https://api.example.com/items",
            "method": "POST",
            "headers": .object(["X-Test": "1", "Accept": "application/json"]),
            "body": #"{"ok":true}"#,
            "via_proxy": true,
            "port": 9095,
        ])

        XCTAssertFalse(result.isError)
        XCTAssertEqual(runner.calls[0].arguments, [
            "compose", "--url", "https://api.example.com/items",
            "--method", "POST",
            "-H", "Accept: application/json",
            "-H", "X-Test: 1",
            "--body", #"{"ok":true}"#,
            "--via-proxy", "--port", "9095",
            "--format", "full",
        ])
    }

    func testRulesManagePassesJSONViaStdinAndHandlesSSLProxying() async throws {
        let runner = MockCLIRunner { args, _, _ in
            if args.contains("ssl-proxying") {
                return CLIOutput(exitCode: 0, stdout: "", stderr: "")
            }
            return CLIOutput(exitCode: 0, stdout: #"{"action":"create","api_version":1,"ok":true,"tool":"throttling"}"#, stderr: "")
        }
        let registry = ProxyMaxxToolRegistry(runner: runner, defaultRulesPath: "/tmp/rules.json")

        let throttling = try await registry.callTool(name: "rules_manage", arguments: [
            "tool": "throttling",
            "action": "create",
            "rule": .object([
                "url": "cdn.example.com/*",
                "download_kbps": 400,
                "latency": 150,
            ]),
        ])
        XCTAssertFalse(throttling.isError)
        XCTAssertEqual(runner.calls[0].arguments, [
            "rules", "throttling", "create", "--rules", "/tmp/rules.json",
            "--download-kbps", "400", "--latency", "150", "--input", "-",
        ])
        let stdinData = try XCTUnwrap(runner.calls[0].stdin)
        let stdinJSON = try JSONValue.decode(from: stdinData).objectValue
        XCTAssertEqual(stdinJSON?["url"]?.stringValue, "cdn.example.com/*")

        let sslEnable = try await registry.callTool(name: "rules_manage", arguments: [
            "tool": "ssl-proxying",
            "action": "enable",
        ])
        XCTAssertFalse(sslEnable.isError)
        XCTAssertEqual(runner.calls[1].arguments, ["rules", "ssl-proxying", "enable", "--rules", "/tmp/rules.json"])

        let sslAdd = try await registry.callTool(name: "rules_manage", arguments: [
            "tool": "ssl-proxying",
            "action": "create",
            "rule": .object(["list": "exclude", "pattern": "*.apple.com"]),
        ])
        XCTAssertFalse(sslAdd.isError)
        XCTAssertEqual(runner.calls[2].arguments, [
            "rules", "ssl-proxying", "create", "--rules", "/tmp/rules.json",
            "--list", "exclude", "--pattern", "*.apple.com",
        ])
    }

    func testAndroidManageCombinesStepLinesAndSummary() async throws {
        let ndjson = """
        {"state":"running","step":"Checking for devices"}
        {"state":"done","step":"Checking for devices"}
        {"action":"install","ok":true,"serial":"emulator-5554","httpPort":9090}
        """
        let runner = MockCLIRunner { _, _, _ in
            CLIOutput(exitCode: 0, stdout: ndjson, stderr: "")
        }
        let registry = ProxyMaxxToolRegistry(runner: runner)

        let result = try await registry.callTool(name: "android_manage", arguments: [
            "action": "install",
            "serial": "emulator-5554",
            "magisk": true,
        ])

        XCTAssertFalse(result.isError)
        XCTAssertEqual(runner.calls[0].arguments, ["android", "install", "--serial", "emulator-5554", "--magisk"])
        guard case .text(let text) = result.content.first else {
            return XCTFail("Expected text content")
        }
        let decoded = try JSONValue.decode(from: text).objectValue
        XCTAssertEqual(decoded?["action"]?.stringValue, "install")
        XCTAssertEqual(decoded?["steps"]?.arrayValue?.count, 2)
    }

    func testBundleAndHARAndBreakpointAndCertAndInfoTools() async throws {
        let runner = MockCLIRunner { args, _, _ in
            switch args.first {
            case "bundle":
                return CLIOutput(exitCode: 0, stdout: #"{"id":"b1","name":"Demo"}"#, stderr: "")
            case "rule":
                return CLIOutput(exitCode: 0, stdout: #"{"id":"r1","url":"api.example.com/a"}"#, stderr: "")
            case "breakpoint":
                return CLIOutput(exitCode: 0, stdout: #"{"action":"list","ok":true,"data":{"paused":[]}}"#, stderr: "")
            case "cert":
                return CLIOutput(exitCode: 0, stdout: "", stderr: "[proxymaxx-cli] root CA installed")
            case "version":
                return CLIOutput(exitCode: 0, stdout: #"{"version":"1.0.0","installed":false}"#, stderr: "")
            case "paths":
                return CLIOutput(exitCode: 0, stdout: "rule file /tmp/rules.json\n", stderr: "")
            case "status":
                return CLIOutput(exitCode: 0, stdout: #"{"running":false}"#, stderr: "")
            default:
                return CLIOutput(exitCode: 0, stdout: "", stderr: "")
            }
        }
        let registry = ProxyMaxxToolRegistry(runner: runner)

        let bundleList = try await registry.callTool(name: "bundle_manage", arguments: ["action": "list"])
        XCTAssertFalse(bundleList.isError)

        let harImport = try await registry.callTool(name: "rule_import_har", arguments: ["path": "/tmp/a.har", "dry_run": true])
        XCTAssertFalse(harImport.isError)

        let bp = try await registry.callTool(name: "breakpoint_control", arguments: ["action": "list"])
        XCTAssertFalse(bp.isError)

        let cert = try await registry.callTool(name: "cert_manage", arguments: ["action": "install"])
        XCTAssertFalse(cert.isError)

        let info = try await registry.callTool(name: "proxy_info", arguments: ["section": "all"])
        XCTAssertFalse(info.isError)
    }
}
