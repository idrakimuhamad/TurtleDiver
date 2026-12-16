import Darwin
import XCTest
@testable import TurtleDiverCLIKit
import TurtleDiverSystem

/// The MCP stdio server: one line in, one line out, with fakes for both the
/// one-shot Ask transport and the retained automation client. No process,
/// socket, setting, Keychain item, VPN or Tailscale command is touched.
///
/// `MCPStdioServer.run` and `Session` require an injected client and ask
/// closure; the production default — a real `AppControlMCPClient` — is never
/// reached from this file.
final class CLIMCPTests: XCTestCase {

    // MARK: - Fixtures

    private enum TestStreamError: Error {
        case read
        case write
    }

    private final class FakeMCPClient: MCPControlClient {
        var isConnected = false
        var pairResults: [AppPairResult]
        var pairCalls = 0
        var sent: [AppOperation] = []
        var sendReply = AppReply(.accepted)
        var disconnectOnSend = false
        var closeCalls = 0

        init(pairResults: [AppPairResult] = []) {
            self.pairResults = pairResults
        }

        func pair() -> AppPairResult {
            pairCalls += 1
            guard !pairResults.isEmpty else {
                isConnected = false
                return .refused(.unavailable)
            }
            let result = pairResults.removeFirst()
            switch result {
            case .pending:
                isConnected = true
            case .refused:
                isConnected = false
            }
            return result
        }

        func send(_ operation: AppOperation) -> AppReply {
            sent.append(operation)
            if disconnectOnSend { isConnected = false }
            return sendReply
        }

        func close() {
            closeCalls += 1
            isConnected = false
        }
    }

    private final class AskSpy {
        var calls: [AppOperation] = []
        var reply = AppReply(.accepted)

        func send(_ operation: AppOperation) -> AppReply {
            calls.append(operation)
            return reply
        }
    }

    private func request(_ id: Any, _ method: String, _ params: [String: Any]? = nil) throws -> String {
        var body: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
        if let params { body["params"] = params }
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func notification(_ method: String, _ params: [String: Any]? = nil) throws -> String {
        var body: [String: Any] = ["jsonrpc": "2.0", "method": method]
        if let params { body["params"] = params }
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func decode(_ text: String?) -> [String: Any]? {
        guard let text,
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return object as? [String: Any]
    }

    private func errorCode(_ response: [String: Any]?) -> Int? {
        guard let error = response?["error"] as? [String: Any] else { return nil }
        return (error["code"] as? NSNumber)?.intValue
    }

    private func result(_ response: [String: Any]?) -> [String: Any]? {
        response?["result"] as? [String: Any]
    }

    private func structured(_ response: [String: Any]?) -> [String: Any]? {
        result(response)?["structuredContent"] as? [String: Any]
    }

    private func isError(_ response: [String: Any]?) -> Bool? {
        result(response)?["isError"] as? Bool
    }

    private func text(_ response: [String: Any]?) -> String? {
        let content = result(response)?["content"] as? [[String: Any]]
        return content?.first?["text"] as? String
    }

    private func initialize(
        _ session: MCPStdioServer.Session,
        _ ask: AskSpy
    ) throws -> [String: Any]? {
        decode(session.handle(line: try request(1, "initialize"), ask: ask.send))
    }

    private func readySession(
        _ client: FakeMCPClient,
        _ ask: AskSpy
    ) throws -> MCPStdioServer.Session {
        let session = MCPStdioServer.Session(client: client)
        _ = try initialize(session, ask)
        XCTAssertNil(session.handle(
            line: try notification("notifications/initialized"),
            ask: ask.send
        ))
        return session
    }

    private func call(
        _ session: MCPStdioServer.Session,
        _ ask: AskSpy,
        id: Any = 2,
        name: String,
        arguments: Any? = nil
    ) throws -> [String: Any]? {
        var params: [String: Any] = ["name": name]
        if let arguments { params["arguments"] = arguments }
        return decode(session.handle(
            line: try request(id, "tools/call", params),
            ask: ask.send
        ))
    }

    private func pairCall(
        _ session: MCPStdioServer.Session,
        _ ask: AskSpy,
        id: Any = 3
    ) throws -> [String: Any]? {
        try call(session, ask, id: id, name: MCPStdioServer.automationPairToolName)
    }

    /// Feed one chunk through the real framing loop. `failRead`/`failWrite`
    /// exercise the fatal transport paths.
    private func runStream(
        _ input: Data?,
        ask: AskSpy,
        client: FakeMCPClient,
        failRead: Bool = false,
        failWrite: Bool = false
    ) -> (output: String, exit: CLIExitCode) {
        var delivered = false
        var output = ""
        let stream = MCPStdioServer.Stream(
            read: {
                if failRead { throw TestStreamError.read }
                guard !delivered else { return nil }
                delivered = true
                return input
            },
            write: { text in
                if failWrite { throw TestStreamError.write }
                output += text
            }
        )
        let exit = MCPStdioServer.run(
            ask: ask.send,
            makeClient: { client },
            stream: stream
        )
        return (output, exit)
    }

    private func responses(_ output: String) -> [[String: Any]] {
        output.split(separator: "\n").compactMap { decode(String($0)) }
    }

    // MARK: - Catalog

    func testToolsListHasTheSevenOperationsAndAutomationPair() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = try readySession(client, ask)

        let response = try XCTUnwrap(decode(session.handle(
            line: try request(2, "tools/list"),
            ask: ask.send
        )))
        let listed = try XCTUnwrap(result(response))
        let tools = try XCTUnwrap(listed["tools"] as? [[String: Any]])
        let names = tools.compactMap { $0["name"] as? String }

        XCTAssertEqual(
            names,
            AppOperation.allCases.map { $0.rawValue } + [MCPStdioServer.automationPairToolName]
        )

        for tool in tools {
            let name = try XCTUnwrap(tool["name"] as? String)
            let description = try XCTUnwrap(tool["description"] as? String)
            XCTAssertTrue(description.lowercased().contains("prompt"), name)
            XCTAssertTrue(description.contains("No standalone fallback."), name)
            XCTAssertFalse(description.contains("no approval prompt"), name)

            let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
            XCTAssertEqual(schema["type"] as? String, "object", name)
            XCTAssertEqual((schema["properties"] as? [String: Any])?.isEmpty, true, name)
            XCTAssertEqual(schema["additionalProperties"] as? Bool, false, name)
        }

        let pair = try XCTUnwrap(
            tools.first { ($0["name"] as? String) == MCPStdioServer.automationPairToolName }
        )
        let pairDescription = try XCTUnwrap(pair["description"] as? String)
        XCTAssertTrue(pairDescription.contains("fingerprint"))
        XCTAssertTrue(pairDescription.contains("MCP-only"))
        XCTAssertTrue(pairDescription.contains("LOCAL Settings"))
        XCTAssertTrue(pairDescription.contains("no alert opens automatically"))
        XCTAssertTrue(pairDescription.contains("select only the subset"))
        XCTAssertTrue(pairDescription.contains("vpn_status"))
        XCTAssertTrue(pairDescription.contains("vpn_connect"))
        XCTAssertTrue(pairDescription.contains("vpn_disconnect"))
        XCTAssertTrue(pairDescription.contains("not a credential"))
        XCTAssertTrue(pairDescription.contains("never falls back"))
        XCTAssertTrue(pairDescription.contains("remote access and diagnostics"))

        XCTAssertTrue(ask.calls.isEmpty)
        XCTAssertEqual(client.pairCalls, 0)
    }

    // MARK: - Handshake

    func testInitializePinsProtocolAndBothHandshakeStepsAreRequired() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = MCPStdioServer.Session(client: client)

        XCTAssertEqual(
            errorCode(decode(session.handle(line: try request(1, "tools/list"), ask: ask.send))),
            -32002
        )

        let initResponse = try XCTUnwrap(decode(session.handle(
            line: try request(2, "initialize"),
            ask: ask.send
        )))
        let initialized = try XCTUnwrap(result(initResponse))
        XCTAssertEqual(initialized["protocolVersion"] as? String, MCPStdioServer.protocolVersion)

        let server = try XCTUnwrap(initialized["serverInfo"] as? [String: Any])
        XCTAssertEqual(server["name"] as? String, "turtlediver")
        XCTAssertEqual(server["version"] as? String, CLIInfo.version)

        let capabilities = try XCTUnwrap(initialized["capabilities"] as? [String: Any])
        XCTAssertNotNil(capabilities["tools"])

        let instructions = try XCTUnwrap(initialized["instructions"] as? String)
        XCTAssertTrue(instructions.contains("prompts the user for all seven"))
        XCTAssertTrue(instructions.contains("do not poll"))
        XCTAssertTrue(instructions.contains("signed peer"))
        XCTAssertTrue(instructions.contains("session grant"))
        XCTAssertTrue(instructions.contains("unchanged"))
        XCTAssertTrue(instructions.contains("automation_pair"))
        XCTAssertTrue(instructions.contains("MCP-only"))
        XCTAssertTrue(instructions.contains("fingerprint"))
        XCTAssertTrue(instructions.contains("LOCAL Settings"))
        XCTAssertTrue(instructions.contains("no alert opens automatically"))
        XCTAssertTrue(instructions.contains("select only the subset"))
        XCTAssertTrue(instructions.contains("vpn_status, vpn_connect and vpn_disconnect"))
        XCTAssertTrue(instructions.contains("not a credential"))
        XCTAssertTrue(instructions.contains("never falls back"))
        XCTAssertTrue(instructions.contains("remote access or diagnostics"))
        XCTAssertTrue(instructions.contains("fails closed"))

        XCTAssertEqual(
            errorCode(decode(session.handle(line: try request(3, "tools/list"), ask: ask.send))),
            -32002
        )

        XCTAssertNil(session.handle(
            line: try notification("notifications/initialized"),
            ask: ask.send
        ))

        let list = try XCTUnwrap(decode(session.handle(
            line: try request(4, "tools/list"),
            ask: ask.send
        )))
        XCTAssertNotNil(result(list))
        XCTAssertTrue(ask.calls.isEmpty)
        XCTAssertEqual(client.pairCalls, 0)
    }

    func testToolsCallBeforeHandshakeIsRejectedAndNotDispatched() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = MCPStdioServer.Session(client: client)

        let before = try call(session, ask, name: AppOperation.vpnConnect.rawValue)
        XCTAssertEqual(errorCode(before), -32002)
        XCTAssertTrue(ask.calls.isEmpty)

        _ = try initialize(session, ask)
        let afterInitialize = try call(session, ask, name: AppOperation.vpnConnect.rawValue)
        XCTAssertEqual(errorCode(afterInitialize), -32002)
        XCTAssertTrue(ask.calls.isEmpty)
    }

    func testAutomationPairRequiresBothHandshakeSteps() throws {
        let client = FakeMCPClient(pairResults: [.pending(UUID())])
        let ask = AskSpy()
        let session = MCPStdioServer.Session(client: client)

        XCTAssertEqual(errorCode(try pairCall(session, ask)), -32002)
        XCTAssertEqual(client.pairCalls, 0)

        _ = try initialize(session, ask)
        XCTAssertEqual(errorCode(try pairCall(session, ask)), -32002)
        XCTAssertEqual(client.pairCalls, 0)

        XCTAssertNil(session.handle(
            line: try notification("notifications/initialized"),
            ask: ask.send
        ))
        XCTAssertEqual(isError(try pairCall(session, ask)), false)
        XCTAssertEqual(client.pairCalls, 1)
        XCTAssertTrue(ask.calls.isEmpty)
    }

    func testInitializedNotificationBeforeInitializeDoesNotReadyTheServer() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = MCPStdioServer.Session(client: client)

        XCTAssertNil(session.handle(
            line: try notification("notifications/initialized"),
            ask: ask.send
        ))

        _ = try initialize(session, ask)
        XCTAssertEqual(
            errorCode(decode(session.handle(line: try request(3, "tools/list"), ask: ask.send))),
            -32002
        )
        XCTAssertTrue(ask.calls.isEmpty)
    }

    func testInitializedWithUnknownParamsDoesNotReadyTheServer() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = MCPStdioServer.Session(client: client)
        _ = try initialize(session, ask)

        XCTAssertNil(session.handle(
            line: try notification("notifications/initialized", ["unexpected": 1]),
            ask: ask.send
        ))
        XCTAssertEqual(
            errorCode(decode(session.handle(line: try request(3, "tools/list"), ask: ask.send))),
            -32002
        )
    }

    func testInitializedNotificationSentAsARequestIsRejected() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = MCPStdioServer.Session(client: client)
        _ = try initialize(session, ask)

        let response = decode(session.handle(
            line: try request(3, "notifications/initialized"),
            ask: ask.send
        ))
        XCTAssertEqual(errorCode(response), -32600)
        XCTAssertEqual((response?["id"] as? NSNumber)?.intValue, 3)

        XCTAssertEqual(
            errorCode(decode(session.handle(line: try request(4, "tools/list"), ask: ask.send))),
            -32002
        )
    }

    func testInitializeNotificationHasNoEffect() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = MCPStdioServer.Session(client: client)

        XCTAssertNil(session.handle(line: try notification("initialize"), ask: ask.send))

        let response = try XCTUnwrap(try initialize(session, ask))
        XCTAssertNotNil(result(response))
        XCTAssertTrue(ask.calls.isEmpty)
    }

    func testSecondInitializeIsRejected() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = try readySession(client, ask)

        let response = decode(session.handle(
            line: try request(3, "initialize"),
            ask: ask.send
        ))
        XCTAssertEqual(errorCode(response), -32600)
    }

    // MARK: - Ids

    func testInvalidIDsAreRejectedWithoutDispatch() throws {
        let badIDs: [Any] = [NSNull(), true, 1.5]
        for id in badIDs {
            let client = FakeMCPClient()
            let ask = AskSpy()
            let session = MCPStdioServer.Session(client: client)
            let response = decode(session.handle(
                line: try request(id, "ping"),
                ask: ask.send
            ))
            XCTAssertEqual(errorCode(response), -32600, "\(id)")
            XCTAssertNotNil(response?["id"] as? NSNull, "\(id)")
            XCTAssertTrue(ask.calls.isEmpty, "\(id)")
            XCTAssertEqual(client.pairCalls, 0, "\(id)")
        }
    }

    func testIntegerAndStringIDsAreAccepted() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = MCPStdioServer.Session(client: client)

        let integer = decode(session.handle(line: try request(7, "ping"), ask: ask.send))
        XCTAssertEqual((integer?["id"] as? NSNumber)?.intValue, 7)

        let string = decode(session.handle(line: try request("abc", "ping"), ask: ask.send))
        XCTAssertEqual(string?["id"] as? String, "abc")
    }

    func testPairWithInvalidIDIsRejectedWithoutPairing() throws {
        let client = FakeMCPClient(pairResults: [.pending(UUID())])
        let ask = AskSpy()
        let session = try readySession(client, ask)

        let response = decode(session.handle(
            line: try request(NSNull(), "tools/call", [
                "name": MCPStdioServer.automationPairToolName,
            ]),
            ask: ask.send
        ))
        XCTAssertEqual(errorCode(response), -32600)
        XCTAssertNotNil(response?["id"] as? NSNull)
        XCTAssertEqual(client.pairCalls, 0)
    }

    // MARK: - Params

    func testUnknownParamsAreRejectedWithoutDispatch() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()

        let session = MCPStdioServer.Session(client: client)
        let badInitialize = decode(session.handle(
            line: try request(1, "initialize", ["unexpected": 1]),
            ask: ask.send
        ))
        XCTAssertEqual(errorCode(badInitialize), -32602)

        let validInitialize = try XCTUnwrap(try initialize(session, ask))
        XCTAssertNotNil(result(validInitialize))

        XCTAssertEqual(
            errorCode(decode(session.handle(
                line: try request(2, "ping", ["unexpected": 1]),
                ask: ask.send
            ))),
            -32602
        )

        let ready = try readySession(client, ask)
        XCTAssertEqual(
            errorCode(decode(ready.handle(
                line: try request(3, "tools/list", ["unexpected": 1]),
                ask: ask.send
            ))),
            -32602
        )
        XCTAssertEqual(
            errorCode(decode(ready.handle(
                line: try request(4, "tools/call", ["name": AppOperation.vpnConnect.rawValue, "unexpected": 1]),
                ask: ask.send
            ))),
            -32602
        )
        XCTAssertTrue(ask.calls.isEmpty)
        XCTAssertEqual(client.pairCalls, 0)
    }

    func testMetaIsAcceptedEverywhereAndNeverDispatchesForItself() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = MCPStdioServer.Session(client: client)
        let clientInfo: [String: Any] = ["name": "test", "version": "1"]
        let meta: [String: Any] = ["trace": "x"]

        let initResponse = decode(session.handle(
            line: try request(1, "initialize", [
                "protocolVersion": MCPStdioServer.protocolVersion,
                "capabilities": [String: Any](),
                "clientInfo": clientInfo,
                "_meta": meta,
            ]),
            ask: ask.send
        ))
        XCTAssertNotNil(result(initResponse))

        XCTAssertNil(session.handle(
            line: try notification("notifications/initialized", ["_meta": meta]),
            ask: ask.send
        ))

        let list = decode(session.handle(
            line: try request(2, "tools/list", ["cursor": "next", "_meta": meta]),
            ask: ask.send
        ))
        XCTAssertNotNil(result(list))

        let ping = decode(session.handle(
            line: try request(3, "ping", ["_meta": meta]),
            ask: ask.send
        ))
        XCTAssertNotNil(result(ping))

        let operation = decode(session.handle(
            line: try request(4, "tools/call", [
                "name": AppOperation.vpnConnect.rawValue,
                "_meta": meta,
            ]),
            ask: ask.send
        ))
        XCTAssertNotNil(result(operation))
        XCTAssertEqual(ask.calls, [.vpnConnect])
        XCTAssertEqual(client.pairCalls, 0)
    }

    func testAutomationPairIsZeroArgumentAndStrict() throws {
        let badArguments: [Any] = [
            NSNull(),
            [String](),
            "x",
            1,
            ["unexpected": "x"],
        ]
        for arguments in badArguments {
            let client = FakeMCPClient(pairResults: [.pending(UUID())])
            let ask = AskSpy()
            let session = try readySession(client, ask)

            let response = try call(
                session,
                ask,
                name: MCPStdioServer.automationPairToolName,
                arguments: arguments
            )
            XCTAssertEqual(errorCode(response), -32602, "\(arguments)")
            XCTAssertEqual(client.pairCalls, 0, "\(arguments)")
            XCTAssertTrue(ask.calls.isEmpty, "\(arguments)")
        }

        let invalidParamClient = FakeMCPClient(pairResults: [.pending(UUID())])
        let invalidParamAsk = AskSpy()
        let invalidParamSession = try readySession(invalidParamClient, invalidParamAsk)
        let invalidParam = decode(invalidParamSession.handle(
            line: try request(5, "tools/call", [
                "name": MCPStdioServer.automationPairToolName,
                "unexpected": 1,
            ]),
            ask: invalidParamAsk.send
        ))
        XCTAssertEqual(errorCode(invalidParam), -32602)
        XCTAssertEqual(invalidParamClient.pairCalls, 0)

        let validClient = FakeMCPClient(pairResults: [.pending(UUID())])
        let validAsk = AskSpy()
        let validSession = try readySession(validClient, validAsk)
        let valid = try pairCall(validSession, validAsk)
        XCTAssertEqual(isError(valid), false)
        XCTAssertEqual(validClient.pairCalls, 1)
        XCTAssertTrue(validAsk.calls.isEmpty)
    }

    func testAutomationPairNotificationHasNoEffect() throws {
        let client = FakeMCPClient(pairResults: [.pending(UUID())])
        let ask = AskSpy()
        let session = try readySession(client, ask)

        XCTAssertNil(session.handle(
            line: try notification("tools/call", [
                "name": MCPStdioServer.automationPairToolName,
            ]),
            ask: ask.send
        ))
        XCTAssertEqual(client.pairCalls, 0)
        XCTAssertTrue(ask.calls.isEmpty)
    }

    func testStructurallyMalformedToolCallsAreInvalidParamsAndNeverDispatch() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = try readySession(client, ask)

        let cases: [Any?] = [
            nil,
            "not an object",
            NSNull(),
            ["arguments": [String: Any]()],
            ["name": 1],
            ["name": AppOperation.vpnConnect.rawValue, "arguments": [String: Any](), "unexpected": 1],
        ]
        for params in cases {
            var body: [String: Any] = ["jsonrpc": "2.0", "id": 6, "method": "tools/call"]
            if let params { body["params"] = params }
            let line = String(
                decoding: try JSONSerialization.data(withJSONObject: body),
                as: UTF8.self
            )

            let response = decode(session.handle(line: line, ask: ask.send))
            XCTAssertEqual(errorCode(response), -32602, "\(String(describing: params))")
            XCTAssertTrue(ask.calls.isEmpty, "\(String(describing: params))")
            XCTAssertEqual(client.pairCalls, 0, "\(String(describing: params))")
        }
    }

    // MARK: - Pre-pair tools

    func testBeforePairingAllOperationsUseTheOneShotAskTransport() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = try readySession(client, ask)

        for operation in AppOperation.allCases {
            let response = try XCTUnwrap(try call(session, ask, name: operation.rawValue))
            XCTAssertEqual(isError(response), false, operation.rawValue)
        }

        XCTAssertEqual(ask.calls, AppOperation.allCases)
        XCTAssertTrue(client.sent.isEmpty)
        XCTAssertEqual(client.pairCalls, 0)
    }

    func testStatusAcceptedAndUnchangedAreNotToolErrors() throws {
        let successes: [AppReply.Outcome] = [.status, .accepted, .unchanged]
        for outcome in successes {
            let client = FakeMCPClient()
            let ask = AskSpy()
            ask.reply = AppReply(outcome)
            let session = try readySession(client, ask)

            let response = try XCTUnwrap(try call(
                session,
                ask,
                name: AppOperation.vpnStatus.rawValue
            ))
            XCTAssertEqual(isError(response), false, "\(outcome)")
            XCTAssertEqual(ask.calls, [.vpnStatus])
        }
    }

    func testFailureOutcomesAreToolErrorsWithTheSanitizedOutcome() throws {
        let failures: [AppReply.Outcome] = [
            .denied, .unavailable, .untrusted, .timeout, .busy, .failed, .invalid,
        ]
        for outcome in failures {
            let client = FakeMCPClient()
            let ask = AskSpy()
            ask.reply = AppReply(outcome)
            let session = try readySession(client, ask)

            let response = try XCTUnwrap(try call(
                session,
                ask,
                name: AppOperation.remoteEnable.rawValue
            ))
            XCTAssertEqual(ask.calls, [.remoteEnable])

            XCTAssertEqual(isError(response), true, "\(outcome)")
            let payload = try XCTUnwrap(structured(response))
            XCTAssertEqual(payload["outcome"] as? String, outcome.rawValue)
            XCTAssertEqual(payload["ok"] as? Bool, false)
        }
    }

    func testDiagnosticsToolReturnsBothSanitizedSnapshots() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        ask.reply = AppReply(.status, vpn: .connected, remote: .attention, enabled: true)
        let session = try readySession(client, ask)

        let response = try XCTUnwrap(try call(
            session,
            ask,
            name: AppOperation.diagnosticsRun.rawValue
        ))
        XCTAssertEqual(ask.calls, [.diagnosticsRun])

        XCTAssertEqual(isError(response), false)
        let payload = try XCTUnwrap(structured(response))
        XCTAssertEqual(payload["outcome"] as? String, "status")
        XCTAssertEqual(payload["vpn"] as? String, "connected")
        XCTAssertEqual(payload["remote"] as? String, "attention")
        XCTAssertEqual(payload["enabled"] as? Bool, true)

        let body = try XCTUnwrap(text(response))
        XCTAssertTrue(body.contains("vpn: connected"))
        XCTAssertTrue(body.contains("remote: attention"))
        XCTAssertTrue(body.contains("enabled: true"))
    }

    func testUnknownToolIsAToolErrorWithoutEchoAndNeverRuns() throws {
        let marker = "SENTINEL-tool"
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = try readySession(client, ask)

        let response = try XCTUnwrap(try call(session, ask, name: marker))
        XCTAssertEqual(isError(response), true)
        XCTAssertFalse(String(describing: response).contains(marker))
        XCTAssertTrue(ask.calls.isEmpty)
        XCTAssertTrue(client.sent.isEmpty)
    }

    func testNullNonObjectAndNonEmptyArgumentsAreRejectedWithoutDispatch() throws {
        let badArguments: [Any] = [
            NSNull(),
            [String](),
            "x",
            1,
            ["unexpected": "x"],
        ]
        for arguments in badArguments {
            let client = FakeMCPClient()
            let ask = AskSpy()
            let session = try readySession(client, ask)

            let response = try call(
                session,
                ask,
                name: AppOperation.vpnConnect.rawValue,
                arguments: arguments
            )
            XCTAssertEqual(errorCode(response), -32602, "\(arguments)")
            XCTAssertTrue(ask.calls.isEmpty, "\(arguments)")
            XCTAssertTrue(client.sent.isEmpty, "\(arguments)")
        }
    }

    func testAbsentAndEmptyArgumentsAreAccepted() throws {
        let cases: [Any?] = [nil, [String: Any]()]
        for arguments in cases {
            let client = FakeMCPClient()
            let ask = AskSpy()
            ask.reply = AppReply(.accepted)
            let session = try readySession(client, ask)

            let response = try XCTUnwrap(try call(
                session,
                ask,
                name: AppOperation.vpnConnect.rawValue,
                arguments: arguments
            ))
            XCTAssertNil(response["error"])
            XCTAssertEqual(ask.calls, [.vpnConnect])
        }
    }

    // MARK: - Pairing

    func testPendingPairReturnsPublicFingerprintAndScopes() throws {
        let fingerprint = UUID()
        let client = FakeMCPClient(pairResults: [.pending(fingerprint)])
        let ask = AskSpy()
        let session = try readySession(client, ask)

        let response = try XCTUnwrap(try pairCall(session, ask))
        XCTAssertEqual(isError(response), false)
        XCTAssertEqual(client.pairCalls, 1)
        XCTAssertTrue(ask.calls.isEmpty)
        XCTAssertTrue(client.sent.isEmpty)

        let payload = try XCTUnwrap(structured(response))
        XCTAssertEqual(payload["outcome"] as? String, "pending")
        XCTAssertEqual(payload["fingerprint"] as? String, fingerprint.uuidString)
        XCTAssertEqual(payload["ok"] as? Bool, true)
        let scopes = try XCTUnwrap(payload["availableScopes"] as? [String])
        XCTAssertEqual(scopes, [
            AppOperation.vpnStatus.rawValue,
            AppOperation.vpnConnect.rawValue,
            AppOperation.vpnDisconnect.rawValue,
        ])

        let body = try XCTUnwrap(text(response))
        XCTAssertTrue(body.contains(fingerprint.uuidString))
        XCTAssertTrue(body.contains("LOCAL Settings"))
        XCTAssertTrue(body.contains("no alert opens automatically"))
        XCTAssertTrue(body.contains("select only the subset"))
        XCTAssertTrue(body.contains("vpn_status, vpn_connect and vpn_disconnect"))
        XCTAssertTrue(body.contains("not a credential"))
        XCTAssertFalse(body.contains("secret"))
        XCTAssertFalse(body.contains("password"))
        XCTAssertFalse(body.contains("token"))
    }

    func testSecondPairWhilePendingAndConnectedIsBusy() throws {
        let first = UUID()
        let second = UUID()
        let client = FakeMCPClient(pairResults: [.pending(first), .pending(second)])
        let ask = AskSpy()
        let session = try readySession(client, ask)

        let initial = try XCTUnwrap(try pairCall(session, ask, id: 3))
        XCTAssertEqual(structured(initial)?["fingerprint"] as? String, first.uuidString)
        XCTAssertTrue(client.isConnected)

        let repeated = try XCTUnwrap(try pairCall(session, ask, id: 4))
        XCTAssertEqual(isError(repeated), true)
        XCTAssertEqual(structured(repeated)?["outcome"] as? String, "busy")
        XCTAssertNil(structured(repeated)?["fingerprint"])
        XCTAssertFalse(String(describing: repeated).contains(first.uuidString))
        XCTAssertFalse((text(repeated) ?? "").contains(first.uuidString))
        XCTAssertEqual(client.pairCalls, 1)
        XCTAssertEqual(client.closeCalls, 0)
        XCTAssertTrue(client.sent.isEmpty)
        XCTAssertTrue(ask.calls.isEmpty)
    }

    func testPendingButDisconnectedPairIsFresh() throws {
        let first = UUID()
        let second = UUID()
        let client = FakeMCPClient(pairResults: [.pending(first), .pending(second)])
        let ask = AskSpy()
        let session = try readySession(client, ask)

        let initial = try XCTUnwrap(try pairCall(session, ask, id: 3))
        XCTAssertEqual(structured(initial)?["fingerprint"] as? String, first.uuidString)

        client.isConnected = false
        let fresh = try XCTUnwrap(try pairCall(session, ask, id: 4))
        XCTAssertEqual(isError(fresh), false)
        XCTAssertEqual(structured(fresh)?["outcome"] as? String, "pending")
        XCTAssertEqual(structured(fresh)?["fingerprint"] as? String, second.uuidString)
        XCTAssertEqual(client.closeCalls, 1)
        XCTAssertEqual(client.pairCalls, 2)
        XCTAssertTrue(client.isConnected)
        XCTAssertTrue(ask.calls.isEmpty)
    }

    func testAfterPairingOnlyTheThreeVPNScopesUseTheRetainedChannel() throws {
        let fingerprint = UUID()
        let client = FakeMCPClient(pairResults: [.pending(fingerprint)])
        let ask = AskSpy()
        let session = try readySession(client, ask)
        _ = try pairCall(session, ask)

        client.sendReply = AppReply(.accepted)
        for operation in [AppOperation.vpnStatus, .vpnConnect, .vpnDisconnect] {
            let response = try XCTUnwrap(try call(session, ask, name: operation.rawValue))
            XCTAssertEqual(isError(response), false, operation.rawValue)
        }
        XCTAssertEqual(client.sent, [.vpnStatus, .vpnConnect, .vpnDisconnect])
        XCTAssertTrue(ask.calls.isEmpty)

        for operation in [AppOperation.remoteEnable, .remoteStatus, .diagnosticsRun] {
            let response = try XCTUnwrap(try call(session, ask, name: operation.rawValue))
            XCTAssertEqual(isError(response), true, operation.rawValue)
            let payload = try XCTUnwrap(structured(response))
            XCTAssertEqual(payload["outcome"] as? String, "unavailable")
        }
        XCTAssertEqual(client.sent, [.vpnStatus, .vpnConnect, .vpnDisconnect])
        XCTAssertTrue(ask.calls.isEmpty)
        XCTAssertEqual(client.closeCalls, 0)
    }

    func testHealthyRetainedRefusalsAndFailuresDoNotCloseOrLoseTheGrant() throws {
        let client = FakeMCPClient(pairResults: [.pending(UUID())])
        let ask = AskSpy()
        let session = try readySession(client, ask)
        _ = try pairCall(session, ask)

        let failures: [AppReply.Outcome] = [.denied, .busy, .failed, .unavailable]
        for (index, outcome) in failures.enumerated() {
            client.sendReply = AppReply(outcome)
            let response = try XCTUnwrap(try call(
                session,
                ask,
                id: 10 + index,
                name: AppOperation.vpnStatus.rawValue
            ))
            XCTAssertEqual(isError(response), true, "\(outcome)")
            XCTAssertEqual(structured(response)?["outcome"] as? String, outcome.rawValue)
            XCTAssertEqual(client.closeCalls, 0, "\(outcome)")
            XCTAssertTrue(client.isConnected, "\(outcome)")
            XCTAssertTrue(ask.calls.isEmpty, "\(outcome)")
        }

        client.sendReply = AppReply(.accepted)
        let recovered = try XCTUnwrap(try call(
            session,
            ask,
            id: 20,
            name: AppOperation.vpnConnect.rawValue
        ))
        XCTAssertEqual(isError(recovered), false)
        XCTAssertEqual(client.sent, [
            .vpnStatus, .vpnStatus, .vpnStatus, .vpnStatus, .vpnConnect,
        ])
        XCTAssertEqual(client.closeCalls, 0)
        XCTAssertTrue(ask.calls.isEmpty)
    }

    func testTimeoutInvalidAndUntrustedAreFatalEvenWhenConnected() throws {
        for (outcome, disconnect) in [
            (AppReply.Outcome.timeout, false), (.invalid, false),
            (.untrusted, false), (.untrusted, true),
        ] {
            let client = FakeMCPClient(pairResults: [.pending(UUID())])
            let ask = AskSpy()
            let session = try readySession(client, ask)
            _ = try pairCall(session, ask)

            client.isConnected = true
            // A real untrusted verification result closes the socket before
            // returning; preserve that reply rather than relabeling it.
            client.disconnectOnSend = disconnect
            client.sendReply = AppReply(outcome)
            let response = try XCTUnwrap(try call(
                session,
                ask,
                id: 10,
                name: AppOperation.vpnStatus.rawValue
            ))
            XCTAssertEqual(isError(response), true, "\(outcome)")
            XCTAssertEqual(client.closeCalls, 1, "\(outcome)")
            XCTAssertFalse(client.isConnected, "\(outcome)")
            XCTAssertTrue(ask.calls.isEmpty, "\(outcome)")

            let payload = try XCTUnwrap(structured(response))
            XCTAssertEqual(payload["outcome"] as? String, outcome.rawValue, "\(outcome)")
            XCTAssertEqual(payload["ok"] as? Bool, false, "\(outcome)")
            XCTAssertTrue(payload["vpn"] is NSNull, "\(outcome)")
            XCTAssertTrue(payload["remote"] is NSNull, "\(outcome)")
            XCTAssertTrue(payload["enabled"] is NSNull, "\(outcome)")
            let body = try XCTUnwrap(text(response))
            XCTAssertTrue(body.contains("vpn status: \(outcome.rawValue)"), "\(outcome)")
            if outcome == .untrusted {
                XCTAssertTrue(body.contains("could not verify the signing identity"), "\(outcome)")
                XCTAssertFalse(body.contains("no longer usable"), "\(outcome)")
            }

            let closed = try XCTUnwrap(try call(
                session,
                ask,
                id: 11,
                name: AppOperation.vpnConnect.rawValue
            ))
            XCTAssertEqual(isError(closed), true, "\(outcome)")
            XCTAssertEqual(client.sent, [.vpnStatus], "\(outcome)")
            XCTAssertTrue(ask.calls.isEmpty, "\(outcome)")
        }
    }

    func testPairRefusalFailsClosedAndAllowsAFreshDeliberatePair() throws {
        let replacement = UUID()
        let client = FakeMCPClient(pairResults: [
            .refused(.denied),
            .pending(replacement),
        ])
        let ask = AskSpy()
        let session = try readySession(client, ask)

        let refused = try XCTUnwrap(try pairCall(session, ask, id: 3))
        XCTAssertEqual(isError(refused), true)
        XCTAssertEqual(structured(refused)?["outcome"] as? String, "denied")
        XCTAssertEqual(client.pairCalls, 1)
        XCTAssertTrue(ask.calls.isEmpty)

        let status = try XCTUnwrap(try call(session, ask, id: 4, name: AppOperation.vpnStatus.rawValue))
        XCTAssertEqual(isError(status), true)
        XCTAssertTrue(client.sent.isEmpty)
        XCTAssertTrue(ask.calls.isEmpty)

        let remote = try XCTUnwrap(try call(session, ask, id: 5, name: AppOperation.remoteEnable.rawValue))
        XCTAssertEqual(isError(remote), true)
        XCTAssertTrue(client.sent.isEmpty)
        XCTAssertTrue(ask.calls.isEmpty)

        let fresh = try XCTUnwrap(try pairCall(session, ask, id: 6))
        XCTAssertEqual(isError(fresh), false)
        XCTAssertEqual(structured(fresh)?["fingerprint"] as? String, replacement.uuidString)
        XCTAssertEqual(client.pairCalls, 2)
        XCTAssertEqual(client.closeCalls, 1)
        XCTAssertTrue(ask.calls.isEmpty)

        let pairedStatus = try XCTUnwrap(try call(session, ask, id: 7, name: AppOperation.vpnStatus.rawValue))
        XCTAssertEqual(isError(pairedStatus), false)
        XCTAssertEqual(client.sent, [.vpnStatus])
        XCTAssertTrue(ask.calls.isEmpty)
    }

    func testRetainedFailureFailsClosedWithoutFallbackAndAllowsAFreshPair() throws {
        let first = UUID()
        let second = UUID()
        let client = FakeMCPClient(pairResults: [.pending(first)])
        let ask = AskSpy()
        let session = try readySession(client, ask)
        _ = try pairCall(session, ask)

        // The socket drops while the request is in flight, after preflight.
        client.isConnected = true
        client.disconnectOnSend = true
        client.sendReply = AppReply(.unavailable)
        let lost = try XCTUnwrap(try call(session, ask, id: 4, name: AppOperation.vpnStatus.rawValue))
        XCTAssertEqual(isError(lost), true)
        XCTAssertEqual(structured(lost)?["outcome"] as? String, "unavailable")
        XCTAssertEqual(client.sent, [.vpnStatus])
        XCTAssertEqual(client.closeCalls, 1)
        XCTAssertFalse(client.isConnected)
        XCTAssertTrue(ask.calls.isEmpty)

        let closed = try XCTUnwrap(try call(session, ask, id: 5, name: AppOperation.vpnConnect.rawValue))
        XCTAssertEqual(isError(closed), true)
        XCTAssertEqual(client.sent, [.vpnStatus])
        XCTAssertTrue(ask.calls.isEmpty)

        client.pairResults = [.pending(second)]
        client.disconnectOnSend = false
        client.sendReply = AppReply(.accepted)
        let fresh = try XCTUnwrap(try pairCall(session, ask, id: 6))
        XCTAssertEqual(isError(fresh), false)
        XCTAssertEqual(structured(fresh)?["fingerprint"] as? String, second.uuidString)
        XCTAssertEqual(client.pairCalls, 2)
        XCTAssertEqual(client.closeCalls, 2)

        let restored = try XCTUnwrap(try call(session, ask, id: 7, name: AppOperation.vpnStatus.rawValue))
        XCTAssertEqual(isError(restored), false)
        XCTAssertEqual(client.sent, [.vpnStatus, .vpnStatus])
        XCTAssertTrue(ask.calls.isEmpty)
    }

    func testClosedRetainedChannelIsNotMislabeledUntrustedAndRequiresFreshPair() throws {
        let client = FakeMCPClient(pairResults: [.pending(UUID())])
        let ask = AskSpy()
        let session = try readySession(client, ask)
        _ = try pairCall(session, ask)

        client.sendReply = AppReply(.status, vpn: .connected)
        let first = try XCTUnwrap(try call(session, ask, id: 4, name: AppOperation.vpnStatus.rawValue))
        XCTAssertEqual(isError(first), false)
        XCTAssertEqual(client.sent, [.vpnStatus])

        // Revoking trust closes the socket. If send were reached, it verifies
        // the peer before liveness and would return .untrusted.
        client.isConnected = false
        client.sendReply = AppReply(.untrusted)

        let lost = try XCTUnwrap(try call(session, ask, id: 5, name: AppOperation.vpnStatus.rawValue))
        XCTAssertEqual(isError(lost), true)
        let payload = try XCTUnwrap(structured(lost))
        XCTAssertEqual(payload["ok"] as? Bool, false)
        XCTAssertEqual(payload["outcome"] as? String, "unavailable")
        let body = try XCTUnwrap(text(lost))
        XCTAssertTrue(body.contains("no longer usable"))
        XCTAssertTrue(body.contains("automation_pair"))
        XCTAssertFalse(body.contains("untrusted"))
        XCTAssertFalse(body.contains("revoked"))
        XCTAssertEqual(client.sent, [.vpnStatus], "preflight must not send on an unusable channel")
        XCTAssertEqual(client.closeCalls, 1)
        XCTAssertFalse(client.isConnected)
        XCTAssertTrue(ask.calls.isEmpty)

        let closed = try XCTUnwrap(try call(session, ask, id: 6, name: AppOperation.vpnConnect.rawValue))
        XCTAssertEqual(isError(closed), true)
        XCTAssertEqual(structured(closed)?["outcome"] as? String, "unavailable")
        XCTAssertTrue((text(closed) ?? "").contains("automation_pair"))
        XCTAssertEqual(client.sent, [.vpnStatus])
        XCTAssertEqual(client.closeCalls, 1)
        XCTAssertTrue(ask.calls.isEmpty)
    }

    func testNoCrossSessionLeakage() throws {
        let first = UUID()
        let second = UUID()
        let clientA = FakeMCPClient(pairResults: [.pending(first)])
        let clientB = FakeMCPClient(pairResults: [.pending(second)])
        let askA = AskSpy()
        let askB = AskSpy()
        let sessionA = try readySession(clientA, askA)
        let sessionB = try readySession(clientB, askB)

        _ = try pairCall(sessionA, askA)

        let aStatus = try XCTUnwrap(try call(sessionA, askA, id: 4, name: AppOperation.vpnStatus.rawValue))
        XCTAssertEqual(isError(aStatus), false)
        XCTAssertEqual(clientA.sent, [.vpnStatus])
        XCTAssertTrue(askA.calls.isEmpty)

        let bStatus = try XCTUnwrap(try call(sessionB, askB, id: 4, name: AppOperation.vpnStatus.rawValue))
        XCTAssertEqual(isError(bStatus), false)
        XCTAssertEqual(askB.calls, [.vpnStatus])
        XCTAssertTrue(clientB.sent.isEmpty)
        XCTAssertEqual(clientB.pairCalls, 0)

        _ = try pairCall(sessionB, askB, id: 5)
        XCTAssertEqual(clientB.pairCalls, 1)
        let bPaired = try XCTUnwrap(try call(sessionB, askB, id: 6, name: AppOperation.vpnDisconnect.rawValue))
        XCTAssertEqual(isError(bPaired), false)
        XCTAssertEqual(clientB.sent, [.vpnDisconnect])
        XCTAssertEqual(clientA.sent, [.vpnStatus])
        XCTAssertEqual(askA.calls, [])
        XCTAssertEqual(askB.calls, [.vpnStatus])
    }

    // MARK: - Bounded and strict

    func testMalformedJSONIsAParseErrorWithoutEcho() throws {
        let marker = "SENTINEL-malformed"
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = MCPStdioServer.Session(client: client)

        let response = decode(session.handle(
            line: "{\"jsonrpc\": \(marker)",
            ask: ask.send
        ))
        XCTAssertEqual(errorCode(response), -32700)
        XCTAssertNotNil(response?["id"] as? NSNull)
        XCTAssertFalse(String(describing: response).contains(marker))
        XCTAssertTrue(ask.calls.isEmpty)
        XCTAssertEqual(client.pairCalls, 0)
    }

    func testOversizeLineIsRejectedBeforeParsingWithoutEcho() throws {
        let marker = "SENTINEL-oversize"
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = MCPStdioServer.Session(client: client)
        let padding = String(repeating: "a", count: MCPStdioServer.maxRequestBytes)
        let line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"pad\":\"\(padding)\",\"marker\":\"\(marker)\"}"
        XCTAssertGreaterThan(line.utf8.count, MCPStdioServer.maxRequestBytes)

        let response = decode(session.handle(line: line, ask: ask.send))
        XCTAssertEqual(errorCode(response), -32600)
        XCTAssertNotNil(response?["id"] as? NSNull)
        XCTAssertFalse(String(describing: response).contains(marker))
        XCTAssertTrue(ask.calls.isEmpty)
    }

    func testUnknownMethodIsAnErrorWithoutEcho() throws {
        let marker = "SENTINEL-method"
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = MCPStdioServer.Session(client: client)

        let response = decode(session.handle(
            line: try request(9, marker),
            ask: ask.send
        ))
        XCTAssertEqual(errorCode(response), -32601)
        XCTAssertEqual((response?["id"] as? NSNumber)?.intValue, 9)
        XCTAssertFalse(String(describing: response).contains(marker))
        XCTAssertTrue(ask.calls.isEmpty)
    }

    func testWrongJSONRPCVersionIsAnInvalidRequest() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = MCPStdioServer.Session(client: client)
        let body: [String: Any] = ["jsonrpc": "1.0", "id": 1, "method": "ping"]
        let line = String(
            decoding: try JSONSerialization.data(withJSONObject: body),
            as: UTF8.self
        )

        let response = decode(session.handle(line: line, ask: ask.send))
        XCTAssertEqual(errorCode(response), -32600)
        XCTAssertEqual((response?["id"] as? NSNumber)?.intValue, 1)
    }

    func testEmptyLinesAreIgnored() {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = MCPStdioServer.Session(client: client)
        XCTAssertNil(session.handle(line: "", ask: ask.send))
        XCTAssertNil(session.handle(line: "   \n", ask: ask.send))
        XCTAssertTrue(ask.calls.isEmpty)
        XCTAssertEqual(client.pairCalls, 0)
    }

    func testUnknownNotificationIsIgnored() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let session = MCPStdioServer.Session(client: client)
        XCTAssertNil(session.handle(
            line: try notification("notifications/cancelled", ["requestId": 1]),
            ask: ask.send
        ))
        XCTAssertTrue(ask.calls.isEmpty)
        XCTAssertEqual(client.pairCalls, 0)
    }

    // MARK: - Framing and lifecycle

    func testMalformedUTF8LineIsAParseErrorAndDoesNotAct() {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let (output, exit) = runStream(Data([0xFF, 0xFE, 0x0A]), ask: ask, client: client)

        XCTAssertEqual(exit, .ok)
        XCTAssertEqual(client.closeCalls, 1)
        XCTAssertTrue(ask.calls.isEmpty)
        XCTAssertEqual(client.pairCalls, 0)

        let lines = responses(output)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(errorCode(lines.first), -32700)
    }

    func testTruncatedLineWithoutNewlineDoesNotAct() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let initializeLine = try request(1, "initialize")
        let initialized = try notification("notifications/initialized")
        let callLine = try request(2, "tools/call", [
            "name": AppOperation.vpnConnect.rawValue,
        ])
        let payload = Data((initializeLine + "\n" + initialized + "\n" + callLine).utf8)

        let (output, exit) = runStream(payload, ask: ask, client: client)
        XCTAssertEqual(exit, .ok)
        XCTAssertEqual(client.closeCalls, 1)
        XCTAssertTrue(ask.calls.isEmpty, "a line without its newline must not be dispatched")
        XCTAssertTrue(client.sent.isEmpty)

        let lines = responses(output)
        XCTAssertEqual(lines.count, 2) // initialize answer + parse error
        XCTAssertNotNil(result(lines.first))
        XCTAssertEqual(errorCode(lines.last), -32700)
    }

    func testCompleteLinesDispatchAndTheInitializedNotificationIsSilent() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        ask.reply = AppReply(.accepted)
        let initializeLine = try request(1, "initialize")
        let initialized = try notification("notifications/initialized")
        let callLine = try request(2, "tools/call", [
            "name": AppOperation.vpnConnect.rawValue,
        ])
        let payload = Data((initializeLine + "\n" + initialized + "\n" + callLine + "\n").utf8)

        let (output, exit) = runStream(payload, ask: ask, client: client)
        XCTAssertEqual(exit, .ok)
        XCTAssertEqual(client.closeCalls, 1)
        XCTAssertEqual(ask.calls, [.vpnConnect])
        XCTAssertTrue(client.sent.isEmpty)

        let lines = responses(output)
        XCTAssertEqual(lines.count, 2) // initialize answer + tools/call result
        XCTAssertNotNil(result(lines.first))
        XCTAssertEqual(isError(lines.last), false)
    }

    func testMalformedJSONLineThroughTheFramingLoopDoesNotAct() {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let (output, exit) = runStream(Data("{\"jsonrpc\":\n".utf8), ask: ask, client: client)

        XCTAssertEqual(exit, .ok)
        XCTAssertEqual(client.closeCalls, 1)
        XCTAssertTrue(ask.calls.isEmpty)

        let lines = responses(output)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(errorCode(lines.first), -32700)
    }

    func testEOFClosesExactlyOneClientPerSession() {
        let client = FakeMCPClient()
        let ask = AskSpy()
        var made = 0

        let exit = MCPStdioServer.run(
            ask: ask.send,
            makeClient: {
                made += 1
                return client
            },
            stream: MCPStdioServer.Stream(
                read: { nil },
                write: { _ in }
            )
        )

        XCTAssertEqual(exit, .ok)
        XCTAssertEqual(made, 1)
        XCTAssertEqual(client.closeCalls, 1)
        XCTAssertTrue(ask.calls.isEmpty)
    }

    func testOutputFailureEndsTheSessionAndCloses() throws {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let input = Data((try request(1, "initialize") + "\n").utf8)
        let stream = MCPStdioServer.Stream(
            read: { input },
            write: { _ in throw TestStreamError.write }
        )

        let exit = MCPStdioServer.run(
            ask: ask.send,
            makeClient: { client },
            stream: stream
        )

        XCTAssertEqual(exit, .failure)
        XCTAssertEqual(client.closeCalls, 1)
        XCTAssertTrue(ask.calls.isEmpty)
        XCTAssertEqual(client.pairCalls, 0)
    }

    func testInitializeRespondsOnLivePipeBeforeInputCloses() throws {
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let client = FakeMCPClient()
        let ask = AskSpy()
        let done = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var exitCode: CLIExitCode?
        let serverOutput = outputPipe.fileHandleForWriting

        DispatchQueue.global().async {
            let exit = MCPStdioServer.run(
                ask: ask.send,
                makeClient: { client },
                input: inputPipe.fileHandleForReading,
                output: serverOutput
            )
            lock.lock()
            exitCode = exit
            lock.unlock()
            try? serverOutput.close()
            done.signal()
        }

        let inputWriter = inputPipe.fileHandleForWriting
        var received = Data()
        let line = try request(1, "initialize")
        try inputWriter.write(contentsOf: Data((line + "\n").utf8))

        let fd = outputPipe.fileHandleForReading.fileDescriptor
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, 2000)
        if ready == 1, descriptor.revents & Int16(POLLIN) != 0 {
            var bytes = [UInt8](repeating: 0, count: 8192)
            let count = bytes.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress, $0.count)
            }
            if count > 0 { received = Data(bytes[0..<count]) }
        }

        try? inputWriter.close()
        XCTAssertEqual(ready, 1, "server must reply while the input pipe stays open")
        let firstLine = String(decoding: received, as: UTF8.self)
            .split(separator: "\n").first.map(String.init)
        let response = decode(firstLine)
        XCTAssertEqual(result(response)?["protocolVersion"] as? String, MCPStdioServer.protocolVersion)
        XCTAssertEqual(done.wait(timeout: .now() + 3), .success)
        lock.lock()
        let exit = exitCode
        lock.unlock()
        XCTAssertEqual(exit, .ok)
        XCTAssertEqual(client.closeCalls, 1)
        XCTAssertTrue(ask.calls.isEmpty)
    }

    func testReadFailureEndsTheSessionAndCloses() {
        let client = FakeMCPClient()
        let ask = AskSpy()
        let stream = MCPStdioServer.Stream(
            read: { throw TestStreamError.read },
            write: { _ in }
        )

        let exit = MCPStdioServer.run(
            ask: ask.send,
            makeClient: { client },
            stream: stream
        )

        XCTAssertEqual(exit, .failure)
        XCTAssertEqual(client.closeCalls, 1)
        XCTAssertTrue(ask.calls.isEmpty)
    }
}
